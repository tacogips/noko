# noko serve

Run or probe the loopback web console. It listens on this machine only.

## Commands

```text
noko serve [--profile NAME] [--host 127.0.0.1] [--port PORT]
noko serve status
noko serve health
noko serve overview
noko serve graphql
```

## Examples

```sh
noko serve status
noko serve health
```

## Notes

`status`, `health` and `overview` ask a running server. Plain `noko serve` starts one and keeps
running, so start it only when asked. `noko serve --help` prints every option of the
server and `noko serve status --help` help for a probe.
Exit 0 success, 1 failure, 2 usage. See `noko help auth` and `noko help environment`.
