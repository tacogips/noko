# Repair X summary framing

## Evidence and invariant

The integrated fixture at `4f5db710` has the same relevant shape as this
checkout at `511d94c1`. The tail of `.riela/incoming/xdiag-stream2.log`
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

## Other format strings and the negative control

Inspection of complete calls, including multiline arguments, in the X
connector, host, CLI, registry and X fixtures found two further affected
templates. Both are in `odin/connectors/x/write_graphql_darwin_test.odin`
in `x_writer_rules_graphql_explicit_null_is_invalid` (218 and 222).
A malformed document could satisfy the rejection check before testing
null. Use these template contents in the existing quoted and raw strings
respectively, or spell out the eight expected documents as plain literals
without fmt.

```text
mutation {{updateStreamRules(%s,%s:null){{sent}}}}
{{"query":"mutation M($v:%s){{updateStreamRules(%s,%s:$v){{sent}}}}","variables":{{"v":null}}}}
```

Each GraphQL selection and each JSON object needs its own escaped pair.
Keep `v.body`, `variable_body`, `v.kind` and `v.name` as data. In particular
`deleteJSON:"{}"` and its JSON-quoted form `deleteJSON:\"{}\"` retain
single braces. Preserve the quote escaping and `addJSON:"[]"` sibling.
Plain documents, expected bytes, builder writes and strings passed through
`%s` are never reinterpreted as templates.

Compare generated documents with independently spelled exact literals
before lowering. For example, the addJSON pair must be

```text
mutation {updateStreamRules(deleteJSON:"{}",addJSON:null){sent}}
{"query":"mutation M($v:String){updateStreamRules(deleteJSON:\"{}\",addJSON:$v){sent}}","variables":{"v":null}}
```

Keep all eight `.Invalid` assertions for literal and variable null across
addJSON/deleteJSON (String) and dryRun/deleteAll (Boolean). Keep positive
omitted-argument controls with valid sibling bodies. If valid framing
exposes optional-null acceptance in `write_arg_value`, record the failing
control separately and leave it open for the lowering repair. Do not
change the parser, omit a case or accept malformed syntax as evidence.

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
