# External CASE custody inventory

[custody_matrix](cases.json) is the custody section of the external
CASE inventory. It contains 4,331 individually named diagnostic rows,
430 requested joins and 51 allocation frontiers. All rows are open. The
frontiers name paths for review and contribute zero allocation occurrences.
The assembly produced data only.

The source table pins the three contract files and the exchange design.
The three contract files are byte-identical between the approved design revision
and the inventory base. The exchange design incorporates the approved review's
421–427 citation correction for the second account POST. C store and image
custody remain separate.

## Expand a row

Read `cases` in `axes.order`, then compare each row's factors against the
corresponding axis columns and ordered values. The last axis varies fastest.
Each ID is `custody_matrix` followed by its block and all factors, separated by
slashes. `coverage.orderedIds` holds the full list. Its SHA-256 is
`43aa0a47d1a3566b5d2f21c705893db744a66b9a5f2dccd6187007a0a618e4b1`,
computed over each ASCII ID followed by one LF, including the last ID.

Use `columns.cases` to read the row. All table indices are zero-based.

1. `fixture` selects an isolated synthetic world, `setup` selects an ordered
   list of step indices, and `route` selects a method and target class or
   non-HTTP operation. A fixture's `world` entries select snapshots.
2. `steps`, `cleanup` and `followup` each select an ordered list in
   `inputs.sequences`. Resolve every occurrence in `inputs.steps`.
   A barrier name is local to its occurrence in the history. Names may recur
   on separate occurrences. The array order determines arrival and release
   order. Read the offered outcome separately from the observation's executed
   operation. Fault occurrence 1 identifies a single named diagnostic barrier.
3. Resolve the step's operands and observation. Read the observation's
   `counts` in the declared order. An explicit zero is the expected count
   for that event. Count setup, target, settlement, cleanup, retry and healthy
   control separately. `before` precedes the target sequence. `after` follows
   cleanup and precedes the independent healthy control.
4. `links` gives a local join ID or an explicit reason for no join. The join
   lists ordered local cut occurrences by section and index. For a setup cut,
   use the case's setup list to resolve the step ID at that position, then
   compare the step's cut name and operation with the intended occurrence.
   If setup order changes, resolve the intended step and occurrence before
   writing its new position. Open projection keys require separate binding
   to S, H, B, P and V. A local cut name gives no production correspondence
   credit.
5. `absent` is a literal lack of a value. An `inapplicable` tag carries a
   clause and reason. An `open` tag refers to an authority and missing
   decision in `openItems`. For case-scoped items, `caseIndices` lists the
   exact positions in `coverage.orderedIds` that reach that tag. Follow the
   case, its fixture and world snapshots, route, ordered steps in all four
   sections, operands, observations, counts, snapshots and linked join.
   List each position once in increasing order. Where present,
   `reviewCaseIndices` lists additional positions with a case-wide review
   obligation under the same item. Use the named pin, ownership and finish
   deficit tables for omitted coordinates. Allocation tags belong to the
   51 open frontiers. Exact site, reachability, occurrence, index, fixture
   and healthy-control IDs remain open.

Snapshots and counts are literal table entries. Lookup adds no defaults and
alters no rows. Positive prefix cuts use one synthetic accepted header byte
and a second accepted byte where applicable. Exact full frame lengths,
header/body and CRLF boundaries, accepted ranges requiring those lengths,
and independent browser receipt and DOM literals remain open. The inventory
contains symbolic identities only.

Full protected sends in setup count one call and reference the open wire byte
count. For a resumed send, the count refers to bytes accepted by that attempt
and the prefix includes bytes already accepted. The prior-login setup shows
options and validated receipt before assertion, counter commit before
insertion, and staging before full send and release. Those composite setup
rows retain open production anchors. The worker handoff and logout ordering
histories stage a response before a winning short send. In
`custodyJoin/logoutOrder/worker/matchingSendWins`, setup positions 30 and 31
bind the B handler and response staging. Both P and B winning-attempt cuts
bind position 32, where the first protected attempt accepts one header byte
before the matching logout retires the session and cancels the continuation.

## Review boundaries

The proposed cases distinguish ACL result and freshness from identity, path
and record decisions. They distinguish observed loss from a change restored
before observation and from a cooperating credential rename. The expected
lifetime order returns loans and credits before join and free. The finish
histories distinguish committed credential changes, SQLite insertion, stage,
delivery and exact-hash deletion. Busy, failure, uncertainty and substituted
DB observations carry an unresolved cleanup branch. Crash histories preserve
durable state and require independent restart preconditions. They cannot
credit a clean abort.

Before sealing this section, independently enumerate the applicable tuples.
Compare both set differences, multiplicity, axis order, ID decoding and every
literal observation. Apply the listed data corruption controls independently.
Resolve in particular per-owner pin applicability, aggregate capacity setup,
fault and cleanup precedence, native barrier anchors, release results, raw
response boundaries and healthy end controls. Establish concrete first-through-
last allocation cases from reviewed source and a separate occurrence census.
Confirm that each joined history reaches the intended cut and matches the
exact producer and consumer tuple, with independent V receipt.

All five CASE sections remain open. Binding exhaustive Veil has no verdict.
The coordinator owns implementation and current typed replay, joined native
observations, JavaScriptCore and offline headless V, asset reproduction,
relocated installed acceptance, native package and importer checks, fatal
bad-memory tests, address and thread sanitizers, safety, packages, check modes,
migration ledger, default and release web gates, and final integration.
A's separate fixture and existing formal inventories, negative controls,
proofs, bounds and evidence remain in force. See the
[preservation requirements](external-cases.md#L485-L495).
