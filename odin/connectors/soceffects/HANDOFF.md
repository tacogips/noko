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

## Meta plan review and Instagram upload inspection

| Entry point | Use |
| --- | --- |
| `plan_digest(plan) -> (Digest, bool)` | Compute the checked native commitment used by approval and execution. Store it in the family metadata at preview. |
| `attempt_encode(out, attempt) -> (int, bool)`, `attempt_decode(encoded) -> (Attempt, bool)`, `attempt_digest(attempt) -> Digest` | Share one canonical claim projection with the post-claim writer, proof verifier and Meta decision installer. Allocate `ATTEMPT_BYTES` for a complete projection. |
| `decision_evidence(attempt_digest, status, audit) -> Digest` | Bind the exact claim, final status and independent audit digest. Nonfinal statuses return zero. |
| `review(ctx, access, intent, proof, out) -> (int, Review_Outcome)` | Reopen and, when independently proved, adjudicate Meta `plan.apply` under the submission lock. Pass current access for the original writer operation. |
| `inspect_upload(ctx, access, intent, user, inspect, allocator) -> bool` | Validate the unresolved Instagram Upload predecessor under its submission lock and call `Upload_Inspection` with the claim and exact correlation. |

`Context.post_claim(user, Attempt)` is required for Meta `plan.apply` and
Instagram `upload`. It runs after the private claim and its required anchor
are durable, before any wire attempt. Return true only after durable
publication of `meta-attempt-v1-<intentHex>` or
`upload-claim-v1-<intentHex>` against the original metadata. A failed callback
leaves the claimed attempt uncertain. The encoded projection contains the
original owner and generation, intent, ordinal, launch, native plan digest,
wire digest and claim tag. Keep it in private files and broker exchanges.

Meta review uses `Proof_Source.bind` to verify the exact plan association with
the authenticated original access, intent, plan and previous intent. Rebind
the writer, reviewer, reader and pinned file through `Context.authorize` at
`.Reconcile` and `.Publish` with purpose `.Reconcile`. Use the pinned broker
for `Proof_Source.lookup`, with no writer credential or provider exchange.
`Context.review_chain` receives the expected phase-1 tags while the submission
lock is held. Its implementation must recover the broker head under the
journal lock, walk the verified chain to genesis and check exact claim,
receipt and resolution presence and order for this intent and plan. Return the
matching resolution anchor tag, including a single interrupted resolution, and
release the journal lock before returning. The executor checks this chain
again when a fresh Meta approval names a verified no-effect predecessor.
The ordinary separately authorized GET reconciliation retains its own API.

The Meta help should distinguish historical `plan.reconcile` from apply and
ordinary status. Review uses the exact plan path and original writer account,
a distinct reader, both related grants and the current file grant. The shared
review exit codes are 0 for a direct Complete or a verified resolution, 1 for
ordinary Unsent or Rejected and output failure, 2 for invalid input, 3 for
denial and 4 for uncertainty or incomplete work. Copy only
`Review_Outcome.out.written` bytes. The dedicated JSON line contains `intent`,
`phase`, `category`, `confirmed`, `durable` and `resolution`, in that order.
A direct Unsent has resolution `none` and grants no retry. A verified
no-effect result can admit one successor with a fresh approval.

Instagram binds the original upload and current accounts before inspection.
Check the upload metadata and claim MACs, file identity, exact correlation,
signed evidence and current authority inside the callback. When applying a
tail, retain the settled proof under this lock before returning and keep proof
and session borrows in the caller arena. Discard the callback results on a
failed inspection. Release this predecessor lock before entering the new
approval's executor. The family help should direct operators to use the last
interrupted upload intent and its exact reader grant with a signed settled
prefix. A settled prefix permits the next bounded tail only. Publishing the
container still requires a durable full upload receipt.

The coordinator can select the new `soc_effects` tests under a private
`TMPDIR` with `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`. They exercise the production
approval, post-claim, Meta review, successor-slot and Instagram inspection
entry points with synthetic material and a refused wire boundary. Run the
existing shared probe and each family importer's offline checks alongside
them. The fixture broker chain is local to these tests. Real journal custody,
family sidecars, peer transport and crash replay require the family and
integration gates.
