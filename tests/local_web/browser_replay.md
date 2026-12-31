# Browser reducer replay

Run from the checkout root after the coordinator generates the browser Quint
corpus. The directed directory contains the 14 files named `{test}.itf.json`.
The simulated directory contains `{seq}.itf.json` for 0 through 999, with 61
states per trace including init. Keep both directories separate so that a
missing, extra, misplaced, or truncated recording fails the replay.

```sh
python3 -B tests/local_web/browser_replay.py \
  --directed "$directed_dir" --simulated "$simulated_dir" \
  --ticket-edit "$ticket_before" "$ticket_after" \
  --revoke-edit "$revoke_before" "$revoke_after"
```

Use the exact integrated source strings for the two edits. Each old string must
occur once between the replay markers. The ticket replacement removes only the
obsolete ticket rejection from completion. Keep its stage check. The revoke
replacement retains only the already-published detail, with the rest of the
reset intact. The edits apply to separate in-memory copies.

The default engine is Apple's system JavaScriptCore shell. The runner extracts
the marked bytes from the sole classic inline script in
`odin/webcli/browser.html`. It runs them inside a strict function and calls
`reduce(null, null)` for each init and `reduce(previous, inp)` for each step.
The numeric binding and target labels from the ITF corpus are exactly
representable JavaScript numbers. The reducer's return supplies `s`, `handled`
(from `accepted`), and `dispatch` (from `read`). The driver records the input it
delivered and derives `previousOnObsolete` from the actual previous view or the
actual initialized view. Each next step starts from the reducer's output.

Each negative witness shares its safe trace's first seven rows and final input.
The clean reducer must reject the negative expectation at row 7. The mutant
must match that whole negative witness and diverge from the corresponding safe
trace at row 7 in the expected field. Five additional controls change one
expectation per ITF variable and require a first mismatch at that exact field.
Record the process exit code and full log. The final `PASS browser reducer` line
includes the trace and row totals.

To drive a real browser, add `--browser-page "$private_dir/browser-replay.html"`
to the same command, then load the generated file URL in a fresh, offline
headless browser. Wait for `#result[data-status]` to change from `running`, and
require `data-status="pass"` and the final `PASS browser reducer` line in its text.
Record the result text and browser exit status. The page embeds the same corpus,
reducer bytes, and controls. It loads no resources and allows only its hashed
inline script under CSP.
