# Saved Wrike reads on the way to the query envelope

## Decision for independent review

At Noko `d04e7a5cc67f185375970ca8972b179d167885de`, take the first
unproved byte transformation in [the variable image](wrike-variable-image.md#subsequent-transport-and-decision-gates).
Prove how **one generated quoted string** survives the core token boundary,
Wrike preflight and core unquoting, with its exact unconsumed suffix.
Apply this to the string occurrences in the saved variables. Measure the
same observations externally, including the actual objects returned by
`wire.parse`. Stop the proof before object assembly. This supplies a
reusable lemma for that assembly. An object round trip assumed from valid
JSON would hide, for example, a truncated escape or a changed destination.

Keep [the validation strategy](wrike-validation-strategy.md) in force.
This step removes zero imports. It neither closes the headless gate nor
authorizes specialization. No production edit, new package in the compiler,
export, binding, grammar, schema, signature change, alternate entry point,
injection, init hook, configuration, provider move or gitlink change.
Wrike opener and fixture ownership, including the separate incoming opener
review, is outside this decision.

## Why this path is still on the critical path

The supplied `.riela/incoming/wconv140.log` identifies
`98cdc14669bcf90ea193eb9d18465d3f50729175`, compiler
`dev-2026-12-nightly:709b1cf` and the failed child log
`/Volumes/NVME 4TB/builds/raven/ibgprep-22c1b25dd30d2a9f/wconv140.yKYQlXkk/workflow-convert.m9_zat9b/01-deps-convert.log`.
The supplied `.riela/incoming/01-deps-convert.log` ends with
`forbidden vendor`, exit 1. Both required directories occur, as do
`vendor/odin-graphql/graphql` and its `internal`. This is the first check
in [check.py](../../tests/workflow_convert/check.py) lines 121–126.
The only change from that root to the sealed root is
`docs/migration/noko-p3-ledger-discrepancies.md`. The source explanation
carries over. There is no fresh task verdict here.

* [Conversion](noko-workflow-convert.md) requires the actual compiler.
  `workflowconvert/emit.odin:compile_document` calls
  `fp.compile(bytes, nil, scratch)`, releases on success and preserves the
  watched allocation failure. Keep workflowcli (also in judge, load and
  prompt) and flowplan, and forbid catalog, cmd, runhost and all vendor.
  Keep the separate workflowcli bans including flowplan and the host's
  required converter. Unreachable procedures and test imports still count.
* In `odin/flowplan/native_wrike.odin` the three direct edges are spec,
  operands and **parent reader**. Under `odin/connectors/wrike`, operands
  reaches admin, reader/request, spec and writer. Admin and writer each
  reach spec and wire. Wire and request each reach spec. Reader/request.odin
  imports the child request, spec and wire. Reader/query.odin imports spec,
  wire, direct and graphql. Reader/direct/build.odin imports request, spec
  and wire. Reader/result.odin imports spec, wire and graphql. Reader/schema.odin
  imports graphql. Graphql/ctx.odin imports internal. The request and direct
  extractions are present. The forwarding direct call and actual validate
  call still select the parent. Changing only the builder call cannot help.
  Preserve parent use in Wrike correlation, query, Darwin read identity,
  runhost and both Darwin CLI connector and specialist tracker delivery.
* The remaining converter report includes flowplan's agentaccess, datastep,
  launchvalues, statestep (including cachepolicy) and stdoutprojection,
  plus connector specs for calendar, documentocr, gmail, googleanalytics,
  googledocs, googlemarketing, googleservice, instagram, metamarketing,
  resend, thread, tiktokbusiness, x and youtube. Documentocr operands also
  reach its spec and authusers/strictjson, its spec reaches gcsreader/spec,
  and gmail/spec reaches googleservice/spec. Keep every edge accounted for.
  Even a vendor-free Wrike decision leaves connector imports outside the
  exact flowplan set. In particular check.py's private stage copies only
  workflowcli, flowplan and those six nonconnector dependencies beside
  workflowconvert. Its missing_imports check would still find connector
  paths. This is a predicted later obstruction, no observed unit verdict.
  Keep that check and the separate planhost copy controls unchanged.
* Preserve [flowplan's design](../../odin/flowplan/design.md), single
  ownership of nominal types, supplied allocator, bounded work, no ambient
  dependencies or callbacks in standalone compilation, first diagnostic,
  zero owner on failure and standalone export/recompile. Keep serviceworkflow,
  serviceoperations, parity-integrations and the Wrike guide's single pinned
  parser and checked executor contracts. No duplicate recognition path,
  privileged host fallback, cached answers or reduced acceptance language.
  Preserve [request lock](wrike-request-lock.md), [combined graph](wrike-flowresult-graph.md),
  integrated CLI lock and [descendant revision](descendant-provider-revision.md)
  controls. No lock edits. The older Wrike designs cite O
  `fe4816fa63e14c8694a26276130b96fc21085118`. HEAD already records F
  `5d798bf55b7e1a75a92e1d21e7cb6690c3e83d3f`. Retain O evidence and require
  independent source and verdict comparison for affected downstream claims
  against F. Do not repeat adoption or transfer an O result to F.

## Evidence and frozen inputs

[Integration observations](native-integration-observations.md) record
document work, framing at `aedc7690e`, external oracle `ff5387137`,
integration `a0e03ddfc`, twelve tests and eleven independent framing
changes on each side. The incoming `wrike-scalar-lean-source-review.json`
covers `7ebbf8186` (838 declarations, 432 theorems, eight scalar controls).
`wrike-scalar-native-and-fault-review.json` covers `646c157e4`, including
the independent table snapshot and U+0345 control, all sizes and storage
fault probes. `scot110.log` reports 17 tests earlier, `scostck112.log`
reports PASS and `scost112.log` reports 20 and execution status 0. Preserve
the earlier failed attempts. These reports concern the constructor.
They grant no general native mutation, second architecture, release,
wire, engine or current integration verdict.

Freeze the sealed tree, especially `odin/flowplan/proofs/{WrikeDocument,WrikeVariables}.lean`,
native_wrike, spec/{spec,cli}, operands/operands, reader/{request/types,
direct/build,query,schema,result} and wire/wire Odin sources. Retain all
[scalar source and runtime assumptions](wrike-scalar-correspondence.md#frozen-source-observations),
its fifteen digests, signed widths, printable union audit and compiler
identity. Additional SHA-256 inputs from incoming `source-digests.txt`
follow. Core paths are relative to encoding/json and engine paths to graphql.

```text
1c06b8d4ae7aa2b768985f400127e9bbc1f5b223122e08fc688272e0832e61fc  tokenizer.odin
c883bdd44c603643a66feb248bbf161895aa4b70ea6888c3e60d33cfb006e3d5  parser.odin
b94d4c2f93f0eab7a6bbe897a71899a344b419a2fafc50f7b1998eff3b0f56cc  unmarshal.odin
caa2948fc2486225371684891de235da6a20794ff52a721c57ecdaacf48ebd18  types.odin
a6037f96f901ce738f508e565161d594b7a9b18244605a9fd504429a4aade292  marshal.odin
02b638426032da0486b271c73f17b4fa2bd8d8dcd169a888e9f6f93296193871  graphql/json.odin
4339a644aabd7469a0825aa0bf129982d324619a0f3c63bc7788d73fbdaaa588  graphql/execute.odin
```

Coordinator must match supplied bytes to actual selected sources, runtime,
options and pins before using them as evidence. Keep the full manifest
including budget, ctx, types, mount, coerce, plan, lifecycle and engine
parser for later gates. Sparse omission says nothing about the linked tree.

## Exact observation

Keep the existing signatures. The last three calls use local core names.

```odin
plan.wrike_selection :: proc(v: plan.Wrike_View) -> (spec.Selection, bool)
operands.direct_request :: proc(s: ^spec.Selection) -> (req.Request, bool)
reader.direct :: proc(r: reader.Request, selection: string, allocator: mem.Allocator) -> (document, variables: string, ok: bool)
reader.validate :: proc(q: reader.Query, sink_grant: string, allocator := context.allocator) -> bool
reader.execute :: proc(q: ^reader.Query, allocator := context.allocator) -> ([]u8, bool)
wire.parse :: proc(source: string, limit: int, allocator: mem.Allocator) -> (json.Value, bool)
make_tokenizer :: proc(data: string, spec := DEFAULT_SPECIFICATION, parse_integers := false) -> Tokenizer
get_token :: proc(t: ^Tokenizer) -> (token: Token, err: Error)
unquote_string :: proc(token: Token, spec: Specification, allocator := context.allocator, loc := #caller_location) -> (value: string, err: Error)
```

Use exactly D from the strategy, successful selection, Read and successful
direct_request of that selection. Reader.Request aliases req.Request.
Preserve every mode and both schema paths, version/account, decoded duplicate
sites, closed operands, seen bits, 4096-byte limits, containment, CLI flags,
grants, target, page and sink checks and the separate effect branch.
Discard populated false results. On successful build with the same Select,
validate with that pair, same grants, single true, empty operation, zero
override, same sink and arena. Keep Invalid_Value at operands and all
earlier failures. The probe sets tenant to "tenant", substitutes its own
authorizer and nil resolver. Execute first refuses nil query or authorizer,
empty document, either string over 65536 bytes or invalid nonempty
operation identifier. Empty variables bypass parsing outside D. Otherwise
require both parse success and json.Object. No REST wire.envelope here.

### Frozen behavior to model

1. Use `.JSON, true` for both tokenizer and parse. True selects integer
   tokens. The tokenizer's validated flag is false. Wire first refuses
   empty, over-limit, invalid UTF-8 or leading EF BB BF before the core's
   BOM skip. At an opening 22, get_token_or_comment fast scans plain ASCII
   to the closing quote or uses scan_string. plain_run_end stops on control,
   high byte, quote or backslash. Audit the eight-byte unaligned load,
   remaining length, unsigned masks and scalar fallback. A conservative
   early fallback is harmless, skipping a stop is fatal. scan_escape's
   bool is discarded. For u the fourth hex digit is current after four
   advances and the loop resumes there. Escaped or unclosed candidates
   go through check_string_literal including valid_utf8. Preserve actual
   offsets, closing delimiter and next byte even for adjacent escapes.
2. Wire.value calls well_formed_string on values. Keys additionally have
   the 512-byte raw token limit including quotes, unquote_string, validity
   and decoded uniqueness per object. Preserve raw control refusal, only
   quote, backslash, slash, b f n r t or u, four hex digits checked by
   the tokenizer before the wire base-16 parse, no lone low and mandatory
   immediate low after high. No surrogate pairing across literal escaped
   backslashes. Core literal syntax alone does not require paired units.
3. After preflight and exact EOF offset the core reparses from the start.
   Parser.unquote_token with valid false is also the public unquote_string
   path. It assumes a token, returns empty for length at most two, and
   can stop early on bad escapes. Never use it as the validator. Plain
   content clones n+1 with trailing zero outside the result. Otherwise
   copy the prefix, allocate interior length + twice UTF_MAX plus invalid
   replacement excess (zero excess here), then unquote_escapes. Short
   escapes write one byte. get_u4_rune accumulates four digits, joins a
   following low via utf16.decode_surrogate_pair and UTF-8 encodes. Plain
   non-ASCII after an escape decodes and re-encodes. A literal EF BF BD
   consumes three. Require every emitted byte, no truncation at NUL.

## Proposed Lean increment

Append private declarations in WrikeVariables before its namespace end
to use the private scalar lemmas without changing visibility. Leave every
old definition, statement, fixture and proof intact, including
generatedDocumentImage, generatedDocumentAndVariables, generatedVariableFailure,
qExact, nExact, savedAtoms, savedScalarImage, scalarLiteralFixtures,
malformedSaved and both literal witness groups. No ABI. The sole new
algorithm is this bounded string observation. No state machine or Quint
addition. Proposed types and conclusion schemata use B = Bytes.

```lean
repair : B → B
scanQ : B → Option (B × B)
wireString : B → Bool
coreRead : B → Option B
usedStrings : Request R → List B
SoundText (u : Inputs V) := ∀ x, u.utf8Valid x = true → CanonicalUtf8 x

readQuoted (t : Ranges) (x z : B) :
  let q := (qWrites t x).flatten
  scanQ (q ++ z) = some (q, z) ∧ wireString q = true ∧
  coreRead q = some (repair x) ∧ CanonicalUtf8 (repair x) ∧
  (repair x).length ≤ 3 * x.length

savedRead (t : Ranges) (saved : D (upstream u) v s r) (sound : SoundText u) :
  ∀ x ∈ usedStrings r, ∀ z : B,
    let q := (qWrites t x).flatten
    scanQ (q ++ z) = some (q, z) ∧ wireString q = true ∧ coreRead q = some x
```

* Define repair independently on original bytes. Take the shortest
  canonical prefix by the existing mathematical canonicalHead, copy its
  original span and recur, else emit EF BF BD and drop **one** byte.
  Prove canonical output, length bound and identity for CanonicalUtf8 by
  induction. No assumption that D implies valid bytes. Instantiate SoundText
  from actual spec.text and frozen UTF-8 checks, only for the identity
  corollary. Preserve malformedSaved's FF counterexample to identity.
  No assumption on Select or on membership of FFFD in arbitrary t.
* scanQ consumes bytes from an opening quote, models the two tokenizer
  paths and literal checks above and returns the actual slice and remainder.
  wireString models the separate interior walk. coreRead takes the scanned
  token, projects the clone or copy loop and reports none on incomplete
  consumption for this proof observation only. Preserve actual prefix and
  error behavior in source review. None here cannot predict a native error.
  No input x, t, known offsets, request, pre-split escape list, encoder
  calls, equality test against a generated image or decoding oracle inside
  these readers. No general JSON parser. Suffix z is opaque, even malformed.
  Only the local token claim is suffix-universal. Wire checks the whole
  source separately.
* Require a negative lemma too. For four ASCII hex digits with independently
  computed positional value in D800–DFFF, the whole token consisting of
  quote, backslash, u, those digits and quote scans successfully with
  empty remainder and wireString returns false. Prove it for both halves,
  and pair it with literal witnesses for a valid pair, an escaped backslash
  before u, a bad hex digit and an escaped final quote without a closer.
  Check the latter two at scanQ. This prevents an always-true preflight
  from satisfying all positive claims. Keep general malformed JSON outside
  the theorem.
* Rewrite qExact to quoted. Strengthen to an interior induction with
  arbitrary following bytes after the real closing quote, consumed input
  and written prefix indices. Prove the fast scan refinement or leave its
  machine correspondence explicitly open for independent mask audit.
  Split quote, slash, backslash, printable spans, controls, BMP, paired
  supplementary and width-one replacement. Use independent ASCII digit
  classification and a left fold multiplying by 16, prove four-digit
  inversion and unit ranges, reconstruct 65536 + 1024 × (high − 55296)
  + low − 56320, prove scalar bounds and encoding by payload arithmetic.
  Use headInverse for canonical spans. Show strict progress, no overread,
  written ≤ interior consumed and exact end, including the escaped then
  raw multibyte branch. Fuel comes from remaining bytes. Audit the real
  strconv base-16 conversion and utf16 helper against these lemmas.
* Enumerate usedStrings in occurrence order, including repetitions, ID
  then present cursor or destination. Derive identifier ASCII and the
  cursor and safe-path text guards from savedGuard, requestValidRest and
  sinkValid, alongside savedFacts. Instantiate savedScalarImage with the
  **same** op, ByteWitness, fields and b. Require a placement corollary
  for each occurrence with prefix p, suffix z, b = p ++ q ++ z and
  scanQ (b.drop p.length) = some (q,z), using positions from unfolding
  varImage with specifiedScalar, never substring search. Prove ordered
  disjoint spans and exact following comma or brace, and analogous literal
  key reads followed by colon for id, destination, scope, accountId,
  folderId, projectId, spaceId, taskId, page, pageSize and nextPageToken.
  Use all ten concrete fixtures plus a repeated ID/cursor witness. This
  gives positions in b only. It gives no envelope offsets.

## Native evidence after proof review

Add only external tests in `tests/wrike/envelope_contract/string_test.odin`
and `wire_test.odin` following document_contract and variable_contract.
First require independent review of the theorem, source mapping and
one-sided proof controls. Then the scalar token tests and saved object
tests can run independently with separate storage and literal oracles.
No private access or production hooks. For each token check nil error,
kind, offset, raw bytes and length, unquoted bytes and length, following
token and final EOF on complete valid inputs. Compare real marshal output
separately. No generated expectations from marshal, unquote, direct,
spec tables, Lean, map iteration or reserialization.

| Original bytes in hex | Whole JSON token as literal source | Read bytes in hex |
| --- | --- | --- |
| empty | `""` | empty |
| 22 5C 2F | `"\"\\/"` | 22 5C 2F |
| 5C 75 30 30 34 31 | `"\\u0041"` | 5C 75 30 30 34 31 |
| 00 0D 0A | `"\u0000\r\n"` | 00 0D 0A |
| E2 80 A8 C3 A9 | `"\u2028é"` | E2 80 A8 C3 A9 |
| F4 8F BF BF | `"\udbff\udfff"` | F4 8F BF BF |
| FF | `"�"` | EF BF BD |
| ED A0 80 | `"���"` | EF BF BD EF BF BD EF BF BD |
| EF BF BD | `"�"` | EF BF BD |

Repeat the entire scalar vector matrix including all ASCII, 0300/0345,
FEFF, D7FF/E000, 10000, emoji, overlong and truncated sequences. Vary
plain prefix and tail lengths 0, 1, 7, 8, 9, 15, 16, 17, alignment,
adjacent escapes and punctuation inside strings. Raw invalid UTF-8 fails
wire before tokenization. Repaired marshal output can pass. Malformed
saved cursor and path fail upstream. Keep malformed scan-admitted Select
on the document side, including comments, NUL and CR/LF.

Exercise the real saved chain through direct then wire.parse with the full
[fixture matrix](wrike-variable-image.md#independent-evidence-requested).
Assert every bool, request, complete literal frame, exact map cardinalities,
keys, tags, values and omissions. For example
`{"scope":{"projectId":"P"},"page":{"pageSize":1000,"nextPageToken":"P"}}`
has two separate P occurrences and Integer 1000. Check destination
`{"id":"A","destination":"/tmp/a\"b\\c"}` byte for byte. Keep all seven
reads, eleven allowed scope pairs, four page layouts, all sizes 1–1000,
ID 512/513, cursor 4095/4096/4097 and path/component boundaries.
Keep untouched reader.validate and public wrike_view_valid comparisons
separate from parse success.

Use direct wire inputs for `{"id":"A","\u0069d":"B"}`, lone or reversed
surrogates, high followed by non-low, short/nonhex escapes, raw controls,
unfinished quote, trailing comma, trailing value, BOM and invalid UTF-8.
Require refusal. Accept paired `\uD800\uDC00` as F0 90 80 80 and
`"\\ud800"` as six literal bytes. Empty source fails. Null and array can
parse but fail execute's object check. Test 65535/65536/65537 with valid
padded objects, 512/513 quoted key bytes, 128/129 distinct keys, 32/33
nested containers, 200000/200001 total values including root (use a
larger explicit wire limit only for this isolated public probe), integer
and finite float boundaries. Keep first failure and distinguish tokenizer,
preflight, core and reader observations where public calls permit.
Do not label a private branch observed from a bool alone.

Require separate one-sided controls for swallowed delimiter, plain scan
off by one, escaped quote, literal backslash-u, hex place value, low-unit
advance, pair offset, bad-byte advance, copied suffix, key unquoting,
duplicate rejection and integer tag. Require exact failing equality or
intended external assertion. Use frozen literal controls on both sides,
including a wrong expected result. Never edit vendor or installed core.
Mutate only isolated proof copies, test witnesses or eligible Noko copies.
Record inaccessible sites as open. Keep all prior controls. Compile errors,
crashes, timeouts and unrelated failures earn no credit.

## Lifetime and refusal

Borrow view and selection synchronously before plan release. Flowplan
owns the dynamic arena for direct and destroys it on every exit. Keep
sticky writes, 16777216 cap, partial false pair, immediate number failure
and suppression of validate. Execute initializes a separate dynamic arena
and sets context.temp_allocator to scratch. Neither init explicitly uses
the supplied backing allocator. Preserve this observed discrepancy as a
hold. Caller-only injection cannot establish scratch behavior.

Keep source and token views stable through last use. Hold keys, parsed
maps, strings, scratch envelope and all partial allocations under their
arena. Never delete capacity-less views or shortened clone slices as exact
allocations. Tests own fresh arenas, destroy on every exit, retain only
exact independent copies when necessary and never reset ambient temporary
storage. Preserve core bytes_make error mapping, parse_object_body's key
and element cleanup before transfer, map_entry error and duplicate checks,
and parse_string cleanup on trailing input. Audit unchecked map make,
allocator semantics and cleanup sizes separately. Ignore any value on
false. No promise that every allocation failure becomes a clean refusal.

Sweep each actual allocation and resize occurrence with tracked backing,
including repeated equal strings, escaped expansion, map growth and
partial errors. Distinguish explicit scratch, ambient backing and response
allocator. Record nil/error, partial writes, cleanup, callbacks and absence
of published owner or effects. Isolate unsafe faults. Any silent loss,
trap, leak or unexpected success stays a discrepancy. Keep probe, interpreter
and context live through synchronous use, destroy engine response with its
allocator on every executed path, preserve the owned live copy and nil dry
body. No authority follows from read-back.

## Remaining independent holds

1. Prove whole wire acceptance and exact typed object construction from
   the same b. Include separators, UTF-8, EOF, duplicates, counters and
   parser depth (core default 128). Full task page takes six wire values
   including root, two container levels and at most two members per object.
   Prove decimal token scan, consumed i64 preflight and core parse_integer's
   short u64 accumulation through i128 to json.Integer i64, including the
   unsigned fallback condition. Preserve finite f64 and all public limits.
2. Prove scratch struct emission from that object. Zero options emit query,
   omit empty operationName and include the non-nil variables union.
   Audit reflection, union tags, i64 spelling and every valid bucket in
   ascending bucket index with sorting off. Allow both orders independently
   for each two-member map until stronger evidence exists. Never splice b.
   Prove full bytes, size and errors for each order. Mount the actual
   schema before execute_json. Independently model F's private json_string
   (borrowed fast path, builder slow path), decode_envelope and run_pipeline.
   The core lemma cannot replace this decoder. Preserve 524288 body before
   UTF-8, unique known keys, required string query, optional null/string
   operation and null/object variables, exact end after JSON whitespace,
   duplicate and number checks, depth 8, 1000 entries, 10000 cumulative
   input nodes (up to five here, structural variables excluded), then
   decoded document 65536 before lexing. Prove transformed query bytes,
   both delimiter spaces, containment and new offsets or first refusal,
   including width-one repairs inside comments. Measure public boundaries
   below, at and above caps separately from reachable saved cases.
3. Preserve every subsequent strategy obligation including selection,
   skipped conflicts, coercion, metadata and template ownership, resource
   proof, authorization, both request decodes, exclusive download, recheck,
   seal and null resolution. Dry success requires execution None, admitted
   positive and (dispatched positive or Data), then found equals sink
   presence. Keep safe unequal nonempty sink in isolation versus upstream
   equality. No selection implementation, worker adoption or compiler
   switch before their separate approvals and full unchanged oracle.
4. Coordinator retains **all** [acceptance gates](wrike-validation-strategy.md#coordinator-acceptance-still-open)
   and subsequent locks. Preserve verify:packages and independent
   workflowdescription, flowcore, runstate and runstore exports, exact
   flowplan and replay, nodecatalog, noderun, instancepatch, Darwin
   runhost, importer and linked checks, browser matrix and protected launch.
   Keep verify:workflow-convert dependencies, all three exports, private
   copies, exact test inventory, five mutants, controls, CLI journeys,
   Report.lean and publish.qnt checks, directed tests and safe simulation
   (Rust, seed 12345, 2000 samples, 12 steps). Keep all existing positive
   proofs, axiom audits, negative controls, invariants, refutations,
   production replays, offline connector and workflow gates, check/vet,
   safety, modes, fatal bad memory, applicable sanitizers, both Darwin
   targets, final full and release suites. No new scheduling or validation
   tool. Require independent review before implementation and acceptance.
   Bind each verdict to reviewed commit, transitive inputs, options, pins,
   tools, command, final numeric exit and complete persistent log path.
   Keep proof, source, native, fault and mutation evidence separate.
   Missing evidence or drift leaves the corresponding gate open.

Design only. No verification performed.
