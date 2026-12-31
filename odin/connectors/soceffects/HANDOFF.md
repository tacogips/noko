# Shared native social execution

The eight family adapters import `connectors/soceffects`. The pure transition
is in `soceffects/decide`, which has no provider, transport, or filesystem
dependency. Each family owns its operation IDs, typed operands, parser, grants,
endpoint builders, reply matching and help. Install the standalone and saved
routes only after those family-local adapters pass their own external probes.

## Adapter API

| Entry point | Use |
| --- | --- |
| `issue(ctx, plan) -> (Approval, Category)` | Persist the immutable preview and mint a random ID plus a keyed confirmation valid for 300 seconds. |
| `render_approval(out, approval) -> (int, bool)` | Render the private approval coordinates. Combine with the family preview's redacted target, recipients, content fingerprint, amounts, scope, expiry and phase list. |
| `check_approval(ctx, plan, approval, launch, unused) -> (Digest, bool)` | Validate the stored preview in a saved-step adapter. Fresh binding requires unused approval. Resume requires the original consumed launch commitment. |
| `execute(ctx, plan, approval, launch, out, allocator) -> (int, Outcome)` | Validate, consume, claim and send. Pass a zero launch digest for a standalone plan. Pass the original host dispatch commitment for a saved step. |
| `status(ctx, access, intent, out, allocator) -> (int, Outcome)` | Reopen authenticated local evidence under current exact status authority. |
| `reconcile(ctx, access, intent, wire, match, out, allocator) -> (int, Outcome)` | Read an authoritative proof for the specific claimed phase. A matching verified absence must establish that the attempt made no effect. Missing results alone leave the outcome unchanged. |
| `poll_status(ctx, access, intent, wire, match, polls, delay, out, allocator)` | Keep the same deadline and status rights across bounded read-only polls. Families clamp delay according to their provider contract. |
| `read_pages(ctx, access, start, bounds, build, decode, allocator) -> (Outcome, u64)` | Execute bounded provider pages, reject repeated cursors, preserve selected item counts and return the continuation privately. Projections stage results under the family's output policy. |
| `read_stream`, `read_frames`, `read_reconnecting_frames`, `wait_live` | Run a bounded foreground read and expose only complete LF or CRLF frames. A separately authorized stream adapter controls reconnect policy and saved-run sink publication. |
| `file_preview`, `file_pin`, `file_close`, `publish_selected` | Inspect and pin input under named file rights, then publish selected results through a private anchored directory. File paths are relative to host-verified roots. |
| `wire_digest`, `upload_target`, `upload_region`, `upload_ack` | Commit exact ordered wire data. Validate provider-issued sessions and upload range acknowledgements before advancing. |
| `preflight_json`, `decode_json`, `verify_webhook_body`, `webhook_challenge` | Validate the original provider representation before selection, or the exact signed bytes before decoding a webhook. |

All pointers and callbacks are synchronous. The trusted host supplies the
private descriptor and key, independent liveness, monotonic deadline, wall
clock and exact authorization at each `Authorization.point`. For before-send
and publication checks, `purpose` preserves the original operation's intent.
Inspect the concrete method, host, target, wire digest and file path when
provided. Bind the authorization to all primary and secondary generations,
credential audiences and account roles. Keep network-capable grant checkers out
of the pure layer. The test transport field is for synthetic fixture composition.

Only explicit primary credential slots are attached. Google Ads' developer
token has its own lease slot and is sent only to the Ads authority. An OAuth 1
family adapter signs the exact ordered parameters and passes the resulting
Authorization value in the OAuth lease slot. Different login generations and
credential choices must produce distinct policy bindings. The private response
borrows the pinned transport session until matching returns. Use
`Wire.sealed_target` for a provider-issued session or protected query.
The ordinary target carries only its path and the audience stays fixed.

A checked file owns an anonymous snapshot. Record `File_Ref` in
`Plan.files` at preview and preflight all distinct references at apply.
`Plan.pinned` borrows the corresponding live snapshot handles. Close them
after the operation. A multipart wire may frame a checked region with a bounded
prefix and suffix. The sender uses an immutable private snapshot and rechecks
the original identity at the first physical write and after receipt.

## Add an operation to an adapter

For a typed pause operation, bind the provider account and resource to
`Access` and `Plan.resource`. Derive `Plan.action` from the stable pause action
on that resource and any explicit operator correlation required by the family.
Adding a new preview, expiry, payload, or approval ID must leave the stable
identity unchanged. Bind the operation's exact operands, provider state
fingerprint, target and assertions in `Plan.operands`.

Build the fixed PATCH input using the family descriptor and its canonical
target builder, and seal it into an `.Exact` phase with `wire_digest`. Return
the same typed wire from `Materialize`. In `Match`, verify the allowed status,
parse the bounded reply, match the provider's exact target and expected state,
and hash the matching evidence. Return `.Complete` only after those checks.
Treat an unrecognized response as uncertain. Read-only phases use
`Phase.inspect` and separately granted typed queries. For a provider-issued
session or resource, use `.From_Predecessor` with a sealed recipe that requires
the prior durable receipt. The phase claim seals the resulting concrete target
and body. Save checked upload progress, including the acknowledged byte prefix,
as receipt evidence before permitting the next phase.

Meta must supply the family-specific broker anchor at claim, recovery,
receipt and reconciliation boundaries. Bind its authenticator to the exact
intent, phase, plan and local record commitment. A missing or failed anchor
stops delivery. The Meta adapter owns the broker's peer identity and CAS
implementation.

## Operator and offline usage

The family help route should describe the following three forms using its exact
operation and grants. Show target assertions required at apply and the bounds
for the selected row.

- Preview uses `--plan` and the exact typed operands.
- Apply repeats the typed operands, adds `--apply ID --confirm DIGEST`, and
  supplies the operation's explicit confirmation assertions.
- Status uses `--status ID` with the current exact operation and status rights.
  A provider check needs the separately granted reader path. Confirmed private
  receipts survive failures writing to stdout.

After uncertainty, consult status first. A new preview for the same logical
action cannot submit while its delivery is unresolved. A verified no-effect
resolution can permit a fresh approval that explicitly names its predecessor.
An accepted prefix remains durable and is never replayed. The shared receipt
is separate from a saved workflow's host result and does not recover missing
host publication.

`tests/soceffects/driver` is an external consumer of the production shared
package. `tests/soceffects/probe.py` owns a private loopback TLS peer and uses
synthetic credentials. It checks each family authority and the shared journal,
wire and upload behavior. Family-native CLI, saved invocation, its policy,
brokers and its complete operation inventory require separate probes.
