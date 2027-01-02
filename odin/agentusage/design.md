# Per-turn provider accounting

Astra design for R4, session noko-agentusage-session-6. Review scope is
odin/agentusage only. This is the initial design. No previous package,
review, tests or .raven/noko-agentusage-check.log were present.

## Contract

One authorized dispatch attempt has one immutable identity and at most
one sealed usage row. A retry has a fresh issue serial even for the same
step. A repeated notification, transport echo, stop or renderer call
cannot create another charge. Count evidence of work independently of
whether its answer can be published. A charge here means inclusion in
an accounting projection. No payment, quota mutation, retry permission,
budget refund or scheduler decision follows from it.

* Hold streaming data privately. Only the coordinator accepting a matching
  terminal receipt can seal it. Preserve earlier sealed rows on later
  failure. Distinct serials commute. Output order is issue order.
* Each dimension has independent presence. Never synthesize total, add
  cached input to input, add reasoning to output, infer price from tokens,
  or equate missing with zero. Context used and window are gauges.
* Newer cumulative observations replace values, including downward
  corrections. Only an explicit, authorized change of counter epoch
  banks the previous interval. Subscription resets have no effect here.
* Rejection changes no ledger field, including sequence, presence,
  disposition and capacity. Terminal rows are immutable. A conflicting
  post-terminal correction requires reconciliation outside this invocation.

## Public boundary and storage

One package with private validation, reduction and decimal helpers. Allow
base/core and vendor/miko/agent for the shared Usage value only. No driver,
process, parser, worker, agentquota, flowrun, CLI, clock or IO dependency.
Adapters and hosts import the contract. Keep composition in the host.
No mutable global state, callbacks, heap allocation or retained strings.
The following are Odin interface contracts, with zero as invalid for
operation, disposition and provider enums (u8).

| Public operation | Result and meaning |
|---|---|
| `init(l: ^Ledger, run: u64) -> Status` | Bind zero storage once to a nonzero run. Refuse reinitialization. |
| `reserve(l: ^Ledger, key: Key) -> Status` | Bind empty serial to a trusted ticket before launch. No measurement yet. |
| `observe(l: ^Ledger, key: Key, event: Event) -> Status` | Apply one validated snapshot, correction or reset to an open row. |
| `finish(l: ^Ledger, key: Key, receipt: Receipt) -> Status` | Atomically reduce an optional last sample and seal. |
| `read(l: ^Ledger, serial: u32) -> (Row, Status)` | Return an independent sealed copy or zero with Empty or Pending. |
| `summary(l: ^Ledger, filter: Filter) -> (Summary, Status)` | Filter All, Claude_Code or Codex. Scan sealed rows once and count pending separately. |
| `render(dst: []u8, l: ^Ledger, serial: u32) -> (string, Status)` | Format a sealed successful row. Result borrows dst until reused. No partial writes. |

Key contains run u64, serial, step, wave, item u32 from flowrun.Ticket,
a nonzero attempt generation u64, provider Claude_Code or Codex, transport
Claude_Stream or Codex_App_Server respectively and a nonzero u64 route
ID. The coordinator pins that ID to immutable selected model (including
explicit default), endpoint and grant scope for this run. IDs are opaque,
never printed or chosen by a provider. Serial is 1..256, step 0..127,
wave zero requires item zero, otherwise wave < serial and item < 8.
AI uses run, serial, generation and route 1 on a private channel and
step, wave and item zero. A fenced owner cannot claim a new serial.
Require full equality on every subsequent operation. Never derive identity
from completion order, prompt, vendor session string or mutable worker slot.

Use fixed [256] slots indexed by serial minus one after validation.
Each holds phase, key, current epoch and sequence, current normalized
sample, banked sums and coverage counts, last event and terminal evidence
for exact replay comparison. A tagged union or shared last-event storage
suffices. Compare fields, never padding or a hash alone. Store at most
1024 bytes per slot, 257 KiB per ledger including header, 4 KiB local
scratch per operation, 512 bytes per line. Enforce sizes in native tests.
O(1) updates and lookup, O(256) summary and ordered traversal, no event
history. Host obtains stable zeroed storage with its checked allocator
before effects, passes by pointer, defers release with the same allocator
after drain and rendering. Never copy a live ledger or release it on
logical revocation. A single writer serializes queries and changes.
Workers return value copies under the existing release/acquire handoff.
Borrow Miko values only through conversion. Release every outcome exactly
once, even on refusal. No ownership of provider text or raw diagnostics.

## Reduction and failure order

Event has sequence u32, epoch u32, kind Patch, Replace or Reset and
agent.Usage. Receipt has sequence and epoch, disposition Success,
Failed, Cancelled, Timed_Out or Unknown, and final mode None, Patch,
Replace or Discard with agent.Usage. A terminal is one event. An open
reservation starts at sequence 0, epoch 1 with an empty sample. Coordinator
assigns consecutive ordinals at source, retaining them on redelivery.
Use at most 16,777,216 observations plus one terminal, respecting smaller
host limits. A terminal without observations uses sequence 1.

Validate in this order, returning the first status. Success is Applied.
On failure return zero output and leave caller storage intact.

1. Invalid_Argument for nil, uninitialized ledger, invalid filter or serial
   outside bounds. Init requires unused storage and nonzero run. Check
   Wrong_Run, then Invalid_Key for invalid dimensions or route pair.
   Reserve on identical binding returns Duplicate even after sealing,
   different binding returns Wrong_Owner. Other mutations require a
   reservation (Empty), then exact binding (Wrong_Owner).
2. Sealed rows refuse with Closed except identical canonical finish
   (Duplicate) or different finish at that same sequence (Conflict).
   Invalid evidence cannot match. On open rows check Stale for smaller
   sequence, Duplicate for equal positive sequence and identical canonical
   event, Conflict for other equality, Gap for a skipped ordinal. Compare
   before arithmetic. Limit on observation beyond cap. The terminal
   position remains available. Never advance past a lost event by guessing.
3. Invalid_Event for invalid enum, illegal mode or nonempty mask on
   None/Discard. Bad_Epoch unless current epoch matches, or for Reset
   exactly current + 1. Reset closes one interval and opens the next with
   the supplied, possibly empty, first sample. No reset on a terminal.
   Validate every present field before banking anything.
4. Invalid_Usage for unsupported mask or present negative, NaN or infinite
   USD. Ignore absent storage, canonicalize both signed zeros to zero.
   Use the seven u64 dimensions and presence semantics of
   vendor/miko/agent/types.odin and odin/agentpolicy/usage.odin.
   Convert reported USD to u64 nanodollars once, rounding the exact
   binary64 value times 10^9 to nearest integer, ties to even. Decode
   significand and exponent, multiply at most 53 bits by 10^9 in u128,
   guard left shifts against the maximum and handle large right shifts
   explicitly. Range if above capacity after rounding or positive but
   rounded to zero. Never silently show tiny positive spend as free.
   Compare normalized values for replay. No floating sum, live pricing,
   estimated price or hardcoded rate. A reported amount stands even
   without model pricing. Without amount cost remains unknown.
5. Patch replaces only present fields. Replace clears omissions and
   installs the complete snapshot. Reset banks the current five token
   counters and cost independently, clears both gauges and starts fresh.
   None keeps current evidence. Discard suppresses all intervals and is
   mandatory for Unknown and forbidden for Success. Failed, Cancelled and
   Timed_Out may retain only independently verified final accounting
   evidence from the authorized owner, otherwise require Discard. Such
   evidence never grants output publication. For present Miko paths use
   Discard on every unsuccessful return. On malformed final data reject
   atomically, then let the coordinator explicitly seal Unknown/Discard
   at the still available ordinal and report the accounting error.
   Apply via one candidate slot and publish only after all guards.

For each additive field Row carries sum u128 and known interval count
u32 over banked intervals plus current, denominator epoch. Discard
produces zero known with the same denominator. Gauges use only the last
interval. Summary contains pending and sealed counts, counts per
disposition, and per field known sum, known intervals, total intervals
and fully measured row count. No gauge sums. None known means absent,
some means partial, all means complete only with at least one interval
and no pending rows. A partial sum is explicitly labelled and never
an exact bill. At most 256 × (2^24 + 1) intervals fit u64 summary
counts and their sums are below 2^97. Guard every increment and addition
against wrap (Overflow, unchanged). Do not use saturating counters.

Example with input 10 and USD 0.25, then Patch input 7, then Reset
to input 2 and output 0, then finish None gives input 9 complete,
output 0 known in one of two intervals, cost 250000000 nanodollars
known in one of two, total absent. Repeating finish cannot add 9 again.
Replacing 10 by 7 without reset yields 7. A new attempt starts empty.

## Host contract and operator view

These are integration requirements. This role has no write grant for
other packages. Keep the production join open until the linked executable
actually uses these transitions. Package-local tests may import real
consumers from a separate test directory without a reverse library edge.

* odin/adapter/run.odin currently copies Claude Step_Outcome.usage only
  on reason None. Preserve that boundary and free_step_outcome. Use
  vendor/miko/claude/frames.odin:643–717 final input (fresh plus cache
  creation and read), separate cached read and total_cost_usd exactly once.
  Never add the context event. odin/agentpolicy/worker/execute.odin:219–231
  normalizes Codex usage. odin/codexturn/host_darwin.odin:497–503 exports
  the accepted result. vendor/miko/codex/frames.odin:628–668,740 and
  agent/session.odin:515–524 expose a last snapshot, with fallback on
  empty result. Use finish Replace for both, including empty success.
  Codex is a fresh single-turn thread. Reject reuse of session-wide
  counters without a verified baseline. Progress has metadata only.
  Do not reconstruct earlier fields, epochs or failed-turn costs from
  text. Patch and Reset require an explicit typed source. No current
  driver promises those messages. Keep policy usage_committed distinct
  from a sealed empty row and from the launch budget.
* odin/aicli/run.odin must seal after final cancellation and verification,
  before writing the answer. In odin/flowrun/host_darwin.odin return
  copied usage alongside the job. Replace both Codex-only writes in
  flowrun/run.odin:319,344 with one common coordinator path for accepted
  agent tickets. Prevalidate a candidate before settlement, commit only
  on scheduler acceptance, with no intervening callback. Exclude literal,
  pass and join bookkeeping. An agent join gets its own serial. Preserve
  prior successes on later failure. Close revoked outstanding reservations
  as Unknown/Discard on coordinator stop, then physically drain. Neither
  stale completion nor duplicate provider stop can publish. Keep scheduler
  cancellation, expiry, failure and cleanup precedence. Uncertain launch
  never permits retry. Accounting failure on an otherwise verified turn
  maps to existing unverified failure, withhold output and never reissue.
* Keep Codex --usage and require the same opt-in for Claude on both
  commands, once in option space, never consume a literal after --.
  Preserve consent, scoped environments, restricted profile, default
  silence, help gates and existing answer and diagnostic bytes. Claude
  flag admission and discovery require an authorized host change. Emit
  one ASCII stderr line plus LF per sealed success in serial order before
  stdout or the final failure. No line for unsuccessful attempts
  (read and summary retain them). No aggregate footer. Example lines follow.

      noko: codex usage serial=1 input=7 output=3 cached=0 total=42 reasoning=1 window=200000 cost_usd=?
      noko: claude usage serial=2 input=9 output=? cached=2 total=? reasoning=? window=? cost_usd=0.250000000

Use unsigned decimal without padding, USD with exactly nine fractional
digits, ? for absent and partial additive fields. Keep context used
available via read. Never print model, path, prompt, IDs other than serial,
raw errors or provider output in usage. Format in temporary storage then
copy if dst fits, else Short_Buffer with unchanged bytes. Non-success
returns Unpublished. At most 131072 usage bytes. Preserve existing
best-effort stderr behavior on broken pipes, stop usage writes on failure,
never repeat a row or alter settlement. Existing stdout write failure
still reports write_failed. Exercise short writes and EINTR in host tests.

## Independent checks required

1. **Package.** External Odin consumer drives the public procedures.
   RC3 reserves two attempts on the same step, different serials and
   generations. Deliver verified failed-attempt evidence with USD 0.25
   and successful retry with USD 0, in both orders and twice. Expect two
   sealed rows, two known costs, sum 250000000 and one success line.
   Repeat with omitted retry cost (one known), both absent, and failed
   evidence withheld by Miko. Check no prompt sentinel in any diagnostic.
   Mutate each ticket component, replay a changed terminal, send a stale
   patch across reset, attempt to reuse a slot and compare all fields
   before and after refusal. Test the worked example, sparse masks,
   poisoned absent storage, gauges alone, no samples, explicit zero,
   subscription refresh between observations, mixed provider filters,
   and a clean second run. Drive sequence cap, 0/1/256/257 serials,
   max u64 tokens across resets, negative zero, infinitesimals, NaN,
   infinity, range edges and exact half cases (1/1024 USD rounds to
   976562, 3/1024 to 2929688). Assert exact and one-short buffers,
   independent retained copies and zero hot-path allocations.
2. **Proof and replay.** For proofs/Agentusage.lean specify a finite
   history of authorized keys, interval maps and sealed receipts using
   naturals. Prove by composition preservation of unique ownership,
   stuttering on refusal, absorbing settlement, independence of distinct
   keys, field replacement, explicit reset conservation, presence of
   zero, exact once-only sums and width bounds. State the integer
   rounding contract separately from the native binary64 decoder.
   Compare Lean and Odin on success and refusal vectors. In model.qnt
   use init, step, safe and named _run witnesses for two slots, two
   owners, two providers, partial/zero, reset, correction, duplicate,
   conflicting and reversed finishes, discard and exhaustion. Bound
   observations to three per slot and depth to 14 for the small model.
   Keep independent history, op, all inputs, status and observables.
   Rust Quint seeded ITF replay uses only decoded inputs against the
   production API, comparing initial state and every result, slot,
   presence, coverage and aggregate. Expose a read-only value snapshot
   for replay of pending state including last event, never render it.
   Reject truncated or empty traces. Preserve seed and shrink failures.
   A theorem about normalized integers and a bounded model do not verify
   the driver, converter, renderer or crash recovery.
3. **Production consumers, pending.** Run the linked odin/cmd/noko
   executable, both ai run and workflow run, against independent absolute
   offline fixture executables. Capture complete exit, stdout, stderr,
   launch count, argv, stdin, cwd and allowlisted environment using
   synthetic HOME and CODEX_HOME. Compare bytes against hand-authored
   goldens, never production formatters. Use the existing restricted
   Codex app-server handshake, correlated thread/turn, tokenUsage.total
   10 then 7 input with the other fields in the example, completed
   once and EOF. Demand the first example line, stdout `ok\n`, exit 0.
   For Claude use a literal then agent, input 4, creation 3, read 2,
   total_cost_usd 0.25 and verified end turn. Demand the second line
   and same output. Also test Claude directly and Codex downstream,
   missing/all-zero counts, partial last snapshot, no flag, approved
   JSON, wrong route, duplicate flag, prompt literally --usage, denial
   with zero starts, bad counts, malformed or repeated wire terminal,
   close failure, timeout and signal. Require no second charge or retry.
   Wire rejection remains a driver decision, distinct from receipt
   redelivery. Run two overlapping children using bounded barriers,
   reverse completion then invert, assert serials 2,3 and one ordered
   join, retain prior success on later failure. Check drain on sibling
   stop, no late line, no secret echo and balanced cleanup. Inject
   allocation and worker-start failures, short writes and EPIPE.
4. **Verification evidence.** Run dependency helper on library and
   importing consumer, both Odin modes, Lean audit, Rust Quint and native
   replay, check.py and integrated mise run test under the appropriate
   gates. Require pristine, targeted failure and restored pass for
   double finish, omitted presence, reset loss, wrong cost rounding,
   reversed output and same-size wrong golden. Match the exact failed
   assertion and step, never a build failure or timeout. Keep complete
   foreground logs, commands, seeds, final statuses and binaries under
   .raven with checkout-hashed private scratch. No implementation,
   proof, model or CLI pass is claimed in this design.

## Migration stage report

Paths below resolve from docs/migration/references.tsv to N =
`.raven/durable/evidence.6pu_ekhj/noko/` (a5e62e1) and riela.tsv to
R = `.raven/durable/evidence.6pu_ekhj/riela/` (627cecc).
D means design-docs/specs/, A means impl-plans/active/ in N and
C means impl-plans/completed/ in R. Archived plans describe evidence only.

* N 32 D/design-workflow-runner.md:81,375 and 277 A/p4-loop-convergence.md:74
  suggest saturating accounting. N crates/core/noko-runner/src/usage.rs
  merges present dimensions and clamps execution tokens, preserving
  reporting in metadata. crates/core/noko-loop/src/budget.rs checks
  optional totals separately. Keep per-attempt collection and replace
  task-local merging and lossy scalar persistence with explicit presence,
  wider sums and an owner ticket. No loop policy enforcement here.
* R 54 D/design-loop-engineering-application-gap-closure.md §S3 and
  485 C/loop-engineering-application-gap-closure.md LA2 require live
  evidence. Sources/RielaCore/LoopCostAccumulator.swift updates last
  present fields, LoopCostEvidence.swift:64–95 counts missing steps.
  Sources/RielaAdapters/AgentGatewayNodeAdapter.swift:653,696,713–727
  carries both events and final data. Keep coverage per field and
  separate final replacement from incremental patches. Duration, budgets,
  persistent summaries and service projections remain open.
* N 216 A/p2-01-workspace-core-contracts.md:96–98, 222 A/p2-08-http-utilities.md
  and crates/ai-agents/noko-ai-agents/src/ (core/types.rs:182–198,
  driver/codex/mapper.rs:111–115, driver/pi_rpc/session.rs:493–502,543–550,
  utilities/models/mod.rs) separate optional usage from price discovery.
  Preserve vendor total 42 even with 7 input and 3 output. Drop remote,
  cached and bundled estimates for this reported-cost view.
  crates/services/noko-adapter/src/worker_exec.rs:182 allows absence.
  issues.tsv GAP-BATCH20261203-109, GAP-BATCH20261203-110 and
  GAP-BATCH20261203-112 require original totals, retry sums and
  message-end-only cost, error then success and cancelled retry fixtures.
  Pi transport and live pricing remain open.
* N 18 D/design-muse-acp-and-unified-usage.md, 182 A/muse-04-unified-usage.md
  and utilities/usage/mod.rs:314–340 under the same AI crate concern
  subscriptions. Keep them with agentquota. R 76 D/design-open-model-provider-routing.md
  and 511 C/open-model-provider-routing.md separate transport and provider.
  Bind both before launch. No fallback or alternate provider discovery.
* N 19 D/design-node-stall-recovery.md and 279 A/p4-node-stall-recovery.md,
  R 17 D/design-agent-prompt-overflow-guard.md and
  518 C/prompt-overflow-guard-04-failure-kind-consumers.md:94–111 inform
  RC3 above. Pending host tests require zero starts on oversized local
  prompt, one on provider rejection, fresh authorization for smaller retry
  and no third start. RC5 checks terminal fencing and unknown disposition
  locally. RC6 checks fresh serial and cross-run refusal. Restart around
  dispatch and receipt, original identity recovery, reconciliation and
  provenance require runstore/runhost. RC1, RC2, RC4 and RC7 remain
  separate history, answer, timer and publication gates.

### Inventory and open consumers

capabilities.tsv:595–596 separates subscription reader and model pricing,
673–674 covers execution and process ownership. Row 291 `cli:workflow usage`
and R 137 D/design-workflow-usage-discovery.md describe callable workflow
discovery. Preserve that separate intent. cli-differences.tsv:58–59 and
assignments.tsv:288 leave `noko model show` and `noko provider save` to
catalog/configuration fixtures with unavailable choice and scoped selection.
No new command root. Under replacements.md and replacements.tsv and the
Phase 8 deferred.tsv split, every following outcome is open. No historical
exclusion, test result or transport retirement grants approval.

| Exact ID | Consumer and pending discriminating fixture |
|---|---|
| ``vemna-feature:agent-gateway.md:15. Tests (`Tests`)`` | Both CLIs stream, cancel and account once |
| ``vemna-feature:agent-gateway.md:16. Conformance tooling (`scripts`)`` | External replay detects duplicate charge and wrong presence |
| vemna-feature:delta-53f3a229.md:Models view | Operator UI separates absent and zero price |
| vemna-feature:delta-53f3a229.md:2.4 Model and provider catalog (Models view) | Catalog denies unavailable model before dispatch |
| vemna-feature:delta-53f3a229.md:3.4 RielaCLI and RielaServer: model/provider catalog, pairing, remotes (14 + 5 files) | Paired CLI and service agree on scoped cost and reject revoked profile |
| vemna-feature:gateways-c.md:1. Package manifest | Linked CLI records pinned Miko route |
| vemna-feature:gateways-c.md:Package manifest | Importing consumer rejects unsupported provider |
| vemna-feature:gateways-c.md:Credential environment variables (names only) | Offline launcher detects ambient key leakage |
| vemna-feature:gateways-c.md:Platform notes | Darwin host drains stalled child before storage release |
| vemna-feature:agent-gateway.md:18. Documentation and project meta (not ported as code) | Reviewer compares discovery with reachable usage options |
| vemna-feature:agent-gateway.md:Pinned revision versus sibling checkout | Build reviewer verifies driver dependency from checkout |
| vemna-feature:agent-gateway.md:Risks and hard parts | Adapter reviewer injects cancellation with held pipes |
| vemna-feature:agent-gateway.md:Surprises found while reading | Adapter reviewer injects EOF after acknowledgement |
| vemna-reference:agent-gateway.md | Route reviewer compares terminal evidence against fixture ledger |
| ``vemna-feature:agent-gateway.md:14. CLI (`Sources/AgentGatewayAppCore`, `Sources/AgentGatewayCLI`, root)`` | Deferred control, both CLI grammars deny duplicate flag before launch |
| ``vemna-feature:agent-gateway.md:17. Packaging and release (`scripts`, `packaging`, root)`` | Deferred bundle, clean installed executable reproduces offline usage |
| desktop:models | Deferred authoring, model picker shows missing rate |
| vemna-feature:app-web.md:S9. Assistant model catalog and workflow editor generation | Editor preserves route through launch and receipt |
| vemna-feature:app-web.md:S8. Web API projection, route table, console GraphQL provider | Service compares authorized CLI and GraphQL results and redaction |

### P6 boundaries

service.md and service.tsv assign N 312 A/p6-plugin-host-catalog.md:325
to dispatch. The controlled close timeout leaves the original cause
unknown. Preserve primary and cleanup outcomes. Lines 721–722 separate
synthetic pricing, generation and transcription from open live provider
checks. Dispatch line 1162 and correction 1171 cover durable local Array
Gather while external mixed routes remain open. Reconciliation 1221
addresses build evidence only. N 314 A/p6-server-http-graphql.md:903
precedes owned ingress at 905. Citation corrections at 969 supersede
earlier continuation and rerun fence notes. None establishes Odin receipt
durability. Pending service tests race two owners, expire one, interrupt
after one accepted child and replay twice through authenticated CLI and
GraphQL after restart. Require one publication, unchanged accounting,
ordered receipts, bounded pagination and no cross-profile leakage.
The current flowapi topology view cannot establish this. Only independent
command and review gates can accept this stage.
