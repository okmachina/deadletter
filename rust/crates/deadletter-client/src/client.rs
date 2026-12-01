//! The thin deadletter layer over `jmap-client`.
//!
//! `jmap-client` (Stalwart, Apache-2.0 OR MIT) implements the JMAP protocol:
//! session discovery, request building, all the typed method helpers. This
//! module adds only what is deadletter-specific:
//!
//! * sign-in against our worker (Basic password or `dl_…` bearer token),
//! * the calls the Swift `DeadletterKit` client makes, in the same shapes
//!   (mailboxes, paged email lists, full detail, seen/flagged, move,
//!   delete, send, blob upload/download),
//! * live updates: `poll_mailbox` keeps a [`MailboxSync`] per list and
//!   applies `Email/queryChanges` incrementally instead of reloading.
//!
//! One call cannot go through `jmap-client`'s typed API:
//! `Email/queryChanges`. RFC 8620 §5.6 says the response carries
//! `oldQueryState`, `newQueryState` and `added` as `[{id, index}]`, and
//! `jmap-client`'s `QueryChangesResponse` is strict about that shape. Our
//! server instead returns `oldState`, `newState`, `hasMoreChanges` and
//! `added` as plain `[Id]` (see `models::LenientQueryChanges`). So
//! `email_query_changes` posts the raw envelope with `reqwest` and parses
//! leniently; it accepts both shapes, so it keeps working if the server
//! is fixed to the RFC shape. The request itself is identical either way.
//!
//! A second adjustment: every request built through `jmap-client`
//! has its `using` list narrowed to core, mail and submission (see
//! `DeadletterClient::request`). `jmap-client` announces eleven
//! capabilities by default; our server 400s on any it does not support.
//!
//! A third: patch removals go through the raw call path, not the
//! builder. `jmap-client`'s patch map is `HashMap<String, bool>`, so
//! clearing a keyword or a mailbox membership is emitted as `false` —
//! and our server (like the RFC's patch rules) only accepts `true` to
//! add and `null` to remove, rejecting `false` with
//! `invalidProperties`. `set_keyword` and `send` therefore post raw
//! envelopes with `null` removals, exactly as DeadletterKit does.

use jmap_client::client::{Client, Credentials};
use jmap_client::core::query::Filter;
use jmap_client::core::response::{EmailGetResponse, EmailSetResponse, IdentityGetResponse};
use jmap_client::email::{self, BodyProperty, Email as JmapEmail, Property as EmailProperty};
use jmap_client::mailbox::{Property as MailboxProperty, Role};
use reqwest::header::{AUTHORIZATION, CONTENT_TYPE};
use serde_json::{json, Value};

use crate::error::{Error, Result};
use crate::models::{
    Attachment, Draft, EmailAddress, EmailDetail, EmailPage, EmailSummary, LenientQueryChanges,
    Mailbox, QueryChanges,
};
use crate::sync::MailboxSync;

/// How the client signs in.
#[derive(Debug, Clone)]
pub enum SignIn {
    /// The account's address and password (HTTP Basic).
    Password { username: String, password: String },
    /// An app token (`dl_…`), sent as a bearer token.
    Token(String),
}

/// The JMAP capabilities this client announces, matching DeadletterKit.
const USING: [&str; 3] = [
    "urn:ietf:params:jmap:core",
    "urn:ietf:params:jmap:mail",
    "urn:ietf:params:jmap:submission",
];

/// Properties of a list row, mirroring `EmailSummary.properties`.
const SUMMARY_PROPERTIES: [EmailProperty; 10] = [
    EmailProperty::Id,
    EmailProperty::ThreadId,
    EmailProperty::MailboxIds,
    EmailProperty::Keywords,
    EmailProperty::From,
    EmailProperty::To,
    EmailProperty::Subject,
    EmailProperty::Preview,
    EmailProperty::ReceivedAt,
    EmailProperty::HasAttachment,
];

/// Properties of a full email, mirroring `JMAPClient.email` in DeadletterKit.
const DETAIL_PROPERTIES: [EmailProperty; 20] = [
    EmailProperty::Id,
    EmailProperty::ThreadId,
    EmailProperty::MailboxIds,
    EmailProperty::Keywords,
    EmailProperty::From,
    EmailProperty::To,
    EmailProperty::Subject,
    EmailProperty::Preview,
    EmailProperty::ReceivedAt,
    EmailProperty::HasAttachment,
    EmailProperty::Cc,
    EmailProperty::Bcc,
    EmailProperty::ReplyTo,
    EmailProperty::SentAt,
    EmailProperty::MessageId,
    EmailProperty::References,
    EmailProperty::TextBody,
    EmailProperty::HtmlBody,
    EmailProperty::Attachments,
    EmailProperty::BodyValues,
];

/// A JMAP client for one deadletter account.
pub struct DeadletterClient {
    inner: Client,
    /// The `Authorization` header value, reused by the raw queryChanges call.
    auth: String,
    /// Blocking HTTP client for the raw call only.
    http: reqwest::blocking::Client,
}

impl DeadletterClient {
    /// Fetches the session at `<server>/.well-known/jmap` and signs in.
    /// `server` is the service's origin, e.g. `https://mail.example.com`.
    pub fn connect(server: &str, sign_in: SignIn) -> Result<Self> {
        let credentials = match sign_in {
            SignIn::Password { username, password } => Credentials::basic(&username, &password),
            SignIn::Token(token) => Credentials::bearer(token),
        };
        let inner = Client::new().credentials(credentials).connect(server)?;
        let auth = inner
            .headers()
            .get(AUTHORIZATION)
            .and_then(|v| v.to_str().ok())
            .unwrap_or_default()
            .to_string();
        let http = reqwest::blocking::Client::builder()
            .timeout(std::time::Duration::from_secs(30))
            .build()?;
        Ok(DeadletterClient { inner, auth, http })
    }

    /// The account id for the user's mail account.
    pub fn account_id(&self) -> &str {
        self.inner.default_account_id()
    }

    /// A request builder whose `using` list is restricted to the
    /// capabilities our server supports (core, mail, submission).
    ///
    /// `jmap-client`'s `Client::build` announces eleven capabilities,
    /// including Contacts, Calendars, WebSocket, Sieve, Blob, Quota and
    /// Principals. Our server rejects any `using` entry it does not know
    /// with a request-level `unknownCapability` (RFC 8620 §3.6.1, HTTP
    /// 400), so every call built the default way fails before it starts.
    /// Narrowing `using` to what the call actually needs is also what
    /// the RFC intends: a client lists the capabilities it wishes to use.
    fn request(&self) -> jmap_client::core::request::Request<'_> {
        let mut request = self.inner.build();
        request.using = vec![
            jmap_client::URI::Core,
            jmap_client::URI::Mail,
            jmap_client::URI::Submission,
        ];
        request
    }

    /// The signed-in username (the account address).
    pub fn username(&self) -> String {
        self.inner.session().username().to_string()
    }

    /// All mailboxes, standard ones first. Mirrors `JMAPClient.mailboxes`.
    pub fn mailboxes(&self) -> Result<Vec<Mailbox>> {
        let mut request = self.request();
        request.get_mailbox().properties([
            MailboxProperty::Id,
            MailboxProperty::Name,
            MailboxProperty::ParentId,
            MailboxProperty::Role,
            MailboxProperty::SortOrder,
            MailboxProperty::TotalEmails,
            MailboxProperty::UnreadEmails,
        ]);
        let list = request
            .send()?
            .unwrap_method_responses()
            .pop()
            .ok_or_else(|| Error::InvalidResponse("no Mailbox/get response".into()))?
            .unwrap_get_mailbox()?
            .take_list();
        Ok(Mailbox::ordered(
            list.iter().map(mailbox_from_jmap).collect(),
        ))
    }

    /// The id of the mailbox with `role` (`inbox`, `sent`, `trash`, …).
    pub fn mailbox_id(&self, role: &str) -> Result<Option<String>> {
        Ok(self
            .mailboxes()?
            .into_iter()
            .find(|m| m.role.as_deref() == Some(role))
            .map(|m| m.id))
    }

    /// A page of emails in `mailbox`, newest first, optionally matching
    /// `search`. Mirrors `JMAPClient.emails`. The returned page carries the
    /// `queryState` to poll with.
    pub fn emails(
        &self,
        mailbox: Option<&str>,
        search: Option<&str>,
        position: i32,
        limit: usize,
    ) -> Result<EmailPage> {
        let mut request = self.request();
        let query = request.query_email();
        let mut conditions = Vec::new();
        if let Some(mailbox) = mailbox {
            conditions.push(email::query::Filter::in_mailbox(mailbox));
        }
        if let Some(search) = search {
            if !search.is_empty() {
                conditions.push(email::query::Filter::text(search));
            }
        }
        if !conditions.is_empty() {
            query.filter(Filter::and(conditions));
        }
        query.sort([email::query::Comparator::received_at().descending()]);
        query.position(position);
        query.limit(limit);
        query.calculate_total(true);
        let ids_ref = query.result_reference();
        request
            .get_email()
            .ids_ref(ids_ref)
            .properties(SUMMARY_PROPERTIES);
        let mut responses = request.send()?.unwrap_method_responses();
        // Responses arrive in call order: [query, get].
        let mut get = responses
            .pop()
            .ok_or_else(|| Error::InvalidResponse("no Email/get response".into()))?
            .unwrap_get_email()?;
        let query_response = responses
            .pop()
            .ok_or_else(|| Error::InvalidResponse("no Email/query response".into()))?
            .unwrap_query_email()?;
        let order: Vec<String> = query_response.ids().to_vec();
        let mut by_id: std::collections::HashMap<String, EmailSummary> = get
            .take_list()
            .into_iter()
            .map(|email| {
                (
                    email.id().unwrap_or_default().to_string(),
                    summary_from_jmap(&email),
                )
            })
            .collect();
        // Email/get returns the list in the order asked, but keep the
        // query's order regardless.
        let emails = order
            .into_iter()
            .filter_map(|id| by_id.remove(&id))
            .collect();
        Ok(EmailPage {
            emails,
            position: query_response.position(),
            total: query_response.total().unwrap_or(0),
            query_state: query_response
                .can_calculate_changes()
                .then(|| query_response.query_state().to_string()),
        })
    }

    /// An email with its text and HTML bodies and attachments.
    /// Mirrors `JMAPClient.email`.
    pub fn email(&self, id: &str) -> Result<EmailDetail> {
        let mut request = self.request();
        let get = request.get_email().ids([id]);
        get.properties(DETAIL_PROPERTIES);
        get.arguments().fetch_text_body_values(true);
        get.arguments().fetch_html_body_values(true);
        get.arguments().body_properties([
            BodyProperty::PartId,
            BodyProperty::BlobId,
            BodyProperty::Size,
            BodyProperty::Name,
            BodyProperty::Type,
        ]);
        let mut list = request.send_single::<EmailGetResponse>()?.take_list();
        let email = list.pop().ok_or(Error::NotFound)?;
        Ok(detail_from_jmap(&email))
    }

    /// Sets or clears `$seen` on the given emails.
    pub fn set_seen(&self, ids: &[String], seen: bool) -> Result<()> {
        self.set_keyword(ids, "$seen", seen)
    }

    /// Sets or clears `$flagged` on the given emails.
    pub fn set_flagged(&self, ids: &[String], flagged: bool) -> Result<()> {
        self.set_keyword(ids, "$flagged", flagged)
    }

    /// Sets or clears one keyword on the given emails, in a single
    /// `Email/set` call.
    ///
    /// This goes through the raw call path, not `jmap-client`'s builder:
    /// the builder's patch map is `HashMap<String, bool>`, so a removal
    /// is emitted as `false` — and our server (like the RFC's patch
    /// rules) only accepts `true` to add and `null` to remove, rejecting
    /// `false` with `invalidProperties`.
    fn set_keyword(&self, ids: &[String], keyword: &str, set: bool) -> Result<()> {
        if ids.is_empty() {
            return Ok(());
        }
        let patch = if set { json!(true) } else { Value::Null };
        let mut update = serde_json::Map::new();
        for id in ids {
            update.insert(id.clone(), json!({ format!("keywords/{keyword}"): patch }));
        }
        let response = self.call_raw("Email/set", json!({ "update": update }))?;
        check_not_updated(&response)?;
        Ok(())
    }

    /// Moves emails into `mailbox`, out of every other mailbox.
    pub fn move_to(&self, ids: &[String], mailbox: &str) -> Result<()> {
        if ids.is_empty() {
            return Ok(());
        }
        let mut request = self.request();
        let set_req = request.set_email();
        for id in ids {
            set_req.update(id).mailbox_ids([mailbox]);
        }
        let mut response = request.send_single::<EmailSetResponse>()?;
        for id in ids {
            response.updated(id)?;
        }
        Ok(())
    }

    /// Moves emails to the Trash, or destroys them if they are already
    /// there. Mirrors `JMAPClient.delete`.
    pub fn delete(&self, emails: &[EmailSummary]) -> Result<()> {
        let trash = self.mailbox_id("trash")?;
        let (in_trash, elsewhere): (Vec<&EmailSummary>, Vec<&EmailSummary>) =
            emails.iter().partition(|email| {
                trash
                    .as_ref()
                    .map(|t| email.mailbox_ids.iter().any(|id| id == t))
                    .unwrap_or(true)
            });
        if !elsewhere.is_empty() {
            let trash = trash
                .ok_or_else(|| Error::InvalidResponse("the account has no Trash mailbox".into()))?;
            let ids: Vec<String> = elsewhere.iter().map(|e| e.id.clone()).collect();
            self.move_to(&ids, &trash)?;
        }
        if !in_trash.is_empty() {
            let ids: Vec<String> = in_trash.iter().map(|e| e.id.clone()).collect();
            let mut request = self.request();
            request.set_email().destroy(ids.iter().map(String::as_str));
            let mut response = request.send_single::<EmailSetResponse>()?;
            for id in &ids {
                response.destroyed(id)?;
            }
        }
        Ok(())
    }

    /// The identity to send from: the one matching the signed-in username,
    /// else the first. Returns `(id, email, name)`.
    pub fn identity(&self) -> Result<(String, String, String)> {
        let mut request = self.request();
        request.get_identity();
        let list = request.send_single::<IdentityGetResponse>()?.take_list();
        let username = self.username().to_lowercase();
        let chosen = list
            .iter()
            .find(|i| i.email().map(|e| e.to_lowercase()) == Some(username.clone()))
            .or_else(|| list.first());
        let identity = chosen.ok_or_else(|| {
            Error::InvalidResponse("the account has no identity to send from".into())
        })?;
        Ok((
            identity.id().unwrap_or_default().to_string(),
            identity.email().unwrap_or_default().to_string(),
            identity.name().unwrap_or_default().to_string(),
        ))
    }

    /// Sends `draft` and files it in Sent. Returns the sent email's id.
    /// Mirrors `JMAPClient.send`.
    ///
    /// This goes through the raw call path, not `jmap-client`'s builder:
    /// the `onSuccessUpdateEmail` patch removes the Drafts membership and
    /// the `$draft` keyword, which must be `null` — and the builder can
    /// only emit `true`/`false` for patch values (see `set_keyword`).
    pub fn send(&self, draft: &Draft) -> Result<String> {
        let (identity_id, identity_email, identity_name) = self.identity()?;
        let drafts = self
            .mailbox_id("drafts")?
            .ok_or_else(|| Error::InvalidResponse("the account has no Drafts mailbox".into()))?;
        let sent = self
            .mailbox_id("sent")?
            .ok_or_else(|| Error::InvalidResponse("the account has no Sent mailbox".into()))?;

        let mut email = json!({
            "mailboxIds": { drafts.clone(): true },
            "keywords": { "$draft": true, "$seen": true },
            "from": [{ "name": name_or_null(&identity_name), "email": identity_email }],
            "to": addresses_as_json(&draft.to),
            "subject": draft.subject,
            "bodyValues": { "body": { "value": draft.body } },
            "textBody": [{ "partId": "body", "type": "text/plain" }],
        });
        if !draft.cc.is_empty() {
            email["cc"] = addresses_as_json(&draft.cc);
        }
        if !draft.bcc.is_empty() {
            email["bcc"] = addresses_as_json(&draft.bcc);
        }
        if !draft.in_reply_to.is_empty() {
            email["inReplyTo"] = json!(draft.in_reply_to);
        }
        if !draft.references.is_empty() {
            email["references"] = json!(draft.references);
        }
        if !draft.attachments.is_empty() {
            email["attachments"] = json!(draft
                .attachments
                .iter()
                .map(|a| json!({
                    "blobId": a.blob_id,
                    "type": a.type_,
                    "name": a.name.as_deref().map(Value::from).unwrap_or(Value::Null),
                    "disposition": "attachment",
                }))
                .collect::<Vec<_>>());
        }

        let responses = self.call(&[
            ("Email/set", json!({ "create": { "draft": email } })),
            (
                "EmailSubmission/set",
                json!({
                    "create": { "send": { "identityId": identity_id, "emailId": "#draft" } },
                    "onSuccessUpdateEmail": { "#send": {
                        format!("mailboxIds/{drafts}"): Value::Null,
                        format!("mailboxIds/{sent}"): true,
                        "keywords/$draft": Value::Null,
                    } },
                }),
            ),
        ])?;
        let (set_name, set_args) = responses
            .first()
            .ok_or_else(|| Error::InvalidResponse("no Email/set response".into()))?;
        if set_name != "Email/set" {
            return Err(Error::InvalidResponse(format!(
                "expected Email/set, got {set_name}"
            )));
        }
        check_not_created(set_args, "draft")?;
        let created_id = set_args
            .get("created")
            .and_then(|c| c.get("draft"))
            .and_then(|d| d.get("id"))
            .and_then(Value::as_str)
            .ok_or_else(|| Error::InvalidResponse("the draft was not created".into()))?
            .to_string();
        let (sub_name, sub_args) = responses
            .get(1)
            .ok_or_else(|| Error::InvalidResponse("no EmailSubmission/set response".into()))?;
        if sub_name != "EmailSubmission/set" {
            return Err(Error::InvalidResponse(format!(
                "expected EmailSubmission/set, got {sub_name}"
            )));
        }
        check_not_created(sub_args, "send")?;
        Ok(created_id)
    }

    /// Uploads a file to attach to a draft.
    pub fn upload(
        &self,
        data: Vec<u8>,
        content_type: &str,
        name: Option<&str>,
    ) -> Result<Attachment> {
        let response = self.inner.upload(None, data, Some(content_type))?;
        Ok(Attachment {
            blob_id: response.blob_id().to_string(),
            name: name.map(str::to_string),
            type_: response.content_type().to_string(),
            size: response.size(),
        })
    }

    /// Downloads an attachment's bytes.
    pub fn download(&self, attachment: &Attachment) -> Result<Vec<u8>> {
        Ok(self.inner.download(&attachment.blob_id)?)
    }

    /// `Email/queryChanges` since `since_query_state` for one mailbox.
    /// Parsed leniently (see the module docs): our server's response shape
    /// differs from RFC 8620 §5.6, and `jmap-client`'s typed response
    /// cannot parse it.
    pub fn email_query_changes(
        &self,
        since_query_state: &str,
        mailbox: Option<&str>,
        max_changes: Option<usize>,
    ) -> Result<QueryChanges> {
        let mut args = json!({
            "sinceQueryState": since_query_state,
            "sort": [{"property": "receivedAt", "isAscending": false}],
        });
        if let Some(mailbox) = mailbox {
            args["filter"] = json!({ "inMailbox": mailbox });
        }
        if let Some(max) = max_changes {
            args["maxChanges"] = json!(max);
        }
        let raw = self.call_raw("Email/queryChanges", args)?;
        let parsed: LenientQueryChanges = serde_json::from_value(raw)?;
        Ok(parsed.into())
    }

    /// One live-update step for a mailbox list: if `sync` has no query
    /// state yet, does a full query and seeds it; otherwise polls
    /// `Email/queryChanges` and splices the changes into the cached id
    /// list, fetching summaries for the added ids. A
    /// `cannotCalculateChanges` answer falls back to a full query.
    pub fn poll_mailbox(
        &self,
        mailbox: &str,
        sync: &mut MailboxSync,
        limit: usize,
    ) -> Result<PollOutcome> {
        let Some(state) = sync.query_state.clone() else {
            let page = self.emails(Some(mailbox), None, 0, limit)?;
            sync.reset(
                page.query_state.clone().unwrap_or_default(),
                page.emails.iter().map(|e| e.id.clone()).collect(),
            );
            return Ok(PollOutcome {
                added: page.emails,
                removed: Vec::new(),
                new_query_state: sync.query_state.clone().unwrap_or_default(),
                full_refresh: true,
            });
        };
        let changes = match self.email_query_changes(&state, Some(mailbox), Some(100)) {
            Ok(changes) => changes,
            Err(Error::CannotCalculateChanges) => {
                let page = self.emails(Some(mailbox), None, 0, limit)?;
                sync.reset(
                    page.query_state.clone().unwrap_or_default(),
                    page.emails.iter().map(|e| e.id.clone()).collect(),
                );
                return Ok(PollOutcome {
                    added: page.emails,
                    removed: Vec::new(),
                    new_query_state: sync.query_state.clone().unwrap_or_default(),
                    full_refresh: true,
                });
            }
            Err(err) => return Err(err),
        };
        let added_ids = sync.apply(&changes);
        let added = if added_ids.is_empty() {
            Vec::new()
        } else {
            self.email_summaries(&added_ids)?
        };
        Ok(PollOutcome {
            added,
            removed: changes.removed,
            new_query_state: changes.new_query_state,
            full_refresh: false,
        })
    }

    /// Fetches summaries for the given ids, in the given order.
    /// Summaries for the given ids, in the order asked. The poll loop uses
    /// this to fetch just the emails queryChanges reported as added, so the
    /// list updates incrementally instead of reloading the whole page.
    pub fn email_summaries(&self, ids: &[String]) -> Result<Vec<EmailSummary>> {
        if ids.is_empty() {
            return Ok(Vec::new());
        }
        let mut request = self.request();
        request
            .get_email()
            .ids(ids.iter().map(String::as_str))
            .properties(SUMMARY_PROPERTIES);
        let list = request.send_single::<EmailGetResponse>()?.take_list();
        let mut by_id: std::collections::HashMap<String, EmailSummary> = list
            .into_iter()
            .map(|email| {
                (
                    email.id().unwrap_or_default().to_string(),
                    summary_from_jmap(&email),
                )
            })
            .collect();
        Ok(ids.iter().filter_map(|id| by_id.remove(id)).collect())
    }

    /// Sends one raw JMAP method call and returns its arguments object.
    /// `accountId` is added automatically, as in DeadletterKit's `call`.
    /// Prefer the typed API; this exists for the two shapes the typed API
    /// cannot express (see the module docs).
    fn call_raw(&self, method: &str, args: Value) -> Result<Value> {
        Ok(self
            .call(&[(method, args)])?
            .into_iter()
            .next()
            .ok_or_else(|| Error::InvalidResponse("no response".into()))?
            .1)
    }

    /// Sends raw JMAP method calls in one request and returns each
    /// response's arguments, in order, keyed by call id. Mirrors
    /// DeadletterKit's `call`.
    fn call(&self, calls: &[(&str, Value)]) -> Result<Vec<(String, Value)>> {
        let method_calls: Vec<Value> = calls
            .iter()
            .enumerate()
            .map(|(i, (method, args))| {
                let mut args = args.clone();
                if args.get("accountId").is_none() {
                    args["accountId"] = json!(self.account_id());
                }
                json!([method, args, i.to_string()])
            })
            .collect();
        let body = json!({
            "using": USING,
            "methodCalls": method_calls,
        });
        let response = self
            .http
            .post(self.inner.session().api_url())
            .header(AUTHORIZATION, &self.auth)
            .header(CONTENT_TYPE, "application/json")
            .json(&body)
            .send()?;
        let status = response.status();
        if status.as_u16() == 401 || status.as_u16() == 403 {
            return Err(Error::Unauthorized);
        }
        let text = response.text()?;
        if !status.is_success() {
            let detail = serde_json::from_str::<Value>(&text)
                .ok()
                .and_then(|v| v.get("detail").and_then(|d| d.as_str()).map(str::to_string))
                .unwrap_or_else(|| text.clone());
            return Err(Error::HttpStatus {
                status: status.as_u16(),
                detail,
            });
        }
        let body: Value = serde_json::from_str(&text)?;
        let responses = body
            .get("methodResponses")
            .and_then(Value::as_array)
            .ok_or_else(|| Error::InvalidResponse("no methodResponses".into()))?;
        let mut out = Vec::with_capacity(responses.len());
        for response in responses {
            let triple = response
                .as_array()
                .ok_or_else(|| Error::InvalidResponse("malformed method response".into()))?;
            let name = triple
                .first()
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_string();
            if name == "error" {
                let type_ = triple
                    .get(1)
                    .and_then(|v| v.get("type"))
                    .and_then(Value::as_str)
                    .unwrap_or("serverFail")
                    .to_string();
                let description = triple
                    .get(1)
                    .and_then(|v| v.get("description"))
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string();
                if type_ == "cannotCalculateChanges" {
                    return Err(Error::CannotCalculateChanges);
                }
                return Err(Error::Method { type_, description });
            }
            let args = triple
                .get(1)
                .cloned()
                .ok_or_else(|| Error::InvalidResponse("malformed method response".into()))?;
            out.push((name, args));
        }
        Ok(out)
    }
}

/// The result of one [`DeadletterClient::poll_mailbox`] step.
#[derive(Debug, Clone)]
pub struct PollOutcome {
    /// Summaries of the emails added since the last poll, newest first.
    pub added: Vec<EmailSummary>,
    /// Ids removed from the list since the last poll.
    pub removed: Vec<String>,
    /// The new query state (already stored in the `MailboxSync`).
    pub new_query_state: String,
    /// True when the poll fell back to a full query (first poll, or the
    /// server could not calculate changes); `added` then holds the whole
    /// page, not just the delta.
    pub full_refresh: bool,
}

fn role_to_string(role: Role) -> Option<String> {
    match role {
        Role::Inbox => Some("inbox".into()),
        Role::Drafts => Some("drafts".into()),
        Role::Sent => Some("sent".into()),
        Role::Trash => Some("trash".into()),
        Role::Archive => Some("archive".into()),
        Role::Junk => Some("junk".into()),
        Role::Important => Some("important".into()),
        Role::Other(name) => Some(name),
        Role::None => None,
    }
}

fn mailbox_from_jmap(mailbox: &jmap_client::mailbox::Mailbox) -> Mailbox {
    Mailbox {
        id: mailbox.id().unwrap_or_default().to_string(),
        name: mailbox.name().unwrap_or_default().to_string(),
        parent_id: mailbox.parent_id().map(str::to_string),
        role: role_to_string(mailbox.role()),
        sort_order: mailbox.sort_order() as i64,
        total_emails: mailbox.total_emails(),
        unread_emails: mailbox.unread_emails(),
    }
}

fn addresses_from_jmap(
    addresses: Option<&[jmap_client::email::EmailAddress]>,
) -> Vec<EmailAddress> {
    addresses
        .unwrap_or(&[])
        .iter()
        .map(|a| EmailAddress {
            name: a.name().map(str::to_string),
            email: a.email().to_string(),
        })
        .collect()
}

fn addresses_as_json(addresses: &[EmailAddress]) -> Value {
    json!(addresses
        .iter()
        .map(|a| json!({ "name": name_or_null(a.name.as_deref().unwrap_or("")), "email": a.email }))
        .collect::<Vec<_>>())
}

/// A display name as JSON: the name, or null when empty (Swift sends null,
/// and the server treats an empty name the same way).
fn name_or_null(name: &str) -> Value {
    if name.is_empty() {
        Value::Null
    } else {
        Value::String(name.to_string())
    }
}

/// Fails when an `Email/set` response reports any id in `notUpdated`.
fn check_not_updated(response: &Value) -> Result<()> {
    if let Some(not_updated) = response.get("notUpdated").and_then(Value::as_object) {
        if let Some((_id, error)) = not_updated.iter().next() {
            return Err(Error::NotSaved {
                type_: error
                    .get("type")
                    .and_then(Value::as_str)
                    .unwrap_or("notUpdated")
                    .to_string(),
                description: error
                    .get("description")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string(),
            });
        }
    }
    Ok(())
}

/// Fails when a `/set` response reports `creation_id` in `notCreated`.
fn check_not_created(response: &Value, creation_id: &str) -> Result<()> {
    if let Some(error) = response.get("notCreated").and_then(|v| v.get(creation_id)) {
        return Err(Error::NotSaved {
            type_: error
                .get("type")
                .and_then(Value::as_str)
                .unwrap_or("notCreated")
                .to_string(),
            description: error
                .get("description")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string(),
        });
    }
    Ok(())
}

fn summary_from_jmap(email: &JmapEmail) -> EmailSummary {
    EmailSummary {
        id: email.id().unwrap_or_default().to_string(),
        thread_id: email.thread_id().unwrap_or_default().to_string(),
        mailbox_ids: email
            .mailbox_ids()
            .into_iter()
            .map(str::to_string)
            .collect(),
        keywords: email.keywords().into_iter().map(str::to_string).collect(),
        from: addresses_from_jmap(email.from()),
        to: addresses_from_jmap(email.to()),
        subject: email.subject().map(str::to_string),
        preview: email.preview().unwrap_or_default().to_string(),
        received_at: email.received_at().unwrap_or(0),
        has_attachment: email.has_attachment(),
    }
}

fn detail_from_jmap(email: &JmapEmail) -> EmailDetail {
    let summary = summary_from_jmap(email);
    let text = body_text(email.text_body(), email, "text/plain");
    let html = body_text(email.html_body(), email, "text/html");
    let text_body = text
        .filter(|t| !t.is_empty())
        .or_else(|| html.clone().map(|h| plain_text_from_html(&h)))
        .unwrap_or_default();
    let attachments = email
        .attachments()
        .unwrap_or(&[])
        .iter()
        .filter_map(|part| {
            Some(Attachment {
                blob_id: part.blob_id()?.to_string(),
                name: part.name().map(str::to_string),
                type_: part
                    .content_type()
                    .unwrap_or("application/octet-stream")
                    .to_string(),
                size: part.size(),
            })
        })
        .collect();
    EmailDetail {
        summary,
        cc: addresses_from_jmap(email.cc()),
        bcc: addresses_from_jmap(email.bcc()),
        reply_to: addresses_from_jmap(email.reply_to()),
        sent_at: email.sent_at(),
        message_id: email
            .message_id()
            .unwrap_or(&[])
            .iter()
            .map(|s| s.to_string())
            .collect(),
        references: email
            .references()
            .unwrap_or(&[])
            .iter()
            .map(|s| s.to_string())
            .collect(),
        text_body,
        html_body: html.filter(|h| !h.is_empty()),
        attachments,
    }
}

/// The concatenated `bodyValues` of the parts of `parts` with the given
/// MIME type.
fn body_text(
    parts: Option<&[jmap_client::email::EmailBodyPart]>,
    email: &JmapEmail,
    mime: &str,
) -> Option<String> {
    let parts = parts?;
    let texts: Vec<&str> = parts
        .iter()
        .filter(|part| part.content_type() == Some(mime))
        .filter_map(|part| {
            let part_id = part.part_id()?;
            email.body_value(part_id).map(|value| value.value())
        })
        .collect();
    if texts.is_empty() {
        None
    } else {
        Some(texts.join("\n"))
    }
}

/// A rough plain-text rendering, for messages with only an HTML body.
/// Mirrors `JMAPClient.plainText(fromHTML:)`.
fn plain_text_from_html(html: &str) -> String {
    let mut text = String::with_capacity(html.len());
    let mut in_tag = false;
    for ch in html.chars() {
        match ch {
            '<' => in_tag = true,
            '>' => in_tag = false,
            _ if !in_tag => text.push(ch),
            _ => {}
        }
    }
    text.replace("&nbsp;", " ")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&amp;", "&")
}
