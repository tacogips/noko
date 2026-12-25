# Provider transport CLI refusal check

`cli_check.py --binary <noko> [--binary <noko> ...] --work <dir>` runs the real
compiled `noko ai run` offline. `--work` must be a subdirectory of the
checkout's `.raven`; it holds a scratch HOME, TMPDIR and cwd. The environment
passed to the binary is only those paths and `PATH=/usr/bin:/bin`.

Asserted for each binary (pass both debug and `-o:speed` builds):

* `ai run --help` documents `--http PROVIDER`, `--credential-fd FD` and the
  older `--claude`, `--codex`, `--protocol` routes.
* All five public rows (openai, anthropic, gemini, openrouter, cursor-api) with
  a valid binding get a key pipe that closes without one byte: exit 2, empty
  stdout, no dial. No key is ever written for a valid public row, because the
  installed transport would open the network with it.
* Grant provider/model/endpoint mismatches, cross-row endpoints, explicit
  `:443`, `:8443`, uppercase host, trailing dot, userinfo, empty userinfo,
  query, plaintext, trailing slash, `%00`, metadata address and mapped
  loopback endpoints exit 2 with empty stdout. Missing or doubled credential
  source exits 2.
* Each mismatch refusal receives a synthetic token on a private pipe. After exit the
  parent reads the pipe back and requires the token intact, so no refusal
  consumed the credential. Stderr is bounded and never echoes the token.
* `PUBLIC_TRANSPORT_READY :: false` and the five public bases are present in
  `odin/httpturns/policy.odin`.
* The existing `tests/http_turns/check.py` (imported, not modified) help,
  success, tool-stop and refusal cases against loopback servers still pass.
  The check fails if that file loses its pinned case markers.

Missing binary, non-executable binary, `--work` outside `.raven` or any failed
assertion fails closed.

## Limitations

* Refusals only. It does not exercise the public dialer, DNS, TLS, peer
  pinning or any provider, and proves nothing about live compatibility.
* Credential non-consumption is observed through the pipe's unread bytes; it
  does not observe the process's syscalls.
* Exit code 2 comes from the current host (`odin/aicli`). `tests/http_models`
  covers public execution over loopback.
* Loopback regressions use local 127.0.0.1 servers on ephemeral ports.
* This file was written without being executed; the coordinator runs it.
