# Linear workflow

Two agent steps run in sequence using deterministic scenario responses. A final `noko/json-compose` step renders the preceding output into the workflow result.

Validate and run the example with its synthetic scenario:

Run these commands from a clean working directory and home, using absolute paths to the example if the repository is elsewhere. Local `.noko/plugins` state in the working directory can affect plugin registry loading.

```sh
noko workflow validate examples/linear
noko run examples/linear --mock-scenario examples/linear/scenario.json --output json
```

The completed output contains `{"value":2}`.
