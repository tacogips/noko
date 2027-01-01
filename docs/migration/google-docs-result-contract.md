# Saved Google Docs result contract

Design against `a3cea6ababd8fff6282b5c0c364d95889247f30b`. The code-ready change is one pure child package and three consumer file edits. Browser manifest binding and existing replay closure repairs belong to separate integration. No verification ran for this design.

## Invariant and dependency

For every byte slice `t`, including nil, the saved success predicate must equal the old `flowcore.result_valid(.Plugin, 0, t)`. On refusal the dividing line between invalid and too large remains the old `flowcore.MAX_RESULT_BYTES`. Keep every outcome field, callback order, evidence byte, buffer prefix, allocation and cleanup observable by callers. This applies to the shared Docs, Drive and Sheets path.

The reported first failures in both `verify:gdocs-read` and `verify:gdocs-write` follow this production path under `odin/`:

```
connectors/googledocs/saved_execute.odin -> flowcore
flowcore/plan.odin -> flowgraph
flowgraph/read_view.odin -> flowplan
flowplan/native_gmail_action.odin -> connectors/gmail/spec
```

Odin selects whole packages. The Gmail subtree ban includes its spec. Flowgraph also reaches pure planhost and flowplan reaches the Wrike reader and vendor GraphQL. Moving a function within flowcore leaves all those edges reachable. Keep the compiler's native validation intact. Neither a spec exception nor an injected validator, alternate build mode or host-only check is admissible.

## Single source of truth

Create `odin/flowcore/result/text.odin`, package `flowresult`. Like the Wrike reader/request extraction, this child has no edge to its parent. Its entire public surface is

```odin
MAX_RESULT_BYTES :: 65536
PLUGIN_LIMIT :: MAX_RESULT_BYTES
text_ok :: proc(t: []u8, limit: int) -> bool
```

Move the untyped constant from `flowcore/kinds.odin`. The second constant names the ordinary plugin row's choice of limit. Move the complete body of `flowcore/plan.odin:text_ok` unchanged, including the early length rejection, byte NUL loop, borrowed string conversion, short-circuit UTF-8 validation and `len(strings.trim_space(s)) > 0`. Its only imports are `core:strings` and `core:unicode/utf8`. No new types, mutable configuration, allocator parameter, grants, callbacks, foreign links, loads or test dependencies.

1. In `flowcore/kinds.odin` import `fr "result"` and declare `MAX_RESULT_BYTES :: fr.MAX_RESULT_BYTES`. In the existing exhaustive switch change only the Plugin row's final field to `limit = fr.PLUGIN_LIMIT`. This is the only assignment of an ordinary plugin ceiling to a kind. Keep its input, recorded, evidence and versioned bits true and repeat Declared. Leave `result_limit :: proc "contextless" (k: Node_Kind, wave: u32) -> int` and `result_valid :: proc(k: Node_Kind, wave: u32, t: []u8) -> bool` untouched.
2. In `flowcore/plan.odin` replace the two now unused core imports with `fr "result"`. Publish `text_ok :: fr.text_ok` in place of the moved body, following `flowrun/core.odin`'s aliases. Keep `text_valid`, the original enum and its numeric identities, plan API and all flowrun exports. Preserve the literal enum inspected by `tests/nodecatalog/check.py`, command M1, data M4/M5 and plugin M1 mutation anchors, including spacing and the wave expression.
3. In `connectors/googledocs/saved_execute.odin` replace the parent import with `fr "../../flowcore/result"`. Change only the two references inside the existing success block:

```odin
if !fr.text_ok(result, fr.PLUGIN_LIMIT) {
    o.status = .Response_Invalid if len(result) <= fr.MAX_RESULT_BYTES else .Response_Limit
} else if !saved_transport_live(&session) {
    o.status = .Cancelled
}
```

The equality follows by substitution. At wave zero `result_limit` returns exactly `kind_traits(.Plugin).limit`, now the same named constant the connector passes to the same procedure. The separate status threshold aliases the original maximum. No connector-side numeric literal, kind table, wave calculation or second text policy is needed. All nonzero waves still take the minimum with 4096. Literal, Pass and Fail keep zero, Agent, Command, Sleep and Container keep 4096, Data, Records, Git, Plugin and Workflow keep 65536 outside waves. Keep the fallback zero, join and window bounds and every other trait. A future change to the plugin row must keep the shared binding and pass external equivalence tests.

## Ownership and precedence

Keep `execute_saved :: proc(env: ^Env, plan: ^Prepared, guard: ^Guard, out: ^strings.Builder) -> Outcome` and all saved function types. Prepared storage stays with its single owner through synchronous use and is released by `prepared_destroy` with its original allocator. Session still owns the acquired lease through deferred destruction. Guard context, prepared inputs and caller builder remain live. Record the prefix length before execution and borrow only `out.buf[start:]` after growth. Count bytes including emitted LF, never capacity, prefix or rune count. Validation reads without allocation, normalization, copying, retention or mutation. A successful finish callback may borrow evidence only during the call. Retained data needs its existing independent owner. Preserve the builder allocator and release responsibility.

* Keep admission, mutation callback requirements, initial liveness, sink admission, lease, claim and send checks in place. Preserve inner errors, including allocation failure, transport limits and HTTP error precedence. Only inner Ok enters validation. Overlength wins even for malformed bytes. In-range invalid beats the first post-result liveness check. Only valid output reaches that check.
* On non-Ok with Applied set Outcome_Unknown/Accepted_Unread. Then a published sink with non-Ok forces Outcome_Unknown/Unknown. For a claimed operation map None to Not_Sent and call finish exactly once with the current outcome and the suffix only on Ok, otherwise nil. Failed durability for Applied, Accepted_Unread or Unknown forces Outcome_Unknown/Unknown.
* Only remaining Ok gets the final transport check. Loss then changes status to Outcome_Unknown for claimed or published work, otherwise Cancelled. Preserve effect and any durable receipt. On every final failure explicitly zero the entire appended region before shrinking to start. Preserve the prefix even on partial writes. No retry, truncation, replacement payload or new permission. Keep direct CLI, JSON, input, error body, page, media, upload and sink limits independent.

## Physical closure and staging

Require the actual compiler source export for the child to contain exactly that repository package with no vendor, parent source, connector or test. For production googledocs require the child and google, auth and transport. Exclude the exact parent directory and all other flowcore files, flowgraph, flowplan, planhost, Gmail including spec, registry, approot, cmd, Miko and Raven. Check resolved file paths and exact package rows in addition to the unchanged guards. A subtree filter on flowcore would include the child and a positive subtree match alone cannot prove the parent is present. For flowcore independently require real parent sources, child and flowgraph. Keep its original exclusions. Verify regular in-tree files, relative imports, compiler-selected production and test closures separately and actual linked dependencies. The existing HTTP client remains in the real connector. Registry stays isolated from googledocs, google, transport and vendor. The CLI must still include googledocs. Test-only registry imports stay in tests.

* `odin/planhost/check.py` recursively copies non-test Odin files below flowcore, including `result/text.odin`. Keep it there with no extra asset. Confirm the staged bytes and relative edges before pristine, mutant and restored replay. Preserve all original witnesses, failure fields and byte restoration. A new top-level sibling would miss this copy.
* `odin/flowrun/window_replay/check.py` privately copies the whole core. Runstate check, family and reconcile stages and `odin/runstore/replay_stage.py` mirror siblings by directory links. Preserve their fixture paths and never mutate a linked source. Full Odin mirrors including command/data/plugin mutations, durable window, prompt, review and `tests/productivitynative/consumer/stage.py` carry the child recursively, even where tests are omitted. Confirm production-only builds, test builds and restored controls use the same source. Keep enclosures, fixtures and existing vendor mounts unchanged.
* There is independent drift. The planhost explicit copy list at this revision omits `connectors/{calendar,gmail,googleanalytics,googledocs,googlemarketing,instagram,metamarketing,thread,tiktokbusiness,x,youtube}/spec` imported by flowplan. These are real dependencies of that staged compiler only. Preserve the existing googleservice dependency of gmail/spec, recursive Wrike reader/request, Document OCR operands, strictjson, gcsreader and both discovery JSON files. `odin/flowplan/tests/replay_controls.py` copies only immediate non-test files of its listed siblings and flowplan/replay. It does not use flowcore and already lacks the native connector closure, including resend, googleservice, Document OCR and Wrike. Its `boundaries.py` peer pins exact compiler and replay sets. Do not claim those stages pass, add a connector tree wholesale, relax a pin or bypass a missing import. Separate integration must reconcile the existing closure under its reviewed physical boundaries, including the independent vendor-free Wrike obligation in `wrike-plan-dependencies.md`. Require clean original and restored runs and the intended behavioral mutant failures. A compile failure kills no mutant.

## Browser inventory handoff

Leave `tests/browser_account/launch.json` and its gate untouched here. Separate reviewed binding must compare both Darwin amd64 and arm64 graphs against actual selected sources. The projected `odinEdges` rows below have empty loads and links. Paths are relative to `odin/` and imports are literal and sorted.

| File | Package | Imports |
| --- | --- | --- |
| flowcore/result/text.odin | flowresult | `core:strings`, `core:unicode/utf8` |
| flowcore/kinds.odin | flowcore | `result` |
| flowcore/plan.odin | flowcore | `../agentaccess`, `../flowgraph`, `core:mem`, `result` |
| connectors/googledocs/saved_execute.odin | connector_googledocs | `../../../vendor/odin-http-client/odin/http`, `../../flowcore/result`, `../auth`, `../productivityreview`, `../transport`, `core:crypto/sha2`, `core:mem`, `core:strings`, `core:time`, `spec` |

Add `odin/flowcore/result/text.odin` once in sorted order to each architecture's `odin/webhost:test`, `odin/webcli:test` and `odin/cmd/noko` buildGraphs. Only the CLI graph contains saved_execute. All three retain flowcore through other paths. No projected change to localweb, webauth/local or either browser replay graph. Preserve exact source, test, document, tool, gitlink, edge and mutation inventories. Verify all applicable source lengths and hashes, graph equality, compiler dependency reports, before/after receipts and final manifest identity on the integrated revision. Review unrelated drift separately. No automatic acceptance of regenerated inventories.

## Coordinator acceptance, still open

1. Use an external offline consumer outside pinned package test inventories. Check old signatures and constant uses through flowcore and flowrun, all twelve rows and wave 0, 1 and maximum u32. Compare the shared predicate with public result_valid and independent expected outcomes. Cover nil, empty, negative and zero text limits, exact positive limits, ASCII and Unicode whitespace, whitespace around content, embedded NUL, malformed and truncated UTF-8, valid multibyte boundaries and lengths 4095/4096/4097 and 65535/65536/65537. Include malformed and blank oversized data, larger inputs and unchanged source bytes. Require failure of controls changing just the plugin binding, inclusive boundary, wave clamp, NUL, UTF-8 or blank rule.
2. Exercise production execute_saved with offline guards and transport fixtures. Check nonempty prefix, forced growth, exact bytes and callback sequence, partial output, allocator failure at each acquisition, lease release and wiped rollback. Cross invalid or oversized output with liveness loss, Applied, published sink and nondurable finish. Check valid output with loss before and after finish, unclaimed reads and unchanged inner failures. Use predicate tests for byte patterns unreachable through real JSON. Keep `tests/productivitynative/docs/workflow.py` runs 98, 99 and 104 including exact LF success, direct 65537-byte success, saved failure with only the service_workflow_failed marker, no payload leakage, unchanged failed resume and fresh success. Keep create 90/92/94/96, accepted_unread on oversized accepted mutation, one send and no redispatch. Retain Drive and Sheets saved journeys, receipts, grants and denial cases.
3. Require both original gdocs tasks through terminal exit, including prerequisites, dependency guards, 28 named googledocs tests (26 historical plus two Sheets), two registry tests, both completion readers, driver, real offline CLI, loopback fixtures and all mutation controls. Preserve Upload.lean hole checks, proof and production vector comparison. Keep package, safety, check-mode, scoped vet and fatal bad-memory checks, all shared importers, node catalog, step mutations, planhost, browser-launch, current consumer replays and final full integration. Use normal unoptimized mode and release mode only as enrolled.
4. This extraction changes no state machine or exact algorithm. The substitution above is its equivalence argument. Upload proofs do not certify saved publication. Retain all existing proofs, model bounds, refutations and replay obligations. Only a genuine new transition system or exact algorithm would need a new reviewed invariant and simulation/model check or theorem before code. Record checked revision, complete inputs, versions, options, Raven pin, modes, counts, terminal exits and complete log paths. Reuse only intact matching evidence and keep current native replay separate. No result is inferred from source inspection or a guard passing alone.
