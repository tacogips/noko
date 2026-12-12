---
name: noko-mesh
description: Configure peers, inspect nodes, and manage delegation policy.
---

# noko mesh

```text
noko mesh init --env-id <id> --role main|sub [--listen <ip:port>] --tailscale-socket <path> [--reset]
noko mesh peer add <env> --peer-id <id> --role main|sub [--addr <ip:port>]
noko mesh peer remove <env>
noko mesh peer list [--output text|json]
noko mesh serve
noko mesh nodes [--output text|json]
noko mesh telemetry [<node>] [--output text|json]
noko mesh delegate-policy set <node> --allow-tags <comma-separated-tags>
noko mesh delegate-policy show <node>
```

The socket path must be absolute; a sub role requires a listen address. Changing the role or environment ID requires `--reset`, which clears peer, policy, and outbox state. Output defaults to text.

```sh
noko mesh peer list --output json
noko mesh delegate-policy show node-a
```

See `noko topic --skill` for topic delegation policy.

## Operation and exit codes

Operational commands use the configured runtime and may access the database or services. Invalid configuration or usage exits 2; execution failure exits 1; success exits 0. `noko mesh --skill` and recognized nested command paths followed by `--skill` print this embedded guide without config admission or runtime side effects. See `noko --skill` for global configuration and exit codes.
