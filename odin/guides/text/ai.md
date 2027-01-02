# noko ai

Run one noninteractive, tool-free local provider turn, or inspect one quota response offline.
The turn gets no tools and no permission prompts and is never retried. It keeps no run store.

## Commands

```text
noko ai run --authorize-launch (--claude ABS | --codex ABS) --workdir ABS --home ABS [--model NAME] (--prompt-stdin | -- PROMPT)
noko ai run --authorize-launch --protocol PROFILE --grant-launcher PROFILE --executable ABS --workdir ABS --scratch-root ABS --model ID --grant-model ID [OPTIONS] (--prompt-stdin | -- PROMPT)
noko ai run --authorize-launch --http PROVIDER --grant-provider PROVIDER --model ID --grant-model ID --endpoint BASE --grant-endpoint BASE --credential-fd FD [OPTIONS] (--prompt-stdin | -- PROMPT)
noko ai quota --route ROUTE --source SOURCE
noko ai decide --help
noko ai decide-public --help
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

## Public typed decisions and extractions

```text
noko ai decide-public --authorize-public-decision --request-stdin
  --provider P --grant-provider P --route R --grant-route R
  --model M --grant-model M --endpoint B --grant-endpoint B
  --workspace-id W --generation G --grant-sha256 H
  --credential-fd C --grant-credential-fd C
  [--deadline-ms N] [--revoke-fd F]
```

| Provider | Route | Exact HTTPS base |
| --- | --- | --- |
| `openrouter` | `decisions`, `extractions` | `https://openrouter.ai/api` |
| `typesafe` | `decisions` | `https://api.typesafe.ai/v1` |

Use a build with the native public decision transport installed. The trusted
operator or parent supplies the grant independently of stdin. Each grant
option must match its request option. Use a concrete model and positive decimal
workspace and generation IDs without leading zeroes. Compute the lowercase
SHA-256 over the exact request bytes, including any trailing newline. Stdin
accepts one UTF-8 JSON object of at most 65536 bytes with the matching model,
a nonblank text state, and either keyed questions or text and text-list fields.

The parent issues a private anonymous read pipe for the authorized destination,
method, model, workspace and generation. Pass its decimal descriptor number
twice and keep credentials out of argv and the environment. Write 1-4096
visible ASCII bytes excluding colon, then close the writer so the command can
observe EOF. The CLI treats the matching arguments as the local operator's
authorization. Remote account identity is determined by the provider.

The optional revocation descriptor is a separate private anonymous read pipe.
Writing any data or closing its writer revokes the invocation. Both descriptor
numbers must be in 3-65535 and their pipes must be distinct from stdio and each
other. The deadline is 60000 ms by default and at most 60000 ms, covering input
through publication.

The command permits one POST. The provider receives the request and may charge
for it. Exit 0 publishes one validated JSON line. Discard stdout on every other
exit, including a short write. Exit 2 indicates invalid syntax, destination or
input. Exit 3 indicates missing or mismatched authority or revocation. Exit 124
is timeout, 130 is cancellation and 1 is another failure. A failure after a
possible write can leave the outcome unknown. The command never retries.
