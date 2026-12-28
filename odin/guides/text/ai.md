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

`noko ai decide --help` lists the independent decision grant options.
`ai decide` accepts a UTF-8 JSON request on stdin, up to 65536 bytes.
Supply the exact SHA-256 of those bytes with `--grant-sha256`, and authorize
the provider, configured model, route, endpoint, workspace and generation.
OpenRouter supports decisions and text extractions. TypeSafe supports
decisions. The explicit `--test-loopback` endpoint serves synthetic providers
on `127.0.0.1`. Public HTTPS and credentials are unavailable for this command.
The deadline covers input and output. The trusted parent can revoke an
invocation through an inherited descriptor. Use the JSON result only after
exit 0 and receipt of a complete line.
