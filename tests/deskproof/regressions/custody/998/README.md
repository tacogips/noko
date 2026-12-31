# Historical physical custody regression 998

The original five-row Rust history and its four-row reduction are frozen
**RED**. Both stop at zero-based row 1, `installV3("foreignControl")`,
with `last.observed.state.inode expected=21 actual=0`. The old model
expects a state pin in the refusal event. Native apply refuses with
`Identity` and the consumer leaves the event inventory empty. The
reduction omits original row 2, the explicit control observation.

| History | Last good (exit 0) | First failure (exit 1) | Extensions (exit 1) |
| --- | --- | --- | --- |
| Original | `all-1` | `all-2` | `all-4`, `all-5` |
| Reduced | `min-1` | `min-2` | `min-3`, `min-4` |

Each suffix in the table follows `case-998-` in [the receipt](receipt.baseline).
The first failing row is also located by its exact half-open byte range
in each stored history. The replay stopped at that row in every RED
attempt. Later rows have no native verdict.

## Reproduction

Use each receipt's `input.asset` verbatim when `prefixBytes` is absent.
Otherwise take the first `prefixBytes` bytes of the asset and append the
two ASCII bytes `]}`. Check the resulting byte length and SHA-256,
then write it under `input.file` in a private coordinator scratch directory.

Run `"$probe" custody "$trace"` once per input on Darwin with the pinned
historical deskproof executable and private native fixtures. Compare the
terminal exit and full transcript, replacing the materialized trace path
with `<trace>` for comparison. Archive each complete log. Current-consumer
results need separate evidence. Keep these controls outside directed and
random corpus discovery.
