# Resend

The native Resend connector reads domains, sent and received email, and
attachments. A writer can send an email, send a batch, or reschedule a
scheduled email after approving an intent. A verifier can check a signed
delivery locally against a known writer receipt. Use
`noko connector resend --help` for the exact command arguments.

## Accounts and policy

Create separate reader, writer, and verifier aliases. Put the account policy
and any credential input under your canonical `$HOME/.noko/nokoapp` directory.
Use mode 0700 for the app root and the immediate input directory, and mode 0600
for regular input files. The policy's owner uses your effective UID and the
app root's device and inode. On macOS, `id -u` and
`stat -f '%d %i' "$HOME/.noko/nokoapp"` give these values.

A policy is a closed JSON object. The following example grants a read of a
single domain and a bounded domain listing. Replace the owner numbers,
tenant and target IDs with the ones you approve.

```json
{
  "version": 1,
  "owner": {"uid": 501, "device": 1, "inode": 12345},
  "family": "resend",
  "account": "mail-read",
  "subject": "example-tenant",
  "role": "reader",
  "origin": "https://api.resend.com",
  "credentialKind": "api-key",
  "operations": ["domains.get", "domains.list"],
  "targets": {"domains": ["example.com"], "domain_ids": ["domain-id"]},
  "limits": {
    "domains.get": {"bytes": 8192},
    "domains.list": {"bytes": 1048576, "items": 25, "pages": 10}
  }
}
```

`subject` is the owner's exact tenant identifier for the opaque credential.
Use the same tenant identifier when linking accounts for an update, status
lookup, or webhook verification. Operations and any target arrays must be
sorted and distinct. Supply positive bounds only for the dimensions the
operation uses.

| Operations | Targets | Limits |
| --- | --- | --- |
| `domains.list`, `domains.get` | `domains` and `domain_ids` | `bytes`, plus `items` and `pages` for a list |
| `emails.list`, `emails.get` | `sent` email IDs | `bytes`, plus `items` and `pages` for a list |
| `receiving.list`, `receiving.get` | `received` email IDs | `bytes`, plus `items` and `pages` for a list |
| `emails.attachments.list/get/download` | `sent` email IDs and `attachments` IDs | `bytes`, plus `items` and `pages` for a list |
| `receiving.attachments.list/get/download` | `received` email IDs and `attachments` IDs | `bytes`, plus `items` and `pages` for a list |
| `emails.send`, `emails.batch` | `domains`, `senders`, and `recipients` | `bytes`, `items`, `recipients`, optional `attachments` and `schedule` |
| `emails.update` | `sent` IDs of scheduled emails | `bytes` and `schedule` |
| `webhooks.verify` | `endpoint` and `writer_account` | `bytes` |

A list allows at most 100 items per page and 100 pages. For a send,
`items` is 1. A batch allows 1–100 emails. `recipients` caps the combined
To, Cc, and Bcc entries per email at 50. Approve individual mailbox addresses
and sender domains. `attachments` limits inline base64 attachments per email.
`schedule` is a future UTC time window in seconds, capped at 30 days.
A reader, download, or verification body is capped at 8 MiB. A writer JSON
file is capped at 16 MiB, and a complete paged listing is capped at 16 MiB.

```sh
ROOT="$HOME/.noko/nokoapp"
noko connector resend auth login --account mail-read --role reader \
  --subject example-tenant --policy "$ROOT/read-policy.json" --key-file "$ROOT/read-key"
noko connector resend auth status --account mail-read
noko connector resend auth logout --account mail-read
```

API login selects a nonempty private credential file first, then the named
environment variable with `--env-name NAME` or `RESEND_API_KEY` by default.
With `--use-store`, an empty selection may reuse the checked credential of the
same bound alias, role, and tenant. A refused credential or ambiguous write
stops login. Store fallback is explicit. Ordinary operations use the saved
binding. Changing a policy or download pin requires a new login, which
invalidates older confirmations. Logout revokes local access.

## Reads and attachment downloads

```sh
noko connector resend domains.list --account mail-read --grant domains.list --limit 25
noko connector resend receiving.get --account inbound --grant receiving.get --id EMAIL_ID
```

The grant must use the canonical dotted operation even when invoking a
spaced alias such as `receiving get`. List operations accept `--before` or
`--after` and return approved items in the provider's page order. A repeated
cursor or failed page withholds the listing. Domain reads include the
verification status returned by Resend.

For a download, put `downloadOrigin` in the reader's policy and pass the
same `--download-origin https://HOST` at login. Use the exact lowercase DNS
host with implicit port 443. It must differ from `api.resend.com`. The
policy needs both the download operation and the direction's metadata get.
The metadata request uses the API key, and the download uses a separate
anonymous TLS connection to the pinned host. Noko checks the attachment,
parent, reference expiry, and exact byte count. Signed download links are
removed from JSON output. The signed target has a 16 KiB secret storage cap
and must also fit the pinned HTTP client's 8 KiB request-line limit.

```sh
noko connector resend receiving.attachments.download --account inbound \
  --grant receiving.attachments.download --email-id EMAIL_ID --attachment-id ATTACHMENT_ID \
  --read-grant receiving.attachments.get --output "$ROOT/attachment.bin" \
  --create-grant "$ROOT/attachment.bin"
```

The parent directory must be private. Noko stages the complete file in a
private sibling directory, then publishes it exclusively. An existing
destination is refused. An unsynced publication is reported separately.
Use the matching `emails.attachments.*` grants for sent attachments.

## Send, batch, and update

For a single send, provide one JSON object. For a batch, provide an ordered
JSON array of 1–100 email objects. Each has a bound `from`, a `to` address
or array, and a subject and text or HTML unless a template supplies them.
The writer validates every item before sending, then transmits the original
JSON bytes, including safe unknown provider fields and case-sensitive map
keys. Use inline base64 for approved attachments. The file and exact
`--read-grant` name the same private path.

```sh
noko connector resend emails.send --account mail-write --grant emails.send \
  --input "$ROOT/mail.json" --read-grant "$ROOT/mail.json" --paid-send --plan
noko connector resend emails.send --account mail-write --grant emails.send \
  --input "$ROOT/mail.json" --read-grant "$ROOT/mail.json" --paid-send \
  --apply INTENT --confirm DIGEST
noko connector resend emails.send --account mail-write --grant emails.send --status INTENT
```

The first command returns the confirmation, target, recipient count, and
expiry. Send and batch require `--paid-send` on both commands. Approval
expires after 300 seconds. If using `--idempotency-key KEY`, supply the same
value on both commands. The store binds it to the tenant, account, operation,
target and body. Reusing a key does not authorize another dispatch.

For `emails.update`, supply `--id EMAIL_ID` and a JSON object containing
`scheduled_at`, an RFC 3339 time in the approved window. Use
`--state-account mail-read --state-grant emails.get` to authorize the
preflight read of the scheduled email. The preview and apply must agree on
its current schedule and the separate reader binding. The update grant is
`emails.update`. Batch sends retain the order and distinctness of receipts.

An intent is consumed before dispatch and a receipt is saved before
reporting success. `accepted_pending` identifies a provider-accepted request
with a known ID. `confirmed` reports a validated successful provider response.
`outcome_unknown` means the evidence cannot establish the complete outcome.
A partial batch may expose observed IDs in order as evidence. Use
`--status INTENT` across restarts. To check current status of known sent
IDs, optionally add `--read-account mail-read --read-grant emails.get`.
This lookup reports the returned last events without settling a lost or
partial send. The executor never retries a mutation after ambiguous delivery.

## Verify a webhook delivery

Create a separate `verifier` account with `credentialKind` set to
`webhook-secret`. The targets identify the logical endpoint and the writer
alias whose receipts it may verify. Provision the endpoint's `whsec_` secret
in a private file at login. The verifier uses this secret alone. For headers
use a JSON object with string values or HTTP field lines. Supply one complete
`svix-id` / `svix-timestamp` / `svix-signature` triple, or the corresponding
`webhook-` names. Keep the body as the exact bytes received.

```sh
noko connector resend webhooks.verify --account mail-hooks --grant webhooks.verify \
  --headers "$ROOT/event.headers" --headers-grant "$ROOT/event.headers" \
  --body "$ROOT/event.body" --body-grant "$ROOT/event.body"
```

Headers are capped at 64 KiB. Noko checks a matching HMAC-SHA256 signature
and allows up to 300 seconds of clock skew. A checked delivery must name a
message with an authenticated receipt for the configured writer. If the
payload supplies account or endpoint assertions, they must match the bound
tenant and endpoint. Verification records the event ID and original body
digest before returning the event type and IDs. Reusing an event ID is
refused across process restarts and signing-secret rotation.

## Saved workflows

Use `noko connector resend --help --operations` to list the saved workflow
operations. Use `noko connector resend emails.send --help --operation` for
the catalog entry for one operation.

In a `noko-plan-2` workflow, give the native node an ordinary step. This
example's native object selects a single send. Supply the SHA-256 of the
exact bytes of the private input file.

```json
{
  "op": "resend.emails.send",
  "version": 1,
  "account": "mail-write",
  "input": "/private/mail.json",
  "inputSha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
}
```

Register the workflow and use its catalog snapshot token and step ID to
preview a writer operation. Match the account, operation and any direct
operands to the saved step. Use the returned intent and confirmation for
the run.

```sh
noko connector resend emails.send --account mail-write --grant emails.send \
  --input /private/mail.json --read-grant /private/mail.json --paid-send \
  --plan --snapshot "$SNAPSHOT" --step send-mail
noko workflow run --store "$RUN_STORE" --run-id 1 --catalog-snapshot "$SNAPSHOT" \
  --authorize-launch --connector-grant resend.emails.send@mail-write \
  --connector-read-grant /private/mail.json --connector-paid-send \
  --connector-apply "$INTENT" --connector-confirm "$CONFIRMATION"
noko workflow resume --store "$RUN_STORE" --run-id 1 \
  --authorize-launch --connector-grant resend.emails.send@mail-write \
  --connector-read-grant /private/mail.json --connector-paid-send \
  --connector-apply "$INTENT" --connector-confirm "$CONFIRMATION"
```

- Send and batch use the same input fields and paid consent. If the preview
  specifies `--idempotency-key`, repeat its value as
  `--connector-idempotency-key` when running and resuming.
- Update adds `id` to the saved operands. Preview takes the matching
  `--id` and the distinct `--state-account` and `--state-grant emails.get`.
  Run and resume use `--connector-state-account` and
  `--connector-state-grant emails.get`. A changed schedule or reader
  binding invalidates the approval. Update does not take paid consent.
- Ordinary reads use the exact operation grant and account. Get operations
  use `id`. Lists take optional `limit` (1–100) and one of `before`
  or `after`. Attachment lists take the parent email ID as `id`.
  Attachment get and download also take `attachmentId`. Download adds an
  absolute `output` path, a direction-specific metadata get
  `--connector-read-grant`, and a `--connector-create-grant` equal to
  that output path.
- Webhook verification takes absolute `headers` and `body` paths and
  their `headersSha256` and `bodySha256` digests. Run and resume take
  the matching `--connector-headers-grant` and `--connector-body-grant`.
  The verifier records the event locally.

Resume uses the original snapshot and committed run result. A consumed
intent cannot launch another send. If the run loses its reply or cannot
establish that it committed the result, use the family `--status` command
to inspect available evidence. A Resend acceptance with message IDs does
not establish delivery.

Historical Resend DELETE routes, public webhook listeners, and unrelated
provider operations are outside this connector slice.
