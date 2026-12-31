# Discover and register service workflow operations

The macOS CLI lists the executable operations for Wrike, Resend and Google
Document OCR through offline help.

```sh
noko connector wrike --help --operations
noko connector resend --help --operations
noko connector google-document-ocr --help --operations
```

Each row shows the qualified ID, command syntax, an example, the effect and
the required account role or grants. The list uses the canonical operation
spellings. Pass the exact suffix after `noko.connector.FAMILY.` for details.

```sh
noko connector wrike tasks.get --help --operation
noko connector resend emails.send --help --operation
noko connector google-document-ocr projects.locations.processors.process --help --operation
```

Use `noko connector FAMILY --help` for direct family help, including setup.
Use the [Wrike guide](wrike.md), [Resend guide](resend.md) and
[Document OCR guide](document-ocr.md) to configure account policy.

## Register an operation in the catalog

Put one `kind: "native"` node in a `noko-plan-2` definition. Set `native.op`
to `FAMILY.OP` and include the account, version and operands for that exact
operation. Keep grants, approval IDs, confirmation digests and credentials
outside the definition. This example uses Wrike, where `operands` is nested.

```json
{
  "format": "noko-plan-2",
  "id": "task-summary",
  "entryStepId": "start",
  "nodes": [
    {"id": "ready", "kind": "literal", "text": "ready"},
    {
      "id": "task",
      "kind": "native",
      "native": {
        "op": "wrike.tasks.get",
        "account": "reader",
        "version": 1,
        "operands": {"id": "T", "select": "id title"}
      }
    }
  ],
  "steps": [
    {"id": "start", "nodeId": "ready"},
    {"id": "read-task", "nodeId": "task"}
  ],
  "transitions": [
    {"fromStepId": "start", "target": {"kind": "local", "toStepId": "read-task"}}
  ]
}
```

Resend and Document OCR place operands directly in the `native` object.
Here are replacements for that object.

```json
{"op":"resend.emails.get","account":"reader","version":1,"id":"message-id"}
```

```json
{"op":"google-document-ocr.projects.locations.processors.list","account":"reader","version":"v1","project":"demo-project","location":"us"}
```

Save the example as `task-summary.json` in the directory named by
`NOKO_CATALOG_PROJECT`. Set `NOKO_CATALOG_CONFIG` and `NOKO_CATALOG_STORE`
to your catalog's private config and store directories. Use absolute paths.
For a new catalog, initialize it with `noko workflow catalog init`.

```sh
noko workflow register task-summary.json --output json
noko workflow catalog show task-summary
noko workflow catalog export task-summary "$SNAPSHOT"
```

Set `SNAPSHOT` to the exact `snapshot` from `show` before exporting. Export
returns the stored source bytes. Registration validates the definition
and stores it without signing in. Running the saved read requires the pinned
snapshot, the existing bound login and the exact operation grant.

```sh
noko workflow run --store "$RUNSTORE" --run-id 1 --catalog-snapshot "$SNAPSHOT" \
  --authorize-launch --connector-grant wrike.tasks.get@reader
```

Use a new run ID in your private run store. Mutations require an approval
from the effect step's preview using `--plan --snapshot SNAPSHOT --step STEP`
and the family-specific rights. `STEP` is the step ID under `steps`. Use the
preview's intent ID and confirmation with `--connector-apply` and
`--connector-confirm` on the saved workflow run. See the
[workflow grammar](../migration/serviceworkflow.md#exact-workflow-grammar)
for the family additions.
