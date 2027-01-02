# X v1 stream-rule writer wire and result contract

Both first failures are in the independent fixtures. Keep the production
encoder, projection and delivery decisions for these two cases. A supplied
boolean determines a query pair even when false. A selected `sent` is nullable
provider text. Only the receipt establishes confirmed progress.

## Red observations

Source baseline `46549c625c02ddef94aa8b6b1a33bb5acc5129e2`. Incoming evidence
is historical. In `.riela/incoming/soc-discovery4.log` the X probe and
aggregate exit 1 at writer vector 41. `xfr-mat2.log` lines 246–247 and
304 locate the two assertions. `xfr-detail3.log` and `xmatrix3.py` isolate
them but catch exceptions, mask strings and strip queries in peer summaries.
They give no acceptance verdict. Tuples below are exit, category, confirmed
mutation phases and durable.

* Lines 243–251, `tests/socialnative/x/journeys.py:126`. Writer xw preview
  gives `0 Complete 0 true`, bad confirmation is denied, apply gives
  `0 Complete 1 true`. The selected frame is exactly `{"sent":null}` against
  `{"sent":true}`. The receipt shape and production renderer
  (`soceffects/status_darwin.odin:194`) give the preceding frame
  `{"category":"Complete","phase":1,"confirmed":1,"acknowledged":0,"durable":true}`.
  One POST is visible. The source-derived target is
  `/2/tweets/search/stream/rules` with no query. Exact wire comparison,
  status, replay and subsequent matrix rows were unreached.
* Lines 285–301, `journeys.py:309`. After six invalid controls, writer and
  application validation, two denials and dual-policy validation, xb previews
  with `0 Complete 0 true`. Correlation `rules-live-false`, explicit false,
  dropped reply give `1 Unknown 0 true`. The full comparison records
  `POST /2/tweets/search/stream/rules?dry_run=false` against
  `POST /2/tweets/search/stream/rules`. The single request was already taken
  from the peer. Body comparison and second apply were unreached.
  `replace(live, arguments=live_args)` kept the omission vector's path.

Both inputs supply only `addJSON` as body material. The encoder yields
`{"add":[{"value":"synthetic"}]}` with `application/json`. This is a source
prediction for both bodies, not a capture from either failed comparison.

## Independent authority

At `a5e62e1aa6e2420f1a24de437dcba95ebf516340` read
`crates/plugins/x/write/src/stream_rules.rs` (new, request, project),
`runtime.rs` (argument and selection checks, removal of omitted variables,
query allowlist) and `bins/noko-x-writer/src/main.rs` (one execute_request,
projection, outer success envelope). The outer `ok` never populates `sent`.
The complete operation fixture set in `bins/noko-x-writer/tests/stream_rules.rs`
establishes the following distinctions.

| Rust test | Evidence to retain |
|---|---|
| sends_one_combined_request_and_projects_nested_fields | One add cats/tag t plus delete ids ["1"], true/false, app preferred. Rule id "2" and tag "t", resultCount 1, nextToken null, **sent "now"** from meta, created 1, notCreated 2, issue/status 400 alongside data. |
| token_flag_and_user_fallback_and_delete_dispatch | Five explicit/app/user precedence and whitespace cases. Delete alone, no flags, no data gives rules [] and deleted 1. |
| malformed_or_missing_credentials_never_reach_network | Missing or blank authority, scalar/broken JSON, no body, bad child, null dryRun, unknown argument and null add alongside valid delete all fail before traffic. |
| variables_and_delete_all_are_sent_once_on_provider_error | Variable add "[]", false/true send both pairs and add [] once despite retry 3 and HTTP 500, historical exit 9. |
| summary_counts_follow_reference_conversion | Bad string and null become 0, "2" becomes 2, 2.9 truncates to 2, unrelated-only summary becomes null in Rust. |
| inline_token_overrides_environment_and_empty_is_missing | Explicit inline wins, empty/missing fail. Successful {} selects sent but does not assert its value. |
| omitted_optional_variable_is_distinct_from_explicit_null | Delete with omitted optional dry variable sends once, supplied null fails validation. The {} success does not assert a boolean either. |

Path-only mock matchers cannot prove absence. The Rust constructor iterates
dryRun then deleteAll, pushes each supplied bool and joins with &. The request
adds ? only for a nonempty query. The projector filters meta.sent to strings
and otherwise emits JSON null even with a successful mutation.

Apply [PS-X3](parity-service.md#L466), [socialnative](socialnative.md#L152),
[xcompletion](xcompletion.md#L205) and its [matrix](xcompletion.md#L797),
[x-integration](x-integration.md) and the [execution amendment](socialnative-x-execution.md#L74)
for native authority, strict counts, privacy, partial results and durability.
The incoming execution review held the full matrix open. Historical token
precedence, permissive success bodies, coercions, raw diagnostics and process
codes grant no native exceptions.

## Request oracle

Keep operation 41 `update_stream_rules` / `updateStreamRules`. Compare the
exact POST target against the bare path above plus the literal suffix below.
Use independent constants. In `odin/connectors/x/article_rules.odin`,
`rules_body` tests typed presence separately from value. `spec/effect.odin`
and `write_contract.odin` classify authority independently of encoding.

| dryRun | deleteAll omitted | deleteAll false | deleteAll true |
|---|---|---|---|
| omitted | empty suffix | ?delete_all=false | ?delete_all=true |
| false | ?dry_run=false | ?dry_run=false&delete_all=false | ?dry_run=false&delete_all=true |
| true | ?dry_run=true | ?dry_run=true&delete_all=false | ?dry_run=true&delete_all=true |

Cross with add only, delete only and both. Parse each supplied string into
an object or array under add/delete, preserving empty containers, types,
order of array entries and nested values. Never put flags in JSON. Require
at least one body operand even with deleteAll. Keep exact method, content
type, unique keys and typed body equality. Fail mutations that omit false,
default an absent flag, swap, repeat or append a pair, add a bare ?, stringify
a container, drop delete or send twice. Keep malformed, duplicate including
escaped and canonically equivalent nested keys, wrong type, unknown field,
dot-segment and bad selection controls. Keep 262144-byte document and embedded
bounds, comparison budgets, deadlines, 1 MiB writer reply and 16 KiB error
limits and all tighter existing limits.

**Separate input discrepancy.** Rust runtime lines 270, 361 and 454 make
this root an exception to the generic optional-null wording in
[xcompletion](xcompletion.md#L160). Native `write_graphql_darwin.odin`
write_argument/write_arg_value can collapse missing and explicit null.
Keep a red parity control for each supplied null (literal or supplied variable,
including a valid sibling body) versus a declared but omitted optional variable.
Require the latter to omit its pair and the former to fail before authorization
or IO for the original mutation. Preserve presence through lowering for this
root if repaired, without changing unrelated optional-null contracts. Check
native JSON and saved ingress separately against their reviewed contracts.
Do not count null as a tested false or omission variant or silently settle
broader input policy in a fixture edit.

## Projection and delivery controls

* Retain the exact vector 41 provider summary with created 1, not_created 0,
  deleted 0 and not_deleted 0 and **no sent**. Require the two exact frames
  above. Pair with identical summary plus meta.sent "now", then another
  distinct string, empty string, null, true, number and a top-level decoy.
  Only strings at meta.sent survive unchanged. Require the selected key even
  when null. Reject missing key, constant null, fabricated true, fallback
  to a count or receipt, and extra fields. Exercise flat and aliased GraphQL
  selections, including no sent selected, through both modes.
* `reply.odin` match_classic_write and rule_result_valid require a valid
  response and object meta.summary before rule_projection. Nested
  `write_projection.odin` write_rule_selected delegates sent to the same
  projector. Check data rows, id/value/tag, pageInfo resultCount and row
  fallback, nextToken, previousToken, newestId and oldestId, selected aliases
  and hidden fields. Keep created/notCreated/deleted/notDeleted 1/2/3/4
  from snake case, explicit zeroes, valid and invalid. Missing counters stay
  absent flat or null when individually selected. Preserve strict full u64
  parsing. Reject strings, null counters, fractions, negatives and overflow.
  Keep Rust coercion and unrelated-only summary differences visible separately
  (native flat unknown-only currently yields {}), never infer delivery from
  a historical projection. Missing summary, malformed rows, nonarray errors,
  duplicate or oversized replies and protected echoes cannot confirm success.
* Replay the combined Rust response including nonempty errors with valid
  summary and sent "now". Require Partial even when errors are unselected.
  Keep native flat errors count only and selected nested status 400 with
  free text redacted to null. Compare clean/empty errors separately. Require
  `1 Partial 0 false` for accepted validation and `1 Partial 0 true` for
  synced single-phase live partial, safe selected data only after publication
  authorization. A malformed reply after live send gives Unknown without
  selection. A failed validation decode yields no accepted item or projection.
* Validation uses true and sole primary 76 `rules.validate`, effective Read.
  Preserve CLI and saved v1 `x.update_stream_rules` with
  `--connector-grant x.rules.validate@xw`. One bounded POST per fresh call,
  one accepted page and item on valid reply, `0 Complete 0 false` on clean
  success. Updated `execute_darwin.odin:551–571` clears only the public
  mutation count. No intent, claim, consumption, durable effect or retry.
  Reject validation plan/apply/confirm/correlation/status and standalone 76.
* Live omitted and false each use sole primary 41. Run **both success and
  drop for each**, fresh independent correlations, retaining the original
  omission success and xb false drop. Require traffic-free 300-second preview,
  exact approval, durable consumption and claims before one send. Changing
  presence even between omitted and false, body, selection, account, grant,
  correlation or confirmation must prevent submission. Keep stale, rollback,
  two-contender and crash/sync controls. No redirect or retry on loss or 500.
  On synced drop require phase 1, acknowledged 0, `1 Unknown 0 true`, no
  selection. For Complete, Partial and Unknown compare the exact first
  receipt on authorized operand-free 41 status and identical consumed apply,
  zero new calls and no recreated selection. Torn evidence cannot authorize
  resend. A family receipt cannot replace a missing saved result.
* Cross 76-only, 41-only and both policies with each mode on CLI and saved
  preview/run/resume. Reject missing, related, swapped or forged pairs even
  with both rights. Keep Invalid usage versus Denied authority, exit 2 and
  zero traffic. Bind verified writer Bearer/OAuth1 with tweet.read, users.read,
  tweet.write or explicit application with tweet.write. No fallback. Preserve
  alias, role, subject, client, generation, origin, entitlement, empty target
  and file root, snapshot/launch and wire seals at send and publication.
  Use synthetic offline fixtures only.

## Disjoint changes and proof boundary

1. Fixture data owner in `tests/socialnative/x/writer_vectors.py` keeps one
   canonical omission row, corrects its exact nullable selection with source
   rationale and supplies separately named string and false cases outside
   the unique inventory. Preserve true as a failing projection mutation.
2. Journey owner in `tests/socialnative/x/journeys.py` consumes those cases,
   replacing the arguments-only copy with the independent false target.
   Keep strict run_write, write_wire, approval, loss and replay assertions.
   Add the paired controls without changing shared comparison semantics.
3. Package tests in `odin/connectors/x/write_wire_darwin_test.odin`,
   `write_reply_darwin_test.odin` and `write_graphql_darwin_test.odin`
   cover the literal grid, metadata, partial and malformed cases independently
   of Python expectations. Isolate any null-presence production work in a
   separately reviewed lowering change. No driver, scheduling, validation
   tool, shared effects, storage, dependency or ownership changes here.

`soceffects/decide/phase.odin` advances only a matching durable Complete.
It cannot establish target bytes, projection, physical call count or actual
sync. X files and state proofs cover separate upload and collection concerns.
No arithmetic or transition change is needed for these two fixture defects.
Retain all bounds, invariants, refutations, mutation controls and production
replays. Any lifecycle change requires prior model review and native replay.
No checks run here. Coordinator retains safety, package/importer, formal,
replay, independent PS-X1–5, isolated and integrated offline journeys and
final integration gates with complete logs and terminal exits. Both failures
remain red until independently exercised, including all previously blocked legs.
