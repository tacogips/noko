# Sandbox backends

`noko sandbox run [options] -- <executable> [arguments...]` runs a command through a host isolation backend.
`noko sandbox run --help` (or `-h`) prints the usage and exits 0.

## Linux: Bubblewrap requirement

The Bubblewrap backend needs upstream Bubblewrap **0.13.1 or later** for verified descriptor mounts.
Older versions cannot enforce the hand-off between admission and mount, so Noko refuses to launch.

Alternatives when a suitable Bubblewrap is not available:

1. Install upstream Bubblewrap 0.13.1 or later.
2. Use the container sandbox backend (`--backend container`, or `sandbox.backend: "container"` in a node).

The denial message names both options.
