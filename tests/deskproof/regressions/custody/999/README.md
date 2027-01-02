# Historical physical custody regression 999

The original five-row Rust history and its four-row reduction are frozen
**RED**. The original validates an absent stamp before
`installV3("foreignControl")` fails native comparison at zero-based row 2.
The reduction omits original row 1, the stamp validation, and fails at
row 1. Both report `last.observed.state.inode expected=21 actual=0`.

| History | Last good (exit 0) | First failure (exit 1) | Extensions (exit 1) |
| --- | --- | --- | --- |
| Original | `all-2` | `all-3` | `all-4`, `all-5` |
| Reduced | `min-1` | `min-2` | `min-3`, `min-4` |

Each suffix in the table follows `case-999-` in [the receipt](receipt.baseline).
The first failing row is located by its exact half-open byte range in each
stored history. Later rows have no native verdict. Follow the
[998 reproduction procedure](../998/README.md#reproduction) with this
case's receipt and assets.
