# Workflow authoring

## Workflow defaults

`defaults.nodeTimeoutMs` sets the default timeout for each node. It has the same
semantics and bounds as `defaults.timeoutMs`; a node's own `timeoutMs` takes
precedence. If both default timeout fields are present, their values must be
equal, otherwise validation reports `conflictingDefaults`.

`defaults.maxLoopIterations` supplies the loop iteration limit when the root
`maxLoopIterations` is absent. Both fields have the same bounds. If both are
present, their values must be equal, otherwise validation reports
`conflictingDefaults`.

These defaults are accepted in Riela-shaped workflows. Other unsupported
upstream fields remain validation errors.

When `workflow run` uses `--output json`, `rootOutput` contains the accepted root payload, including fields such as `text` when supplied by the workflow. `output` is an alias of the same value for existing Noko clients.
