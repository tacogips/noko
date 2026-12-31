
## Offline browser census on 2027-01-01

At `c2a7fcd10` the [census](census.py) and [checks](test_census.py)
implement the [independent comparison plan](census-plan.md). The coordinator
confirmed 41 distinct pinned authorities (including historical versions)
and 185 spans. The earlier inventory stopped at
`Invalid(independentComparisonIncomplete)`. The final pristine command
now reports `Open`, with 232 worlds, 3,900 local records, 104 direct and
6,764 expanded references and 194 outstanding entries. It grants no
service access. The five ordered ID counts are 1,476, 4,331, 4,462, 850
and 49,094. Independent review accepted the exact offline scope.

Local evidence includes `bcguard81op.log`, `bcpins81op.log`,
`bcpristine81op.log` (exit 0, Open) and `bcblobs81op.log` (exit 0, 91
tests). `bcunion80.log` records the disjoint comparison before the public
result was added. The earlier 88 tests included a temporary incomplete
expectation. The new controls check the frozen Open result, immutability
and rejection with no partial publication. A whole-section marker is
checked as its own type instead of a list of case indices.

The first ledger covers one example. The original local log
`bcjoinfirst71.log` is retained separately. Source-pin review remains
open, as do other ledgers, actual ceremony hooks and browser use.
There is no new formal verdict or production acceptance in this change.
