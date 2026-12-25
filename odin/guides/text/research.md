# noko research

Ask research questions and keep the conversations as local threads.

## Commands

```text
noko research ask QUESTION [--topic T] [--thread ID] [--output text|json|jsonl]
noko research show THREAD [--output text|json|jsonl]
noko research close THREAD
noko research promote THREAD --title TEXT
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
