# deadletter in Rust

The Swift→Rust conversion of deadletter, on branch `rust/day-rewrite`.
The Swift code still serves all traffic; this is a gradual conversion,
not a flag day.

## Layout

- `crates/deadletter-client/` — the thin JMAP layer over Stalwart's
  `jmap-client` 0.4.5 (Apache-2.0 OR MIT) for the Day app: session/auth,
  mailboxes, paged lists, detail, seen/flagged, move, delete, send,
  blobs, and live updates via Email/queryChanges polling
  (`poll_mailbox` + `MailboxSync`). Native only: jmap-client needs
  reqwest + tokio, so this crate never compiles for wasm32 — the worker
  never depends on it.
- `crates/worker/` — the Cloudflare Worker skeleton on workers-rs
  0.9.0: routing shell, bindings (`MAILBOXES`/`DIRECTORY` DOs, `MAIL`
  R2 bucket, `SEND_EMAIL`), and MIME via `mail-parser` 1.0.3 +
  `mail-builder` 2.0.1 (default features off — they break wasm).
  Compiles to wasm32-unknown-unknown. The real port (JMAP server, DOs
  with SQLite, R2, send_email, Email Routing) is milestone 2+.
- `apps/deadletter-day/` — the Day app (its own workspace: Day
  requires an empty `[workspace]` in the app crate). Sign-in, mailbox
  list, message list with search, message view, compose; live updates
  via queryChanges polling from the start. See its README.

## Tests

```sh
cargo test -p deadletter-client -p deadletter-worker
# Live client test against the real Swift server (query-changes-r3
# worktree, which has the queryChanges server):
#   cd ~/workspace/qc-r3 && ./node_modules/.bin/wrangler dev --port 8877 ...
#   DEADLETTER_TEST_BASE=http://127.0.0.1:8877 cargo test -p deadletter-client --test live
cargo test --manifest-path apps/deadletter-day/Cargo.toml  # app unit tests (mock mode)
```

## Build

```sh
cargo check -p deadletter-worker --target wasm32-unknown-unknown
day build -t linux-gtk --project apps/deadletter-day
day launch -t linux-gtk --project apps/deadletter-day --env DEADLETTER_MOCK=1
```

## Licensing

deadletter has no LICENSE file yet. The adopted crates are all
Apache-2.0 OR MIT; adding MIT or Apache-2.0 to the repo would make the
position explicit — a decision for Sevki.
