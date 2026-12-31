# X Writer

## User operations

With the matching route and account rights available, preview a direct message
and apply the approved intent using the same arguments and selection.

```sh
noko connector x create_direct_message --account xw --grant create_direct_message \
  --arguments '{"participantId":"42","text":"Hi"}' --select id,eventType --plan
noko connector x create_direct_message --account xw --grant create_direct_message \
  --arguments '{"participantId":"42","text":"Hi"}' --select id,eventType \
  --apply INTENT --confirm DIGEST
noko connector x create_direct_message --account xw --grant create_direct_message --status INTENT
```

DM participants and events use numeric IDs. Group messages use an ordered list
of 2–50 distinct recipients. Write projections can request selected event
fields, including `id`, `eventType`, `createdAt` and `attachmentMediaKeys`.
Missing optional event data appears as null. A confirmed deletion includes the
target ID and `deleted:true`.

For a validation-only request, use the dedicated validation grant. An explicit
`deleteAll` is part of the validation request and the provider reports its
validation result.

```sh
noko connector x update_stream_rules --account xw --grant rules.validate \
  --arguments '{"addJSON":"[{\"value\":\"synthetic\"}]","dryRun":true,"deleteAll":false}' \
  --select summary
```

Live updates use `update_stream_rules` and preview plus confirmation. Rule
changes accept an add or delete JSON object or array. Draft articles accept
either plain text or checked rich content state with UTF-16 ranges. Publish
uses the exact draft ID and returns the selected post ID.

GraphQL accepts a single supported mutation and explicit output fields. A JSON
envelope may hold the document and optional variables. For example, use
`mutation { hideReply(postId:"42", hidden:false) { ok } }` with the canonical
`hide_reply` grant. An alias changes only the response key. OpenAPI
`payload` is available through private output authorization. An empty successful
provider body yields an empty payload object. Encrypted chat input comes from
protected references. A finalize operation in processing yields a pending
receipt for separately authorized status checks.

## Integration

- Use `decode_write_arguments(template, raw, input, arena)` for the typed
  Writer rows and `lower_write(source, arena)` for ordinary GraphQL. Use
  `lower_write_input(source, input, arena)` when an exact file reference list
  or a protected document is present. `Write_Input.files` is ordered and must
  be exhausted exactly. The host prepares it under the exact file grants.
  `protected_document` records provenance established by the host. Only set it
  for a document or argument object resolved from private input references.
  Keep borrowed input and the caller-owned arena alive through execution.
  Saved operands must clone strings, projection fields, arrays and file refs
  into the frozen view. The host sets the checked timeout and correlation.
  Use `WRITER_HELP` for the corresponding enabled routes.
- Call `normalize_write` before planning, resolving rights or selecting a
  target. It trims optional OpenAPI text while leaving required text intact.
  `write_policy_operands` gives the flat shape for `spec.rights_for`, including
  ordered attachments. It omits an explicitly empty additional-owner list
  from the flat type-check view. The original still distinguishes an empty
  multipart field from omission. `write_right` returns the required primary
  pair and effective mode. Bind both the required and supplied pair, using
  the complete ordered related and actor grants independently. Keep the
  approved product, origin, role, credential, entitlement and generation
  checks as conditions of each new route.
- Use `write_target` only when it returns `handled=true`. Its targets for
  rows 44–74 frame the operation and ordered resource coordinates with lengths.
  Retain the current selectors and v1 commitments for existing flat operations.
  Add `write_projection_digest` to extended commitments along with the original
  operand presence, timeout, selectors, ordered file refs, grants, consent and
  generations. Keep the normalized original, including its aliases, for
  materialization and matching. GraphQL matching returns the selected root
  object. The CLI can place it in the usual result envelope.
- Use `write_output_admitted` with the actual private output binding before
  preview or send. `write_private_output` identifies selection of `payload`.
  Carry its authorization in committed access and revalidate it at send and
  publication. For ordinary JSON writes use `build_wire` or `publish_wire`.
  Only the protected-input path calls `protected_chat_wire`, with the fields
  already resolved into a private arena under the current plan. Keep that
  arena and the exact request out of logs and public previews, then wipe the
  protected input and request storage on release. Only the checked account
  binding may add the credential. Seal the actual wire after adding the
  credential header shape.
- For a phase match, use `match_bound_write(operands, expected_seal, sent,
  response, reply, arena)`. Pass the verified user subject as `reply.actor`
  for DM participant matching, a current private output authorization when
  required and any leased secret spellings that must never be echoed. The
  projection borrows the match arena. Copy it to the operation arena before
  the phase callback returns. Keep only the checked correlation and evidence
  digest in the journal. `write_http_status` classifies redacted diagnostics
  independently of delivery certainty.
- Use `rule_validation_wire` only from the approved validation lifecycle
  with the exact supplied pair `{76, "rules.validate"}`. It constructs the
  sole bounded POST with `dry_run=true`, preserving `delete_all` presence.
  Pass its sealed wire to the existing one-page read exchange. That caller
  checks the same audience, credential and policy at send and publication and
  permits only the read verb with empty approval coordinates. Use
  `rule_validation_reply` in the page decoder and stage its projected bytes
  in operation storage. The validation phase issues no intent. Keep live
  `update_stream_rules` on the existing effect journal.
- Keep the CLI, saved dispatch and catalog changes in the same integration
  increment as the protected input and output bindings. Reject unauthorized
  forms before opening any account. Keep the existing one-use confirmation
  in the execute lifecycle.

## Media

With typed completed predecessor receipts from the same submission, call

```odin
wire, ok := x.publish_wire(original_operands, bound_authority, verified_actor,
                           ordered_completed_media_ids, phase_arena)
```

Pass exactly one numeric ID per attachment in operand order. The Writer places
IDs in post `media.media_ids`, DM `attachments`, or group `message.attachments`.
Use the same writer matcher for the final response. Keep the generated body
alive through the phase exchange. The Media lane owns pins, region and
multipart framing, completion proofs and polling authorization.

Use `match_bound_write` for standalone multipart responses with the exact
materialized seal and operands. `ok,payload` use the same private output
rules. Selected `id` and `mediaKey` require real returned fields. A standalone
finalize with matched processing info returns `Pending` and the precise
upload ID. Join it to the reviewed read-only processing/status chain and
keep the original finalize claim.

## Coordinator verification

The Writer type-check covers the test bodies. The coordinator runs the Writer
runtime selection under fatal bad-memory checking, then verifies the joined
CLI, saved, actor, policy, recovery and independent TLS fixtures. Run the
existing PS-X1–5, formal replay and safety gates as approved. The offline
Writer journal test stops at the production before-wire fault. The independent
TLS suite observes the submitted requests.
