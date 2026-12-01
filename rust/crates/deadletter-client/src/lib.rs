//! Thin deadletter layer over Stalwart's `jmap-client` crate.
//!
//! The protocol lives in `jmap-client` (Apache-2.0 OR MIT); this crate
//! adds only what is deadletter-specific: sign-in against our worker,
//! the calls the Swift `DeadletterKit` client makes in the same shapes,
//! and live updates via `Email/queryChanges` polling with incremental
//! application to the cached list ([`sync::MailboxSync`]).
//!
//! The one place the layer goes around `jmap-client` is
//! `Email/queryChanges`: our server's response shape differs from
//! RFC 8620 §5.6 (see [`models::LenientQueryChanges`]), so that call is
//! posted raw and parsed leniently. Everything else goes through the
//! typed API.
//!
//! The crate is blocking/sync and native-only: `jmap-client` depends on
//! reqwest + tokio and does not compile for wasm32. The worker never
//! depends on it — the worker is the server.

pub mod client;
pub mod error;
pub mod models;
pub mod sync;

pub use client::{DeadletterClient, PollOutcome, SignIn};
pub use error::{Error, Result};
pub use models::{
    Attachment, Draft, EmailAddress, EmailDetail, EmailPage, EmailSummary, Mailbox, QueryChanges,
};
pub use sync::MailboxSync;
