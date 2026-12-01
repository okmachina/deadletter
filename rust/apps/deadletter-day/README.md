# deadletter-day

Deadletter as a native app, built with [Day](https://daybrite.dev): one
Rust codebase, native UI per platform. This is milestone 1 of the
Swift→Rust conversion — the app shell plus a working vertical slice.

## Screens

- **Sign in** — server URL, address, password (in memory only; the
  password is never persisted).
- **Mail** — mailbox buttons, search, message list, message detail
  (headers + plain-text body, reply, delete).
- **Compose** — to / subject / body, send.

## Live updates

The app polls `Email/queryChanges` every 15 s and splices the delta
into the visible list (added messages join it newest-first, removed
ones leave it) instead of reloading. The poll is skipped while a
search is active. This is built on `deadletter-client`'s `poll_mailbox`
and `MailboxSync`.

## Mock mode

`DEADLETTER_MOCK=1` signs in against canned data and delivers one live
update ~2 s after sign-in, so the UI and the dayscript walkthrough run
with no server:

```sh
day launch -t linux-gtk --script dayscript/demo.yaml --env DEADLETTER_MOCK=1
```

## Targets

Linux/GTK builds and runs on this host (`day build -t linux-gtk`).
macOS/iOS/Android need their own toolchains (Xcode, Android SDK) and
have not been built here.

## Known limits (milestone 1)

- Message rows show subject + sender + date; the preview line the
  Swift app shows is not in the row yet.
- Search queries the server on every keystroke (no debounce); the last
  response wins only by arrival order.
- No attachments UI yet (upload/download exist in the client crate).
- HTML bodies are not rendered; the plain-text body is shown.
- The session mutex is held across network calls, so concurrent
  actions serialize.
- A synthetic dayscript `tap` does not select a GTK list row (the
  walkthrough selects by index instead); whether a real mouse click
  selects was not testable headlessly. Pushed detail pages also render
  black in `day drive` window-image screenshots under Xvfb, although
  the element tree and text assertions prove the content is there.
