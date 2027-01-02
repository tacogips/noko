# Records query matcher

First design for [the scan contract](../../docs/migration/noko-service-records.md#L112-L126).
Independently approved by design-review with no P0/P1 findings. Implemented in
`pattern.odin` (grammar, compile, matcher), `query.odin` (scan and accounting),
`query_test.odin` (oracle), `records_test.odin` (regressions) and
`proofs/Query.lean`. Implementation notes: a hand-built Alt that the parser
would refuse, or an allocation failure, returns incomplete `.Interrupted`
before any row is touched; malformed UTF-8 in the pattern is checked once over
the whole pattern, after the length check and before per-branch syntax.

## Observable contract

Keep `records.parse_pattern` and `records.query` as called by `owner.query_rows`.
Preserve signatures, result fields, one Alt per branch in source order and the
owner's alternative count check. Scan one snapshot of live ordinary rows in
scope, in ascending key order. Search decoded JSON strings and the stored
compact JSON of other values. Return each matching key once. Leave SQLite
progress, cancellation, snapshot admission and merging of stop reasons with
the owner. No index, regex library or new dependency.

Reject more than 1,024 pattern **bytes** first with `.Pattern_Too_Long`.
Require valid UTF-8 (malformed pattern gives `.Unsupported_Syntax`). Split on
`|`. Empty input or a bare empty branch gives `.Empty_Pattern`. Each branch
has optional initial `^`, zero or more atoms and optional final `$`. An
anchor alone or `^$` is valid. An atom is one literal Unicode scalar followed
by at most one postfix. Plain consumes one occurrence, `+` one or more,
`*` zero or more and `?` zero or one. Reject misplaced anchors, orphan or
stacked postfixes, backslash, brackets, parentheses, dot and braces with
`.Unsupported_Syntax`. All other literals retain exact, case-sensitive
meaning. No escapes, normalization or grapheme folding.

Try every scalar boundary including start and EOF. Start anchor holds at
offset zero or immediately after LF. End anchor holds at EOF or immediately
before LF. CR is ordinary. Actual LF is a repeatable literal and can cross
lines. Zero-width success counts immediately, even on empty text. Thus
`a*` matches any value, `^a*$` requires an empty or all-a line, and `^$`
matches the final empty line after LF. Advance by the decoded width (1–4),
never into continuation bytes. U+FFFD encoded correctly is an ordinary scalar.
Use the store's valid JSON/UTF-8 invariant. Fail closed on unexpected decode
failure, with incomplete `.Interrupted`, never a raw quoted-string fallback.

## Bounded machine and accounting

Validate once in the parser. Keep Alt bodies borrowed from the pattern.
Compile once per query into bounded scalar/postfix slots and branch ranges.
For P pattern bytes, A atoms and B branches, A + B ≤ P + 1 since each
separator costs a byte. Give each branch a terminal slot. Use two sparse
FIFO lists of unique slot indices with membership stamps, each at most
1,025 entries. Initialize fixed workspace once per call. Reset lists by
length and fresh generation, never by scanning slots per boundary. Distinct
nonempty generations fit in an int since each enqueue comes from a charged
operation with at most two outputs. No recursion or saved start positions.

Process branches in order, restarting text at zero only for a new branch.
At each boundary perform these operations in order.

1. Charge one boundary step. Decode one lookahead scalar or EOF, test the
   start condition and enqueue slot zero of this branch if eligible after
   carried states. Keep the preceding LF flag. This includes failed starts.
2. Charge one step **before** each FIFO pop, including terminal, mismatch,
   skip and EOF cases. A terminal succeeds iff the end condition holds.
   For atom i, enqueue i+1 on the current list for `*` or `?`. On equal
   non-EOF input enqueue i on the next list for `*` or `+`, and i+1 there
   for every mode except `*` (its forward skip runs at the next boundary).
   Each pop includes at most one comparison and two constant-time insertion
   attempts, including duplicate checks. Retain membership after popping.
3. Once drained, finish that branch at EOF, otherwise advance one scalar,
   swap lists and repeat even if no state survived. Stop on the first hit.
   Only exhaustion of every branch establishes a miss.

Invariant for review — carried states represent exactly the paths consuming
through the preceding scalar. Fresh starts add all eligible empty prefixes.
Forward skips compute nullable closure, and only consuming edges cross to
the next boundary. Equal slots at equal boundaries have identical futures.
Consequently no path count multiplies work. For N scalars a full row costs
at most (N + 1)(A + 2B) steps, including EOF and branch starts. Parsing and
compilation are separately bounded O(P). JSON decoding is covered by row
bytes. No uncharged substring comparison, prefix search or closure walk.

Clamp each supplied budget to zero through its hard cap. Before each pending
row poll with current visited, then check rows (4,096), then stored JSON
length against remaining bytes (8,000,000) by subtraction. On admission
increment visited and scanned before decoding, including misses, skipped
candidates and a subsequently interrupted row. Refused rows cost neither.
Before **each** boundary or pop poll with current visited, then require
steps below the shared transition limit (16,000,000), then increment by
one before doing work. Never reset counters between branches or rows.

First failed check stops the call immediately with complete false and
respectively `.Interrupted`, `.Rows`, `.Bytes` or `.Transitions`. Keep only
previously established hits. No increment on denial, no retry or fallthrough.
Exact use is legal if no more work is needed. Only normal scan exhaustion
returns complete true and `.None`. An empty snapshot requires no poll or step.

Keep machine helpers package-private in `pattern.odin` and scan integration
in `query.odin`. Use only needed core imports. Allocate exact Alt and result
key buffers with their respective supplied allocators. Caller frees returned
slices with the same allocator, keys borrow store strings, pattern lives
through query. Preserve allocation extent when returning a shorter prefix
(use an exact final copy from scratch). Keep sorted pointers, intermediate
hits and decoded values in call-local or caller temp scratch, never free
the caller's arena. Defer release of individually owned scratch on all exits.
Never silently truncate on allocation failure. Preserve owner resource
handling for a missing Alt buffer and fail incomplete on lost query work.

## Acceptance before merge

* Add standalone runnable `proofs/Query.lean`. Model bounded lists or sets
  of slots, fresh starts, skip and consuming successors and unique processing.
  Prove slot range preservation, frontier bound, termination of closure by
  remaining unseen pops and the row step bound above. Model guarded row and
  step admission, pending work, hit/miss completion and absorbing stops.
  Induct over arbitrary runs to prove all three counters bounded, denied
  work uncharged, first reason stable and complete implies no pending row
  or unfinished matcher and no stop. Derive that exhaustion or cancellation
  cannot produce a complete miss. Include equality and one-more-work cases.
  Relate model events to the two charge sites and row guard explicitly.
  No admits, sorry, new axioms or changes to ServiceRecords proofs. Native
  decoding and language equivalence need separate tests.
* In `query_test.odin` build an independent oracle from generated grammar
  trees. Enumerate starts and legal repetition counts over scalar arrays,
  checking anchors directly. Share no parser, state machine or budget logic.
  Compare rendered patterns through the production entry against exact
  ordered keys, completeness and reason. Exhaust all texts of length 0–3
  over a, 日 and LF, all single branches of 0–2 atoms over that alphabet
  with all four modes and anchor combinations, and all ordered pairs of
  valid branches of at most one atom each. Exclude bare empty branches
  from positives. Batch texts as rows and report counterexamples.
* In `records_test.odin` replace only the obsolete `a*` negative with positive
  empty, repeated and anchored mismatch assertions. Keep every other control.
  Add all orphan and doubled/mixed postfixes, postfix on anchors, empty
  branches, malformed UTF-8 and multibyte 1,024/1,025-byte edges. Cover
  日 and 日本 in 日本語, supplementary scalars, decomposed marks vs composed
  letters, escaped JSON LF, repeated literal LF, CRLF, blank lines, anchor
  only, disjoint alternatives, overlapping starts and compact nonstrings.
* Assert counters, reason, complete and retained keys at zero, exact and
  one short for each budget, including a hit before a stopped row, oversized
  budgets and cancellation deep inside one long row followed by a clean retry.
  A miss of `z` on 日 costs four steps, including EOF. Stress many `a*`
  atoms before a missing suffix, long shared literal prefixes and failed
  anchored starts. Check full oracle misses on small cases and exact cutoffs
  on large cases. Preserve owner controls — eight 1,000,000-byte quoted rows
  of a cost 8 × 999,999 × 2 = 15,999,984 steps for `zzz`, so row nine stops
  at `.Bytes`. For `zzz|yyy|xxx` the same scan stops at `.Transitions`.
* After approval and implementation, Riela owns the specified diff check,
  Raven Lean proof, both records optimization modes and owner suite with
  memory checks. Require complete logs and final exit statuses. No gate
  has run at design time.
