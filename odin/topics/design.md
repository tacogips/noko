# odin/topics: topic policy authority (R5, surface S5)

One instance has one human-facing MainBot. A topic partitions policy and
timeline under that MainBot. It is not an actor, a bot or a provider account.
The old actor-per-bot design is superseded. This gate records decisions only:
it executes nothing and holds no provider, network, scheduler or system clock.

**Not yet integrated.** Riela and CLI dispatch do not call this package. Nothing
here claims they enforce topic policy; that is the later integration pass.
An admission receipt is historical evidence, never a live grant.

## Packages

* `odin/topics` is pure. It imports core and `odin/workboard` (identifiers and
  `text_valid`), never `odin/workboard/store`. `State` is created with
  `state_new` (the only allocation) and every operation runs in constant memory.
* `odin/topics/store` is the private Darwin store and the byte codec. It imports
  the pure package. Every call takes a caller-owned private 0700 directory
  descriptor, a bot and an allocator, and owns no global path or environment.
* Replay, Quint model and Lean proof sit beside the package. Tests are in
  `tests/topics`, with the gate `tests/topics/check.py` run by `verify:topics`.

## Identity and types

Every topic field is `workboard.Topic_ID`. Every incoming or decoded ID, nested
key and cursor goes through `workboard.topic_valid` before any slice, index or
comparison, so forged lengths, bad prefixes and nonzero unused inline bytes are
refused (`Invalid_Topic`, or `Corrupt` in an image). Titles are at most 256
bytes and pass `text_valid`; bytes are stored inline and returned exactly
(Japanese titles round-trip across reopen). Identity never derives from a title.
`MainBot_ID`, `Request_ID`, `Revision`, `Order_Version`, `Sequence` and `Tick`
are distinct `u64`; wrong mixes fail to compile (negative tests).

## Adopting an existing board

Topic policy lives in separate storage, not in workboard task storage. A host
that already has a registered board reads the board's MainBot identity and then
explicitly calls create with that `MainBot_ID` and a chosen title for each topic
to bring under policy. Nothing is registered by a read, by `get`/`list`/`history`
on an empty directory (they return Missing or an empty list and create no file),
or by moving a card. The board is never rewritten, no anchor is created, titles
are not synchronized and no task is migrated. Missing policy denies admission.
The first create binds the instance to its nonzero MainBot forever; any other id
gets `Wrong_Bot`.

## Behavior

* Up to 32 topics (archives included), listed pinned first then in explicit
  order. Create appends unpinned, Active, revision 1. Duplicate ids or titles
  are refused. Rename changes the title only.
* Every edit carries the exact `(bot, topic, revision)` key observed from get or
  list and must match the separately given target (`Scope_Mismatch` otherwise).
  A stale revision is `Stale` and wins over lifecycle checks. Each accepted edit
  raises that topic's revision by one; revisions stop at `max(u64)-1024`
  (`Overflow`). Denials change no bytes.
* Reorder moves to a final zero-based index inside the pin group; pin and unpin
  append to the destination group; others keep relative order. Create, reorder,
  pin and unpin require the current `Order_Version` and advance it (`Stale_Order`).
* Lifecycle: Active to Paused, Snoozed, Settled or Archived; Paused and Snoozed
  resume to Active; Settled and Archived topics accept only archive (settled) or
  nothing (archived). Snooze takes a caller `now` and `until` (ticks 0..2^63-1)
  with `0 < until-now <= 86400` (`Bad_Deadline`), and a clock sample earlier than
  the topic's last committed timed edit is `Clock_Regressed`.
* Work resumes from Paused immediately, and from Snoozed only when
  `now >= deadline`: `deadline-1` is `Not_Due`, equal and later succeed. Expiry
  alone never changes state and never permits admission; only the explicit resume
  edit does. Launch is forbidden unless the topic is Active at the exact revision.
* Admission checks scope, presence, revision and Active in that order, then the
  instance-wide receipt table (1024, never evicted, `Admission_Full` for fresh
  requests only). The same request id and binding returns success with
  `fresh = false`; another binding is `Conflict`. A fresh request writes one
  receipt and one history event without changing the topic revision. Any later
  policy edit revokes earlier receipts permanently, even after resume.
* History keeps the last 32 events per topic, each with sequence, kind, resulting
  revision and an operation argument. Reads take `(bot, topic, after)` and a limit
  of 1..32, return strictly later events and the last delivered cursor (unchanged
  when empty), and reject a wrong scope, a future cursor or an expired cursor
  (`oldest` is reported for restart). Topics never see each other's events.

## Storage

One little-endian image `topics.img` (header: magic `NKTP0001`, version 1,
payload length, FNV-1a checksum; at most 1 MiB, checked before allocation) and
one reserved stage `topics.stage`. Each call opens its own descriptor, verifies
the directory (owner, mode 0700, no ACL) and takes a nonblocking directory
`flock`: shared for reads, exclusive for writes through acknowledgement. Busy
returns immediately. The image is reloaded and fully validated under the lock
(canonical ids, uniqueness, order, lifecycle, contiguous histories, receipt
consistency, exact EOF). Files must be same-device single-link regular 0600 files
opened without following links.

A writer decides with the pure package, encodes and validates the candidate, only
then discards a validated private orphan stage, creates the stage exclusively,
writes, syncs and full-syncs it, renames it atomically, syncs the directory and
full-syncs the file. A failure before the rename keeps the old image and discards
the writer's own stage. A failure after it returns `Indeterminate`, never a
grant; reopening reconciles by exact receipt, and a repeat of an already
recorded request is confirmed only after renewed durability barriers. Readers
never repair or clean anything. Typed reasons separate Invalid, Missing, Stale,
lifecycle denials, Limit, Busy, Unsafe, Unsupported, Corrupt, Out_Of_Memory, IO
and Indeterminate. Scratch is one `State` (about 150 KB), one image buffer
(under 1 MiB) and nothing else; scans are bounded by the 32 and 1024 caps.

## Evidence

Run `mise run --jobs 1 verify:packages` then `mise run --jobs 1 verify:topics`
through the coordinator. The gate runs, with complete logs, paths and exit
statuses kept under `.raven`:

* dependency checks on pure, store, consumer, worker and replay;
* Raven Lean (`proofs/Topics.lean`): revision increments, stale preservation,
  exact authority, revocation, stable reorder permutation, snooze bound and the
  resume boundary, with no holes or axioms;
* Raven Quint check, named witnesses and 21 seeded random traces
  (including seed 5162887) of `model.qnt`, replayed through the real store from
  init and every input, comparing reasons, full projections, receipts and cursor
  pages, with pristine pass, then stale bypass, reversed order and history leak
  controls failing at `status`, `cur.order` and `cur.ev1`, then clean pass;
* unit tests in debug and speed with bad memory fatal, plus seeded unit-level
  failures for the same three defects;
* an independent two-topic consumer in debug and speed with a tracking allocator,
  allocation failure at every site, deadline -1/equal/+1, byte-compared
  directories on reads and denials, and every publication cut;
* process tests: pause before admit (zero receipts), admit before pause (one
  revoked receipt), concurrent races, duplicate-request race, Busy, kills before
  and after the rename, lost replies, unsafe modes, links and stages,
  corruption, truncation, forged ids and lengths, unsupported version, partial
  stage.

## Gaps

* Authored without a local compile or test run in the producing session; the
  verifier's results are the evidence of record.
* Trusted local storage and honored barriers are assumed; a hostile owner that
  rolls back files is out of scope. Single-host flock only.
* Receipt lookup needs the exact binding; there is no listing of receipts.
* The model has two topics, two requests and short histories; 32-event rollover
  and the 1024 receipt cap are covered by unit tests, not the model.
* Integration with Riela and CLI dispatch, a live dispatch authority check and
  any aggregate `test` dependency belong to the integration pass.
