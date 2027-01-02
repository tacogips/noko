# Native X media

Standalone upload sends one multipart request to `api.x.com` with a bearer
binding. The two append commands send one explicitly indexed segment. An
approval for one append applies to a single upload, conversation where
applicable, and segment index. Changing the file or correlation cannot open
a second action slot for that segment.

In an integrated CLI, preview an upload with a private regular file. Apply
with the same arguments and read grant, replacing `--plan` with
`--apply ID --confirm DIGEST`.

```sh
noko connector x upload_media --account writer --grant upload_media \
  --read-grant /private/media/photo.png \
  --arguments '{"filePath":"/private/media/photo.png","mediaCategory":"tweet_image","shared":false,"additionalOwners":[]}' \
  --select ok,payload,id,mediaKey --plan
```

For standalone append, supply `mediaId` and `segmentIndex`. Chat append
instead takes `id`, `conversationId`, `mediaHashKey` and `segmentIndex`.
Indices range from 0 through 9223372036854775807. Files must be nonempty
and at most 512 MiB, with room in the policy's request limit for multipart
framing. Select `ok,payload,id` on either append. The projection includes
native ID fields only when the provider returned checked values. Keep payload
output in private result storage.

For attached posts and DMs, supply ordered `attachments` and equally ordered
exact path grants. Images allow JPG, JPEG, PNG and WebP up to 5,000,000 bytes
each, with up to four images. A standalone GIF attachment allows
15,000,000 bytes. A single MP4, MOV or WebM allows 512,000,000 bytes. Optional
alt text is nonblank and at most 1,000 Unicode characters. Video disallows
alt text, and DM uploads skip metadata.

```sh
noko connector x create_post --account writer --grant create_post \
  --reader-account media-reader --reader-grant media.status \
  --related-grant media.initialize@writer --related-grant upload_media@writer \
  --related-grant append_media_upload@writer --related-grant finalize_media_upload@writer \
  --related-grant create_media_metadata@writer --read-grant /private/media/photo.png \
  --arguments '{"text":"Blue sky","attachments":[{"kind":"image","filePath":"/private/media/photo.png","altText":"Blue sky"}]}' \
  --select id,text --plan
```

The approval covers INIT, ordered APPEND regions, FINALIZE, any post metadata,
and one publication. While processing is pending, the only permitted
request is a bounded STATUS read for that verified upload ID. Status reports
the durable phase and acknowledged file bytes. On reopening, reconciliation
may confirm a disputed phase. It cannot send the suffix or resubmit a post.

## CLI and saved host

1. Call `media_input_paths(id, raw, input_paths, arena)` to validate literal
   coordinates and compare any supplied `--input` list. Require exact
   equality with the ordered read grants. For a direct invocation call
   `media_describe_file(ctx, main_access, rights, path, limit, arena)` after
   binding file rights and policy roots. The access is checked against the
   absolute path before opening. Saved callers supply their frozen
   `spec.File_Ref` values. Build the tagged arguments and attachments with
   `media_decode_arguments`, then check `media_operands_valid` before bind
   or dispatch. Use `media_policy_target` for 72–74 and the normal publication
   selector for posts and DMs. Expose `media_help` through registry help.
2. Bind the primary, exact writer phase rights and separate same-subject
   STATUS reader under the policy. Pass related bindings in
   `spec.rights_for` order. CLI syntax uses the dedicated reader flags for
   STATUS. Normalize them into the `Command.related` entry
   `{spec.secondary_right(.Media_Status), command.reader_account}`.
   Keep `media.initialize` limited to attachments. Require the additional
   `upload_media` grant even though INIT and APPEND each use their own
   narrower send right. Bind an upload-only OAuth1 audience for legacy
   posts. The auth owner verifies credentials, canonical actors, alias,
   generation, scopes, limits and the same principal across these bindings.
   Include the complete set of private grants and generations in the main
   access. Preserve the same main owner/action namespace across reapproval.
   The chat APPEND policy selector binds both upload and conversation.
3. Call `media_prepare(&state, &ctx, cmd, options, invocation.plan, preview, a)`
   at issue, saved identity binding and apply. Its return category is
   `.Complete` only when all pins and phase recipes are ready. Keep the
   owner, all immutable command and binding borrows, policy root FDs and
   effect context live through the foreground call. Defer
   `media_close(&state)` and surface a failed close without losing the
   durable status of a completed effect. The plan owns no separate resources.
   The command's absolute paths stay in the media commitment. Existing
   `soc.Plan.files` and snapshots use root-relative paths. During shared
   file authorization use `media_file_paths(&state, relative, &paths)` to
   match and reauthorize their absolute policy coordinates. The shared
   owner must support equal relative names under distinct policy roots by
   committing absolute identities alongside anchored relative coordinates.
4. Standalone uses the returned `soc.Plan` directly through `soc.issue`,
   existing clock custody, `soc.check_workflow_binding` and `soc.execute`.
   For both classes use the common approvals, status and cancellation.
   Render the actual length of `plan.phases` in preview. Publish
   `media_projected(&state)` only from the original live apply after durable
   final `.Complete` and a fresh output grant. A reopened result never
   substitutes for a saved host result. Use main plan access for status.

## Shared execution and writer calls

- For an attached plan returned by `media_prepare`, install the reviewed
  authenticated-prefix and processing callbacks before issue or apply.
  The v1 materializer is nil on this plan, so old shared execution refuses
  it before consuming approval. Wrap `media_materialize_prefix` with the
  shared callback's `plan.user` cast. Supply one verified complete
  `soc.Outcome` per earlier ordinal with its intent, evidence digest,
  correlation, cumulative acknowledgment and confirmed count. Never build
  this slice from arguments, caller output or unauthenticated records.
  On `.From_Predecessor`, use `media_phase` for exact grant and bounds
  and check the materialized wire digest. At phase admission, send and
  publication revalidate the main binding and the exact phase binding.
- Set `Media_Options.credential` to acquire/revalidate the indicated binding
  and return its lease secret or exact OAuth1 signature. The callback
  borrows the prepared wire by value. Keep the returned secret alive
  through the callback consumer's exchange and retire it in the host at
  the end of that phase. The media lane selects the restricted upload
  authority only for legacy post upload and metadata. It always passes the
  ordinary API authority to the final writer callback. Never allow a bearer
  on the upload audience.
- The writer supplies `publish_wire` and `match_write` through
  `Media_Options.publish` and `match_publish`. Lower ordered IDs into
  `media.media_ids` for posts, `attachments:[{media_id}]` for DMs and
  nested message attachments for a new group. The build callback is a pure
  encoder. During preflight it receives maximum-width synthetic numeric
  IDs only to size the request, with no credential or effect. During live
  materialization it receives only the IDs from this plan's verified INIT
  receipts. At match, projected bytes are cloned before scratch expires.
- Opt in only FINALIZE ordinals to the receipt-parented processing chain.
  Pass `media_status_recipe(&state, ordinal)` through the authenticated
  recipe/phase adapter. After a durable Pending receipt use
  `media_finalize_processing` on the matched reply for the first delay.
  `media_poll_wait` is foreground, observes cancellation and the original
  monotonic deadline. Charge durably under the original submission lock
  before each STATUS request and share the bound of `MEDIA_MAX_POLLS`
  across reopen. Use `media_status_wire` with the authenticated outcome
  and bound STATUS credential. Use `media_status_match` to observe
  Waiting, Failed or checked Effect; only the verified Effect with
  successfully synced resolution can advance the live cursor. Preserve
  the acknowledged prefix and increment confirmed exactly once.
- On reconcile, reconstruct the STATUS descriptor from the authenticated
  phase recipe, verified outcome and fresh binding. `Media_Status_Recipe`
  has no file or credential and allows checks after the original file has
  disappeared. Keep the shared parent's validation, deadline/generation
  checks, poll charge and no-suffix-on-reopen behavior. Exercise the
  receipt/resolution parent checks in the shared journal. The media tests
  below exercise phase wire decisions and matching, with separately
  constructed prefix fixtures for the attached callback boundary.

## Coordinator verification

With the coordinator's private `TMPDIR` and binary path under `.raven`:

```sh
odin check odin/connectors/x -no-entry-point -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access
odin check tests/socialnative/xmedia -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access
odin build tests/socialnative/xmedia -o:none -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access -out:"$verification_run/xmedia"
"$verification_run/xmedia"
python3 -B tests/socialnative/xmedia/probe.py --driver "$verification_run/xmedia"
```

The foreground native fixture checks exact partition and byte arithmetic,
anchored file grants and hard-link rejection, stale bytes, the physical
journal's before-wire interruption and duplicate claims, both attachment
wire variants, and status matching. The TLS fixture exercises one physical
POST and compares the exact multipart bytes, projection, reopened receipt
and call count. The coordinator also owns registered CLI/saved/GraphQL
cases, the physical pending-resolution cases, replay, safety and final
integration checks specified in the reviewed design.
