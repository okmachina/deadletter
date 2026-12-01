//! deadletter Cloudflare Worker in Rust — skeleton (milestone 1).
//!
//! The Swift worker still serves all traffic; this crate only proves the
//! Rust worker compiles to wasm, the bindings resolve, and the adopted
//! MIME crates work in workerd. The real port (JMAP server, Durable
//! Objects with SQLite, R2, send_email, Email Routing) is milestone 2+.
//!
//! Adopted here (both Apache-2.0 OR MIT):
//! * `mail-parser` 1.0.3 — replaces Swift MailCore parsing of inbound
//!   mail (headers, bodies, attachments, search-text extraction).
//! * `mail-builder` 2.0.1 with default features off — replaces MailCore
//!   message building (compose, replies). Default features must stay off:
//!   they pull `gethostname` via rustix, which refuses
//!   wasm32-unknown-unknown.

pub mod mail;

use serde_json::json;
use worker::{event, Context, Env, Method, Request, Response, Result};

/// The bindings the Swift `wrangler.jsonc` declares, which the Rust
/// worker will use with the same names when it takes over.
pub mod bindings {
    pub const MAILBOXES: &str = "MAILBOXES";
    pub const DIRECTORY: &str = "DIRECTORY";
    pub const MAIL_BUCKET: &str = "MAIL";
    pub const SEND_EMAIL: &str = "SEND_EMAIL";
}

#[event(fetch)]
pub async fn main(mut req: Request, env: Env, _ctx: Context) -> Result<Response> {
    let url = req.url()?;
    match (req.method(), url.path()) {
        (Method::Get, "/health") => Response::from_json(&json!({
            "ok": true,
            "worker": "deadletter-rust-skeleton",
            "bindings": {
                "mailboxes": env.durable_object(bindings::MAILBOXES).is_ok(),
                "directory": env.durable_object(bindings::DIRECTORY).is_ok(),
                "mail_bucket": env.bucket(bindings::MAIL_BUCKET).is_ok(),
                "send_email": env.send_email(bindings::SEND_EMAIL).is_ok(),
            },
        })),
        (Method::Post, "/__rust-smoke") => {
            let raw = req.bytes().await?;
            let parsed = mail::parse_inbound(&raw)
                .ok_or_else(|| worker::Error::from("could not parse message"))?;
            let built = mail::build_message(
                "deadletter@example.com",
                "jane@example.com",
                "smoke",
                "smoke test",
            )?;
            Response::from_json(&json!({
                "parsed_subject": parsed.subject,
                "parsed_from": parsed.from,
                "parsed_text": parsed.text,
                "built_bytes": built.len(),
            }))
        }
        _ => Response::error(
            "rust worker skeleton: the Swift worker still serves this route",
            501,
        ),
    }
}
