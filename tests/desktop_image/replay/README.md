# Desktop image ITF replay

This standalone Odin executable consumes the retained ordinary traces of
`specs/desktopimage.qnt`. It initializes the production machine for every
trace, dispatches the decoded operation and callback operands, and compares
`op`, `input`, `s`, `reply` and `requested` at every row. The expected state,
reply and request are used only in comparison. A recorded refusal can change
the event even when the state stutters.

The coordinator builds the executable with the pinned toolchain and runs it
on the directed and simulation inventories separately. Keep its binary and
logs under the coordinator-owned run directory.

```sh
odin build tests/desktop_image/replay -o:none -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access -out:"$replay"
"$replay" "$expected_rows" "$trace"
```

Arguments are `ROWS TRACE` pairs. Take each row count and file name from the
retained, independently reviewed inventory. Compare the actual file lists to
that inventory before dispatch. Using counts calculated from the files being
replayed would allow a truncated trace with a valid prefix to pass. For an
inventory with one tab-separated count and absolute path per line, run this
once for each corpus and retain the complete output and exit status.

```sh
while IFS="$(printf '\t')" read -r rows trace; do
  "$replay" "$rows" "$trace" || exit "$?"
done < "$inventory"
```

Require 107 directed and 1,000 simulation traces and 84,620 rows across the two
retained inventories. Exit 1 identifies the first differing row and field.
Exit 2 means invalid input, including malformed wire values, unexpected fields
or a missing or extra row. Row indices must be consecutive and use the ITF JSON
integer metadata representation. State and input numbers use canonical ITF
bigints. Duplicate keys are rejected throughout, while nonsemantic trace
metadata may accompany the required ITF format and successful status.

The package tests exercise the six bad guards with test-only predicates applied
to the shared completion reducer. The executable always uses the public
ordinary transition. The model's existing mutation obligations retain their own
witnesses, evidence and execution gates.
