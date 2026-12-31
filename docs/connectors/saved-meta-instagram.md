# Saved Instagram and Meta Marketing steps

Register a `noko-plan-2` definition with `noko workflow register FILE`. Put
the connector in one ordinary native step. Use literal operands and the
canonical operation, version and account of that step. Keep the snapshot
token returned on registration and use a separate private run store.

## Instagram media reads

```json
{"id":"media","kind":"native","native":{"op":"instagram.media.list","version":1,"account":"ir","operands":{"login":"instagram","accountId":"123","limit":2}}}
```

Use `login` with the value `instagram` or `facebook`. For `media.list`,
choose exactly one of `accountId`, `account-id` or `target-account` for
the same (string) target ID. Use one of `after` or `cursor` for a paging
cursor. The saved definition preserves the spelling you supplied. The
selected profile must authorize the operation for the chosen login.

```sh
noko workflow run --store "$RUN_STORE" --run-id 7 --catalog-snapshot "$TOKEN" \
  --authorize-launch --connector-grant instagram.media.list@ir
noko workflow resume --store "$RUN_STORE" --run-id 7 \
  --authorize-launch --connector-grant instagram.media.list@ir
```

## Instagram changes

Preview the exact saved effect using its step ID. For an Instagram upload
in step `send-video` under the account `iw`, use `instagram.upload` in the
definition and `upload` in the connector preview. The saved `input` holds
the relative path, byte length and lowercase SHA-256. Give the preview and
launch rights to that exact path and the original predecessor. For an
upload starting at zero, the predecessor status grant is `publish.create`.

```sh
noko connector instagram upload --account iw --grant upload --plan \
  --snapshot "$TOKEN" --step send-video --read-grant video \
  --reader-account iw --reader-grant publish.create
noko workflow run --store "$RUN_STORE" --run-id 8 --catalog-snapshot "$TOKEN" \
  --authorize-launch --connector-grant instagram.upload@iw \
  --connector-read-grant video --connector-reader-account iw \
  --connector-reader-grant publish.create --connector-yes \
  --connector-apply "$INTENT_ID" --connector-confirm "$CONFIRMATION"
```

For a continuation after an interrupted upload, the saved step uses the
prior upload intent and the independently confirmed offset. Set the
predecessor status right to `upload` for the original writer in both
commands. The private host verifies the settled proof before issuing a
fresh approval for the continuation. Publishing after upload requires a
durable full upload receipt. Resume with the original run store, grant,
secondary rights, confirmation and `--connector-yes`.

## Meta Marketing

Use canonical local operation names in saved steps and grants. For
example, use `meta-marketing.ads.campaign.delete` in the definition and
`--connector-grant meta-marketing.ads.campaign.delete@fw` when launching.
Preview the exact saved step with `ads.campaign.delete`. At launch and
resume, use the original approval and `--connector-confirm-id` for the
saved ID. For `plan.apply`, also grant the exact saved relative plan path
and supply the account, path and status confirmations from the preview.

Run `plan.reconcile` through the standalone Meta Marketing connector.
It cannot appear as a saved step or serve as a saved operation grant.
A family reconciliation cannot publish a missing workflow result.
Workflow resume uses the original snapshot and rights to recover a
committed host result and never submits an uncertain effect again.
