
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

## Additional parsed head observations on 2027-01-01

At `0758df4c8` the two [additional observations](head-facts.md) compare
Host and Origin independently and preserve the peer flag, announced
length and Cookie field presence. No admission or authentication uses
these functions. The original account routes and membership of the
installed command are unchanged.

The unmodified tests passed. Isolated edits produced precisely these
first differences (`bauth86a.log`, `binp86a.log`).

| Changed behavior | First probe | Field |
| --- | --- | --- |
| Keep the first Host | 19 | host |
| Match a numeric Origin | 672 | origin |
| Keep the first Origin | 676 | origin |
| Force the loopback flag | 23 | peer_loopback |
| Clear the announced length | 2510 | announced |
| Require exact Cookie name case | cOoKiE alone | cookie_field_present |

The package and four external tests passed 29 cases normally and with
address and thread sanitizers (`bcomb86.log`, `bsan86address.log`,
`bsan86thread.log`). Six importer packages passed 80 cases
(`bimports86a.log`, `bimports86b.log`). Source, safety and mode evidence
is in `bval86.log`, `safety86b.log` and `modes86b.log`.

The ordinary dependency export cannot see the two new `#+test`
entry points (`bdeps86.log`). Both actual test exports succeeded.
The initial reader incorrectly required that a test compilation exclude
localweb's own tests. Rechecking those exact exports confirmed the five
existing localweb tests in each test closure and no additional local
package. The separate production check excludes tests under odin
(`btestdep86.log`, `bdeprecheck86.log`). This adds no ceremony, browser
or selector verdict and resolves no binding or web timeout.

## Destination field correction on 2027-01-01

At `2588063fd` the passive field observer compares the literal five
bytes `empty` from [Fetch Metadata §2.1](https://www.w3.org/TR/fetch-metadata/#sec-fetch-dest-header).
A zero-byte field value is wrong, an omitted field is absent and a
repeated field is duplicate. Only the wire parser removes outer space
and horizontal tab. No live handler uses these observations.

The [regression](fetch-destination.md) first reproduced three field
failures at `fa97a52d7` and six discrepancies through the real parser at
`5b610f06c` (`bdred88.log`, `bdwireold88.log`). The same tests passed
after changing one literal. All eight compiling one-site changes failed
at the specified first probe and field (`bdmut88a.log`). The wire test
covers fourteen valid heads and a rejected malformed name.

Localweb, line, fields, authority, head_inputs and webhost passed 62
tests in each of the ordinary, address and thread runs
(`bdgreen88.log`, `bdsan88a.log`, `bdsan88t.log`). Webconfig,
serviceclient, account replay, webdispatch and webcli passed another
50 tests (`bdimp88a.log`, `bdimp88b.log`). See `bddeps88.log`,
`bdte88.log`, `safety88b.log`, `modes88b.log` and `bdval88.log`
for production and actual test dependency checks, safety, modes
and the independent review match. The pre-existing large Editor
stack warning in webhost/bootstrap_test.odin remains.

This covers only the observed field and wire examples. All outstanding
joins, model verdicts, typed replay, full web and installed acceptance
obligations in [the design](fetch-destination.md#acceptance-remains-open)
remain open.

## Four observations from one request on 2027-01-01

At `6e9eb40eb` a [wire comparison](head-wire.md) passed eleven probes
including the first delimiter, a missing delimiter, surplus bytes,
conflicting framing and a field overflow. Ten heads reached the real
parser. Eight supplied the very same ordered fields to the four
observers. Three probes made no observation calls. Peer and port were
test inputs. The comparison established no peer identity.

The incomplete enum literals in the first attempt failed compilation
(`bcheck92a.log`). The corrected package passed 32 tests. The first
attempt to select the tests individually then exited 127 because
`odin test` had removed its executable. With a retained executable both
named tests passed together and separately, one test per selection
(`bcheck92b.log`, `bcheck92c.log`). Both sanitizer runs passed all
32 tests (`bwasan93a.log`, `bwtsan93a.log`). All eight isolated edits
failed at the predicted first probe and field (`bm93a.log`).
Test source closures matched across modes. The production and external
observer sources were unchanged. See `bhcheck93.log`, `safety93b.log`,
`modes93b.log` and `bval93.log`.

This leaves the accepted design's interpretation limits intact. No
new model verdict, ceremony, full head, dispatch or acceptance follows.

## Encoding observations on 2027-01-01

The reviewed test at `723d160c2` compared 14 ordered literal rows to
the existing credential and challenge code. Six independent changes
to the encoder or decoder triggered the intended failures. The length
control reused its earlier matching run. The final control log
`ivect98e.log` identifies the source and binary digests, with run
ledger SHA-256
`ef371148b180720178754ce9b4ed440b7ef9ae6a3fcdd194b33276f9f2ae02f2`.
The safety check reported zero findings in 3,762 files and the check
mode policy passed on the same commit (`bsafe122.log`).

This is partial coverage. The complete repeated encoding rows, byte
vectors, credential limit, binding model, production replay and
installed enrollment and revocation still need their own evidence.

## Expanded offline checks on 2027-01-01

At `75d6a0619`, the reviewed external encoding test passed a package
check and both exact test selections on Darwin arm64. The compiler
was `dev-2026-12-nightly:709b1cf` in debug mode with `-o:none`, vet,
one thread, fatal bad memory and state logging. Eleven local inputs
matched the tracked files and the exported dependencies. The encoding
test SHA-256 was
`b97e4c5d16bf97b64e3e72542e519c72776d59d452e274c9c43c1559dccf457e`.
Both names used one binary. The first covered 1,032 rows including the
eight anchors. The second checked ten synthetic ID boundaries including
the syntax counts, refusal classifications and empty results.

The six original encoding controls and the new length-three control
failed at their predicted fields. The stricter maximum raw and text
length controls failed at the expected registration and syntax fields.
Two additional wrong-expectation fixtures independently detected the
empty case's registration and assertion error fields. These fixtures
do not discharge the two distinct verifier-site controls in the design.
No live credentials or registration were used.

Local coordinator logs `ivect128` and `ivb128` record the two private
runs. Their invocation indexes hash to
`5d355a857d3e1526354d0e648310cc25f05a7a938a343b48a27928552ca08cf6`
and `93997a403703cbe2804a97eba0ee73b9455f636b0e16cec7e4951fbe251a40ba`.
A sparse checkout omitted mode fixtures. The populated tree passed both
safety and mode checks (`bsafe128b`). This result does not settle the
remaining proof binding, ledger, other configurations, integrated browser
gates, or operator journeys.
