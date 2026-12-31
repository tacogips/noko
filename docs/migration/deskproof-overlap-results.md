# Durable overlap replay results

**The historical replay gate is open.** Starting with `init`, 56 of 1,000
histories disagree with the writer. The failure is reproducible with
`init, freezeTwo, Reload, Run`. The abstract policy selects `Reserve`.
The live writer returns `Stale` because the review belongs to the prior
selection. Publishing that write would violate the
[reviewed authority rule](deskproof-overlap-counterexample.md).
Keep the original histories and both checks until the owner adjudicates
the two successor contracts.

## Inputs

The source at `ac57a619` and Raven at `9fb5bc05` produced 16 positive
directed cases with 134 rows, two historical witnesses and two sets of
1,000 random histories. The Rust simulation used seed 12345, 1,000 samples,
1,000 traces and 60 edges from each initialization. Both original and
regenerated historical inputs agree on the states at every index.
Veil checked `safe`, `runSuccessor`, `frozenCapture` and `equalReload` over
645,424 states for each initialization. Rust refuted `noFull` in 41 states
and `noRace` in 13 states with seed 42. These results concern the model.

## Comparison with the writer

Both the frozen consumer at `ac57a619` and the strict one at `a7ab03c3`
passed the 16 directed cases. Both failed on historical trace 109 at row
12, on its 13-row prefix at row 12, and on the minimized word at row 3.
Both immediately shorter prefixes passed. Row indices start at zero.
The [saved receipt](../../tests/deskproof/regressions/overlap/109/receipt.baseline)
pins the two witnesses, consumers, measured results and the complete
historical trace digest.

| Strict consumer | Whole histories passed | Rows fully compared | First disagreements | Later rows without a verdict |
| --- | ---: | ---: | ---: | ---: |
| `physicalInit` | 1,000 | 61,000 | 0 | 0 |
| `init` | 944 | 58,013 | 56 | 2,931 |

The unfiltered historical replay exited 1 on trace 109. Individual replay
of all histories established the totals above. At 109 the first 12 rows
completed. The comparison stopped before the successor check on row 12.
The remaining 48 rows were unexecuted.

A separate diagnostic fed the same 61 rows of operands to the live model.
All 61 rows changed the writer mode. Another 372 field changes occurred in
49 rows. The native consumer accepted this diagnostic and the two
deletion controls. Its success cannot fill any missing historical row.
The original process exit and every individual failure stay visible in
the receipt. No acceptance check reads these observations as a waiver.
