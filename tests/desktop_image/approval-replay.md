# Retained approval Q inputs and current replay

**Invariant.** An inventory match means every independently named original
was observed exactly once in manifest order with its pinned bytes, complete
frame and linked rows. A replay match additionally needs independent
observations covering every field at every cut from empty actors. Missing
observations stay missing even when two expected images agree.

## Evidence boundary

Use the [recorded review at 0e3b01315](../../docs/migration/native-integration-observations.md#approval-model-and-passive-consume-inventory-on-2027-01-01)
for formal scope only. Keep the [audit pins](approval-witness-audit.md#freeze-inputs-before-running-anything)
for Q at 70305988e (no imports), approval-inventory.json, Raven and
executable. Pin aprecord78.json independently to SHA-256
`210eb5ed306ea0fc121a3b33f0b2203029335fdbebe0b63c10d0606f05961b92`.
The coordinator checks the original index, 129 supporting records, reviews,
keys, options, tools, final exits and complete logs before provisioning.
Reuse intact identical evidence including Veil safe (2,216,671 states).
The lowering comparison over 1,195,627 rows proves sampled inclusion only.
Do not infer per-corpus lengths from it. No formal invocation for inventory.

| Separate input | Required identity and use |
| --- | --- |
| directed | 1,184 ordinary `_run` declarations in source order, seed 12345. Keep all 75 ordinary twins, first differences and subsequent probes, journeys 0895–0902 including contenders and suffixes. |
| continuation | 60 `_witness` declarations in their own order. Preserve each ordinary/selected step, deletion, assertion and suffix, including combinations that remain safe. Never submit a faulty suffix as ordinary expected behavior. |
| seeded | 1,000 original Rust sequences, seed 12345, 1,000 samples, 1,024 steps, init plus at most 1,024 transitions. Preserve actual sequence names, order, lengths and repeated contents. |
| Refutations and supplement | Outside those 2,244 files. Keep 75 Rust-first safe violations (each named step, seed 42, 20,000 samples, 1,024 steps) as original receipts and text logs. Keep the 150 separately keyed audit ITFs (75 ordinary/deleted pairs, 16,230 rows) with their generated source and assessment. Preserve all 11 different prefixes. Bind challenge, full prefix, first actual divergence and named failed conjunct per control. No log conversion, twin substitution, new search or credit for native mutation coverage. |

## First independent cuts

Use one standalone Odin package main in `tests/desktop_image/approval_replay`.
Follow [work_replay](work-replay.md) with base, core, pinned quint-odin JSON
and desktopdelivery (dd) only. Keep helpers private, Darwin I/O isolated.
No imports between executables, production exports, private access, fixture
switches, scripts or gate changes. Internal signatures below use dd.Digest
for SHA-256, dd.Error, mem.Allocator and posix.FD.

```text
Corpus = enum {Invalid, Directed, Continuation, Seeded}
Entry = (name: string, rows, bytes: u64, sha256: Digest)
Expected = (name: string, rows: u64)
Cursor = (pc,lane,number,carry,scope: u32)
Edge = (offer,sample,disposition,output,effect,next: u32)
Row = (audit,cursor: Cursor, edge: Edge)
Limits = (count,depth: int, manifest_bytes,trace_bytes,trace_rows,bytes,rows: u64)
Pin = (corpus: Corpus, key,manifest: Digest, limits: Limits, order: []Expected)
Issue = (err: Error, stage,field: string, entry,row: int)
Result = (matched: bool, first,cleanup: Issue)
decode_manifest([]u8, []Entry) -> (int, Error)
check_manifest([]u8, []Entry, ^Pin) -> Issue
decode_row([]u8, u64) -> (Row, Error)
check_link(Row, Row) -> Error
decode_trace([]u8, Entry, Limits, []Row) -> (int, Issue)
compare_rows([]Row, []Row) -> Issue
inventory([]string, FD, FD, Allocator) -> Result
```

Start these three independent changes immediately after design review.
Each owns its types and matching tests. Use package checks without an
entry point until the Darwin command lands. No placeholder success paths.

1. **manifest.odin** owns Corpus through Expected, Limits, Pin, Issue and
   Result. Parse W's four columns ROWS, TRACE, BYTES, SHA256 separated
   by single tabs, ASCII LF including final LF, no header. Cap at 1,184
   entries, 512 bytes per line including LF, 255 per basename. Require
   positive canonical decimal u64, 64 lowercase hex, plain exact ITF leaves,
   no paths, duplicates or case aliases. Check raw manifest length and
   digest before parsing in the command. Check every pair against independent
   order, exact count, checked sums and maxima. Exercise all three capacities,
   one beyond, overflow, short output and swapped equal-length files.
2. **row.odin** owns Cursor, Edge, Row, decode_row and check_link. Require
   exactly #meta with canonical JSON integer index equal to the supplied
   zero-based index, audit, cursor and edge with exactly those 16 leaves.
   Each leaf is a singleton #bigint with unsigned canonical decimal string,
   checked before narrowing. Only row zero has both cursors (1,0,0,0,0)
   and edge (0,0,0,0,0,1). Thereafter audit equals previous cursor.
   Require both domains 1..318, 0..39, 0..9, 0..699, 0..4 respectively,
   offers 1..28, 101..175 or 256..347, sample 1..65535, disposition
   1..8 and next = pc + 318 × lane of cursor. Check closed sample,
   output and effect alphabets from Q declarations including packed
   outcomes, copy suffixes and symbolic forms. Preserve all bits. No
   evaluation of applicable, reduce or safe. Exercise init, repeat,
   refusal, symbolic, stopped and both sides of each bound.
3. **Independent expected fields** can be prepared now from the
   [Consume table](../../docs/migration/desktop-image-link.md#first-independent-inventory-one-consume-family).
   Freeze the 13 literal positions of 0012 including audit and cursor
   at each position, independently of the parser and native tests.
   After both readers land, implement compare_rows and its test in fields.odin
   and fields_test.odin. Compare 208 scalar positions in declared order,
   reject a single substitution at each with exact row and field, plus
   insertion, omission and swap. Require send 10, refusal 11 and negative
   delivery 12. Compare this table to the actual retained span at ingestion.
   Keep literals test-only. The existing private 318-byte B5 cases and alinkproof77.log remain
   separate passive evidence. Neither supplies a live service or Burn.

**trace.odin** joins the first two cuts. Frame before allocation or recursive
parse, cap depth and array counts independent of member order. Check exact
entry length and digest over the same bytes decoded. Require exactly
#meta, vars in retained order (audit, cursor, edge), states with exactly
entry.rows elements. Freeze the original metadata schema per corpus
(format ITF, status ok, exact Q source, description fields and timestamp
types and limits) against originals before admission. Reject malformed
UTF-8, duplicate decoded keys including escape aliases at any depth,
unknown/missing fields, coercion, trailing data, repeated init and gaps.
Decode each original span in process and check every link. Return only a
complete typed prefix of caller storage. Test with small literal envelopes
before original delivery, including valid truncated prefixes and late errors.
Add the 25-row restart witness (failure 23, spend 24) as a separate
continuation check and one independently indexed Rust trace through its
last row before scaling to all files. Neither sample earns corpus credit.

## Ingestion depends on independent pins

Before reading candidate directories the coordinator must supply separately
reviewed per-corpus manifest hashes, evidence keys, exact manifest and total
ITF bytes, total rows, largest file, longest trace, maximum JSON depth and
metadata bounds measured on authenticated originals. Bind independent
declaration/sequence and length tables and schema to those keys. Freeze
them in the executable. These numbers are **open** where absent from the
record. No W/E limits, guessed sizes, caller-selected budgets or discovery
from files under test. Keep manifests and originals external. Reconcile
all three inventories to the index before reporting combined coverage.

Use `inventory CORPUS SHA256 MANIFEST_LEAF DIRECTORY_LEAF` with the three
lowercase corpus names above. Require exact compiled pin agreement before
taking ownership of inherited parent directories 3 and 4. Follow W's
held_inputs and inventory_files Darwin checks including exact spelling,
no-follow relative opens, regular single-link distinct identities, backing
storage, stable held/named stamps, bounded retries, short reads, EINTR,
EOF and exact directory membership before and after. Hold manifest through
final recheck. Stream one bounded trace and typed row buffer at a time.
Check arithmetic before allocation. Names borrow immutable manifest bytes,
rows last through comparison only. Copy escaping diagnostics. Clear partial
outputs on failure, release original sizes with the original allocator,
close once in reverse order and retain first and cleanup errors separately.
Revalidate on reuse. Future dispatch requires complete preflight then
revalidation of the exact bytes consumed in the same process.

Report key, consumer revision, corpus, totals, stage, entry, row, field
and differences. Zero requires an explicit complete inventory match and
successful report, always `accepted=false`. Exit 2 for invalid evidence,
3 for unavailable pins, IO, cleanup, allocation or unsupported candidate
and replay. Reserve 1 for comparison mismatch. Test-only private clones
exercise wrong pins, aliases, replacement, missing/extra files, truncation,
hash drift, allocation at every acquisition and close faults. Separately
repin malformed clones in unit tests to reach each inner rejection and
mutate valid fields to reach comparison. Require the intended first site.
No override in the command or changes to originals.

## Independent projections remain open

Follow [protocol §1564 onward](../../docs/migration/desktop-image-approval-protocol.md#coordinator-acceptance-and-subsequent-replay),
[residuals](../../docs/migration/desktop-image-evidence-binding.md#proposed-residual-partition-for-link-l)
and [L](../../docs/migration/desktop-image-link.md#row-destinations-and-multiplicities)
in full. Freeze a separate field-to-observer and fixture manifest before
execution. For each trace, row, layer and ordinal bind journey, exact ID,
occurrence, actor, channel, sequence, opcode, subaction and cut. Keep
literal directed operands and constructive seeded inverses from actual
prefixes apart from expected rows. Re-encode every scalar. Drive only
offer/sample and independent operands. Pass observed values across layers.

Compare init and every actual before to prior actual after, all unchanged
fields, writes even on equal values, raw copies and every shared observation.
Cover op, input, both images, demand, disposition, emission and delta
recursively including all cells, pointwise arms, selectors, both Frame/Fact
sides, 32 defect bits and 20 columns. Require ordered one-to-one coverage,
including refusals and expanded fills. Corrupt each projection independently,
swap slots, drop late probes and reorder equal events. No duplicate reducer.

* Separate actual local channel/wire/records roles, Engine_Effects session
  and launcher finish/bridge replays from paired command, supervisor,
  authenticated peer, wait, private IO and recipient observations.
* Keep E machine and W gates independent. Join real produce, verify,
  external review, handoff and finish across 1–62 with L's exact repetitions,
  310/311 and 697/698 expansions, both attempts, winners, ID orders and
  physical negatives. Direct adversarial probes cannot certify journeys.
* Recording fixtures can witness local reactions only. Missing active
  actors, durable owner writes, exclusion, restart, confirmation, host
  authentication, hidden starts and actual disclosure keep affected rows
  open. Require both directions of L for ordinary and each single deletion.

Coordinator retains scoped vets, dependencies before/after, package and
importer tests, fatal bad memory, safety, sanitizers, modes, all existing
proofs, controls, custody and offline gates, current replay and independent
review of the checked revision. Preserve original failures with seed and
first difference, minimize regressions separately. Full suite at final
integration only. No new machine or exact algorithm here. An unmatched
transition requires reviewed Quint invariant, simulation, exhaustive check,
isolated refutations and current replay. A new exact algorithm needs a
reviewed Lean theorem and proof before implementation. No checks run here.
