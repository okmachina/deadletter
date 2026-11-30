# flaremail

An email provider that runs entirely on Cloudflare, written in Swift with [WorkerKit](https://github.com/sevki/WorkerKit).

- **Receiving**: Cloudflare Email Routing hands each message to the worker's `email` handler. The worker resolves the recipient (accounts, aliases, `+subaddresses`, catch-alls) and stores the message. Unknown recipients are rejected at SMTP time.
- **Reading and sending**: a [JMAP](https://jmap.io) server (RFC 8620 core, RFC 8621 mail, submission and vacation response). JMAP runs over HTTPS, so it is the client protocol a Worker can serve. Workers can't accept the raw TCP that IMAP and SMTP submission need.
- **Storage**: one SQLite-backed Durable Object per account holds its mailboxes, threads, keywords and search index. Message sources and uploads live in R2.
- **Web pages**: sign-in, account settings (JMAP connection details, app tokens, password) and an admin console. They are rendered server-side with [Elementary](https://github.com/elementary-swift/elementary).

```
Email Routing ──▶ @Event(.email) handler ──▶ DirectoryObject (routing)
                                      └───▶ MailboxObject(account) ──▶ R2
JMAP client ──HTTPS──▶ /jmap/api ──▶ MailboxObject(account) ──▶ send_email binding (outbound)
```

## Layout

| Path | What it is |
|---|---|
| `Sources/MailCore` | RFC 5322/MIME parsing and composition (encoded-words, RFC 2231 parameters, quoted-printable, base64, charsets, addresses, dates). It doesn't use Foundation, which keeps the wasm small. |
| `Sources/JMAP` | The JMAP server and the directory, written against small `SQLDatabase` / `BlobStore` / `MailTransport` protocols. |
| `Sources/FlareMail` | The Worker: the `@Event(.fetch)` and `@Event(.email)` handlers, auth, the `MailboxObject` and `DirectoryObject` Durable Objects, R2/SQL/WebCrypto/`send_email` adapters, the pages. |
| `Clients/FlareMailKit` | A Foundation-based JMAP client package for the apps (sign-in, mailboxes, paging, search, flags, moves, sending, attachments). |
| `Apps/FlareMail` | The Skip (iOS and Android) app's SwiftUI sources and setup steps. It is not built yet; see its README. |
| `Tests/MailCoreTests`, `Tests/JMAPTests` | Native tests. The JMAP tests run against real SQLite, and `ClientTests` runs FlareMailKit against that server in process. |
| `Tests/e2e` | Runs the built worker under `wrangler dev`: provisioning, inbound mail, JMAP, uploads, sending, tokens and the web pages. |

## Building and testing

You need Swift 6.4 and the matching Swift SDK for WebAssembly (see [WorkerKit's README](https://github.com/sevki/WorkerKit#building)). The JMAP tests also need SQLite headers (`apt install libsqlite3-dev`).

```bash
swift test --build-system native     # MailCore and JMAP, natively
Scripts/build.sh                     # build/worker/{worker.mjs,WorkerKit.wasm}
npm ci && npm run test:e2e           # the built worker under wrangler dev
```

## Deploying

The release build is about 16 MB of wasm (4.7 MB gzipped). That's over the Workers Free plan's 3 MB script limit, so deploying needs the Workers Paid plan (10 MB).

1. Create the bucket and set the admin secret (16+ characters):

   ```bash
   npx wrangler r2 bucket create flaremail-mail
   npx wrangler secret put ADMIN_TOKEN
   npx wrangler deploy
   ```

2. Optionally set `PUBLIC_URL` in `wrangler.jsonc` (for example `https://mail.example.com`). Without it, JMAP session URLs use the request's own origin.
3. Open `/admin`, sign in with the admin token, add your domain, and create accounts and aliases.
4. In the Cloudflare dashboard, enable **Email Routing** for the domain and add a **catch-all** rule with the action **Send to a Worker** → `flaremail`. flaremail itself decides which addresses exist.
5. Point a JMAP client at `https://<your worker>/.well-known/jmap` with your address and password. You can also create an app token on the account page, or with `POST /auth/token` using Basic auth.

### Outbound mail

Sending uses the `send_email` binding. Without Cloudflare's Email Sending service, that binding can only deliver to verified destination addresses on your account. With Email Sending enabled for your domain, it can deliver to anyone. A JMAP submission may only use a `From` address that the account owns: its own address, its aliases, or any address in a domain it has a catch-all alias for.

### Admin API

Every call needs `Authorization: Bearer $ADMIN_TOKEN`:

```bash
curl -H "Authorization: Bearer $ADMIN_TOKEN" -d '{"name":"example.com"}' https://…/api/admin/domains
curl -H "Authorization: Bearer $ADMIN_TOKEN" -d '{"address":"jane@example.com","password":"…","name":"Jane","quotaBytes":1073741824}' https://…/api/admin/accounts
curl -H "Authorization: Bearer $ADMIN_TOKEN" -d '{"address":"*@example.com","target":"jane@example.com"}' https://…/api/admin/aliases
curl -H "Authorization: Bearer $ADMIN_TOKEN" -X PATCH -d '{"forwardTo":["jane@elsewhere.example"]}' https://…/api/admin/accounts/jane@example.com
```

## JMAP support

| Capability | Methods |
|---|---|
| core | `Core/echo`, result references, creation-id references, upload/download, event source (one `StateChange` per connection, with `retry`) |
| mail | `Mailbox/get,changes,query,set`, `Thread/get,changes`, `Email/get,changes,query,set,import,parse`, `SearchSnippet/get` |
| submission | `Identity/get,changes,set`, `EmailSubmission/get,changes,query,set` (with `onSuccessUpdateEmail`/`onSuccessDestroyEmail`) |
| vacationresponse | `VacationResponse/get,set`. Auto-replies follow RFC 3834: once a week per sender, never to lists or automated mail. |

Known gaps: `/queryChanges` returns `cannotCalculateChanges`, `Email/copy` isn't implemented (there's one account per user), and text search uses a substring index rather than full-text search. Submissions are sent immediately, so they can't be undone. Every data type shares one state counter, which RFC 8620 allows: `/changes` may sometimes return nothing new.

## Security notes

- Passwords are stored as PBKDF2-SHA256 hashes (100,000 iterations, the Workers maximum) with a random salt. Tokens are stored only as SHA-256 hashes.
- JMAP endpoints accept only `Authorization` credentials, never cookies, so allowing CORS from any origin can't be used against a signed-in browser. The web pages use `SameSite=Strict` cookies, check `Origin` on every POST, and send a strict CSP.
- Downloads are served as attachments with `nosniff` and a sandboxing CSP.