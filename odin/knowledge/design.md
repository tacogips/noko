# odin/knowledge

R5 knowledge domain and storage slice: bounded, versioned notes with library and notebook
scopes, provenance, tags, directed links, content-addressed attachments, a change feed with
durable tombstones, and a private Darwin file store. The reviewed design is
`impl-plans/noko-knowledge/design.md`. Historical behavior comes from the Rust revision
`a5e62e1` (`noko-knowledge` model, notes, attachments, changes, tags and `cli_knowledge`).
This store is independently authoritative; a later slice projects it into Hako as a
rebuildable index. There is no fallback index, database, network, Rust shim or compatibility
layer here.

## Packages

| Package | Role |
| --- | --- |
| `odin/knowledge` | Pure typed domain: `Note_ID`, `Revision`, `Version`, `Cursor`, `Content_ID`, grants, commands, validation, candidate transitions and authorized queries. No filesystem, environment, clock or foreign import. Hashing uses Odin `core:crypto/sha2`. |
| `odin/knowledge/store` | Darwin descriptors, image codec (magic, lengths, SHA-256 trailer), locking, content-addressed objects, publication, and the read and write entry points. Raw state and descriptor helpers are private. |
| `odin/knowledge/replay` | Quint trace replay against real stores (fresh handles for every comparison). |
| `tests/knowledge/consumer` | Separate package using only the public API on real private directories. |
| `tests/knowledge/negative` | Wrong-identifier compile failures with a typed companion. |

Gate: `mise run --jobs 1 verify:packages`, then `mise run --jobs 1 verify:knowledge`
(`tests/knowledge/check.py`). Complete logs and a manifest land under `.raven/knowledge-check.*`.

## Contract as implemented

- **Authority.** Every call takes a fresh `Grant` (actor, operation set, exact scopes). An empty
  grant denies. A scope is library, notebook and optional topic; a nil topic matches only
  topicless notes. A note outside the grant's read scope is reported as `Missing`, so neither
  the note nor a link endpoint is revealed. The change feed and tombstones need the separate
  `indexing` flag.
- **Metadata versus content.** `list`, `detail` and `outgoing` return metadata only.
  `read_markdown` and `read_attachment` need `Read_Content`, the live note and its current
  revision; a digest alone grants nothing.
- **Text.** Names and tags are clean UTF-8, no NUL, nonblank, at most 256 bytes. Markdown is at
  most 16 MiB before and after redaction of synthetic `sk-` tokens (`sk-` at a token boundary
  plus at least eight token characters becomes `[REDACTED]`). The title is the first `# ` line,
  else the first nonempty line, capped at 200 bytes on a rune boundary. The lookup slug
  lowercases and collapses punctuation runs to one hyphen; letters of any script, including
  Japanese, survive. Slug classification of non-ASCII punctuation uses explicit Unicode ranges
  (general punctuation, symbols, CJK punctuation, fullwidth punctuation) rather than a full
  Unicode property table.
- **Markers.** Chat-log markers in custom classes, category tags and topics are refused
  including case, separator and whitespace aliases (`chat-log`, `ChatLog`, `chat_log`,
  `CHAT LOG`, no-break space). Regular commands cannot create `Chat_Log` notes, set
  `read_only`, or touch System, read-only or ChatLog material (edit, delete, attach, outgoing
  links). The only way to create immutable material is `ingest` with a `System_Grant`.
- **Provenance.** Create derives `User` or `AI` from the actor; edits preserve it; an AI actor
  cannot mutate User notes.
- **Version logic.** `apply` checks the expected store version first, then the target revision
  exactly (also for duplicates), and uses checked u64 successors. An effective command advances
  the store version and the target's revision once. Rejections and exact duplicate links or
  bindings change nothing. IDs are caller-supplied, nonzero, and never reused after deletion.
- **Edges and deletion.** Edges are ordered `(source, destination, kind)` triples. Delete removes
  incident edges and bindings atomically, emits their removals and a permanent tombstone
  carrying the note's scope and successor revision.
- **Feed.** Typed changes with a gapless sequence, version, kind, operation, note, peer,
  revision and digest; container registrations are rows too. `changes_since` returns strictly
  greater sequences, a cursor at the last row, or the request cursor when empty.
- **Bounds.** 64 tags, 4096 IDs including tombstones, 4096 edges, 4096 bindings, 4096
  containers, 65536 changes, 100 per page, 32 MiB per attachment, 64 MiB image. The whole
  transaction is preflighted; exhaustion refuses without dropping history.
- **Attachments.** Bytes are hashed with SHA-256, written to a private stage, synced and
  installed without replacement (`renameatx_np` with `RENAME_EXCL`) under `objects/<hex>`,
  with the directory synced, before the image that references them is published. An existing
  object is reused only after exact verification; a mismatch is `Object_Conflict` and is never
  overwritten. The binding (digest, length, media type) is bound to the checked note in its
  successor revision. Every read that exposes a referenced note or its bytes verifies existence,
  length and digest first.
- **Publication.** Writers hold an exclusive directory lock, reload the current image, run the
  pure domain, prepare the complete candidate image and publish through an exclusive stage, file
  and directory syncs and an atomic rename. A failure before the rename leaves the old image (possibly with an
  unreferenced object) and removes the image stage while its name still holds it as a private
  single link. Stage names carry the process id and a process-wide ticket, so a stage left by a
  dead process does not block later writers, and no unknown name is removed. A failure after it returns `Indeterminate` with no receipt; that handle
  refuses writes until reopened or re-snapshotted, and a reopened handle sees the durable
  result.
- **Ownership.** `open` takes a live private (0700, owner, no ACL) directory descriptor,
  opens its own descriptor, and never closes the caller's. Files must be 0600 single-link
  regular files on the same device. No `HOME`, path or symlink fallback, and no mode repair.
- **Ownership of returned data.** Every result owns storage from the caller's allocator, valid
  after the store is closed, released with `page_release`, `summary_release`,
  `change_page_release`, `tombstone_release`, `binding_row_release` or
  `store.attachment_release`.

## Evidence map

| Behavior | Implementation | Evidence |
| --- | --- | --- |
| Distinct IDs, bounds, checked arithmetic | `types.odin`, `state.odin` `succ` | unit `checked_arithmetic_refuses_overflow`, `bounds_at_and_beyond_the_limit`, `tests/knowledge/negative`, Lean `succ_*` |
| Title, redaction, UTF-8, slug | `text.odin` | unit `title_and_redaction`, `list_filters_paging_and_slugs` |
| Reserved markers, tags | `text.odin` | unit `reserved_markers_and_aliases_are_refused`, `tags_are_sorted_unique_and_bounded`, consumer `case_policy` |
| Authority and scope exactness | `apply.odin`, `query.odin` | unit `authorization_is_exact_and_hides_out_of_scope`, consumer `case_policy` |
| Immutable material, ownership | `apply.odin` | unit `immutable_material_and_ownership` |
| Links, attachments, deletion | `apply.odin` | unit `links_attachments_and_deletion`, consumer `case_roundtrip`, Quint `link_run`, `dedupe_run`, `delete_run` |
| Change cursor pages | `query.odin` | unit `change_pages_concatenate`, consumer `case_roundtrip` |
| Stale version and revision | `apply.odin` | unit `stale_version_wins_and_changes_nothing`, `stale_revision_rejects`, consumer `case_stale_writers` (thread race), Lean `stale_no_receipt`, Quint `stale_run`, `revision_run` |
| Publication cuts and recovery | `store_darwin.odin` | consumer `case_faults` (13 attachment cuts, 7 image cuts), Quint `orphan_run`, `object_fault_run`, `indeterminate_run`, `attach_indeterminate_run`, Lean `every_cut_safe`, `premature_publication_unsafe` |
| Unsafe files and damage | `store_darwin.odin`, `codec.odin` | consumer `case_unsafe` (mode, symlinks, hard links, flipped bytes, truncation, trailing bytes, missing, short and substituted objects, descriptor reuse) |
| Allocation failure, leaks, bad frees | every procedure takes the caller allocator | consumer `case_allocation_failure` and the tracking allocator in debug and speed builds; unit runs with `ODIN_TEST_FAIL_ON_BAD_MEMORY` |

## Model and negative controls

`model.qnt` has two notes, two digests, one link per source, stale versions, duplicate and
deduplicated attachments, three fault classes, deletion with tombstones and reopen, with named
`_run` witnesses for every rejection kind. `replay/main.odin` drives real stores from the
trace inputs only and compares status, version, revisions, bindings, edges, physical objects
and the whole feed through fresh handles, then compares contents, attachment bytes, ordering
(also through the existing handle) and size-one cursor pages against what the replay itself
sent.

Seeded defects are compile-time (`KNOWLEDGE_MUTANT`, empty in production): `stale_bypass`,
`stale_revision` and `early_publish` (the image is published before the object is installed).
`check.py` requires the clean baseline to pass, each mutant to fail its unit test or the
consumer and its specific replay comparison, shrinks the failing trace, requires the
minimized trace to fail the mutant and pass the clean build, and finally requires restored
production to pass all traces again.

## Delivery status

Written in this pass: the pure domain, the store, the codec, unit tests, the consumer, the
Quint model, the Lean proof, the replay, negative compile tests, `tests/knowledge/check.py`
and the `verify:knowledge` task. The authoring sandbox could not run `odin`, `mise`, Lean or
Quint, so **nothing has been compiled or executed by the author**. The compile, test, proof,
replay and negative-control results are pending the independent verify node, and the
recorded exit statuses and log paths belong to that gate's output, not to this file. Expect
the first run to surface compile or proof corrections.

## Remaining gaps and follow-ups

- CLI, file import and export, TTY rendering and root help (no command was added).
- Hako projection of the change feed as a rebuildable index, including its use of tombstones.
- Research and chat sourcing that produces ChatLog material, and distillation and promotion
  of ChatLog notes into knowledge.
- Caller-supplied identifiers: ID allocation policy (for example UUIDs) belongs to the
  command layer.
- Attachment objects are immutable and never garbage-collected; orphans left by interrupted
  publications are reused by exact content ID but not reclaimed.
- Content verification hashes whole objects per read; streaming reads and a verification
  cache are future work.
- The Quint model covers two notes and two digests; larger bounds are exercised only by unit
  tests and the consumer.
