# Saved social connector steps

These examples use synthetic accounts and targets in a private offline
fixture. Use the installed family's operation help to confirm the exact
operation, account role, operands and rights.

A saved social workflow uses the `noko-plan-2` format and one ordinary
native step. Use literal, pass or fail steps for any surrounding steps.
Register the definition with `noko workflow register workflow.json` and
keep its snapshot token. Use a private run store separate from the catalog.

For example, a step named `change` can point to this node.

```json
{"id":"pause","kind":"native","native":{"op":"tiktok-business.campaigns.status.update","version":1,"account":"bw","operands":{"advertiserId":"123","resourceId":"456","resourceFamily":"MANUAL","status":"DISABLE"}}}
```

For authorized file input, the operation's operand schema names its file
reference. Supply the exact byte length and lowercase SHA-256 of the file. Use an
absolute path unless the family opens the input from its own private root.
YouTube, Instagram, TikTok Business and Meta Marketing use relative paths
within those roots. Supply
the same path as a file grant at preview, run and resume.

Preview an effect by selecting its exact account, operation, snapshot and
step. The preview uses the operands from the registered definition.

```sh
noko connector tiktok-business campaigns.status.update --account bw \
  --grant campaigns.status.update --plan --snapshot "$TOKEN" --step change
```

Review the target and effect. Use the private intent ID and confirmation
from that preview within five minutes. Pass any operation-specific target
assertions permitted by the preview.

```sh
noko workflow run --store "$STORE" --run-id 27 --catalog-snapshot "$TOKEN" \
  --authorize-launch --connector-grant tiktok-business.campaigns.status.update@bw \
  --connector-apply "$ID" --connector-confirm "$DIGEST" --connector-confirm-status DISABLE
```

For a read, `--authorize-launch --connector-grant F.OP@ACCOUNT` supplies the
primary right. Supply the exact additional rights required by the operation.

| Right | Preview | Run and resume |
| --- | --- | --- |
| An additional operation | `--related-grant OP@ACCOUNT` | `--connector-related-grant OP@ACCOUNT` |
| A separate reader | `--reader-account ACCOUNT --reader-grant OP` | `--connector-reader-account ACCOUNT --connector-reader-grant OP` |
| A specific path | `--read-grant`, `--create-grant`, `--headers-grant`, or `--body-grant` | The same option prefixed with `--connector-` |
| Charge exposure | `--allow-paid` | `--allow-paid` |

Use the additional operation's local name, without the family prefix.
Repeat related and file grant options for distinct entries when the
operation allows them.

Resume uses the stored snapshot and the original authorization, including
the secondary rights, assertions, intent ID and confirmation.

```sh
noko workflow resume --store "$STORE" --run-id 27 \
  --authorize-launch --connector-grant tiktok-business.campaigns.status.update@bw \
  --connector-apply "$ID" --connector-confirm "$DIGEST" --connector-confirm-status DISABLE
```

The run store preserves committed results. If delivery became uncertain,
inspect the family's private receipt using its separately authorized status
route. A receipt can describe provider delivery while the workflow lacks a
committed result. Resume cannot submit an already consumed approval again.
