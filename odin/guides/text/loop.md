# noko loop

Read, compare and start review loops. The read actions use confirmed local review runs that you
grant and start, repair or write nothing.

## Commands

```text
noko loop status ID --root ROOT --run ID:REV:DEF [--output json]
noko loop evidence ID --root ROOT --run ID:REV:DEF [--output json]
noko loop gates ID --root ROOT --run ID:REV:DEF [--output json] [--gate review|accept] [--check]
noko loop list [DEF] --root ROOT --run ID:REV:DEF... [--workflow DEF] [--status LABEL] [--gate-decision passed|rejected|accepted] [--limit 1..50] [--output json|table]
noko loop history [DEF] --root ROOT --run ID:REV:DEF... [--workflow DEF] [--status LABEL] [--gate-decision passed|rejected|accepted] [--limit 1..50] [--output json|table]
noko loop stats [DEF] --root ROOT --run ID:REV:DEF... [--limit N]
noko loop baseline set --root PATH --definition HEX --session ID [--grant ID@REV]... [--note TEXT] [--force]
noko loop baseline show|clear --root PATH --definition HEX [--grant ID@REV]...
noko loop findings ID --root PATH --definition HEX --grant ID@REV [--gate review|accept] [--severity LEVEL]
noko loop regress --root PATH --definition HEX [--grant ID@REV]...
noko loop diff CANDIDATE_ID --root PATH --definition HEX --grant ID@REV [--grant ID@REV ...] [--baseline ID]
noko loop promote WORKFLOW_FILE [--scope project|user]
noko loop recover SESSION_ID --store ROOT --run-id NEW (--from-step STEP | --from-gate GATE --policy FILE) [GRANT]
noko loop start [--store ROOT --run-id ID] [OPTIONS] FILE
noko loop start --verify ID --review ID --repair ID --accept ID --authorize-launch --review-driver ABS --workdir ABS --home ABS [--max-steps N] [--deadline-ms MS] [--param K=V]... [--allow-dependency ID]... FILE
```

## Examples

```sh
noko loop list --root "$ROOT" --run "$RUN" --limit 10
noko loop gates 1 --root "$ROOT" --run "$RUN" --check
```

## Notes

REV is the committed revision, 1 to 4096, and DEF the SHA-256 of the admitted source as 64 hex.
OPTIONS of `start` are those of `noko workflow run` (`noko workflow run --help`, with a store
`noko workflow run --store --help`), and with the review flags those of `noko workflow review-run`.
`start` and `recover` run a workflow; an agent step needs a launch grant. `promote` writes a
definition and `baseline set` writes the baseline. `gates --check` exits 3 on a rejection and 1
while a decision is missing. See `noko loop --help` and `noko loop status --help`.
Exit 0 success, 1 failure, 2 usage.
