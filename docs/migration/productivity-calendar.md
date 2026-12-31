# Saved Google Calendar workflows

A saved workflow names one Calendar operation, a Google account alias and
literal operands. Register the definition in the catalog, then use its
snapshot token to launch the saved step. The request uses the account you
bound with `noko google auth login --account ALIAS --service calendar` for
reader access or `--service calendar:writer` for writer access.

`noko connector calendar --help --operations` lists the saved operations.
`noko connector calendar OP --help --operation` shows the exact grant and a
sample native object. The standalone `noko calendar` commands remain available.

| Operation | Operands | Role and effect |
|---|---|---|
| `calendars` | Empty object | Reader GET for the calendar list |
| `events` | `calendar` | Reader GET for events on one calendar |
| `event` | `calendar`, `id` | Reader GET for one event |
| `free_busy` | `body` | Reader POST for busy intervals |
| `create` | `calendar`, `body` | Writer POST for one event |
| `update` | `calendar`, `id`, `body` | Writer PATCH for one event or occurrence |
| `delete` | `calendar`, `id` | Writer DELETE for one event or occurrence |
| `raw_read` | `method: "GET"`, `path`, `access` | Reader with `auto` or `read`, writer with `write` |
| `raw_write` | `method`, `path`, `access: "write"`, optional `body` | Reviewed writer POST, PUT or PATCH |
| `raw_delete` | `method: "DELETE"`, `path`, `access: "write"`, optional `body` | Reviewed writer DELETE |

Body operands contain JSON text. Lists return one page with the provider's
next-page token when present. Use a separately granted `raw_read` with
`pageToken` in the relative Calendar path for the next page. Raw operations
use the fixed Calendar origin and reject override or credential query keys
and repeated query keys. A raw POST to `freeBusy` still needs writer review.

## Read a saved step

Save a definition like this one as `busy.json`.

```json
{
  "format": "noko-plan-2",
  "id": "calendar-busy",
  "entryStepId": "use",
  "nodes": [{
    "id": "busy",
    "kind": "native",
    "native": {
      "op": "calendar.free_busy",
      "version": 1,
      "account": "cr",
      "operands": {
        "body": "{\"timeMin\":\"2026-01-01T00:00:00Z\",\"timeMax\":\"2026-01-02T00:00:00Z\",\"items\":[{\"id\":\"primary\"}]}"
      }
    }
  }],
  "steps": [{"id": "use", "nodeId": "busy"}],
  "transitions": []
}
```

```sh
noko workflow register busy.json
noko workflow catalog show calendar-busy
noko workflow run --store "$store" --run-id 11 --catalog-snapshot "$token" \
  --authorize-launch --connector-grant calendar.free_busy@cr
noko workflow resume --store "$store" --run-id 11 \
  --authorize-launch --connector-grant calendar.free_busy@cr
```

Here `$store` is the absolute private run-store directory and `$token` is
the snapshot from `catalog show`. A successful read commits one complete
private JSON line. `noko session result 11 --store "$store"` reads that
result. Reopen uses the original compiled snapshot and the same grant.

## Review and apply a change

For an update, use a native object such as the following in a new registered
definition, with a writer account bound to `cw`.

```json
{"op":"calendar.update","version":1,"account":"cw","operands":{"calendar":"primary","id":"E","body":"{\"summary\":\"Planning\"}"}}
```

```sh
noko connector calendar update --account cw --grant update --plan \
  --snapshot "$token" --step use
noko workflow run --store "$store" --run-id 12 --catalog-snapshot "$token" \
  --authorize-launch --connector-grant calendar.update@cw \
  --connector-apply "$id" --connector-confirm "$digest"
noko workflow resume --store "$store" --run-id 12 \
  --authorize-launch --connector-grant calendar.update@cw \
  --connector-apply "$id" --connector-confirm "$digest"
noko connector calendar update --account cw --grant update --status "$id"
```

The review displays the target, selected event fields, body size, digests,
expiry, ID and confirmation. Use the reported ID and confirmation for
`$id` and `$digest`. The approval is tied to this account, sign-in, snapshot,
step and exact request. A create with a Meet request freezes the generated
request ID in the reviewed body. A saved mutation consumes its approval
once, and a new launch needs a fresh review after five minutes or a change
of sign-in. The local status command uses the original sign-in and does not
contact Google. `Accepted_Unread` means Google accepted the change but
there is no complete safe result. For `Unknown`, check the calendar before
authorizing another change. Resume follows the journal and does not repeat
an uncertain mutation.

The offline journey uses synthetic aliases, local TLS peers, isolated
catalog and run stores, and the shipping Calendar wire and retry code.
It is in `tests/productivitynative/calendar/journey.py`.
