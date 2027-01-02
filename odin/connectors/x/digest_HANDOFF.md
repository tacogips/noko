# Native X digest

Digest is a local action. It takes one bounded JSON configuration and returns a
single selected payload or, for a nonempty persistence preview, an approval.
It never opens credentials or calls a provider or messaging service.

## Usage

Supply `--account xr --grant digest --select payload` for a configured local
alias. Supply the matching `--related-grant digest.ACTION@xr` for each call.
Use one JSON configuration on stdin or an inline
`--arguments '{"input":{...}}'` for small inputs. Use an explicitly granted,
pinned input when the host offers that form.

| Action | Input and result |
| --- | --- |
| `read-state` | Reads the approved private backing. Returns `previousState`, `sinceId`, the qualified username, and the fetch window. Defaults are 60 minutes and 50 posts. |
| `normalize-fetched-posts` | Takes the first cursor payload and first gateway payload in upstream order. Returns projected posts and page information. The fetched cursor includes out-of-window posts. |
| `validate-summary-output` | Takes the first normalized payload and first summary proposal. Resolves source IDs against the selected posts and rebuilds links, view totals, author counts and reply text. |
| `persist-state` | Takes the last object payload. Preview, then apply the exact approval for a nonempty numeric cursor. An empty cursor returns `persisted:false` at preview without creating an approval. |
| `no-digest-output` | Takes the last object payload and preserves its cursor, state file and persisted flag. Returns an empty reply and a false send suggestion. |

For example, after the host registers the lane, the following returns
`status:"no_digest"`, cursor `"42"`, and `persisted:true`.

```sh
noko connector x digest --account xr --grant digest \
  --related-grant digest.no-digest-output@xr --select payload \
  --arguments '{"input":{"operation":"no-digest-output","upstream":[{"output":{"payload":{"persisted":true,"maxFetchedPostId":"42"}}}]}}'
```

Put previous results under `upstream[].output.payload` in workflow order.
Optional `version` is the string `"1"`. Optional `nowIso` fixes the clock.
Optional `stepId` is echoed. Payloads carry `addon:"noko/x-digest"`. A send
suggestion is data for a downstream workflow. It confers no messaging authority.

For local state, include the exact absolute `--read-grant` for the backing.
Persistence also needs the same exact `--create-grant`. Choose `--plan`
before `--apply ID --confirm DIGEST`. Use the same input and grants for apply.
Status needs the exact persist right and backing read grant. The host
locates the private policy-selected target for that intent.

State settings resolve from `workflowInput`, then the top-level configuration,
then approved settings. The file default is `x-digest/state.json` under the
configured state root. For the SQLite backend use `"stateBackend":"kv"`.
Defaults are `kv` for `kvRoot`, `x-digest` for `stateStoreId` and `digest-state`
for `stateKey`. Supply `stateScope` or `workflowId`. The file limit is 1 MiB,
the SQLite image limit is 16 MiB, and the input and selected output limits
are each 8,000,000 bytes. All limits remain subject to owner policy.

## Host API

- `DIGEST_HELP` describes the input and effect. Register the single public row
  75 and use the action IDs 11–15 only in exact related rights.
- Use `parse_input` for bounded stdin and inline CLI commands. For a saved
  literal use the frozen `Command` and exact bytes. Call
  `digest_input(raw, arena)` and `digest_state_target(root_path, input,
  settings, arena)` to resolve the target and absolute grant before loading the
  corresponding private capability. A decoded plan borrows its raw numeric
  token text and allocator. Target strings borrow their inputs and the arena.
- Dispatch through `digest_run(ctx, cmd, raw, pin, out, allocator)` before
  entering the single-wire or OAuth paths. Its first result is the byte count.
  Convert `Outcome.category` with the host's normal exit mapping. Use the core
  approval format for a nonempty plan and pass the output bytes to the
  requested sink only when the outcome authorizes publication. The caller owns
  all output storage. The implementation frees its per-call temporary arena.
- Supply `Digest_Context` with an owner fingerprint, current generation,
  wall and monotonic clocks, deadline, current private capability and rooted
  descriptor. Pure transformations need dispatcher and action authorization.
  State paths need a capability for the exact action, alias, root, target and
  limits. The host must use one canonical anchored root for a backing and
  coordinate every writer through the digest lock. SQLite consumers of this
  backing use detached images through this boundary.
- The authorization callback checks the supplied primary and action right at
  each checkpoint. Treat `Digest_Check.path` as the exact absolute coordinate
  for its point. `Claim` and `Replace` require persistence authority and a fresh
  owner/generation check. `Status` and its `Receipt` point authorize recovery
  journal bookkeeping and syncing the already visible backing. Verify the
  launched run and action rights at each saved checkpoint. A callback never
  transfers a credential. Supply the intent journal key from private host
  storage. Record names are reserved under `.noko-x-digest-` in the state root.
- For a pinned input provide the anchored private input root and the
  `soceffects.file_identity` captured with the approved input. Use a relative
  path or the exact absolute path under that root in the frozen reference.
  The caller owns the private snapshot bytes and descriptors. The lane checks
  the read grant, hash, length and captured identity again. Install the
  authorization callback before any authorized pin inspection.
- Pass the saved preview and launch commitments in `Digest_Context`.
  `digest_workflow_approval` checks an unused approval at binding. Use the
  same frozen input and launch for dispatch. Use `digest_status` with a typed
  operand-free `.Status` command, the original ID, and the matching backing,
  owner generation and saved preview/launch when reopening. Status compares
  authenticated records and actual old/new image and inode evidence. It
  returns evidence only. Restore a saved result through the host's committed
  publication record.
- `digest_normalize_direct` is the historical explicit-window helper. It
  returns plain normalized payload bytes and uses u128 ordering. Workflow
  normalization uses the signed-64 ceiling.

## Offline replay

Use `digest_replay_apply` with an observer and the same typed command,
approval and private backing used by `digest_run`. Arrange trace inputs
independently of the expected Quint state. Map claim/stage/replace/sync to
the real checkpoints. The observer returning true interrupts the call
with zero output. Use a fresh `digest_status` for reopen and an independent
read-state action to inspect the actual file or KV row. To exercise a lost
rename for an initially absent backing, remove the fixture's successor leaf
after the replace cut and then reopen. For a previously existing backing,
preserve the original inode in the fixture when arranging an old image.
Observe publication separately from the journal receipt. The coordinator
owns the formal driver, generated traces, and integrated CLI/saved gates.
