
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

## Parsed request observations on 2027-01-01

Commit `bd80725dd` combines the two [first native observations](first-native.md).
The caller retains the request and header bytes. The new functions only
observe supplied values. No route calls them yet. The existing service
and admission behavior remain unchanged.

The coordinator reused the unchanged selector model, its import and its
1,030 checked traces. The Veil search covered 73,066 states. The eight
required negative cases had Rust counterexamples (`bsp83.log`).
`bline83d.log` and `bfields83d.log` show the clean probes and these four
first differences on isolated compiling edits.

| Edit | First probe | Field |
| --- | --- | --- |
| Map login finish to register finish | login_finish | path |
| Strip the query | status? | path |
| Retain the first field | duplicate-site | site |
| Compare the prefix case-sensitively | x-RiElA-cSrF | riela |

The first helper expected the wrong test summary format. It had already
captured the first path difference. The revised helper checked the
original log and reused it. The pinned compiler accepts `-o:none` on
tests. Its check command rejects this flag.

The combined comparison and the 25 localweb tests passed with both new
tests (`bcomb83.log`). The same 27 passed with address and thread
sanitizers. Another 80 tests passed across webconfig, serviceclient,
browser account replay, webdispatch, webcli and webhost
(`bimports83a.log`, `bimports83b.log`). The dependency checks passed
after adding `--collection noko=odin` to the three external test checks
(`bdeps83.log`, `bdeps83b.log`). Safety and mode checks passed at the
combined commit. These package observations establish no browser access
or ceremony replay.

### Reproducing the structural citation

A separate audit (`bcaudit84.log`) checked all 41 distinct Git source
versions and 185 inclusive spans, including 132 clauses in the 33 ordered
ledger source records. It confirmed the [five section digests and
ordered ID lists](cases-assembly.md) over 60,213 coordinates and checked
the history references against those IDs. The 19 partners comprise
13 publication, three head, two installed and one custody reference.

The [first join review](join-evidence.md) cited a local structural
comparison. The four ASCII lines below reproduce its 345 bytes including
the final LF. SHA-256 is
`c4e4671cd08f8aac50c1a894b4b32bf154a27ed23cb1b6479e16350864ab0486`.

```text
356139ad0b34d6d576c69df296697aaa40feac07
ledger 92909 ac05ad07ab09698ba138bc39db330a97387930eff76329b9bacffc37c5a02c05
33 pinned source bytes and clause bounds matched
PASS root 1222, 14 cuts, 13 unique backward producer matches, 19 partner references across 4 families, 13 negative descriptors. 27 gaps preserved. No execution or model credit.
```

This preserves the historical citation for inspection. The pinned
ledger, its sourcePinReview item and every outstanding operation remain
unchanged. The four observations and these counts grant no execution
or acceptance credit.
