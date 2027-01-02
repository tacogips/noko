# Repair X summary framing

## Evidence and invariant

At `c309641c` the three production templates below still use single
literal braces. The [saved stream contract](socialnative-x-saved-stream.md)
and `saved_oauth_and_stream` still require the count and stop summary.
The tail of `.riela/incoming/xdiag-stream2.log`
records one GET to `/2/tweets/sample/stream`, no pending or unexpected
requests, and `saved Ok` followed by one 51-byte frame flagged for a missing
brace (`%!(MISSING CLOSE BRACE)`). The assertion stopped the journey.
This is failure evidence only. The peer cannot certify host publication,
and later assertions about the file and resume still need to run.

In `tests/socialnative/x/driver/saved.odin`, the driver prints the verdict
and writes exactly `out[:n]`. In `x_workflow_dispatch`, a formatter
diagnostic can fit in the buffer and survive the final live check.
Odin fmt treats single template braces as formatting syntax. A non-full
buffer therefore says nothing about JSON validity.

**Invariant.** Each rendered summary occupies exactly the reported byte
prefix, with one compact object in the existing key order and one terminal
LF included in the length. The typed result determines every value.
No diagnostics, padding, extra lines, selected data or receipt details
belong in that prefix. A path that withholds output still reports zero.
Rendering cannot grant authority, change a verdict, or repeat an effect.

## Production edits

Change only literal delimiters in the three existing `fmt.bprintf` format
arguments. Use these Odin string literals, retaining argument order.

| Site under `odin/` | Format |
| --- | --- |
| `runhost/x_darwin.odin:144` | `"{{\"count\":%d,\"stop\":\"%v\"}}\n"` |
| `connectors/x/integration_cache_journal_darwin.odin:209` | `"{{\"category\":\"%v\",\"durable\":%v}}\n"` |
| `connectors/x/integration_local_darwin.odin:264` | `"{{\"category\":\"%v\",\"durable\":%v}}\n"` |

Double both opening and closing literal braces in the template only.
The count is decimal, stop and category are quoted closed enum names,
and durable is an unquoted lowercase boolean. Keep the existing borrowed
output slices and synchronous copy. No new allocator, exported helper,
dependency, parser, fallback string, postprocessing or diagnostic filter.

* **Host.** Keep the 512-byte minimum before dispatch, all rights, binding,
  ticket, deadline, cancellation and live checks, and the one launch fence.
  Format only after `stream_saved_file` returns valid, including sink
  identity, sync and close. Preserve `0, .Lost` on invalid completion,
  `len(summary) == len(out)` or lost final liveness. Return the actual length
  with `.Ok` otherwise. Retain both Exhausted and Ended and the actual
  count. Keep selected NDJSON exclusively in the private sink.
* **Collection.** Keep `collection_cache_summary`'s independent
  `len(out) < 128` rejection with empty Invalid outcome. Copy the outcome
  by value and change only `written`. Preserve preview, scope, binding,
  generation, launch, parent and receipt checks, final revalidation,
  resource-close failures and local response ceiling. Missing consumption
  gives Unsent/false, disputed evidence Unknown/false and matched Complete
  or Partial receipts true. Early denials bypass formatting.
* **Digest.** Keep `local_digest_execute`'s Status branch after preparation.
  Only a non-Denied `digest_status` result reaches the existing 96-byte
  stack buffer. Copy the formatted line to caller storage before returning
  and retain the copy count. Preserve the exact policy and backing checks,
  lock, recovery, claim cleanup, exit and close behavior. Unsent can have
  a durable receipt, so never infer durability from category. Leave the
  non-status response slices and preview bounds alone.
* Both direct paths enter `x.execute` with its existing 512-byte minimum
  and preview/launch pairing rules. The finite set of names fits the
  smaller internal buffers. Keep all policy limits, including the
  8,000,000-byte local input ceiling, unchanged. No new smaller public
  minimum, new status admission rule or changes to shared `soc.status`.

## Completed prerequisite and retained controls

The P1 in `.riela/incoming/native-x-summary-review.json` applies to
`37e4df13`. Malformed templates could pass the negative test on syntax
alone. Repairing only the documents exposed eight real failures in one
test. With a valid sibling body, optional-null conversion discarded each
supplied null and lowering returned `.Valid`.

* `8563901a` replaced both templates in
  `odin/connectors/x/write_graphql_darwin_test.odin` with checked
  `strings.concatenate` calls. The GraphQL and JSON delimiters are literal
  data. Each pair shares the same prefix and suffix and varies only the
  argument value or the value of the supplied variable member.
* `80e54011` implemented the reviewed [writer null contract](socialnative-x-writer-null.md).
  In `write_graphql_darwin.odin`, `write_variable` retains member presence
  and `write_argument` distinguishes a missing optional reference from
  a supplied null. For the resolved `.update_stream_rules` root,
  `lower_write_input` rejects literal and supplied variable nulls before
  `write_arg_value`. Other roots and native JSON retain their own rules.

The supplied `.riela/incoming/xnullu2.log` reports 79 passing
`connectors/x` tests and no failed packages. It records no process exit
status. This is prior evidence for the completed prerequisite only.
Leave the writer, its tests and all paired controls unchanged in this
summary repair.

In `x_writer_rules_graphql_explicit_null_is_invalid` retain both literal
and declared-variable forms for every row. All eight nulls must be
`.Invalid`. All eight replacements must be `.Valid` and build the exact
POST to `/2/tweets/search/stream/rules` with the indicated suffix and body.

| Argument | Valid sibling | Replacement | Query suffix | Body |
| --- | --- | --- | --- | --- |
| addJSON (String) | `deleteJSON:"{}"` | `"[]"` | empty | `{"add":[],"delete":{}}` |
| deleteJSON (String) | `addJSON:"[]"` | `"{}"` | empty | `{"add":[],"delete":{}}` |
| dryRun (Boolean) | `addJSON:"[]"` | `false` | `?dry_run=false` | `{"add":[]}` |
| deleteAll (Boolean) | `addJSON:"[]"` | `false` | `?delete_all=false` | `{"add":[]}` |

Preserve the independent `x_writer_rules_graphql_omitted_optional_variables_stay_absent`
POST and exact body checks, missing-member and alias cases, native
optional-null controls and all bounds in the writer contract. A syntax
error cannot stand in for null rejection.

## Other format strings

The multiline preview metadata in `integration_preview_darwin.odin:17`,
account packet in `account_darwin_test.odin:29` and X media attachment
templates in `tests/socialnative/xmedia/attachments.odin:62,119,197`
already double literal delimiters. Leave them alone. The local filename,
reader diagnostics, CLI stream diagnostic and registry examples have no
unescaped structural template braces. Registry JSON arguments are data.
The saved driver writes bytes directly.

## Required offline witnesses

Use independent literal bytes including LF and compare both length and
full prefix before any trimming or line splitting. Decode the object and
check exact keys and types. Keep existing integrated expectations intact.

1. Exercise the real saved dispatch in `saved_oauth_and_stream` through
   `saved-selectors-stream`. Require exactly `saved Ok\n{"count":1,"stop":"Exhausted"}\n`
   on the raw channel and the existing two rows after splitting. Require
   one expected sample GET, no pending or unexpected calls, private
   `{"id":"42"}\n` only, one new fence and unchanged older fences.
   Unpublished resume stays Lost with no GET, replacement or new fence.
   Keep the separate reader callback and OAuth1 controls. Retain inclusive
   1–1000 events and 1–86400 seconds, zero and upper-plus-one refusals,
   the post-fence pre-GET cuts, stale ticket, grant/path, existing-file,
   symlink and closed-sink negatives. Exactly 1,048,576 frame bytes before
   LF succeeds with the same summary, one extra loses without a file.
   Preserve the 16 MiB per-dial body cap and total request, byte and time
   budgets. Include a distinct count or Ended witness where available.
2. Extend `x_integration_empty_collection_cache_approval_stays_local` in
   `integration_darwin_test.odin`. Keep the private policy, real plan,
   apply, absent cache file and duplicate Unknown checks. On its existing
   direct `execute` Status call require exit 0, Complete, durable, correct
   intent and receipt evidence plus exactly `{"category":"Complete","durable":true}\n`.
   Also query the issued ID before consumption for exit 1 and
   `{"category":"Unsent","durable":false}\n`. Exercise the private summary
   at 127 and 128 bytes, including Partial/true and Unknown/false and
   unchanged non-length fields on success.
3. Add a sibling direct digest integration case using `digest_test_dir`,
   the private file policy and key setup of the invalid-clock case,
   `digest_test_command(.Persist_State, DIGEST_TEST_FIRST, path, a)`,
   `integration_test_approval` and real `execute` apply. Query status before
   apply and again after durable persistence for the same exact Unsent
   and Complete lines and exits above. For the Complete receipt also
   check phase 1, confirmed 1, matching intent and evidence. Reopen again
   without a second replacement. Preserve the invalid-clock negative.
   Calling `digest_status` alone or the backend driver skips the renderer.
4. For both direct witnesses use a separate status command with empty
   operands, no create grants, approval containing only the ID, exact
   account, primary, related and read grants, and zero preview and launch.
   Retain X/Bearer for the collection fixture and Invalid origin and
   credential for local digest. No provider. Check 511 bytes rejects
   with exit 2 Invalid and zero written, and 512 admits valid status.
   Wrong authority must deny with exit 2 and zero written. Preserve
   all existing refusal, uncertainty, recovery and short-output controls.

This is a formatting design only. No build, tests or formal execution
were performed. The coordinator retains package and importer checks,
safety, the full offline X journey, existing proof, replay and mutation
gates and final integration. Record terminal status and complete log path
for each run. The diagnostic supplies no passing verdict.
