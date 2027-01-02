# noko serve

Run or probe the loopback web console. It listens on this machine only.

## Commands

```text
noko serve [--profile NAME] [--host 127.0.0.1] [--port PORT]
noko serve status
noko serve health
noko serve overview
noko serve graphql
noko serve client --help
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


## Managed service client

Use an explicit owner-private profile with `noko serve client`. Run `noko serve client --help`
for the family and add `--help` after any verb for its exact arguments.

- `enroll` collects one approved device pair on private stdin and validates the separately
  delivered `session.status` key. Supply both listener PIDs from trusted local launches.
- `save` names an enrolled direct binding. `list` and `show` display public metadata.
- `use` selects a saved name for later invocations. `remove` invalidates the saved and direct
  binding in that profile. Manage the service grant separately.
- `status` reads one run's fixed status from the direct endpoint, with `--remote NAME`, or
  with `--selected`. The profile and both authorizations must still be current at publication.

Every verb takes `--profile-dir P`. Enrollment and status use literal IPv4 loopback endpoints
and pinned local processes. Each exchange has a five-second deadline and a 64 KiB response limit.
