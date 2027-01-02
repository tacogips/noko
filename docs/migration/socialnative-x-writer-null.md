# X writer GraphQL null handling for updateStreamRules

## Decision and evidence

For the resolved GraphQL mutation `updateStreamRules`, a supplied null
invalidates the whole mutation. Only an absent argument or a reference to a
declared optional variable with no supplied member can omit that operand.
At least one valid body operand must remain. Apply this rule before deriving
any authority. In particular, losing a null `dryRun` can turn invalid input
into a candidate live write.

At source revision `9e22e19668cdaab05bc6eaddea88e39cced4f71a`, the paired
controls in `odin/connectors/x/write_graphql_darwin_test.odin` explain the
integration failure at `8563901a`. The supplied log
`.riela/incoming/xnullu1-package.log` (lines 144–155 and final summary)
reports one failed test out of 75. All eight negative assertions in
`x_writer_rules_graphql_explicit_null_is_invalid` got Valid. The matched
non-null controls had no reported failures and the independent omission
test succeeded. This is prior failure evidence only. The log does not give
a process exit code or establish a run at the design revision.

At historical revision `a5e62e1aa6e2420f1a24de437dcba95ebf516340`,
`crates/plugins/x/write/src/runtime.rs` in `decode_mutation` initializes
`omitted_variable` to false per argument, sets it only on a missing lookup
(line 270), rejects any other null for this field (361), then removes
remaining nulls (454). This exception qualifies the general optional-null
rule in [xcompletion](xcompletion.md#L158), as recorded in the
[wire design](socialnative-x-writer-wire.md#L99).
`bins/noko-x-writer/tests/stream_rules.rs` covers null literals beside a
valid delete and contrasts missing and null dry variables.
`crates/plugins/x/write/src/stream_rules.rs` requires a nonempty body map,
accepts objects or arrays, and emits each supplied boolean even when false.

## Smallest production change

Confine the repair to `odin/connectors/x/write_graphql_darwin.odin`.
`soc.json_member` already aliases `strictjson.member`, which returns
`{}, false` on a miss and a node with `true` on a hit. The zero kind is
`.Null`. Currently `write_variable` discards that boolean. A literal null
also yields a successful zero node from `write_literal`. Both paths reach
`write_arg_value`, which converts an optional null to nil. By normalization
the distinction is lost and a valid sibling satisfies the body check.

1. Store the lookup boolean as `supplied` on private `Write_Variable`.
   Keep rejection of missing or null required variables. No second lookup,
   new allocation, retained input or public operand change is needed.
2. Return `(node, omitted_variable, valid)` from private `write_argument`.
   A literal always has omitted=false. A matched reference returns
   omitted=`!v.supplied` only after existing type, list and requiredness
   checks and marking the declaration used. Invalid references still fail.
3. In the argument loop of `lower_write_input`, keep parameter lookup and
   duplicate marking even for missing variables. After checking valid,
   return empty operands and `.Invalid` when
   `id == .update_stream_rules && node.kind == .Null && !omitted_variable`.
   Otherwise use the existing conversion, normalization, projection and
   exact wire preflight. Clarify the comment above `decode_write_arguments`
   to distinguish its native optional-null policy.

Use the ID from `spec.resolve_root` after parsing the root alias.
`r:updateStreamRules` and bare calls have identical checks. An alias named
`updateStreamRules` on another mutation cannot select this policy.
`write_selection` accepts field and child aliases such as `when:sent` and
`rows:rules { key:id }`. Preserve collision and child checks. The bounded
writer grammar has no fragment expansion. Named spreads, inline fragments,
trailing fragment definitions, extra roots and declaration defaults using
`=` remain invalid. Do not add a second parser or search raw text for null.

The ordinary writer CLI calls this lowerer before `parse_network`. Preserve
usage exit 2 with `invalid operation, operands or grant`, distinct from
UNSUPPORTED. Require zero preview, authorization, journal, output file or
transport activity for invalid inline mutations. Keep protected document
identity and operation checks intact. The protected chat route cannot
supply a rules mutation. Leave native JSON, saved operands, other writers,
shared JSON, submodules and policy unchanged. In particular the native
optional-null control in `write_wire_darwin_test.odin` must still form its
delete-only request.

## Acceptance cases

Keep both independent tests unchanged. For each row below exercise both
literal null and a declared reference with `{"v":null}` in variables.
Keep the sibling valid and identical for the replacement control.

| Argument | Declaration | Sibling | Valid replacement and required effect |
| --- | --- | --- | --- |
| addJSON | String | deleteJSON:"{}" | `"[]"` yields `{"add":[],"delete":{}}` |
| deleteJSON | String | addJSON:"[]" | `"{}"` yields the same combined body |
| dryRun | Boolean | addJSON:"[]" | `false` appends `?dry_run=false` |
| deleteAll | Boolean | addJSON:"[]" | `false` appends `?delete_all=false` |

Both flag controls keep `{"add":[]}`. Omission removes only the tested
member or pair. Keep `x_writer_rules_graphql_omitted_optional_variables_stay_absent`
and its exact POST to `/2/tweets/search/stream/rules`. Supplement separately
with the following offline cases.

- Exercise a bare mutation, missing envelope variables, `"variables":null`,
  an empty map and a partial map containing only a valid sibling. Each
  lacks the referenced optional member. Preserve timeout 30000 ms by
  default. A present null in a mixed map fails even with valid siblings,
  reversed argument order, an escaped equivalent variable key or repeated
  use of one variable. A missing reference still counts as used. Missing
  both body operands fails even with deleteAll true.
- Pair aliased valid and null cases with the same legal nested selection
  and matching grants. Test fragments separately with valid values so a
  syntax failure cannot satisfy a null control. Keep unknown, duplicate,
  unused, undeclared, non-nullable missing/null, wrong type and extra
  envelope field failures. Reject arrays or objects directly bound to
  String or Boolean, including ones containing null. Embedded JSON text
  `"null"` fails the object/array check. Valid encoded arrays or objects
  may contain nested nulls. Preserve strict duplicate checks and all
  document, embedded input, declaration and projection bounds.
- Retain the full flag presence matrix, ordered dry_run then delete_all,
  and exact body checks. True dryRun alone selects read grant 76
  `rules.validate`. False or omitted selects live grant 41
  `update_stream_rules` with existing approval and recovery. Neither grant
  rescues explicit null. Keep nullable response `sent`, partial results,
  redaction and the aliased journey in `tests/socialnative/x/journeys.py`.
  Preserve unrelated optional nulls with a valid other-root control.

Implementation and verification remain open. The coordinator owns package
vetting, memory-checked X tests, CLI and socialnative integration controls,
safety and final gates. Record complete log paths and terminal exit statuses
for those runs. This design changes no state machine or proof obligation.
