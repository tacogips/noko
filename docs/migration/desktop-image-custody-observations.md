# Delivery custody observations on 2027-01-01

This branch preserves the model and offline work at `335b79525`.
The downstream module holds directed cases. The proof core contains
the same production definitions. Discovery lists both files, with no
skip and no unresolved row. The proposed command and import checks
passed at Raven `9fb5bc05a5e8e5299daec843e15e59b1f72c0258`.

The previous 180-second search had no verdict. It was not run again.
After the split, `proofInit` and `proofStep` satisfied `safe` across 827
states using Veil in 45.777 seconds. This is a local proof. It does not
cover the unrestricted `init` and `step` machine.

The changed inputs have their own evidence. All ten Rust-first refutations
produced byte-identical output to the prior controls. The two selections
of each fault visited 33, 14, 35, 30 and 62 states respectively, for 348
states in total. The 1,000 traces at seed 12345 matched after decoding,
including all 97,000 sampled states. The 720 directed cases ran in
batches. The single-batch gate remains open.

The coordinator retained keys, options, stream paths and digests in
`qv129.json` (SHA-256
`f9728c36c73853f75b78db8287bd08fddbec28d267a35d328fea934b6ac9d911`).
The local proof key is
`83d94a16bf464c9a17e53bb368621ad004410e42669055d28b70e6dd0216839f`.
See `qs120-verify`, `qv129`, `qcmp122`, `qeq121`, `quagg121` and
`qdis120` in the local logs. The review covers the module split and
this evidence. Production correspondence, evidence transfer, replay,
negative controls and full integration remain separate obligations.

## Offline parent pipe preparation

At `6fc405c9e` the parent can reserve a private nonblocking pipe for either
return edge, build its descriptor inheritance list and close the descriptors
it acquired. All 15 offline parent tests passed on Darwin with the project
Python. They exercise collisions, refusal on uncertain state, isolation
between owners and cleanup on failed preparation. The independent review
found no P0 or P1 within this scope. See the local `qpu130` log.

Child adoption, frame transfer, controlled replay and the separate
foreground rehearsal are still open. This result grants no delivery credit.

## Offline transfer across both private edges

At `c3c01a9dd`, checked registration, adoption, bounded write and read
operate on owned pipes. On Darwin, both maximum frames (4808 and 5869
bytes) passed with actual child processes. The eleven transfer tests also
cover cancellation, an exhausted budget, short writes, a retained writer,
wrong-child refusal and checked descriptor cleanup. The local `qxt132`
log records these results. Independent review found no P0 or P1 in this
offline increment.

The earlier combined discovery at `c2ff74225` passed all 15 parent tests
but failed to import the new transfer fixture. The only change since
then was to bind the fixture's fifth saved function, `fcntl.fcntl`.
Retain the parent results from `qjt132` and the seven codec tests from
`idret104test` at `133160fb7`. All their implementation and fixture
inputs remain unchanged since the respective runs.

The consumer of the custody traces, callers, containment guarantee and
paired physical rehearsal remain open. These unit observations cannot
authorize the foreground route.

## Independent replay and its limits

The reader now retains the original inputs through the final custody
check. The endpoint records observed actions and teardown without access
to expected results. The comparator checks only the effects and fields
in its current scope. It rejects divergence and requires a separate audit
after close. These are test fixtures. They do not establish deployment
readiness.

Local integration log `qcor140` at `d4ae70ced` records two passing tests
in 691.457 seconds against the original evidence. The driver returned
1,000 sampled and 715 directed traces and closed 1,715 sessions. It
made 141,158 advances over 142,873 rows. The five controls belong to
inventory admission alone. No formal search was repeated.

| Observation | Rows |
| --- | ---: |
| Partial local return-pipe effects | 13,419 |
| Unsupported initialization | 1,715 |
| Unsupported following an earlier gap | 2,949 |
| No local endpoint observation for the stimulus | 124,790 |
| Complete | 0 |

No trace is fully covered. The report retains 201 open fields, 77 twin
gaps and `accepted=false`. Coverage outside the two private endpoints,
the full delivery chain and the installed product remain open.

The initial replay had diverged on nominal row 5. The regression at
`54eec7f24` contains the exact six original states through that cut.
The unrelated negative example for a lost-custody discard now checks
the original alphabet's absent actor and rejects the invalid X actor.
The new regression uses a test-only entry with its own size and digest.
It cannot satisfy inventory admission. `qorig141` records the extraction,
`qu140b` the ten event tests and `qr141` both regression tests, unchanged
integration test bodies and matching source hashes. The final dependency,
fixture and comparator reviews covered these bytes or their unchanged
predecessors. No final migration or release verdict is implied.
