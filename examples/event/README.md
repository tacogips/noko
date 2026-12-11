# Synthetic event

Emit a local synthetic webhook event and verify that its rule dispatches a deterministic mock workflow. The conformance check exports the resulting session and asserts that the rule rendered the event payload into the workflow variables.

The rule in `events.json` maps `{{event.payload.text}}` to the workflow's `text` input. The `noko/json-compose` node renders the mock agent's `value` into its output.

The workflow can also be validated and run directly with its synthetic scenario:

Run these commands from a clean working directory and home, using absolute paths to the example if the repository is elsewhere. Local `.noko/plugins` state in the working directory can affect plugin registry loading.

```sh
noko workflow validate examples/event
noko run examples/event --mock-scenario examples/event/scenario.json --output json
```

The completed output contains `{"value":1}`.
