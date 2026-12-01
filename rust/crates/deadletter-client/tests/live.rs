//! Live tests against the real Swift worker under `wrangler dev`.
//!
//! Run the server first, from the query-changes-r3 worktree (it has the
//! queryChanges server; the conversion branch base does not):
//!
//! ```sh
//! cd ~/workspace/qc-r3
//! ./node_modules/.bin/wrangler dev --port 8877 --ip 127.0.0.1 \
//!   --persist-to ~/workspace/.dl-live-persist \
//!   --var ADMIN_TOKEN:dev-admin-token-0123456789 \
//!   --show-interactive-dev-session=false
//! ```
//!
//! Then:
//!
//! ```sh
//! DEADLETTER_TEST_BASE=http://127.0.0.1:8877 cargo test -p deadletter-client --test live
//! ```
//!
//! Without `DEADLETTER_TEST_BASE` the tests skip (they pass without doing
//! anything), so plain `cargo test` stays offline.

use deadletter_client::{DeadletterClient, Draft, EmailAddress, MailboxSync, SignIn};
use reqwest::blocking::Client as Http;
use serde_json::json;

const PASSWORD: &str = "correct horse battery";
const ADMIN_TOKEN: &str = "dev-admin-token-0123456789";

fn base() -> Option<String> {
    std::env::var("DEADLETTER_TEST_BASE").ok()
}

fn admin(http: &Http, base: &str, method: &str, path: &str, body: serde_json::Value) {
    let response = http
        .request(method.parse().unwrap(), format!("{base}/api/admin{path}"))
        .header("authorization", format!("Bearer {ADMIN_TOKEN}"))
        .header("content-type", "application/json")
        .json(&body)
        .send()
        .unwrap();
    // Provisioning is idempotent: a previous run may already have created
    // the domain or account (409) — that is fine for the test.
    assert!(
        response.status().is_success() || response.status().as_u16() == 409,
        "admin {method} {path} -> {}: {}",
        response.status(),
        response.text().unwrap_or_default()
    );
}

fn send_inbound(http: &Http, base: &str, from: &str, to: &str, subject: &str, id: &str) {
    let raw = format!(
        "From: Alice <{from}>\r\nTo: Jane <jane@example.com>\r\nSubject: {subject}\r\nDate: Sun, 29 Nov 2026 10:00:00 +0000\r\nMessage-ID: <{id}>\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nHello from the live test.\r\n"
    );
    let response = http
        .post(format!("{base}/cdn-cgi/handler/email?from={from}&to={to}"))
        .body(raw)
        .send()
        .unwrap();
    assert!(
        response.status().is_success(),
        "inbound -> {}",
        response.status()
    );
}

#[test]
fn live_end_to_end() {
    let Some(base) = base() else {
        eprintln!("skipped: set DEADLETTER_TEST_BASE to run live tests");
        return;
    };
    let http = Http::new();

    // Provision a fresh account (the persist dir is fresh per run).
    admin(
        &http,
        &base,
        "POST",
        "/domains",
        json!({ "name": "example.com" }),
    );
    admin(
        &http,
        &base,
        "POST",
        "/accounts",
        json!({ "address": "jane@example.com", "password": PASSWORD, "name": "Jane" }),
    );

    let client = DeadletterClient::connect(
        &base,
        SignIn::Password {
            username: "jane@example.com".into(),
            password: PASSWORD.into(),
        },
    )
    .expect("connect");
    assert_eq!(client.username(), "jane@example.com");
    assert!(!client.account_id().is_empty());

    let mailboxes = client.mailboxes().expect("mailboxes");
    for role in ["inbox", "drafts", "sent", "trash"] {
        assert!(
            mailboxes.iter().any(|m| m.role.as_deref() == Some(role)),
            "missing {role} mailbox in {mailboxes:?}"
        );
    }
    let inbox = client
        .mailbox_id("inbox")
        .expect("inbox id")
        .expect("inbox");
    let trash = client
        .mailbox_id("trash")
        .expect("trash id")
        .expect("trash");

    // Seed the sync state with a full query (empty inbox).
    let page = client
        .emails(Some(&inbox), None, 0, 50)
        .expect("list inbox");
    assert_eq!(page.emails.len(), 0);
    assert!(
        page.query_state.is_some(),
        "server must return a queryState"
    );
    let mut sync = MailboxSync::new();
    sync.reset(
        page.query_state.clone().unwrap(),
        page.emails.iter().map(|e| e.id.clone()).collect(),
    );

    // One delivery, then poll: the queryChanges path, not a reload.
    send_inbound(
        &http,
        &base,
        "alice@example.org",
        "jane@example.com",
        "Live one",
        "live-1@example.org",
    );
    let outcome = client.poll_mailbox(&inbox, &mut sync, 50).expect("poll 1");
    assert!(!outcome.full_refresh, "expected an incremental poll");
    assert_eq!(outcome.added.len(), 1, "added: {:?}", outcome.added);
    assert!(outcome.removed.is_empty());
    let first = outcome.added[0].clone();
    assert_eq!(first.subject.as_deref(), Some("Live one"));
    assert_eq!(first.from[0].email, "alice@example.org");
    assert!(!first.is_seen());

    // Full detail, then mark seen and check it sticks.
    let detail = client.email(&first.id).expect("detail");
    assert!(detail.text_body.contains("Hello from the live test"));
    client
        .set_seen(&[first.id.clone()], true)
        .expect("set seen");
    let page = client
        .emails(Some(&inbox), None, 0, 50)
        .expect("list again");
    assert!(page
        .emails
        .iter()
        .find(|e| e.id == first.id)
        .unwrap()
        .is_seen());

    // A second delivery polls in; moving it out of the inbox polls out.
    send_inbound(
        &http,
        &base,
        "alice@example.org",
        "jane@example.com",
        "Live two",
        "live-2@example.org",
    );
    let outcome = client.poll_mailbox(&inbox, &mut sync, 50).expect("poll 2");
    assert_eq!(outcome.added.len(), 1);
    let second = outcome.added[0].clone();
    assert_eq!(second.subject.as_deref(), Some("Live two"));
    client
        .move_to(&[second.id.clone()], &trash)
        .expect("move to trash");
    let outcome = client.poll_mailbox(&inbox, &mut sync, 50).expect("poll 3");
    assert!(outcome.added.is_empty());
    assert_eq!(outcome.removed, [second.id.clone()]);

    // Deleting from Trash destroys it.
    let trash_page = client
        .emails(Some(&trash), None, 0, 50)
        .expect("list trash");
    assert!(trash_page.emails.iter().any(|e| e.id == second.id));
    let trashed = trash_page
        .emails
        .into_iter()
        .find(|e| e.id == second.id)
        .unwrap();
    client.delete(&[trashed]).expect("delete");
    let trash_page = client
        .emails(Some(&trash), None, 0, 50)
        .expect("list trash again");
    assert!(!trash_page.emails.iter().any(|e| e.id == second.id));

    // Blob upload/download round trip.
    let attachment = client
        .upload(b"attachment body".to_vec(), "text/plain", Some("notes.txt"))
        .expect("upload");
    assert_eq!(attachment.size, 15);
    let bytes = client.download(&attachment).expect("download");
    assert_eq!(bytes, b"attachment body");

    // Search finds the remaining message.
    let found = client
        .emails(Some(&inbox), Some("Live one"), 0, 50)
        .expect("search");
    assert_eq!(found.emails.len(), 1);
    assert_eq!(found.emails[0].id, first.id);

    // Send a message; it is filed in Sent.
    let sent_id = client
        .send(&Draft {
            to: vec![EmailAddress::new("alice@example.org")],
            subject: "Re: Live one".into(),
            body: "Thanks, Alice.".into(),
            ..Default::default()
        })
        .expect("send");
    assert!(!sent_id.is_empty());
    let sent = client.mailbox_id("sent").expect("sent id").expect("sent");
    let sent_page = client.emails(Some(&sent), None, 0, 50).expect("list sent");
    assert!(
        sent_page.emails.iter().any(|e| e.id == sent_id),
        "sent mail not in Sent: {:?}",
        sent_page.emails.iter().map(|e| &e.id).collect::<Vec<_>>()
    );

    // Bulk summary fetch, as the poll loop uses it for added ids.
    let summaries = client
        .email_summaries(&[sent_id.clone(), "does-not-exist".into()])
        .expect("summaries");
    assert_eq!(summaries.len(), 1);
    assert_eq!(summaries[0].id, sent_id);
    assert_eq!(summaries[0].subject.as_deref(), Some("Re: Live one"));
    assert!(client.email_summaries(&[]).expect("empty").is_empty());
}
