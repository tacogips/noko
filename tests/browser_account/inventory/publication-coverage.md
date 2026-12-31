# Publication CASE inventory

[publication_matrix](cases.json) is the synthetic publication section. The approved
[external CASE design](external-cases.md#publication_matrix) and
[binding inventory obligation](../proofs/binding/remaining.md#L159-L177)
govern its scope. All rows are pre-implementation observations for review.
Execution credit is zero.

| Layer | Scheduled IDs | Independent review domain |
| --- | ---: | --- |
| Base | 3,808 | 8 named events × 7 routes × 2 sides × 34 history/outcome pairs |
| Busy | 1,564 | 23 route/resource positions × 2 sides × 34 pairs |
| Additional send | 41,888 | 616 route/event memberships × 2 sides × 34 pairs |
| Boundary | 616 | 7 routes × 4 events × 2 sides × 11 boundary history/outcome pairs |
| Absence-only | 544 | 2 routes × 4 events × 2 sides × 34 pairs |
| Independent receipt | 280 | 7 routes × 2 server events × 2 histories × 2 sides × 5 receipt outcomes |
| Durable and staging operations | 394 | Per-operation route, site and side lists, including non-lock fault sites |
| **Total** | **49,094** | |

Digest of the full ordered ID list, encoding each ASCII ID with one trailing
LF, is `d72daa9f661b6c6dafa4d056f365060b0271f632f90161b4d0df90f02e88d39e`.
Each layer also has its ordered IDs and digest.

## Stable IDs

The family is `publication_matrix`. The route names the block. After that
block, send IDs use event, side, history and offered result in that order.
Operation IDs use operation, side and outcome.

- Send `publication_matrix/enrollFinish/busy_D/after/first/full` was
  `publication.enrollFinish.busy-D.after.first.full`.
- Operation `publication_matrix/enrollFinish/cleanupDelete/after/acquireError_D`
  was `publication.enrollFinish.cleanupDelete.after.acquireError-D`.

To encode a legacy ID, replace the `publication` family with
`publication_matrix`, join the same coordinate atoms with slashes and
replace each hyphen within a coordinate atom with an underscore. The original
coordinate atoms contain only ASCII letters, digits and hyphens. After
the family, each underscore therefore decodes to one hyphen. Case and
all other characters carry through exactly. The block and factor labels in
the row dictionaries retain their original spelling.

Sort the census by decoded coordinate labels in case-sensitive ASCII
order, starting with the route and event or operation and varying the
last axis fastest. Each layer is a subsequence of the full census.
The case row, both census lists and every indexed join therefore refer
to the same original coordinate.

## Reading the inventory

The case shards are keyed by route and then by event or non-send operation.
The first cell is the complete stable ID. The remaining cells are indices
into the fixed dictionaries named by `caseColumns`. An operation row uses
`operationSteps` and `operationExpectations`. A send row uses `steps` and
`expectations`. Expand a send by taking its setup segments, preceding
attempt rows from `prefixes`, and its indexed `stepLiterals`, in that
order. Then read the observation, cleanup and healthy control. Read join
references to paired cases against `coverage.orderedIds`. Join cut entries
point to the case's local segments. Exact native projection row positions
remain open.

Each send or operation expectation lists its open items in its last cell.
That list includes the inline markers in the expectation and the open items
in the case's referenced segments. Response authority stays open wherever
the expected HTTP result depends on it. Stage operations also depend on
the exact frame bytes. `coverage.openItemCaseIndices` lists every affected
case for each declared item as an individual index into
`coverage.orderedIds`. The lists follow census order. `scopeFreeze`
applies to the whole section and lists all its cases.

For the census, independently list the five ordinary history/outcome sets
from the review. Each route has 7 first and 27 resumed offers per side.
Across the seven routes this gives 49 first and 189 resumed offers per side,
with 35 instances of each outcome except 28 partial headers. Use the literal
busy membership lists for S, D, W and E, yielding 272, 340, 476 and 476.
For additional sends, use the literal event membership and site keys.
Boundary, operation, absence and receipt domains have separate tables.
Compare both set differences, multiplicity, order, decoded factors and each
segment. The negative review controls record eight ways to challenge those
comparisons.

A before-side busy coordinate reaches its selected position with exactly
the acquired prefix and unwinds it in reverse. An after-side busy coordinate
preserves the syscall and records the competing request while the worker
owns that resource. Only a pending continuation can reach a subsequent busy
acquisition. Each after-side busy row links to its independent before-side
witness. The base expectation partitions 2,856 called targets and 952
prevented targets. The busy expectation partitions 782 called targets and
782 prevented targets. These counts describe planned observations. Each
prevented offer preserves its accepted prefix and earns zero syscall outcome
coverage. Independent receipt can diverge from release and server settlement.

The finish snapshots retain the committed enrollment or advanced counter
through abort. They distinguish retirement and reserved debt at settlement
from an independent confirmed deletion once the fault is released. Retry,
remaining debt, uncertain commit, DB substitution and stranded crash rows
have separate operation coordinates. Both retry schedules record a busy
first acquisition, retained deletion debt, handback and a fresh handoff
before the target retry. A refusal at reservation prevents the session
insert, and a failed DB acquisition releases only the acquired prefix.
Confirmed-absence cases leave the setup step that establishes absence open.
A crash before cleanup leaves the prior-process row stranded. The
post-call crash coordinate still requires evidence of a cut before
confirmed deletion with the row remaining. Healthy controls use a distinct
connection and intent. A freshly elected owner supplies the control
after crash or permanent owner loss.

For DB operations, `beginImmediateCount` counts attempts, including a
failed `BEGIN IMMEDIATE` and the separate attempts in a bounded retry.
Acquisition of D may start a transaction even when a later resource
prevents the mutation. Open allocation or operation cuts leave affected
call counts and lock prefixes open. The absence-only lock obligation also
covers the preceding attempts in a resumed history.

## Open obligations

Exact synthetic frame and request octets, complete signed fixtures, route
frame capacities, body interval feasibility, precise DOM and receipt
literals, absence-only lock paths, response authority and combined fault
precedence remain open. Review final settlement for full syscalls followed
by invalidation, public reachability of matching logout against a
provisional hash, fresh image resolution, release-site reachability, cleanup
combinations and exact commit/rollback branches. Resolve these from
independently reviewed clauses. The ordered coordinates preserve open cases
for review and confer no coverage credit for an unresolved fixture or
branch.

Concrete production barriers, fault and allocation indices, native
projection anchors, installed identities and wire offsets remain open.
The coordinator owns independent CASE review, assembly of all five CASE
families, manifest freeze, the outstanding binding exhaustive Veil verdict,
and all subsequent formal and native gates. Preserve existing inventories,
proofs, negative controls and observations. Current typed replay, joined
cleanup, packed-view and asset checks, ownership and mutation controls,
safety, package and importer checks, sanitizers, installed acceptance and
final integration remain separate.
