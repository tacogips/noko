# noko ai

Run one noninteractive, tool-free local provider turn, or inspect one quota response offline.
The turn gets no tools and no permission prompts and is never retried. It keeps no run store.

## Commands

```text
noko ai run --authorize-launch (--claude ABS | --codex ABS) --workdir ABS --home ABS [--model NAME] (--prompt-stdin | -- PROMPT)
noko ai run --authorize-launch --protocol PROFILE --grant-launcher PROFILE --executable ABS --workdir ABS --scratch-root ABS --model ID --grant-model ID [OPTIONS] (--prompt-stdin | -- PROMPT)
noko ai run --authorize-launch --http PROVIDER --grant-provider PROVIDER --model ID --grant-model ID --endpoint BASE --grant-endpoint BASE --credential-fd FD [OPTIONS] (--prompt-stdin | -- PROMPT)
noko ai quota --route ROUTE --source SOURCE
```

## Examples

```sh
noko ai run --authorize-launch --claude "$CLAUDE" --workdir "$WORK" --home "$HOME_DIR" -- "Summarize the word tree"
noko ai quota --route codex --source wham < "$RESPONSE"
```

## Notes

`ai run` starts an agent only with `--authorize-launch`; the child has no tools. With `--http` it
uses the network to the granted endpoint only. The answer is on stdout, diagnostics on stderr.
`ai quota` reads at most 65536 bytes from stdin, never starts anything and reports one JSON line.
Every option is in `noko ai run --help` and `noko ai quota --help`.
Exit 0 success, 1 failure, 2 usage. To give an agent tools and keep the work see `noko help send`.
