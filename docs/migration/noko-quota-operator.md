# R4-F5 · Offline quota inspection

First design against `24cd7bf`. Implementation waits for explicit approval by
the independent read-only design reviewer. All checks below are pending.

## Command

```text
noko ai quota --route ROUTE --source SOURCE
noko ai quota --help
```

Accept either flag order, each exactly once, with separate lowercase values.
Accept solitary `-h` too. Reject everything else before reading stdin.
Help lists all pairs, input format, EOF, limits, time policy, output units,
exit codes and both synthetic examples below. Never ask for credentials.

```sh
printf '%s\n' '{"five_hour":{"utilization":0}}' | noko ai quota --route claude --source oauth
printf '%s\n' 'Trial credits: 25/100' | noko ai quota --route kiro --source text
```

The caller selects one response and asserts its origin. Stdin is untrusted.
The result describes that sample only. It authenticates no account, grants
no model access and predicts no future availability. No paths, environment
lookup, profile discovery, subprocess, network, storage, ledger or fallback.

## Ownership and publication invariant

Follow [the reviewed reader](../../odin/agentquota/review.md) and its
[consumer](../../odin/agentquota/consumer/main.odin). Keep agentquota,
its proofs, process driver and dependency pins unchanged.

1. In `odin/cmd/noko` dispatch exact `ai quota` before the aicli fallback.
   Pass the entire tail to `odin/quotacli`. Never fall through on error.
   Keep AI run behavior and identical narrow AI help aliases. Add a shared
   pointer to quota help there without implying launch authorization.
2. One package owns parsing, bounded stream handling, Reader orchestration,
   a pure publication decision and formatting. Keep helpers private.
   Expose the synchronous runner and the production decision for external
   replay. Borrow argv, descriptors and clock context through return only.
   Use a fresh address-stable Reader per invocation. Assign nonzero owner,
   account, generation and grant ID locally in this isolated message domain.
   Never share tickets. Use `supported` and bind the same Key and ID in
   Request and Grant. Only `.Response` is possible. Leave all paths empty.
3. Call `init` and `begin` before input. Use advancing monotonic milliseconds,
   checked grant expiry at start plus 30000 ms, budget 10000 ms and maximum
   age 300000 ms. Sample UTC Unix ms independently from the system clock.
   Reject clock failure or overflow. No caller clock flags. Bound stdin waits
   to the remaining budget across fragments and interrupts. Cancel pending
   work on input failure. Read through EOF or byte 65537, then stop.
   Use one checked caller-allocator buffer, defer wipe and free on every
   exit. Borrow its immutable slice only through acquisition.
4. For complete input call `acquire` once with Response, the exact returned
   ticket, status Ok and absent Reply observation. Submit overflow to the
   Reader as 65537 bytes. Reselect with `read` on that ticket. Publish iff
   the ticket matches the original selection, both outcomes agree, code is
   Ok, cleanup is clear and snapshot key matches the full selected Key.
   Require Fresh or Stale, at most two windows and at least one window
   or present credits. Use only the selected snapshot.
   Never retain a prior result or emit a valid prefix of a rejected sample.
5. Reader alone decodes and computes freshness. It uses receipt when no
   observation exists, rejects future observations and requires an original
   observation for session. Session is always stale. Age strictly above
   the limit or any reset at or before receipt also makes a sample stale.
   Stale data remains visible. Never advance resets or clear hits.

## Wire contract

Success writes one compact JSON object plus LF to stdout, empty stderr,
exit 0. Use this key order and lowercase snake case enum names. Print
unsigned decimal integers. Percentages and credit amounts use millionths
of a percentage point and millionths of the named unit respectively.

* Emit `route, source, observed_ms, received_ms, freshness, any_limit_hit,
  earliest_reset_ms, windows, credits`.
* Emit exactly the counted windows in Reader order with `name,
  duration_seconds, used_percent, remaining_percent, hit, reset_ms, expired`.
* Emit credits with `unit, enabled, unlimited, used, limit, balance,
  used_percent, reset_ms, expired` or null for absent credits.
* Unknown optional values are null. Preserve false, zero, epoch zero,
  overage above 100000000 and independent hit bits. For each known reset
  `expired` means `reset_ms <= received_ms`. Both are null for an absent
  reset. Never borrow a sibling reset. Grant expiry is a separate failure.

Help writes only fixed stdout and exits 0. Usage and incompatible pairs
exit 2 with `usage` and `unsupported` respectively. Other failures exit 1.
Before publication keep stdout empty and write only `noko ai quota: CODE`
plus LF to stderr. Use lowercase Reader codes verbatim, including
`missing` for explicit no data, `unavailable` for unavailable transport,
`malformed` for invalid data and `expired_grant` for authority expiry.
Keep auth, throttle, timeout, oversize and allocation failures distinct.
Use `binding` for inconsistent results and `io` for stream failure.
Never print arguments, payload fragments, account handles or OS messages.
Stage output in a checked 4096-byte buffer. Bound writes and diagnostics
with a shared 1000 ms output budget, handle short writes and broken pipes without
SIGPIPE termination. A failed sink may retain a prefix. Return failure
without replaying it. Scripts must check exit status.

## Acceptance cases

Use independent byte goldens for both streams and exact exits. Run real
`odin/cmd/noko` binaries with debug `-o:none` and `-o:speed`. Bracket live
receipt with host UTC samples and substitute only verified clock fields
and their deterministic derivatives into literals. Also compare complete
fixed-clock outputs through the production runner. No production test flags.

| Route and source | Required regression |
| --- | --- |
| claude oauth | Zero plus 125% weekly, unknown first reset, 125 cents becomes 1250000 USD millionths. Bad second row discards both. |
| codex wham | Leading whitespace, 25% and relative 60 s reset, balance 12.5 and unlimited. Accept credits alone. Reject mixed session fields even with credits. |
| codex session | Observation 1000 and 300 minutes yield 18000 s and reset 61000 with a 60 s offset. Reject missing observation. |
| gemini status | Product antigravity and fraction 0.25 yield 75000000 used. Preserve Gemini. Reject wrong product. |
| antigravity status | Repeat identical bytes with distinct route. Check fractions zero and one, disabled-only Missing and out-of-range rejection. |
| kiro text | Plan suffix after date, CRLF at 1024 content bytes, unknown duration, 0/0 hit with absent versus explicit zero credit percent. Reject invalid escapes. |
| muse allowance | Null duration defaults, zero usage, duplicate aliases, future observation, no usage, missing auth, expired token and throttling. |

Exercise all unsupported pairs and malformed arguments with unreadable
stdin. Test both help aliases and execute the example inputs. Check empty,
invalid UTF-8, trailing documents, duplicate keys, 65536 versus 65537 bytes,
fragmentation, stalled input, read failure, short and closed output.
Check two independent polls across reset equality, age equality and one
ms beyond, stale without expiry, epoch zero, grant equality, clock rollback,
wrong ticket and cross-route selection. Inject allocation failure at each
owned allocation. Require balanced frees, stable descriptors and zero bad
memory in both modes. Put synthetic canaries in argv, ignored metadata,
malformed bytes and isolated environment. Require no echoes or side effects.
Use only owned foreground fixtures with finite watchdogs. Intervention fails.

## Proof and integration gates

* In `odin/quotacli/proofs/Verified.lean` prove the publication decision
  equivalent to all step 4 guards for every input. Treat Reader freshness
  as given. Both Fresh and Stale permit publication when other guards hold.
  Prove absent reset stays unknown and present reset expires exactly at
  or before receipt over UInt64. Run a concrete oracle against the Odin
  decision on all Boolean combinations, fresh and stale, zero, equality,
  adjacent and maximum times. Audit axioms. No placeholders. This covers
  projection guards and reset classification only. Native tests establish
  clock, Reader, byte and ownership behavior.
* Model select, reject, receive, settle and publish independently in Quint.
  At most one acquisition and publication per invocation, no launches,
  no publication after failure. Record op and inputs from init onward.
  Require deterministic witnesses for both freshness values, mismatched
  binding, failure, overflow and absent, equal and future resets. Check
  invariants and seeded traces with pinned Raven. Replay from a separate
  Odin import through real production decisions using only action inputs.
  Compare phase, counts, route, disposition, freshness and reset presence
  and expiry initially and after every step. Replay deterministic witnesses
  as well as seeded traces. Require nonempty coverage.
  Mutate expected route, publication on denial, stale bit and equality
  expiry separately. Require exact step and field mismatches between
  passing pristine and restored runs. Retain minimized genuine regressions.
* Compile an external consumer. Check direct imports and pinned `deps.py`
  closure for package and consumer. Allow base/core, quotacli, agentquota
  and its transitive `vendor/miko/process` only beyond the entry point.
  Forbid direct process use, adapters, provider drivers and usage accounting.
  Verify the composed binary separately.
* Append `.Ai_Quota` after `.Document_Convert` in `odin/operator`. Restrict
  `at` catalog projection to the two document operations. Add a typed
  TABLE entry for `noko.ai.quota` with a trailing quota group, Reads_Local
  limited to stdin, None grant, Json result, exact syntax, example, bound
  and offline help. Extend the footer and strict Odin and Python oracles.
  Freeze the original 70 IDs in order including both catalog projections.
  Assert 71 unique entries, exact lookup, bounds, rendering, root aliases
  and leaf reachability. Coordinator reconciles concurrent appends.
* Add `verify:quota-operator` to `mise.toml` and the test aggregate. Fail
  closed on missing pinned tools, missing cases or incomplete evidence.
  Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
  Use `mktemp -d "$root/run.XXXXXXXX"` for private fixture HOME and cwd.
  Set TMPDIR, TMP and TEMP to the run directory. Clean only that run.
  Separate unique build, trace and
  evidence directories under `.raven`. Keep complete logs and final exit
  statuses. Never reuse stale artifacts. No live providers or listeners.

After approval and implementation the verification node owns these commands.

```sh
git diff --check HEAD
mise run --jobs 1 verify:quota-operator ::: verify:discovery ::: test:agentquota
```

The coordinator runs `mise run test` after integration. Service, restart,
installation and live account parity remain open under capability 595.
