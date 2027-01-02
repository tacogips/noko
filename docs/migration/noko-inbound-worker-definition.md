# Register a chat reply worker

Use a complete JSON file with one inline `noko/chat-reply-worker` node. For
example, save this as `chat-test.json` in the catalog's project directory.

```json
{
  "id": "chat-test",
  "nodes": [
    {
      "id": "reply",
      "kind": "plugin",
      "pluginId": "noko/chat-reply-worker",
      "version": "1",
      "config": { "textTemplate": "Synthetic reply" }
    }
  ],
  "steps": [{ "id": "reply", "nodeId": "reply" }]
}
```

```sh
noko workflow register chat-test.json --output json
noko workflow catalog inspect chat-test
noko workflow catalog show chat-test
noko workflow catalog export chat-test
```

Use `noko workflow register - --output json` for standard input. Use
`--id ID` to change the root ID, or `--overwrite` to append a new revision.
The public workflow registry accepts the same JSON definition through its
register operation. The displayed workflow digest is the SHA-256 of the exact
registered bytes, including whitespace and any root ID change. Catalog detail
also shows the fixed worker instance digest and the numeric topology.

## Data-fed replies

A definition can put `noko/json-compose`, `noko/array-select`,
`noko/array-batch` or `noko/json-transform` steps before the reply. These
data nodes require version `"1"`. The reply node also accepts an omitted
version. A compose payload such as `{"replyText":"{{message}}"}` takes the
current step input's `message` field and can feed the following reply.

```json
{
  "id": "chat-compose",
  "nodes": [
    {
      "id": "prepare",
      "kind": "plugin",
      "pluginId": "noko/json-compose",
      "version": "1",
      "config": { "payload": { "replyText": "{{message}}" } }
    },
    {
      "id": "reply",
      "kind": "plugin",
      "pluginId": "noko/chat-reply-worker",
      "config": { "textTemplate": "{{input.replyText}}" }
    }
  ],
  "steps": [
    { "id": "start", "nodeId": "prepare" },
    { "id": "end", "nodeId": "reply" }
  ],
  "transitions": [{ "fromStepId": "start", "toStepId": "end" }]
}
```

The first step is the entry. Each step may have one direct successor, declared
once in the root transitions or in the step's `transitions` array as
`{"toStepId":"end"}`. The path from entry must reach exactly one reply step
and end there. All declared nodes and steps are checked, including unused ones.
A worker definition takes no catalog parameters or dependency permissions.
Use a single file and inline nodes. The schema has no `format`, bundle assets,
conditional transitions, loops, external calls or agent steps.

In `textTemplate`, paths such as `{{input.replyText}}` and
`{{inbox.latest.output.payload.replyText}}` refer to the terminal step input.
A blank render looks for the first nonblank string in `replyText`, `text`,
`payload.replyText` and `payload.text`, in that order. The text limit is
4,096 UTF-8 bytes and the live platform may impose a lower limit.

## Revisions and execution authority

Registration, inspection, export and restore are catalog operations. A send
requires an admitted live chat event and an exact reply grant for the active
user workflow's origin, sequence and source digest. Generic workflow and task
runs refuse the worker. A restore preserves the target's bytes and digests and
creates a new sequence, so a grant for the previous sequence cannot be reused.
A selected workflow stays pinned until the serve owner drains it.
