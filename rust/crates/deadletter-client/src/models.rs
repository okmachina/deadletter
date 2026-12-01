//! Plain data types for the deadletter client.
//!
//! These mirror the Swift `DeadletterKit` models (`Clients/DeadletterKit`)
//! so the Day app can be ported screen by screen without re-learning the
//! shapes. They are deliberately independent of `jmap-client`'s types:
//! the client layer converts into them, and the app only ever sees these.

use serde::Deserialize;

/// An email address with an optional display name.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct EmailAddress {
    pub name: Option<String>,
    pub email: String,
}

impl EmailAddress {
    pub fn new(email: impl Into<String>) -> Self {
        EmailAddress {
            name: None,
            email: email.into(),
        }
    }

    /// The name, or the address when there is none.
    pub fn display_name(&self) -> &str {
        match &self.name {
            Some(name) if !name.is_empty() => name,
            _ => &self.email,
        }
    }
}

/// A folder of mail.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Mailbox {
    pub id: String,
    pub name: String,
    pub parent_id: Option<String>,
    /// Role string such as `"inbox"`, `"drafts"`, `"sent"`, `"trash"`.
    pub role: Option<String>,
    pub sort_order: i64,
    pub total_emails: usize,
    pub unread_emails: usize,
}

impl Mailbox {
    /// Standard mailboxes first, in a conventional order, then the rest by
    /// sort order and name. Mirrors `Mailbox.ordered` in DeadletterKit.
    pub fn ordered(mut mailboxes: Vec<Mailbox>) -> Vec<Mailbox> {
        const ROLES: [&str; 6] = ["inbox", "drafts", "sent", "archive", "junk", "trash"];
        mailboxes.sort_by(|a, b| {
            let rank = |m: &Mailbox| {
                m.role
                    .as_deref()
                    .and_then(|r| ROLES.iter().position(|x| *x == r))
                    .unwrap_or(ROLES.len())
            };
            let (ra, rb) = (rank(a), rank(b));
            if ra != rb {
                return ra.cmp(&rb);
            }
            if a.sort_order != b.sort_order {
                return a.sort_order.cmp(&b.sort_order);
            }
            a.name.to_lowercase().cmp(&b.name.to_lowercase())
        });
        mailboxes
    }
}

/// An email in a list: what a row needs.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct EmailSummary {
    pub id: String,
    pub thread_id: String,
    pub mailbox_ids: Vec<String>,
    pub keywords: Vec<String>,
    pub from: Vec<EmailAddress>,
    pub to: Vec<EmailAddress>,
    pub subject: Option<String>,
    pub preview: String,
    /// Unix seconds.
    pub received_at: i64,
    pub has_attachment: bool,
}

impl EmailSummary {
    pub fn is_seen(&self) -> bool {
        self.keywords.iter().any(|k| k == "$seen")
    }
    pub fn is_flagged(&self) -> bool {
        self.keywords.iter().any(|k| k == "$flagged")
    }
    pub fn is_draft(&self) -> bool {
        self.keywords.iter().any(|k| k == "$draft")
    }
}

/// A file attached to an email.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Attachment {
    pub blob_id: String,
    pub name: Option<String>,
    pub type_: String,
    pub size: usize,
}

/// An email with its body, for reading.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EmailDetail {
    pub summary: EmailSummary,
    pub cc: Vec<EmailAddress>,
    pub bcc: Vec<EmailAddress>,
    pub reply_to: Vec<EmailAddress>,
    /// Unix seconds.
    pub sent_at: Option<i64>,
    pub message_id: Vec<String>,
    pub references: Vec<String>,
    /// The plain-text body (converted from the HTML part when there is no
    /// text part).
    pub text_body: String,
    /// The HTML body, when the message has one.
    pub html_body: Option<String>,
    pub attachments: Vec<Attachment>,
}

impl EmailDetail {
    pub fn id(&self) -> &str {
        &self.summary.id
    }
}

/// A message to send.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Draft {
    pub to: Vec<EmailAddress>,
    pub cc: Vec<EmailAddress>,
    pub bcc: Vec<EmailAddress>,
    pub subject: String,
    pub body: String,
    /// Message-IDs (without angle brackets) this replies to.
    pub in_reply_to: Vec<String>,
    pub references: Vec<String>,
    /// Uploaded blobs to attach.
    pub attachments: Vec<Attachment>,
}

impl Draft {
    /// A reply to `email`, quoting its text. Mirrors `Draft.reply` in
    /// DeadletterKit.
    pub fn reply(to: &EmailDetail, all: bool, me: Option<&str>) -> Draft {
        let recipients = if to.reply_to.is_empty() {
            to.summary.from.clone()
        } else {
            to.reply_to.clone()
        };
        let mut cc = Vec::new();
        if all {
            let me = me.map(str::to_lowercase);
            for addr in to.summary.to.iter().chain(to.cc.iter()) {
                let lower = addr.email.to_lowercase();
                if Some(&lower) == me.as_ref() {
                    continue;
                }
                if recipients.iter().any(|r| r.email.to_lowercase() == lower) {
                    continue;
                }
                cc.push(addr.clone());
            }
        }
        let subject = to.summary.subject.clone().unwrap_or_default();
        let subject = if subject.to_lowercase().starts_with("re:") {
            subject
        } else {
            format!("Re: {subject}")
        };
        let quoted = to
            .text_body
            .lines()
            .map(|line| format!("> {line}"))
            .collect::<Vec<_>>()
            .join("\n");
        let sender = to
            .summary
            .from
            .first()
            .map(EmailAddress::display_name)
            .unwrap_or("someone");
        Draft {
            to: recipients,
            cc,
            subject,
            body: format!("\n\n{sender} wrote:\n{quoted}\n"),
            in_reply_to: to.message_id.clone(),
            references: to
                .references
                .iter()
                .chain(to.message_id.iter())
                .cloned()
                .collect(),
            ..Default::default()
        }
    }
}

/// One page of an email list.
#[derive(Debug, Clone)]
pub struct EmailPage {
    pub emails: Vec<EmailSummary>,
    pub position: i32,
    pub total: usize,
    /// The `queryState` for this query: the input to the next
    /// `Email/queryChanges` poll. `None` when the server says it cannot
    /// calculate changes for the query.
    pub query_state: Option<String>,
}

impl EmailPage {
    pub fn has_more(&self) -> bool {
        self.position as usize + self.emails.len() < self.total
    }
}

/// One item added to a query's results, with its index in the new results.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AddedItem {
    pub id: String,
    /// Position in the new results. `None` when the server did not report
    /// one (our server returns plain ids); the caller then appends.
    pub index: Option<usize>,
}

/// The result of an `Email/queryChanges` call.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct QueryChanges {
    pub old_query_state: String,
    pub new_query_state: String,
    pub added: Vec<AddedItem>,
    pub removed: Vec<String>,
    pub total: Option<usize>,
    /// Present in our server's response, absent from the RFC shape.
    pub has_more_changes: bool,
}

/// The wire shape of an `Email/queryChanges` response, parsed leniently.
///
/// RFC 8620 §5.6 says the response carries `oldQueryState`,
/// `newQueryState`, `added` as `[{id, index}]`, `removed` as `[Id]` and
/// `total`. Our server (Swift `QueryChanges.swift`, the
/// `flaremail/query-changes` work) instead returns `oldState`, `newState`,
/// `hasMoreChanges` and `added` as plain `[Id]` — the same shape as
/// `/changes`, not `/queryChanges`. `jmap-client`'s strict
/// `QueryChangesResponse` therefore fails to parse our server's response,
/// so the thin layer parses this lenient struct from a raw call instead.
/// Both shapes are accepted, so this keeps working if/when the server is
/// fixed to the RFC shape (see the milestone-1 report).
#[derive(Debug, Clone, Deserialize)]
pub struct LenientQueryChanges {
    #[serde(rename = "accountId")]
    #[allow(dead_code)]
    pub account_id: String,
    #[serde(rename = "oldQueryState", alias = "oldState")]
    pub old_query_state: String,
    #[serde(rename = "newQueryState", alias = "newState")]
    pub new_query_state: String,
    #[serde(rename = "hasMoreChanges", default)]
    pub has_more_changes: bool,
    #[serde(default)]
    pub total: Option<usize>,
    #[serde(default)]
    pub removed: Vec<String>,
    #[serde(default)]
    pub added: Vec<LenientAddedItem>,
}

/// One `added` entry: either a plain id (our server) or `{id, index}`
/// (RFC 8620 §5.6).
#[derive(Debug, Clone, Deserialize)]
#[serde(untagged)]
pub enum LenientAddedItem {
    Id(String),
    Item { id: String, index: usize },
}

impl From<LenientQueryChanges> for QueryChanges {
    fn from(raw: LenientQueryChanges) -> QueryChanges {
        QueryChanges {
            old_query_state: raw.old_query_state,
            new_query_state: raw.new_query_state,
            added: raw
                .added
                .into_iter()
                .map(|item| match item {
                    LenientAddedItem::Id(id) => AddedItem { id, index: None },
                    LenientAddedItem::Item { id, index } => AddedItem {
                        id,
                        index: Some(index),
                    },
                })
                .collect(),
            removed: raw.removed,
            total: raw.total,
            has_more_changes: raw.has_more_changes,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Our server's actual shape (Sources/JMAP/QueryChanges.swift).
    const SERVER_SHAPE: &str = r#"{
        "accountId": "acc1",
        "oldState": "41",
        "newState": "43",
        "hasMoreChanges": false,
        "added": ["m1", "m2"],
        "removed": ["m0"],
        "total": 12
    }"#;

    /// The RFC 8620 §5.6 shape.
    const RFC_SHAPE: &str = r#"{
        "accountId": "acc1",
        "oldQueryState": "41",
        "newQueryState": "43",
        "added": [{"id": "m1", "index": 0}, {"id": "m2", "index": 3}],
        "removed": ["m0"],
        "total": 12
    }"#;

    #[test]
    fn parses_our_servers_shape() {
        let parsed: LenientQueryChanges = serde_json::from_str(SERVER_SHAPE).unwrap();
        let changes = QueryChanges::from(parsed);
        assert_eq!(changes.old_query_state, "41");
        assert_eq!(changes.new_query_state, "43");
        assert!(!changes.has_more_changes);
        assert_eq!(changes.total, Some(12));
        assert_eq!(changes.removed, ["m0"]);
        assert_eq!(
            changes.added,
            [
                AddedItem {
                    id: "m1".to_string(),
                    index: None
                },
                AddedItem {
                    id: "m2".to_string(),
                    index: None
                },
            ]
        );
    }

    #[test]
    fn parses_the_rfc_shape() {
        let parsed: LenientQueryChanges = serde_json::from_str(RFC_SHAPE).unwrap();
        let changes = QueryChanges::from(parsed);
        assert_eq!(changes.old_query_state, "41");
        assert_eq!(changes.new_query_state, "43");
        assert_eq!(
            changes.added,
            [
                AddedItem {
                    id: "m1".to_string(),
                    index: Some(0)
                },
                AddedItem {
                    id: "m2".to_string(),
                    index: Some(3)
                },
            ]
        );
    }

    #[test]
    fn jmap_clients_strict_response_rejects_our_servers_shape() {
        // Proof of why the lenient path exists: jmap-client's own
        // QueryChangesResponse requires oldQueryState and {id, index} adds.
        let result = serde_json::from_str::<jmap_client::core::query_changes::QueryChangesResponse>(
            SERVER_SHAPE,
        );
        assert!(
            result.is_err(),
            "strict parse unexpectedly accepted the server shape"
        );
    }
}
