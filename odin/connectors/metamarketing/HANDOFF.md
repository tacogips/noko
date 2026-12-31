# Meta Marketing native boundary

The pure version 1 table in `spec` owns canonical grant spelling, row IDs,
roles and operand shape. Registry and saved workflow adapters consume it
directly. CLI and saved admission must match the primary alias and the exact
operation. The policy target is the concrete relative Graph path. The writer
also binds the exact ad account in its immutable operands. Account-level
policy never authorizes an unrelated node by inference.

GET and bounded collect use the Facebook Graph audience. Writer admission
requires a checked PAUSED payload under the selected ad account. Deleter
admission requires its own alias and exact ID or path echo. A schema 5
offline plan provides input to approval and has its own 900-second age
ceiling. Local plan publication needs an exact create grant. Saved work
uses the coordinator's existing catalog and dispatch fences.

The distinct-owner Unix broker stores authenticated journal heads and moves
them through a pending compare-and-set before dispatch. Restart deals with
pending evidence before delivery. Claim, receipt and reconciliation require
an intent-, phase- and plan-bound anchor. Local status uses current policy.
Remote reconciliation needs independently correlated proof and never accepts
a workflow-supplied verdict.

The approved design reserves executable media upload for separate review of
an authorized provider route and its crash cuts. The table exposes no
upload dispatch. Credential management, broker setup and local catalog
inspection belong outside saved steps.

## Recover an interrupted Plan Apply

Use the original writer alias, relative schema-5 plan file, target account
and Graph API version. The original intent comes from the approval output.

```sh
noko connector meta-marketing plan.reconcile \
  --account fw --grant plan.reconcile --related-grant plan.apply@fw \
  --target-account act_123 --api-version v25.0 \
  --input pause.json --read-grant pause.json \
  --intent INTENT_HEX --reader-account fr --reader-grant graph.get
```

Grant the writer both operations on the complete decoded path, for example
`act_123/campaigns`, under the private files root. The writer also needs
the existing `plan.apply` file-read permission at the literal empty
target. The separate reader needs `graph.get` on that same complete path
with the literal empty file root. Both accounts must describe the same
issuer, subject and client. Current grants and an intact original file are
required even after the plan or the approval has aged out for dispatch.

The result has fields `intent`, `phase`, `category`, `confirmed`,
`durable` and `resolution`. A direct result has resolution `none`.
A durable adjudication returns `verifiedEffect` or `verifiedNoEffect`
with exit 0. Direct success also returns 0. An unused approval or a
direct Unsent or Rejected receipt returns 1. Unknown, Pending or Partial
returns 4. Grammar errors return 2, and a denied inspection returns 3
without a result. Read the durable outcome again using the same command
after an interrupted invocation. Only a verified no-effect resolution
allows one freshly confirmed linked Plan Apply using `--previous`
with the original intent.

## Broker owner setup and decision installation

Keep the writer's existing private `broker.json` and run the foreground
listener under the configured broker UID. Use a different UID for the
writer. In the broker-owned 0700 state directory, provision 0700
`audits`, `decisions` and `conflicts` directories and a single-link
0600 `adjudicator.v1`. Its length-framed fields are
`noko.meta.adjudicator.v1`, broker UID, writer UID, `plan.apply`,
and the independent operator's 32-byte Ed25519 public key. Each field
has an eight-byte little-endian length prefix, and each UID is an
eight-byte little-endian integer. The independent operator holds the
private key outside the broker and writer.

The writer can privately transfer `effects/meta-attempt-v1-INTENT_HEX`
to the independent audit operator. It identifies the claim and supplies
the exact wire commitment. The operator needs a settled delivery audit
to sign a decision. The broker owner stages those audit bytes in the
exclusive private 0600 file `audits/LOWERCASE_SHA256`. The full decision
packet format and framing are in the [completion design](../../../docs/migration/metacompletion.md).

```sh
noko connector meta-marketing broker-install-decision \
  --state-dir /private/path/to/broker-state --writer-uid WRITER_UID \
  < /private/path/to/signed-decision
```

Install while the signed decision is valid. An identical repeat is
idempotent. A second valid decision for the same claim quarantines that
claim. Missing, stale or damaged evidence keeps an unresolved claim
unknown. A durably reopened resolution remains valid after the signed
packet expires.

## Integration entry points

The shipping CLI routes to `broker_proof_source(^Host)` and calls
`review_plan(^Host, Plan_Review, effects.Proof_Source, []u8, mem.Allocator)`
for the rendered byte count and reopened `effects.Review_Outcome`.
The broker maintenance entry calls `broker.install_decision(broker.Config,
[]u8)` with the complete signed packet. The slices and host descriptors
remain with the caller for the duration of these synchronous calls.
