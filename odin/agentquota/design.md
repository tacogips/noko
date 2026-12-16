# Subscription quota for one selected account

Astra design and stage report for Neon review. This proposal covers only
`odin/agentquota` on Darwin. The consumer asks for a single bounded reading.
It can tell which account supplied it, how old it is and which allowance
ran out. It cannot spend a grant, infer affordability or start a turn from
a reading. There is no global state, periodic task, disk history or price input.

## Invariants for review

1. Every start binds one immutable route, account, profile revision, source
   and grant to one fresh ticket. At most one launch per ticket. A denied,
   cancelled or expired admission has zero effects.
2. Only the current live ticket can commit, once, after complete validation
   and physical cleanup. Revocation prevents publication immediately. Stale
   successes and failures cannot touch a successor, even on A → B → A.
3. A successful snapshot has at least one measurement. Every row inherits
   exactly its snapshot identity and observation instant. Window keys are
   unique within it. Preserve explicit zero, overage, unknown values and
   stale data independently. No partial result or retained last success on error.
4. Every acquired resource has one owner through release. A stop decision
   never transfers storage to a successor while a process still borrows it.

## Public boundary

One package with private scanners, provider decoders and Darwin driver.
Use base/core and the pinned `../../vendor/miko/process` for process ownership.
Follow `vendor/miko/claude/session.odin` for launch and drain. Keep quotas
independent of Miko turn drivers, adapter, agentusage, CLI, service, GUI,
network and credential stores. No vendor edits. A separate executable
`odin/agentquota/consumer` imports the parent and exercises the following API.
Names describe Odin signatures. Use u8-backed enums with invalid zero,
explicit presence bits, fixed arrays and counted values.

* `Key` holds Route (Claude, Codex, Gemini, Antigravity, Muse, Kiro),
  opaque nonzero account and profile generation (both u64), Source and
  Transport (Response or Process). The host assigns collision-free handles,
  advances generation on every profile or authority change and binds the
  selected input channel to that account. Never derive identity from output.
  `Grant` contains the exact Key, nonzero u64 grant ID, exclusive monotonic
  expiry in ms and authorized process paths when applicable. Host-issued
  capabilities are trusted in-process inputs. Never deserialize them from a body.
* `init(^Reader, owner: u64)` once on fresh storage. A nonzero owner is
  unique across readers sharing messages. `begin(^Reader, Request, Grant,
  Clock) -> (Ticket, Code)` validates then installs a Pending generation.
  Request holds Key, expected grant ID, budget 1..30000 ms and maximum
  observation age 0..86400000 ms. Ticket copies owner, increasing u64 serial,
  Key and grant ID. Never wrap. At max serial refuse Exhausted. Failed begin
  leaves state unchanged. Successful begin supersedes previous work and
  clears the visible outcome. On profile deselection call revoke even if
  the replacement request is invalid.
* `acquire(^Reader, Ticket, Input) -> Outcome` claims Pending → Running
  under the reader lock exactly once. Input is a tagged union matching the
  transport. Response borrows a host-supplied `Reply{ticket, status,
  observed_ms, bytes}` from an authenticated channel. Check the complete
  echoed ticket before accessing bytes. Process uses only the pinned grant
  paths and package-defined arguments. Its private pipe binds the reply to
  the ticket. Both paths use the same private decode and commit operations.
  No public unchecked snapshot setter. The host can prepare a Reply offline
  between begin and acquire. Waiting on that external source belongs to the
  host and consumes the original budget.
* `cancel(^Reader, Ticket) -> bool` latches Cancelled only for matching
  Pending or Running. `revoke(^Reader) -> bool` invalidates the current
  selection, including any published value. `read(^Reader, Ticket) ->
  Outcome` copies current state under lock. Wrong ticket returns Superseded
  without payload. Pending and Running return In_Progress. Repeated acquire
  returns Already_Claimed without affecting the first call. A matching
  cancelled ticket returns Cancelled. Terminal outcomes are immutable until
  selection changes. Returned copies are historical values. Consumers must
  reselect by ticket before displaying asynchronous completions.
* Clock supplies bounded, thread-safe, nonblocking monotonic and UTC Unix
  millisecond samples with caller context. Sample under lock with no reentry.
  Use a real advancing monotonic clock in production. Reader is address-stable,
  noncopyable, caller-owned through all returns. Serialize begin, claim,
  admission, cancellation and publication with one mutex. Never lock across
  IO, decode, allocation, shutdown or a join. Keep at most two physical
  acquisitions per reader including revoked ones. Claim at capacity returns
  Busy leaving Pending retryable. Use two independent slots, release by
  original ticket only, in the final locked commit even on supersession.
  A claimed slot owns a copy of the grant and timing state. Never consult
  successor paths or overwrite them during cleanup. A stopped live slot
  remains In_Progress to read until cleanup commits the latched cause.
  Pending cancellation is immediately terminal. The selecting host orders
  begin calls synchronously before handing tickets to asynchronous workers.
  No internal threads. Caller joins concurrent calls before destroying reader.

### Admission and settlement order

Validate request shape and bounds, supported route/source pair, then grant
identity and paths, then clock and expiry at begin. Invalid, Unsupported,
Denied and Expired_Grant are distinct. For every claimed operation sample
in order under lock at entry, before setup, at Miko's final launch callback,
each IO iteration, before decode and at commit after cleanup.

1. Reject foreign or superseded ticket, then latched cancellation. Wrong
   Reply ticket on a current call is Mismatched_Response. Never consume
   another ticket. Invalid input variant is Invalid.
2. Monotonic regression or failed clock is Clock_Error. Check now >= grant
   expiry before Timeout (now − start >= budget). Guard subtraction and
   compare with previous sample. No deadline addition or budget renewal.
   Expiry applies even after valid bytes arrive. A final check wins over an
   uncommitted success. A detected failure latches its first cause under
   lock and stops work. Cancel cannot overwrite that cause during drain.
   Superseded callers always return Superseded with their own cleanup flags.
3. Check size before copying, then transport outcome, syntax and structure,
   provider semantics, time validity and freshness. Oversize beats malformed.
   Stop reading on overflow. Map allocation failure where detected to
   Out_Of_Memory. Setup/IO or abnormal child failure is Temporary, absent
   executable is Unavailable. Reply statuses Missing_Auth, Unauthorized,
   Rate_Limited, Unsupported and Temporary carry no measurements. Distinguish
   provider auth rejection from local Expired_Grant. Process exit 10, 11,
   12, 13 encode respectively Missing_Auth, Unauthorized, Rate_Limited,
   Unsupported in the bridge contract. Other nonzero exits are Temporary.
   Never classify by arbitrary stderr substrings.
4. On any cleanup uncertainty set independent cleanup flags (lost, overrun,
   reap_failed). Return Cleanup_Failed if otherwise successful. No publication
   of data on any failure. Commit one complete Outcome by value or a code
   and zero snapshot. Return only closed codes, counts and flags in diagnostics.

## Acquisition limits and trust

For every source below accept either bounded bytes or one **explicit local
bridge** chosen by the trusted host for that profile. This is a one-shot
executable contract. It accepts argv consisting of absolute exe,
`quota-read`, lower-case route and lower-case source as spelled below,
stdin EOF and exactly one provider document on stdout. No account text in
argv. Grant pins absolute executable, private cwd and HOME (each 1..1023
UTF-8 bytes, no NUL, no dot segments). Copy paths at begin. Environment
only HOME and PATH=/usr/bin:/bin. No shell, search, inherited environment,
status file, implicit auth probe, fallback or retry. Fixtures must implement
the bridge directly. This choice permits real process admission for every
route without claiming stock vendor CLIs accept this argv. Native vendor
session handshakes, login and remote retrieval reside outside the package.
A malicious authorized executable is outside the trust boundary.

Use process.child_init and launch with a non-nil Cancel_Check mapping the
sampled reason back to the caller. Test no launch even for an absent path.
The callback is the last package admission point. Changes racing actual
spawn require immediate owned shutdown. Close stdin, drain nonblocking
stdout in chunks up to 4096, sample between chunks even under continuous
output. wait_ready for at most min(10 ms, positive remaining budget, grant
remaining). Require EOF and clean inspect_exit, poll boundedly if only
one arrives. Discard stderr via Miko. Always call shutdown once after a
successful launch, including normal exit, with observed leader state,
100 ms TERM grace and 1000 ms reap policy. Preserve group identity until
release. No detached work, PID reuse or voluntary-exit wait on cancellation.
Kernel reap can outlast the policy. Never report an overrun as timely.
Escaped descendants and OS ownership loss have no cleanup guarantee.

Cap raw input at 65536 bytes inclusive, read one extra byte for overflow.
One checked allocation per claim up to 256 KiB total scratch including
input, parser and argv. Use the caller's thread-safe allocator and defer
wipe and free on all paths. No input-sized stack arrays, growing DOM or
hidden temporary allocator. Reader and each returned Outcome fit 32 KiB
and 4 KiB respectively. Reply bytes immutable through acquire only. Copy
every retained value inline. Zero failed outputs. Clear retired slots.
No payload, account, path, plan text, stdout or stderr in logs or traces.

## Normalized value and decoder contract

Snapshot stores Key, observed_ms, received_ms (UTC u64), Fresh or Stale,
up to two Windows in table order, optional Credits, any_limit_hit and
optional earliest known reset across rows. Capture receipt at complete
input before parsing. Use Reply observation or process receipt unless a
provider observation is present. Require matching explicit observations
if both supplied. Reject future observations. A session reading is always
Stale. Otherwise stale if receipt − observation exceeds max age or any
known reset <= receipt. Freshness describes receipt only. No extrapolation,
automatic replenishment or advancing a reset on read. Staleness never
clears a hit. No comparison of UTC against monotonic time.

Window holds named slot, optional duration in whole seconds, used and
remaining percent, hit and optional reset_ms. Duration never identifies
a row. Credits carries unit USD or Provider_Credits, optional enabled,
unlimited, used, limit, balance, used percent and reset. Keep amounts
separate from percentages. For Kiro associate credits with BillingCycle.
Use checked decimal fixed point (u64 millionths of a unit or percentage
point, input magnitude <= 10^9 whole units, up to six fractional places).
Use u128 intermediates for products and ratios, round half up once at
output, reject out-of-range results. Compare exact ratios for hits, never
round into exhaustion. Preserve used above 100, remaining = max(100 −
used, 0). Hit at >=100. No inference from cost, tokens, model, price,
plan or another window. Exclude provider plan labels from the projection.

Accept exactly one UTF-8 JSON object with trailing JSON whitespace only,
depth <= 8, <= 256 tokens, <= 32 members per object and decoded keys
1..64 bytes. Validate escapes and surrogate pairs. Reject duplicate decoded
keys and alias collisions. Skip bounded unknown metadata after validating
syntax. Never recursively discover measurements. Reject competing source
shapes, wrong types, exponent or signed measurement tokens, invalid enabled
rows and junk suffixes. Missing/null optional rows or resets mean absent.
Empty or metadata-only documents are Malformed. Explicitly disabled-only
quota or explicit no-data response returns Missing. No guessing zero.
Accept integer epochs through 253402300799999 ms, RFC3339 with explicit
offset and up to millisecond precision, real Gregorian dates 1970..9999,
no leap seconds. Normalize to UTC and range-check. Multiply seconds by
1000 and minutes by 60 with prechecks. Relative seconds add to observation,
never decode time. Validate both reset forms if present and require agreement.
Unknown reset stays absent even alongside a known sibling. Epoch zero is known.

| Route and source | Accepted measurements and expected conversion |
|---|---|
| Claude / oauth | five_hour then seven_day with utilization in percent and optional resets_at RFC3339. Durations 18000 and 604800 seconds. Optional extra_usage with is_enabled, used_credits and monthly_limit in cents divided by 100 to USD, utilization optional. Retain reported values even when disabled. Credits alone suffice. |
| Codex / wham | rate_limit.primary_window then secondary_window with used_percent and positive limit_window_seconds (u32). reset_at Unix seconds or reset_after_seconds. Optional credits with has_credits, unlimited and balance (number or same decimal string) in provider credits. Require at least one flag. Credit-only response allowed. |
| Codex / session | Explicit historical record with primary and secondary, used_percent, positive window_minutes converted to u32 seconds, resets_at Unix seconds or resets_in_seconds. Same credits. Require an explicit original observation via Reply or root observed_ms for a bridge. No directory scan. |
| Gemini / status and Antigravity / status | Require product antigravity. quota keys gemini-5h and gemini-weekly have the Claude durations. Skip disabled=true. Require remaining_fraction in [0,1]. Remaining percent = fraction × 100, used = complement, hit only at zero. reset_time RFC3339 or reset_in_seconds. Preserve the requested route. |
| Muse / allowance | allowance.window then weekly, usedPercent, optional positive windowDurationMins (defaults 300 and 10080), resetsAtMs and allowance.observedAtMs integer ms. Accept fiveHour for window and snake_case equivalents. Unsuffixed resetsAt and observedAt accept RFC3339 or integer Unix seconds. Without allowance, reason server_sent_no_usage → Missing, not_logged_in/api_key/no_allowance → Missing_Auth, unauthorized/token_expired → Unauthorized, rate_limit → Rate_Limited. Reject conflicting reason and data or unknown reason. |
| Kiro / text | UTF-8 lines, at most 128 lines of 1024 bytes each. Strip only complete ANSI SGR sequences up to 32 bytes. Reject other controls except tab and CRLF/LF. Trim lines and match labels ASCII case-insensitively. Optional Estimated usage header with Resets on YYYY-MM-DD at midnight UTC. Credits (U of L covered in plan) optionally followed by comma and P%. Prefer that row over Trial credits: U/L then Bonus credits: U/L. Reject duplicate or malformed recognized rows. BillingCycle has unknown duration. Balance max(L−U,0) in provider credits. Use P when supplied, otherwise 100U/L. L=0 forces window 100% hit while credit percentage retains explicit P or absence. |

## Acceptance matrix for implementation

Run each case from a separately compiled consumer against production
begin/acquire/read, once with a borrowed reply and once with a real
foreground fixture executable for every supported pair. Use independent
literal expected values, a synthetic clock and an external launch record.
Inspect every field including presence bits, source, identity, disposition
and cleanup. Assertions may use synthetic handles in memory. Emit case
IDs and mismatch field names only. No raw inputs in evidence.

* Q1 Claude 0% plus 125% weekly yields 100 and 0 remaining, one hit,
  no reset for the first row. Check 125 cents = 1.25 USD, disabled credits,
  credits alone, empty OAuth failure and an invalid second row discarding
  the first. Vary or omit unrelated price metadata with identical results.
* Q2 Codex primary 25% of 18000 s at 1700000000000 ms with +60 s resets
  at 1700000060000. Preserve balance "12.5" and unlimited independently.
  Give secondary the same duration but a different overlapping reset.
  Reverse field order. Compare a 300 minute session at 100% with a later
  receipt, still stale and anchored to its observation. Reject empty WHAM.
* Q3 Send identical status bytes to both routes. Fraction 0.25 gives
  75% used and 25% remaining. Check 0 and 1, disabled sibling, all disabled,
  wrong product, fraction 2, missing reset, conflicting absolute and relative
  times and equivalent offset instants. A Gemini grant cannot read Antigravity.
* Q4 Muse cover observedAtMs, both aliases separately, both default durations,
  alias duplication, explicit zero versus no usage, missing auth, token expiry,
  throttle and negative usage. Q5 Kiro cover colored 50 of 100 plus bonus,
  trial 25/100, 0/0 with absent and explicit 0%, valid leap-day reset,
  invalid date, unterminated escape, NaN and duplicate primary lines.
* Q6 Synchronize two calls with bounded barriers. Hold A after launch, switch
  to B and complete B first. Deliver late success and late failure from A.
  Repeat within one profile and after A → B → A. Test cancel and revoke
  during decode, wrong owner, serial, grant, generation, route and account,
  duplicate claim, slot pressure, max serial and repeated terminal actions.
  Assert exactly one current publication, unchanged B, balanced physical
  returns and immediate absence of revoked data. Newer polls with older
  observation times retain their actual age. Never merge previous windows.
* Q7 Assert exact argv, cwd, env and EOF. Already cancelled, expired or
  timed out with nonexistent executable must give the specific cause and
  zero starts. Repeat with a real marker fixture. Flip each condition
  inside final admission after setup. Race cancel with expiry and expiry
  with timeout. Check exact equality, regression, u64 maxima, expiry
  while reading, continuous output, fragmented writes, nonzero exit with
  valid bytes, stderr canary, ignored TERM, stalled process, held pipe,
  early EOF and late success after cancellation. Verify one launch after
  admission, no retry, joined leader, group gone and stable descriptors.
  Inject cleanup loss and require no success. Use owned watchdogs.
  Watchdog intervention fails a case.
* Q8 Check every bound at and just beyond capacity, including 65536 vs
  65537 bytes, invalid UTF-8, escaped duplicates, depth, trailing values,
  numeric overflow, invalid reset, age at and just past threshold and reset
  exactly at receipt. Poison borrowed storage on return. Fail each allocation
  and setup stage. Check tracking allocator balance and absence of raw
  diagnostics on every branch in debug and optimized builds with vet.

Neon proof target in `proofs/Agentquota.lean` is preservation under arbitrary
finite histories. Prove fresh serials and non-wrap, at most one claim and
commit, exact ownership for visibility, stale action noninterference with
the current selection, distinct physical slots bounded by two, admissible
remaining time under unsigned guards, complement bounds and checked reset
conversion. Use independent mathematical predicates and no new axioms.
These specifications do not verify the parser, mutex or OS.

Exercise a bounded Quint model with two accounts, shared decoder routes,
two slots, small serial maximum, before/equal/after clocks and symbolic
whole, bad and empty responses. Record init, operation, inputs, decisions,
current ticket, slots, launch and commit counts, cause and visible result.
Require reachable stale return, overlap, refusal, expiry, cancellation and
success. Replay Rust-backend traces via the same production transitions
using input alone. Compare every observable from init onward. Use public
synchronization barriers or the production transition API where needed,
never an alternative scheduler. Check compiler dependencies for package
and external consumer using the package-design helper. Require pristine,
targeted wrong-route, missing-expiry and stale-commit controls with precise
failures, then restored passes. Record commands, pinned versions, seeds,
bounds, counts, full log paths and final exit statuses under .raven.
Keep minimized failing regressions under tests. Run package gates and
`mise run test` at implementation. Only command gates and independent review
can accept the stage.

## Stage report and source map

The indexes below are in `docs/migration`. Resolve N paths relative to
`.raven/durable/evidence.zayfb42e/noko/` (a5e62e1) and R paths relative to
`.raven/durable/evidence.zayfb42e/riela/` (627cecc). Historical results
supply comparison cases only.

* `references.tsv` 18 → N `design-docs/specs/design-muse-acp-and-unified-usage.md`
  §3, 182 → N `impl-plans/active/muse-04-unified-usage.md`, 387 →
  N `impl-plans/completed/p2-10-usage-dispatch-cli-bin.md`. Replace the
  earlier stdio-only strategy and extensible registry with a closed route
  and source matrix. N `crates/ai-agents/noko-ai-agents/src/utilities/usage/mod.rs`
  189–197 registers six routes for five implementations. In that directory
  `claude.rs`, `codex.rs` including inline tests, `gemini.rs`, `muse.rs`
  and `kiro.rs` map respectively to Q1–Q5. `runner.rs` maps to Q7–Q8.
  Compare the same crate's `tests/cli_and_usage/{usage,usage_contract,gemini_usage,muse_usage,kiro_usage,usage_process_group}.rs`.
  Replace raw CLI error matching with typed reply/exit codes. Preserve
  explicit zero capacity in Kiro. Deliberately change Muse's synthetic
  two zero windows to Missing because the server supplied no measurement.
  Reject ambiguous timestamps and malformed siblings instead of skipping
  them. No transparent stale fallback, implicit retry with different flags,
  live status-file watcher, account-file reads or provider login. The bridge
  replaces those IO strategies for this lane. Direct Claude get_usage,
  Codex app-server, live status probing and native CLI compatibility remain
  unverified. No GUI or plan-tier parity claim.
* `references.tsv` 184 → N `impl-plans/active/muse-06-composition-wiring.md`.
  N `src/composition/mesh.rs` 32–61 consumes worst utilization, hits and
  next reset. N `crates/ai-agents/noko-ai-agents/src/cli/commands.rs` 134
  projects subscription-usage. Retain distinct rows and earliest instant
  for these consumers. No routing decision or command registration here.
* `riela.tsv` 76 and 511 → R `design-docs/specs/design-open-model-provider-routing.md`
  and `impl-plans/completed/open-model-provider-routing.md`. Keep explicit
  route validation from the superseded design, replace default selection
  with Unsupported (Q3). Row 673 → R `impl-plans/process-admission-deadline.md`
  and R `Sources/RielaAdapters/LocalProcess.swift` 691–699, 789, 858,
  905. Recheck before setup and launch. Preserve group cleanup for the
  unavoidable spawn race (Q7). No Swift scheduler or wall deadline import.

### Ledger and outstanding consumers

`capabilities.tsv` 595, ``vemna-feature:agent-gateway.md:10. Subscription usage reader (`Sources/AgentGatewayAppCore`)``,
maps to Q1–Q8. Historical ported status grants no Odin approval.
The adjacent model pricing capability and row 291 workflow usage are
separate operations. `cli-differences.tsv` has no subscription leaf.
Line 59 provider save conveys no quota grant. Recheck discoverability
in both directions when a command exists.

Reassessed related exclusions from `replacements.tsv` and `replacements.md`
below. Each fixture is proposed and every decision remains open.

| Exact ID | Consumer and fixture | Remaining outcome |
|---|---|---|
| vemna-feature:agent-gateway.md:15. Tests (`Tests`) | external reader Q1–Q8 | provider gate still needs R4 recorded stream, cancel and one charge |
| vemna-feature:agent-gateway.md:16. Conformance tooling (`scripts`) | reader Q3 and Q6 wrong-route control | replace script equality with behavioral oracle, R4 unavailable model rejection pending |
| vemna-feature:agent-gateway.md:18. Documentation and project meta (not ported as code) | reviewer checks Q1–Q5 against registry | documentation has no runtime operation, evidence review pending |
| vemna-feature:agent-gateway.md:Risks and hard parts | process consumer Q7 | cleanup under contention pending |
| vemna-feature:agent-gateway.md:Surprises found while reading | reader Q4 and Q5 | no-data and zero-capacity distinction pending |
| vemna-feature:agent-gateway.md:Pinned revision versus sibling checkout | reviewer compares pinned Q3 vector | sibling Gauge comparison pending |
| vemna-reference:agent-gateway.md | reviewer maps Q1–Q8 to pinned crate | broader gateway evidence remains open |
| vemna-feature:agent-gateway.md:14. CLI (`Sources/AgentGatewayAppCore`, `Sources/AgentGatewayCLI`, root) | deferred.tsv 13 control, CLI two-poll reset | command and discovery pending |
| vemna-feature:agent-gateway.md:17. Packaging and release (`scripts`, `packaging`, root) | deferred.tsv 9 bundle, installed CLI offline poll | installation pending |

`service.md` and `service.tsv` assign dispatch to N
`impl-plans/active/p6-server-http-graphql.md` 903. Lines 905–909 add owned
first-Start ingress with host custody. Line 969 corrects earlier citations.
N `impl-plans/active/p6-plugin-host-catalog.md` 1162 records the mixed-route
gap, 1171–1174 add durable Gather recovery, and 1221 reconciles historical
gates without closing parity gaps. Provider line 722 concerns live pricing,
outside this read. Q6–Q7 cover local ownership only. Catalog grants, service
entry authentication, dispatch recovery, provider renewal and build gates
remain open. No durable record or replay receipt is created here.

Under `recovery-cases.md`, RC3 shares Q6–Q8 late-result rejection and
redaction. Its oversized handover, restart and reversed duplicate terminal
charges belong to runhost and agentusage. RC4 shares Q6–Q7 transfer fencing,
with timer claims, lost acknowledgement and restart still pending. RC1
reservation recovery and RC2 suspended answers have no quota transition.
No RC closes here. Future CLI and authenticated loopback GraphQL must query
the same reader across two polls straddling reset, reject cross-profile
authority, retry with a fresh grant, compare exact outcomes after restart
and show unchanged per-turn ledger. Compare sanitized units and reset
boundaries with AI Usage Gauge separately.

**Current status** — initial design only. No previous package, review,
tests or `.raven/noko-agentquota-check.log` existed. Q1–Q8, dependency
checks, proofs, replay, native tests and consumer joins are pending.
