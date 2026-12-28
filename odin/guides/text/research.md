# noko research

Ask research questions and keep the conversations as local threads.

## Commands

```text
noko research ask QUESTION [--run ID] [--topic T] [--thread ID] [--output text|json|jsonl]
noko research show THREAD [--output text|json|jsonl]
noko research close THREAD
noko research promote THREAD --title TEXT
noko research --list [--limit N] [--cursor CURSOR]
noko research --pending THREAD [--after ATTEMPT]
noko research --cancel THREAD --attempt ATTEMPT
noko research --remove THREAD
noko research --tool
```

## Examples

```sh
noko research ask "$QUESTION" --topic "$TOPIC"
noko research show "$THREAD" --output json
```

## Notes

`ask` gets its answer from a model route and writes the thread; `close` and `promote` change it.
`show` only reads. There is no help form, so use this guide.
Exit 0 success, 1 failure, 2 usage. See `noko help model`.

To ask about a completed run, pass `--run ID` with its authorized topic.
The host must bind a private run directory and a current topic grant through
`NOKO_RESEARCH_RUNS` and `NOKO_RESEARCH_RUN_GRANT`. Run answers keep the
citation for the confirmed evidence revision. Showing the history needs only
the research store and owner binding.

The tool reads one UTF-8 JSON object from stdin through EOF. Use
`{"operation":"askRun","run":"7","question":"Which steps completed?","topic":"ops"}`.
Pass `thread` to continue a conversation. The host must authorize the write
and the run read. Success returns the same JSON as CLI ask with
`--output json`. Errors return a code on stderr and leave stdout empty.

Use `--pending` to find active attempt IDs. Cancellation prevents the named
attempt from publishing if it wins the race with the answer. Removal hides a
conversation from listing and show while retaining its history and receipts
in the store. Use `close` to archive the conversation and keep it visible.
