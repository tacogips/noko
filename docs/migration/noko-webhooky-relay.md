# Webhooky sources in Noko events serve

Select `relay.stream` for an authenticated Webhooky subscription or
`relay.verify` for a feed whose payloads contain original signed HTTP
requests. Both use the same TLS endpoint and fetch UUID. Each source grants
one operation. Verification failures stop that source.

Start the integrated host with
`noko events serve --source-grants --remote-sources --runtime-environment-channel stdin`.
Configure the source and its rules in the private `BASE/events/events.json`.
Set the source kind to `webhooky`, set `network` to `true`, and supply one
`fetch_uuid` or `fetchUuid`. Use the default plugin and hook, or specify
`"plugin":"webhooky","hook":"relay"`. To deliver historical fetched
records in stream mode, set `include_fetched` to `true`.

Put the version 2 grant beside `events.json`. For example, a grant for
ordinary authenticated records is

```json
{
  "version": 2,
  "grants": [{
    "source_id": "inbox",
    "adapter": "webhooky",
    "account": "private-relay",
    "endpoint": "https://relay.example.org",
    "operation": "relay.stream",
    "channels": [],
    "config_sha256": "REPLACE_WITH_SHA256_OF_EXACT_EVENTS_JSON"
  }]
}
```

The initial runtime environment frame must supply `WEBHOOKY_BASE_URL`,
`WEBHOOKY_API_KEY`, and `WEBHOOKY_API_SECRET` together. The base URL must
equal the granted HTTPS origin, written as a lowercase DNS hostname with
no trailing slash. Omit the source's `env` property to select these three
names, or list all three explicitly. Keep credential values in the private
launcher. Keep them out of source JSON and the grant. The connector sends
the key and secret in the Authorization header for `GET /_ws/<fetch_uuid>`.

## Signed feeds

To use `relay.verify`, add `scope`, `frame_authority`, and
`registration_sha256` to that source's grant. Set `frame_authority` to
the original sender's numeric Host value, such as `127.0.0.1:8443`.
Use four unpadded octets and an unpadded port from 1 to 65535. This
authority is independent of the local listener and the relay endpoint.

Create a private `BASE/registrations` directory with mode 0700 and a
regular, single-link registration file with mode 0600. Its filename is
the lowercase SHA-256 of the following UTF-8 fields, in order. Prefix each
field with its byte length encoded as eight unsigned big-endian bytes.

1. `noko.webhooky.registration.v1`
2. The instance selected by the serve owner
3. The source ID
4. The grant account
5. The HTTPS origin
6. The fetch UUID
7. `webhooky`
8. `relay`
9. The grant scope
10. The exact frame authority

Hash the exact bytes of this private file for `registration_sha256`.
The file contains the six strings `instance`, `source`, `scope`,
`kind`, `profile`, and `key`. Choose `svix-v1` or
`timestamp-body-v1` and provision a 16–64 byte independent signing key
encoded in standard base64. Keep the registration and signing key within
the private owner root.

Configure the sender to forward one complete `POST /hooks/v1 HTTP/1.1`
request in the outer record's JSON string `payload`. Preserve the exact
HTTP headers and body bytes. Set the original `Host`,
`Content-Type: application/json`, `Content-Length`,
`Hook-Timestamp`, and `Hook-Signature`. Svix also uses `Hook-Id`.
The signed JSON body includes the instance, source, scope, kind, record
time `t`, fetched flag, and inner payload. The signed and outer record
times must match. Verification drops signed fetched records, and the
outer fetched flag is subject to `include_fetched`.

A regular Webhooky stream authenticates the connection. It carries no
original sender signature, so use `relay.verify` only when the sender can
supply this intact signed frame.

## Settlement and reconnects

The serve owner reads one complete candidate at a time, pauses while its
head is held, and keeps settled identities across reconnects. A stream
checkpoint records the last committed event ID in
`<source_id>:<lowercase-sha256>` form. Redelivery of any indexed stream
event with matching content leaves the batch and dispatch limit unchanged.
A verified candidate gets a private SQLite replay entry and pending handoff in one
transaction before checkpoint publication. Pending handoffs survive
restart and clear only after settlement. Their replay keys are eligible
for expiry after the handoff clears. Keep the private relay replay
database with its source checkpoint and receipt index when moving or
archiving the event root. Change bindings by assigning a fresh source ID.

The relay protocol supplies no upstream cursor, acknowledgement, or
replay-from query. After a disconnect, Noko resubscribes to the same UUID.
An upstream delivery gap is possible unless Webhooky redelivers the missing
records. Closing a connection or stopping the process preserves durable
pending work. The host can discard partially received or uncommitted data.

## Serve composition

The stock stream driver registers in the production serve composition.
Serve usage includes the relay operation descriptions. The adapter supplies
`ees_relay_descriptor`, `ees_relay_registration_id`, `ees_relay_open`,
and `ees_relay_prepare`. Bind the registration ID into the
relay tuple and separately pin the registration file digest in the grant.
At second parse, reject remote webhooky sources with extra grant fields,
channel overlap, or conflicting cursor and source reservations. For dry
runs, validate only the descriptor and report the suppressed source.

Validate the three admitted values with `webhooky.credentials` before
readiness. Call `ees_relay_open` after pinning BASE and the source store
lock in stable reader storage with a thread-safe allocator. Pass the full
remote binding in both the options and store. Set `existing_position` if a checkpoint already exists. The owner
runs `current`, `recover`, `ees_relay_prepare`, `settled`, and
`close`. Only the owner-issued exchange runs on the worker. Keep the
request and cancellation state valid until that worker returns. Treat
the eight-record limit as a ceiling. The driver returns at most one
record and retains at most 16 KiB of read-ahead between exchanges. Reserve
credits for the 8 MiB wire message and request output before issuing.

Recover before any exchange and before an uncertain retry. Cross-check a
recovered page against any pending checkpoint by predecessor, token, and
exact envelope. Run the normal admission checks before checkpoint
publication. For a fresh page, call `ees_relay_prepare` after checking the
ticket, cancellation, epoch, catalog, and source authority. Apply the typed
result as follows.

| Prepare result | Owner action |
| --- | --- |
| `Publish` | Publish the pending source batch, then offer through ordinary source dispatch. |
| `Duplicate` | Release this observation and ask for further input without publication. |
| `Hold` | Keep the exact ticket and observation for a bounded, rechecked retry. |
| `Unknown` | Re-read the durable handoff before retrying the same candidate or restarting. |
| Other | Fence the source and preserve any durable pending state. |

After receipt and seen-index durability and cursor publication, call
`settled` with the checked candidate position. If recovery returns Idle
and `ees_relay_recovered_promotion` is true, check the settled index
witness for the current position before calling `settled`. An already
settled event with a new valid replay key still follows the normal
durable duplicate and cursor settlement path. Compare epoch and binding
again before every retry or effect. Stop the issued exchange and join it
before closing the driver. Read `ees_relay_notice` after each exchange
on the owner thread and emit its fixed diagnostic if present.

## Offline verification

Run the connector tests with fatal memory errors enabled. From the
checkout root, with the pinned Odin toolchain and dependencies prepared

```sh
odin test odin/connectors/webhooky -o:none -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access \
  -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 \
  -out:"$RAVEN_RUN_DIR/eventrelay-connector"

python3 -B tests/eventrelay/loopback.py -- \
  odin test odin/cmd/noko -o:none -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access \
  -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 \
  -define:ODIN_TEST_NAMES=main.event_relay_descriptor_gate,main.event_relay_tls_stream,main.event_relay_tls_limits_and_cancel,main.event_relay_signed_open_pins_registration,main.event_relay_signed_reopen \
  -out:"$RAVEN_RUN_DIR/eventrelay-native"
```

The loopback runner creates an ephemeral CA and verifies the exact
subscription count alongside the Odin assertions. The fixture uses the
production upgrade, connector, registration, replay and settlement
entry points. The signed registration control checks the exact scope and
file hash and refuses a symlink substituted for the registration directory.
It makes no relay connection. Full serve dispatch, seen-index recovery and
unchanged v1 journeys require the integrated serve owner and its separate checks.
