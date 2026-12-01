//! The shared state for one window, and every action the UI triggers.
//!
//! Network work runs on Day's blocking pool (`day::spawn_blocking`)
//! because `deadletter-client` is a blocking client; results come back
//! to the main executor (`day::task`), where signals update. Live
//! updates are a `day::task` loop that sleeps 15 s, polls
//! Email/queryChanges, and splices the delta into the list — never a
//! full reload while the user is looking at it.

use crate::{Section, res};
use day::prelude::*;
use deadletter_client::{
    DeadletterClient, Draft, EmailAddress, EmailDetail, EmailSummary, Mailbox, MailboxSync,
    PollOutcome, SignIn,
};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};

/// How often the app polls Email/queryChanges for live updates.
const POLL_INTERVAL_MS: u32 = 15_000;
/// The mock poll is faster, so the dayscript walkthrough stays short.
const MOCK_POLL_INTERVAL_MS: u32 = 2_000;
/// How many messages a page holds.
const PAGE_SIZE: usize = 50;

/// One window's state. `Copy` copies the handles, not the data — every
/// field is a `Signal` handle, so actions can move the scene into any
/// number of `Fn` closures.
#[derive(Clone, Copy)]
pub(crate) struct Scene {
    /// The worker's base URL, e.g. `https://mail.example.com`.
    pub server: Signal<String>,
    /// The account's address.
    pub address: Signal<String>,
    /// The account's password. In memory only, never persisted — the
    /// Swift app's password storage is a known not-done item there too.
    pub password: Signal<String>,
    pub signing_in: Signal<bool>,
    /// The last error, or empty.
    pub status: Signal<String>,
    pub signed_in: Signal<bool>,
    pub section: Signal<Section>,
    pub mailboxes: Signal<Vec<Mailbox>>,
    pub selected_mailbox: Signal<Option<String>>,
    pub emails: Signal<Vec<EmailSummary>>,
    /// The search field's text.
    pub query: Signal<String>,
    /// The nav-stack path: the ids of the messages pushed as detail.
    pub path: Signal<Vec<String>>,
    pub detail: Signal<Option<EmailDetail>>,
    pub detail_loading: Signal<bool>,
    pub compose_to: Signal<String>,
    pub compose_subject: Signal<String>,
    pub compose_body: Signal<String>,
    pub sending: Signal<bool>,
    /// True when launched with `DEADLETTER_MOCK=1`: sign-in succeeds
    /// against canned data, so the dayscript walkthrough is deterministic.
    pub mock: bool,
    /// Whether the mock poll has already delivered its live update.
    pub mock_polled: Signal<bool>,
}

/// The live session: the client plus the queryChanges state for the
/// selected mailbox.
pub(crate) struct Session {
    pub client: DeadletterClient,
    pub sync: MailboxSync,
}

/// The live session, shared with the blocking pool threads that run the
/// JMAP calls. `None` until sign-in succeeds. Process-wide, not per
/// window: `Scene` must stay `Copy` (Day actions are `Fn` closures),
/// and an `Arc` field would break that. One account per process.
static SESSION: OnceLock<Arc<Mutex<Option<Session>>>> = OnceLock::new();

fn session() -> &'static Arc<Mutex<Option<Session>>> {
    SESSION.get_or_init(|| Arc::new(Mutex::new(None)))
}

/// Locks the session, recovering from a poisoned mutex (a blocking job
/// that panicked mid-call) instead of failing every later action.
fn lock() -> MutexGuard<'static, Option<Session>> {
    session().lock().unwrap_or_else(|err| err.into_inner())
}

impl Ambient for Scene {
    fn create() -> Self {
        Self::create_with_mock(day::env("DEADLETTER_MOCK").as_deref() == Some("1"))
    }
}

impl Scene {
    /// Builds a scene with the mock flag given directly; the tests use
    /// this so plain `cargo test` works without the environment flag.
    fn create_with_mock(mock: bool) -> Self {
        let scene = Self {
            server: Signal::new(String::new()),
            address: Signal::new(String::new()),
            password: Signal::new(String::new()),
            signing_in: Signal::new(false),
            status: Signal::new(String::new()),
            signed_in: Signal::new(false),
            section: Signal::new(Section::Mail),
            mailboxes: Signal::new(Vec::new()),
            selected_mailbox: Signal::new(None),
            emails: Signal::new(Vec::new()),
            query: Signal::new(String::new()),
            path: Signal::new(Vec::new()),
            detail: Signal::new(None),
            detail_loading: Signal::new(false),
            compose_to: Signal::new(String::new()),
            compose_subject: Signal::new(String::new()),
            compose_body: Signal::new(String::new()),
            sending: Signal::new(false),
            mock,
            mock_polled: Signal::new(false),
        };
        // The server and address survive a relaunch; the password does not.
        day::prefs::bind("deadletter.server", scene.server);
        day::prefs::bind("deadletter.address", scene.address);
        scene
    }

    fn poll_interval_ms(self) -> u32 {
        if self.mock {
            MOCK_POLL_INTERVAL_MS
        } else {
            POLL_INTERVAL_MS
        }
    }

    /// Signs in with the server, address and password fields.
    pub(crate) fn sign_in(self) {
        if self.mock {
            self.sign_in_mock();
            return;
        }
        let server = self.server.get_untracked();
        let address = self.address.get_untracked();
        let password = self.password.get_untracked();
        if server.is_empty() || address.is_empty() || password.is_empty() {
            self.status.set(res::str::sign_in_missing().format());
            return;
        }
        self.signing_in.set(true);
        self.status.set(String::new());
        day::task(async move {
            let connected = day::spawn_blocking(move || {
                DeadletterClient::connect(
                    &server,
                    SignIn::Password {
                        username: address,
                        password,
                    },
                )
            })
            .await;
            match connected {
                Ok(Ok(client)) => {
                    *lock() = Some(Session {
                        client,
                        sync: MailboxSync::new(),
                    });
                    self.signing_in.set(false);
                    self.signed_in.set(true);
                    self.load_mailboxes();
                    self.arm_poll();
                }
                Ok(Err(err)) => {
                    self.signing_in.set(false);
                    self.status
                        .set(format!("{}: {err}", res::str::sign_in_failed().format()));
                }
                Err(_) => {
                    self.signing_in.set(false);
                    self.status.set(res::str::sign_in_failed().format());
                }
            }
        });
    }

    fn sign_in_mock(self) {
        self.mailboxes.set(mock_mailboxes());
        self.selected_mailbox.set(Some("inbox".into()));
        self.emails.set(mock_emails());
        self.signed_in.set(true);
        self.status.set(String::new());
        self.arm_poll();
    }

    /// Loads the mailbox list, then the inbox.
    pub(crate) fn load_mailboxes(self) {
        if self.mock {
            self.mailboxes.set(mock_mailboxes());
            return;
        }
        day::task(async move {
            let result = day::spawn_blocking(move || {
                let guard = lock();
                let sess = guard.as_ref()?;
                Some(sess.client.mailboxes())
            })
            .await;
            match result {
                Ok(Some(Ok(mailboxes))) => {
                    let mailboxes = Mailbox::ordered(mailboxes);
                    let inbox = mailboxes
                        .iter()
                        .find(|m| m.role.as_deref() == Some("inbox"))
                        .map(|m| m.id.clone());
                    self.mailboxes.set(mailboxes);
                    if let Some(inbox) = inbox {
                        self.select_mailbox(inbox);
                    }
                }
                Ok(Some(Err(err))) => self.status.set(err.to_string()),
                _ => {}
            }
        });
    }

    /// Selects a mailbox and loads its first page.
    pub(crate) fn select_mailbox(self, id: String) {
        self.selected_mailbox.set(Some(id));
        self.path.set(Vec::new());
        self.detail.set(None);
        self.load_emails();
    }

    /// Loads the selected mailbox's first page for the current search.
    /// Called when the mailbox or the search changes.
    pub(crate) fn load_emails(self) {
        if self.mock {
            return;
        }
        let Some(mailbox) = self.selected_mailbox.get_untracked() else {
            return;
        };
        let search = self.query.get_untracked();
        day::task(async move {
            let result = day::spawn_blocking(move || {
                let mut guard = lock();
                let sess = guard.as_mut()?;
                let page = sess
                    .client
                    .emails(Some(&mailbox), Some(&search), 0, PAGE_SIZE);
                Some(page.inspect(|page| {
                    sess.sync.reset(
                        page.query_state.clone().unwrap_or_default(),
                        page.emails.iter().map(|e| e.id.clone()).collect(),
                    );
                }))
            })
            .await;
            match result {
                Ok(Some(Ok(page))) => self.emails.set(page.emails),
                Ok(Some(Err(err))) => self.status.set(err.to_string()),
                _ => {}
            }
        });
    }

    /// Starts the live-updates loop: poll Email/queryChanges on an
    /// interval and splice the delta into the list. The task keeps
    /// running after its handle is dropped; it stops when the app does.
    /// Under unit tests there is no backend, so `day::sleep` would panic
    /// on the missing delayed poster — the loop simply does not start.
    pub(crate) fn arm_poll(self) {
        if !day::reactive::has_main_poster() {
            return;
        }
        let interval = self.poll_interval_ms();
        day::task(async move {
            loop {
                day::sleep(interval).await;
                if !self.signed_in.get_untracked() {
                    return;
                }
                self.poll_once().await;
            }
        });
    }

    /// One poll tick: queryChanges for the selected mailbox, applied
    /// incrementally. A search is not polled — queryChanges covers the
    /// mailbox's query, not the search text.
    async fn poll_once(self) {
        if self.mock {
            self.poll_mock();
            return;
        }
        let Some(mailbox) = self.selected_mailbox.get_untracked() else {
            return;
        };
        if !self.query.get_untracked().is_empty() {
            return;
        }
        let result = day::spawn_blocking(move || {
            let mut guard = lock();
            let sess = guard.as_mut()?;
            Some(
                sess.client
                    .poll_mailbox(&mailbox, &mut sess.sync, PAGE_SIZE),
            )
        })
        .await;
        match result {
            Ok(Some(Ok(outcome))) => self.apply_poll(outcome),
            Ok(Some(Err(err))) => warn!("live poll failed: {err}"),
            _ => {}
        }
    }

    /// Splices a poll outcome into the visible list: a full refresh
    /// replaces the page; otherwise added messages join it (newest
    /// first) and removed ones leave it.
    fn apply_poll(self, outcome: PollOutcome) {
        if outcome.full_refresh {
            self.emails.set(outcome.added);
            return;
        }
        self.emails.update(|emails| {
            emails.retain(|e| !outcome.removed.contains(&e.id));
            for added in outcome.added {
                if !emails.iter().any(|e| e.id == added.id) {
                    emails.push(added);
                }
            }
            emails.sort_by_key(|e| std::cmp::Reverse(e.received_at));
        });
    }

    fn poll_mock(self) {
        if self.mock_polled.get_untracked() {
            return;
        }
        self.mock_polled.set(true);
        let mut emails = self.emails.get_untracked();
        emails.insert(0, mock_live_update());
        self.emails.set(emails);
    }

    /// Opens a message: pushes its id on the detail stack, fetches the
    /// full body, and marks it read.
    pub(crate) fn open_email(self, id: String) {
        self.path.update(|path| path.push(id.clone()));
        self.detail.set(None);
        self.detail_loading.set(true);
        if self.mock {
            self.detail_loading.set(false);
            self.detail.set(
                mock_emails()
                    .into_iter()
                    .find(|e| e.id == id)
                    .map(|summary| EmailDetail {
                        summary,
                        cc: Vec::new(),
                        bcc: Vec::new(),
                        reply_to: Vec::new(),
                        sent_at: None,
                        message_id: Vec::new(),
                        references: Vec::new(),
                        text_body: "Hello from the mock server.\n\n— Mock".into(),
                        html_body: None,
                        attachments: Vec::new(),
                    }),
            );
            return;
        }
        let id_for_seen = id.clone();
        day::task(async move {
            let result = day::spawn_blocking(move || {
                let guard = lock();
                let sess = guard.as_ref()?;
                Some(sess.client.email(&id))
            })
            .await;
            match result {
                Ok(Some(Ok(detail))) => {
                    self.detail_loading.set(false);
                    self.detail.set(Some(detail));
                    self.mark_seen(id_for_seen);
                }
                Ok(Some(Err(err))) => {
                    self.detail_loading.set(false);
                    self.status.set(err.to_string());
                }
                _ => self.detail_loading.set(false),
            }
        });
    }

    /// Marks one message read, on the server and in the visible list.
    fn mark_seen(self, id: String) {
        let job_id = id.clone();
        day::task(async move {
            let _ = day::spawn_blocking(move || {
                let guard = lock();
                let Some(sess) = guard.as_ref() else {
                    return;
                };
                let _ = sess.client.set_seen(&[job_id], true);
            })
            .await;
        });
        self.emails.update(|emails| {
            if let Some(email) = emails.iter_mut().find(|e| e.id == id)
                && !email.keywords.iter().any(|k| k == "$seen")
            {
                email.keywords.push("$seen".into());
            }
        });
    }

    /// Deletes a message: Trash, or destroy when it is already there.
    pub(crate) fn delete_email(self, id: String) {
        let Some(summary) = self.emails.get_untracked().into_iter().find(|e| e.id == id) else {
            return;
        };
        self.path.update(|path| path.retain(|p| *p != id));
        self.emails
            .update(|emails| emails.retain(|e| e.id != summary.id));
        if self.mock {
            return;
        }
        day::task(async move {
            let result = day::spawn_blocking(move || {
                let guard = lock();
                let sess = guard.as_ref()?;
                Some(sess.client.delete(std::slice::from_ref(&summary)))
            })
            .await;
            if let Ok(Some(Err(err))) = result {
                warn!("delete failed: {err}");
            }
        });
    }

    /// Prefills compose as a reply to the open message.
    pub(crate) fn reply(self) {
        let Some(detail) = self.detail.get_untracked() else {
            return;
        };
        let me = self.address.get_untracked();
        let draft = Draft::reply(&detail, false, Some(&me));
        self.compose_to.set(
            draft
                .to
                .iter()
                .map(|a| a.email.clone())
                .collect::<Vec<_>>()
                .join(", "),
        );
        self.compose_subject.set(draft.subject);
        self.compose_body.set(draft.body);
        self.section.set(Section::Compose);
    }

    /// Sends the compose draft.
    pub(crate) fn send_message(self) {
        let to: Vec<EmailAddress> = self
            .compose_to
            .get_untracked()
            .split([',', ';'])
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(EmailAddress::new)
            .collect();
        if to.is_empty() {
            self.status.set(res::str::send_missing_to().format());
            return;
        }
        let draft = Draft {
            to,
            cc: Vec::new(),
            bcc: Vec::new(),
            subject: self.compose_subject.get_untracked(),
            body: self.compose_body.get_untracked(),
            in_reply_to: Vec::new(),
            references: Vec::new(),
            attachments: Vec::new(),
        };
        if self.mock {
            self.compose_to.set(String::new());
            self.compose_subject.set(String::new());
            self.compose_body.set(String::new());
            self.section.set(Section::Mail);
            self.status.set(res::str::sent().format());
            return;
        }
        self.sending.set(true);
        self.status.set(String::new());
        day::task(async move {
            let result = day::spawn_blocking(move || {
                let guard = lock();
                let sess = guard.as_ref()?;
                Some(sess.client.send(&draft))
            })
            .await;
            self.sending.set(false);
            match result {
                Ok(Some(Ok(_))) => {
                    self.compose_to.set(String::new());
                    self.compose_subject.set(String::new());
                    self.compose_body.set(String::new());
                    self.section.set(Section::Mail);
                    self.status.set(res::str::sent().format());
                }
                Ok(Some(Err(err))) => {
                    self.status
                        .set(format!("{}: {err}", res::str::send_failed().format()));
                }
                _ => self.status.set(res::str::send_failed().format()),
            }
        });
    }

    /// The messages the list shows: the page, filtered by the search
    /// text while typing (the server query follows on reload).
    pub(crate) fn visible_emails(self) -> Vec<EmailSummary> {
        let query = self.query.get().to_lowercase();
        self.emails
            .get()
            .into_iter()
            .filter(|e| {
                query.is_empty()
                    || e.subject
                        .as_deref()
                        .unwrap_or_default()
                        .to_lowercase()
                        .contains(&query)
                    || e.from
                        .iter()
                        .any(|a| a.display_name().to_lowercase().contains(&query))
            })
            .collect()
    }
}

/// The canned mailbox list for mock mode.
fn mock_mailboxes() -> Vec<Mailbox> {
    Mailbox::ordered(vec![
        Mailbox {
            id: "inbox".into(),
            name: "Inbox".into(),
            parent_id: None,
            role: Some("inbox".into()),
            sort_order: 1,
            total_emails: 2,
            unread_emails: 2,
        },
        Mailbox {
            id: "sent".into(),
            name: "Sent".into(),
            parent_id: None,
            role: Some("sent".into()),
            sort_order: 2,
            total_emails: 0,
            unread_emails: 0,
        },
    ])
}

/// The canned messages for mock mode.
fn mock_emails() -> Vec<EmailSummary> {
    vec![
        EmailSummary {
            id: "mock-1".into(),
            thread_id: "t1".into(),
            mailbox_ids: vec!["inbox".into()],
            keywords: Vec::new(),
            from: vec![EmailAddress {
                name: Some("Alice".into()),
                email: "alice@example.org".into(),
            }],
            to: vec![EmailAddress::new("jane@example.com")],
            subject: Some("Welcome to Deadletter".into()),
            preview: "Your mock mailbox is ready.".into(),
            received_at: 1_700_000_000,
            has_attachment: false,
        },
        EmailSummary {
            id: "mock-2".into(),
            thread_id: "t2".into(),
            mailbox_ids: vec!["inbox".into()],
            keywords: vec!["$seen".into()],
            from: vec![EmailAddress {
                name: Some("Bob".into()),
                email: "bob@example.org".into(),
            }],
            to: vec![EmailAddress::new("jane@example.com")],
            subject: Some("Re: Welcome".into()),
            preview: "Looks good.".into(),
            received_at: 1_699_000_000,
            has_attachment: true,
        },
    ]
}

/// The message the mock poll delivers, so the walkthrough can watch a
/// live update arrive without a server.
fn mock_live_update() -> EmailSummary {
    EmailSummary {
        id: "mock-live".into(),
        thread_id: "t3".into(),
        mailbox_ids: vec!["inbox".into()],
        keywords: Vec::new(),
        from: vec![EmailAddress {
            name: Some("Carol".into()),
            email: "carol@example.org".into(),
        }],
        to: vec![EmailAddress::new("jane@example.com")],
        subject: Some("Live update".into()),
        preview: "This arrived while the app was open.".into(),
        received_at: 1_701_000_000,
        has_attachment: false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A scene in mock mode; the tests use this so plain `cargo test`
    /// works without the environment flag.
    fn mock_scene() -> Scene {
        Scene::create_with_mock(true)
    }

    #[test]
    fn mock_sign_in_loads_canned_mail() {
        let scene = mock_scene();
        scene.sign_in();
        assert!(scene.signed_in.get());
        assert_eq!(scene.mailboxes.get().len(), 2);
        assert_eq!(scene.emails.get().len(), 2);
    }

    #[test]
    fn mock_poll_delivers_one_live_update() {
        let scene = mock_scene();
        scene.sign_in();
        scene.poll_mock();
        assert_eq!(scene.emails.get().len(), 3);
        assert_eq!(scene.emails.get()[0].id, "mock-live");
        scene.poll_mock();
        assert_eq!(scene.emails.get().len(), 3, "the second poll adds nothing");
    }

    #[test]
    fn reply_prefills_compose() {
        let scene = mock_scene();
        scene.sign_in();
        scene.open_email("mock-1".into());
        assert!(scene.detail.get().is_some());
        scene.reply();
        assert_eq!(scene.compose_to.get(), "alice@example.org");
        assert!(scene.compose_subject.get().contains("Welcome"));
        assert_eq!(scene.section.get(), Section::Compose);
    }
}
