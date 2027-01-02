# Browser reducer replay

Run from the checkout root after the coordinator generates the browser Quint
corpus. The directed directory contains the 14 files named `{test}_run.itf.json`.
The simulated directory contains `{seq}.itf.json` for 0 through 999, with 61
states per trace including init. Keep both directories separate so that a
missing, extra, misplaced, or truncated recording fails the replay.

The packed `odin/webcli/browser.html` at `5ce72727` is 14,840 bytes and has
SHA-256 `d04e3c5e4fba59ba41cfc94a913c278bfd0c0b21f8057cf8c1f6da4f8a7dc047`.
The isolated offline `--compare` log `.riela/incoming/brpack-compare1.log`
records byte equality for this artifact and its receipt at `be7b77d2`.
The literal before and after arguments below come from that comparison and
are recorded in `.riela/incoming/bmut1.json`.

Set `directed_dir` and `simulated_dir` to the generated corpus directories.
Both commands extract the reducer from the packed `odin/webcli/browser.html`
only. The readable `odin/webcli/browser.src.html` is an authoring input.

```sh
python3 -B tests/local_web/browser_replay.py \
  --directed "$directed_dir" --simulated "$simulated_dir" \
  --ticket-edit '"current"!==g' '("complete"!==u&&"current"!==g)' \
  --revoke-edit '{...c(s,"blocked","revoked"),detail:n}' '{...c(s,"blocked","revoked"),detail:s.detail}'
```

In the packed file, `/*replay:start*/` and the minified `function reduce(s,e)`
are on line 36, and `/*replay:end*/` is on line 37. The slice includes both
markers and has SHA-256
`0497ca01cff9ae739a8e9ebefc4134fcf7148e1064ea7d3746096e1fac1ad509`.
Each before string must occur exactly once in that slice. The ticket edit
bypasses the obsolete ticket rejection only for completion, preserving the
stage guard. The revoke edit retains the published detail while preserving
the rest of the reset. The runner applies the edits to separate in-memory
copies.

After any regeneration, follow the [offline comparison procedure](../../docs/migration/browser-console-packaging.md#offline-authoring-and-independent-comparison).
Require an independent `--compare` in fresh offline scratch with the verified
pinned dependencies, byte equality for the packed HTML and Odin receipt, and
a complete log with exit zero. Refresh the document and reducer hashes,
marker locations and both literal edit pairs from that comparison. Check
uniqueness on the packed slice and repeat both replay runs with the full
corpus and all controls. Keep the packed HTML and receipt intact during replay.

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
The clean reducer must reject the negative expectation at zero-based row 7.
The mutant must match that whole negative witness and first diverge from the
corresponding safe trace at row 7, in `handled` for the ticket edit and
`s.detail` for the revoke edit. Five additional controls change one
expectation per ITF variable and require a first mismatch at that exact field.
Record the process exit code and full log. The final `PASS browser reducer` line
includes the trace and row totals.

To generate the offline browser harness, set `private_dir` to an existing
private run directory and use the same corpus and literal edits.

```sh
python3 -B tests/local_web/browser_replay.py \
  --directed "$directed_dir" --simulated "$simulated_dir" \
  --ticket-edit '"current"!==g' '("complete"!==u&&"current"!==g)' \
  --revoke-edit '{...c(s,"blocked","revoked"),detail:n}' '{...c(s,"blocked","revoked"),detail:s.detail}' \
  --browser-page "$private_dir/browser-replay.html"
```

Load the generated file URL in a fresh, offline headless browser.
Wait for `#result[data-status]` to change from `running`, and
require `data-status="pass"` and the final `PASS browser reducer` line in its text.
Record the result text and browser exit status. The page embeds the same corpus,
reducer bytes, and controls. It loads no resources and allows only its hashed
inline script under CSP.
