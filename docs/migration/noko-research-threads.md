# Native research threads

Revised design. All gates are open. Require explicit approval from read-only design review before implementation.

## Command contract

At `a5e62e1aa6e2420f1a24de437dcba95ebf516340`, use `src/commands/research.rs` for parsing and streams, `src/composition/bots.rs` for topic choice and receipts, and the orchestrator's `research/{thread,rag,promote}.rs` for effects. Preserve these CLI bindings.

| Operation | Tail after exact `research` | Allowed pairs |
| --- | --- | --- |
| `Cli.research.invoke` | QUESTION | `--topic SLUG` `--thread REF` `--output FORMAT` |
| `Cli.research.ask` | `ask` QUESTION | Same three pairs |
| `Cli.research.show` | `show` REF | `--output FORMAT` |
| `Cli.research.close` | `close` REF | None |
| `Cli.research.promote` | `promote` REF | Required `--title TITLE` |

Only those four exact verbs consume the first word. Any other word starts an implicit question. Consume one argument before flags. Reject a missing or dash-leading argument. Accept pairs in any order, once each. A value may start with one dash. A double dash starts another flag and cannot supply a value. Reject extra words, equals forms and unknown flags. Preserve parser order and diagnostics.

```text
missing research argument
invalid argument: ARG
invalid flag: ARG
missing value for FLAG
promote requires --title
invalid output format
```

Usage exits 2 before reading the host binding, opening stores or dispatching. Domain and execution errors exit 1 with redacted stderr and no success payload. Success exits 0 after checked writes. A broken pipe fails even after commit. Default to `text`. Both `json` and `jsonl` print one compact object and newline on stdout, with no text banner.

* Ask prints markdown on stdout and `Thread: REF` on stderr. The object has `thread_ref`, `answer_markdown`, `citations` and `drone_refs`. Both arrays remain present when empty.
* Show prints ordered `Role: text` lines. Its object has `thread_ref`, `topic`, `status`, RFC3339 `created_at`, nullable `closed_at` and `turns`. Each turn has numeric `seq`, `role`, `text`, string array `cited_doc_keys` and nullable `drone_id`. Preserve `Open`, `Closed`, `Failed`, `User`, `Bot` and `DroneRef`.
* Close prints the receipt's `note_id`. Promote prints `work_item_id`. Each is a single ID line. Encode native note and task IDs as strings at the receipt boundary. Pass the task ID unchanged to native work show. Do not invent historical UUIDs for native counters.

## Owners and authority

Add one import and one additive exact `args[1] == "research"` branch guarded by length in `odin/cmd/noko/main.odin`. Pass the tail to `researchcli.process_main`. Preserve every existing line, fallback, operation ID, discovery entry, catalog, proof and pin.

* `odin/research` owns typed commands, validation, pure transition decisions and the promotion recovery decision. Reuse workboard topic IDs. Keep CLI, files, SQL, provider and test dependencies out.
* `odin/research/store` owns thread persistence, intents, links, hand-backs and receipts in its own database file under the bound research directory. Link Hako's pinned SQLite archive and follow the locking and open checks of `memory/store`. Never export database handles. A single `memory/store` value caps at 65536 bytes and cannot hold a full conversation, so do not use it for threads. Use bound statements and checked schema versions. No Turso, system SQLite or shadow board. Before the first statement it compares the file SQLite holds with the pinned one through `odin/sqlitefile`, which the routine store shares. That package reads the pinned unix VFS layout and is a recorded Gekko gap.
* `odin/researchcli` owns host binding, parsing, rendering, retrieval and foreground composition in separate files. Use public topic policy, `knowledge/store`, `workboard/store`, `vendor/hako/search` and adapter calls. Recheck identity and topic policy at publication. Never infer authority from a slug, card, request or fixture.
* `odin/workboard`, `odin/knowledge`, `odin/topics`, `odin/retrieval` and `odin/searchcli` stay unchanged. No codec, proof or schema of theirs changes.

Borrow argv and callbacks through return. Copy retained bytes before advancing statements or releasing adapter results. Return owned snapshots with caller allocator and matching release. Unwind partial allocations, statements, transactions, locks, descriptors and owned workers on every exit. Compute remaining lengths in an int local before conversion to size_t.

## Host binding

The binding is process environment set by the host. It is never a CLI flag or a request field. There are no `_FD` variants, defaults, fallbacks or home lookups. Variables of other commands never substitute.

| Name | Value | ask | show | close | promote |
| --- | --- | --- | --- | --- | --- |
| `NOKO_RESEARCH_MAINBOT` | Owner, canonical decimal u64, nonzero | Yes | Yes | Yes | Yes |
| `NOKO_RESEARCH_STORE` | Research database directory | Yes | Yes | Yes | Yes |
| `NOKO_RESEARCH_WRITE` | Exactly `1`, the write grant | Yes | No | Yes | Yes |
| `NOKO_RESEARCH_TOPICS` | Topic policy directory | Yes | No | No | No |
| `NOKO_RESEARCH_KNOWLEDGE` | Knowledge store directory | Yes | No | Yes | Yes |
| `NOKO_RESEARCH_BOARD` | Workboard directory | Yes | No | No | Yes |
| `NOKO_RESEARCH_LIBRARY` | Knowledge library name for retrieval | Yes | No | No | No |
| `NOKO_RESEARCH_NOTEBOOK` | Knowledge notebook name for retrieval | Yes | No | No | No |
| `NOKO_RESEARCH_AGENT` | Absolute Claude launcher file | Yes | No | No | No |
| `NOKO_RESEARCH_AGENT_CWD` | Agent working directory | Yes | No | No | No |
| `NOKO_RESEARCH_AGENT_HOME` | Agent HOME and TMPDIR directory | Yes | No | No | No |

A command reads only the names marked Yes. Validate all of them before opening any store.

* A directory is an absolute path of at most 4096 bytes with no empty, `.` or `..` part. Walk it from `/` with no-follow opens. Every ancestor belongs to root or the effective user and has no group or other write bit. The final directory belongs to the effective user with mode 0700. This matches the `catalog_directory` rule in `odin/cmd/noko/catalog_darwin.odin`. Each store also applies its own checks.
* All bound directories have pairwise different device and inode. The launcher is an absolute regular executable file outside all of them, with no symlink and no group or other write bit.
* The child environment is exactly `HOME` and `TMPDIR` from `NOKO_RESEARCH_AGENT_HOME` and `PATH=/usr/bin:/bin`. Nothing else is inherited.
* Any missing, empty, malformed, unsafe or aliased value exits 1 with `research host binding unavailable`. Nothing is created or written and no agent starts. Show of an absent database reports `research thread not found` and creates nothing.

The owner is the MainBot ID. It keys every research row, query, join, intent and receipt. Topic policy calls pass it, so a topic directory bound to another MainBot refuses. Rows of another owner behave as absent. Knowledge and workboard stores carry no owner, so their bound directory is the boundary. Every intent records the device and inode of the directory it publishes to. A retry under a different directory refuses with `research host binding unavailable`.

## Decisions and durable effects

1. Parse a distinct UUID ThreadRef, including older UUID versions. Generate fresh UUIDv7 references. Report `invalid ThreadRef` or `research thread not found` as appropriate. Normalize a bare slug once to `topic:SLUG`. Choose explicit topic, else stored topic, else `topic:general` for a new question. Never retarget a continuation. Show uses one read snapshot without creating data or starting a host.
2. Admit continuation only for the same owner and topic, Open, unarchived, with no conflicting pending intent. Return `thread is closed or belongs to another topic` on topic or writability conflict. Validate before agent work and compare the same revision again in the write transaction. Never hold a writer across a turn.
3. Build sources by the retrieval contract below. Run the existing Miko-backed adapter on the `.Claude_Code` route with model `claude-sonnet-5-6`, medium effort, `Deny_All` and `NoTools`. Require a completed structured turn with `answer_markdown`, `cited_doc_keys`, `needs_research_drone` and `research_plan`. Reject missing, malformed or blank final answers and keys outside the supplied sources. Preserve citation order. No direct provider calls or production fixture replies.
4. Commit new metadata, turns and Done receipt together. Append at checked max sequence plus one from zero under a unique owner, thread and sequence key. Reject signed SQLite overflow. Redact text and citation keys before storage. Reject text above 65536 bytes after redaction. Append User then Bot unless the last non-DroneRef turn is the same pending redacted User question. Then append only Bot. A repeated answered question is new work. Require a typed drone ID and valid output reference for DroneRef. Reject corrupt roles, sequences, JSON and IDs on read. The single archive note of a thread is bounded by the knowledge limit of 16 MiB: header, every turn and every artifact line, sized inside the write transaction of the writer's revision. An append that would pass it fails with `research thread is full` and writes nothing. A thread already over the bound stays readable and takes no more turns. Unless it is already archived, its close and fresh promotion fail with `research thread is full` before a transcript is built: they change no domain data and settle only their own receipt as Failed. Redaction never grows the text, so this bounds the prepared note too.
5. Close freezes one ordered immutable transcript with topic, thread and linked artifact references. It records the note, Closed status, first close time and one durable hook intent. Retry returns the same note without changing time or repeating the hook. Preserve history. An archived Open thread also refuses append. Closing it reuses the note. Preserve the Failed overlay and refuse new turns.
6. Promote validates the title with the workboard text rule. It requires `topic_lookup` to return `Anchored` for the thread topic before any effect. Otherwise it fails with `topic has no board item`. Historical promotion archived first. Preflight intentionally avoids that side effect on refusal. Reuse the archive even after close. Promotion alone leaves status unchanged. Create one Backlog Task under the topic anchor and record the note link in the research store. Queue one durable hand-back keyed by `research-promote:THREAD:TASK` with `[board:TASK] TITLE`, topic, Auto placement and detach false. A promotion receipt proves publication, linkage and durable enqueue. It makes no claim of downstream execution.

## Retrieval contract

`odin/retrieval` indexes only tasks and comments, so it is not used. `odin/searchcli` excludes chat logs and returns only short snippets, so it is not used either. `odin/researchcli` builds one in-memory Hako index with `vendor/hako/search`.

* The allowed topics are the chosen topic and `topic:general`. Each must pass the owner's topic policy. A missing or refused chosen topic refuses the ask. A missing or refused `topic:general` only drops that source. Apply the same check to the chosen topic when it is `topic:general`.
* Knowledge notes come from `knowledge/store` list and read calls. The grant holds `.List`, `.Read` and `.Read_Content` for exact scopes only. These are the bound library and notebook, and the `research` library with its `chat-log` notebook, each for each allowed topic. Topicless notes are excluded. Both `Knowledge` and `Chat_Log` categories are included.
* Board rows are the titles of workboard tasks of kind `Task` whose `topic` is allowed. Anchors, folders, projects and comments are excluded.
* The document key is `note:` or `item:` followed by the native u64 as exactly 20 zero-padded decimal digits. This is the `noko search` format. An example is `item:00000000000000000012`. Cited keys store this text. No UUID form is produced.
* Query the question with `relaxed = true` and limit 20. Before using each hit, parse its key, read the source again from the captured snapshot and check its topic is allowed. Drop any hit that fails.
* Snippet text is the redacted note markdown or task title. The total is at most 32 KiB, cut at a UTF-8 boundary. No hit means an empty source list, so any citation is rejected.

## Archive and promotion recovery

SQLite cannot roll back a knowledge publication or a workboard image rename. Each external publication follows an intent committed in the research store. A pending close or promote intent refuses new turns on that thread. Never hold a research writer transaction across an external call. Every retry reads the target store again before it publishes. Intent creation and completion are serialized by owner and thread. Prevalidate all effects before the first intent.

The archive intent holds owner, thread, topic, note ID, knowledge directory identity and the transcript digest. The note ID is one past the highest live or tombstoned ID. Publish with `knowledge/store.ingest` under a trusted `System_Grant` as `Chat_Log` in library `research` and notebook `chat-log` at the observed version. The transcript is derived only from the frozen turns and names the ThreadRef. On retry, read that ID.

* A note with the same category, place, topic and prepared markdown is this publication. Record it.
* No note and no tombstone with that ID means unpublished. Publish.
* Any other content under that ID belongs to another writer. Choose a new ID in a replacement intent.
* A tombstone under that ID is an unknown outcome. Fail closed with `research archive outcome is indeterminate`.

`odin/workboard` has no note link and gains none. The research store owns the link. The promote intent is keyed by owner, thread and title. It holds note ID, board directory identity, anchor parent, expected board version V and planned task ID N from `next_task`. Publish with `workboard/store.apply` at version V. A `Stale_Version` reply means nothing was applied, so replace the intent from a fresh snapshot. After an interruption or uncertain reply, read a snapshot and apply the first matching rule.

| Snapshot | Decision |
| --- | --- |
| Version equals V | Not applied. Apply at V |
| Version is below V | Corrupt or replaced store. Fail closed |
| Task N is absent | Not applied. Replace the intent |
| Task N has `edit_version` V+1, revision 0 and the intended topic, `Task` kind, primary parent and title | Applied. Adopt N |
| Task N has `edit_version` V+1, revision 0 and any other content | Another writer made that version. Replace the intent |
| Task N exists in any other state | Unknown origin. Fail with `research promotion outcome is indeterminate`. Keep the intent. Create nothing |

Tasks are never deleted and IDs only increase, so an absent N proves the create did not apply. A title search never decides recovery. One residual limit remains. Another local writer could create an identical task at version V after this process stopped before its apply. That card has the planned ID, parent, topic and title, so it is adopted and no duplicate appears. An indeterminate intent has no automatic repair and is a documented gap.

After the card is known, one research transaction records the link, the hand-back and the Done receipt. A repeat with the same owner, thread and title returns the recorded task ID, even after the card was edited. It makes no second card or hand-back. The same title alone never links an unrelated card. Different titles may create different tasks.

`odin/research/store` exposes a public read of the recorded owner, thread, title, note ID, task ID and hand-back for independent verification. `close_hook` reads the note of a thread's one durable close hook.

## Foreground receipt and gaps

Historically submission serialized inbox insertion and selected an ephemeral host or an existing holder. For ask, close and promote require a real foreground executor and a fresh request ID bound to owner, operation and input. Observe the same durable receipt. Only matching Done with a valid operation result can succeed. Failed propagates its error. Missing gives `inbox entry not found`. Pending or running waits within a bound. On host exit reread once to cover a concurrent commit. Otherwise report `bot host stopped before inbox receipt` with safe detail. Join owned work and propagate join failure. Cancel and reap on interruption. Never stop a borrowed host.

An ask receipt stores its input as `sha256-v1:` and the hex SHA-256 of the exact framed input (`ask`, the question as typed, the topic and the `--thread` value, one NUL between them). The unredacted question is not stored, and a receipt for another input does not match. Close and promote receipts store the framed input. Ask rows written before this rule hold the typed question as is, including anything redaction would remove. They stay readable and are not rewritten; a user who needs them gone deletes the research store. Every commit and failure settles only the Pending receipt with the same identity, owner, operation and input bytes. Any other request is refused before the domain writes of its transaction take effect, and the receipt stays Pending.

The archive and promote intents change only by compare and write under the writer lock (`claim_intent`, `complete_intent`). A writer records an intent only while the store still holds what it read, or still none, and nothing is published or linked. A first completion applies only while the open intent equals, in every field, the one the writer published under: note, directory and transcript digest for an archive; note, directory, parent, board version and task for a card. A replacement may keep the task number, so the number alone proves nothing. A later completion repeats the recorded note or task. An open archive intent whose digest differs from the loaded transcript publishes nothing: both are read again, and a difference that persists fails the close and keeps the intent. A writer that is refused reads again and adopts the other writer's note or card.

Ordinary refusal leaves domain data unchanged, including no empty thread, partial pair, archive, card or hand-back. Keep failure receipts distinct from domain effects. Roll back precommit faults. After an uncertain commit or interruption report failure and reconcile on reopen by the intent's owner, operation and input. Never promise rollback after publication.

Persistent host attachment, hook delivery and hand-back consumption require their respective hosts. Do not start a service here. Reject unsupported execution explicitly, including unavailable agents. A drone request starts a supervised read-only drone as [noko-research-mesh](noko-research-mesh.md) describes (written, not yet built or run). Never treat a research plan as an answer. The bounds are three rounds and two drones. Preserve existing links. Missing durable archive, queue, board or foreground support blocks acceptance of the affected command.

## Acceptance evidence

* Port `research_show_json_schema`, `research_answer_and_close_archives` and `research_promote_creates_board_item` from `tests/integration/cli_research.rs`. The old tests checked a seeded general thread, implicit answer then Closed with two turns, and title readback through board show. Extend them in debug and `-o:speed` against the actual pinned Noko binary. Seed authorized stores through public APIs. Reopen in new processes. Run `noko work show --store DIR --topic topic:general --json TASK` on the bound board and check parent, lane and title. Check the note link and hand-back through the public `research/store` read. Check the transcript through `knowledge/store`. Repeat promotion and close across restart.
* Exercise all five forms in both builds. Cross implicit and explicit questions with both topic spellings, thread alone, matching pairs in either order and all formats. Check exact streams, exits, escaping, nulls, arrays and old JSON fixtures. Vary answers, titles, IDs and citations. Check continuation, pending handoff once, redaction, invalid citation without creation, size edges, same-title unrelated cards and owner isolation. Count zero agent calls for show, close, promotion and rejected input.
* Ask over a fixture with a general note, a chosen-topic note, a chat log, a board task and a foreign-topic note. Check the supplied sources, exact keys, topic exclusion and the 32 KiB bound.
* Probe each binding name for missing, empty, relative, symlinked, wrong-mode and aliased values. Require no created file and no agent call.
* Probe every parser error, near-match routes, unknown and foreign IDs, topic mismatch, closed, archived and failed threads, missing parent, invalid title, unavailable adapter, empty response, stale writer, missing or mismatched receipt, accepted without completion, cancellation, premature stop and final-read race. Compare snapshots before and after refusal. Inject allocation, busy, write, commit, rename, enqueue and lost-output failures. Cut after each intent and publication. Cover every archive rule and every row of the promotion table, including a competing writer and an edited card. Restore dependencies and retry across reopen. Check no duplicate effects or leaked resources.
* Prove in Lean that for last sequence n and batch width k in {1,2}, admission requires owner and topic equality, Open, no archive or conflict, equal revision and n ≤ 2^63 − 1 − k. Prove equivalence to the production comparison, strict ordered in-range successors on acceptance and unchanged state on refusal. Prove that the recovery decision applies the recorded intent only when the version equals V and adopts only the exact as-created card. Compile and evaluate boundary examples warning-free without placeholders or new axioms. Compare native decisions at zero, exact limit and one past. These theorems do not prove IO durability.
* Model actual owner, topic, status, revision, ordered turns, archive, board version and next ID, competing writer, card link, queue and receipt phases in Quint. Include refusal, interruption, recovery and retry. Record operation and inputs from init onward. Parenthesize boolean action bodies and avoid reserved names. Require deterministic witnesses for each branch. Replay decoded inputs through public production decisions from an independent package. Compare all observations at init and each step. Reject targeted mutants for owner omission, archived append, sequence overflow, early success, duplicate promotion, title-only adoption, a skipped topic recheck, an intent claim that ignores what was read, a claim that ignores only the tag it read, a completion for another target and an append past the transcript bound. Retain seed and minimized failing ITF under tests for regressions.
* Compile independent public consumers. Check transitive imports with the package dependency helper, private visibility, native Hako linkage and absence of provider imports in the pure consumer. Check for hardcoded replies, fixture paths and bypasses. Run checked allocations and failure cleanup with existing ODIN flags including `ODIN_TEST_THREADS=1` and `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`.

Use pinned mise tools and existing Hako build prerequisites. Resolve `root=$(python3 -B scripts/odin_paths.py)` before HOME changes. Use a private run per AGENTS.md and separate private Raven build, trace and scratch directories under `.raven`. Set every `NOKO_RESEARCH_` name to fixture paths. Confine fixture HOME, XDG, temp variables, cwd, databases and deterministic Miko process fixtures to that Raven run. Clear inherited environment and allow only fixture executables. No live providers, credentials, real data, network, GUI or services. Join foreground children. Clean only exact owned paths. Fail on missing prerequisites, skipped cases or incomplete logs.

## Integration notes

The integrating host must set the binding table. Without it every well-formed `noko research` command fails closed. The command shares no board implicitly with `noko work`. Point `NOKO_RESEARCH_BOARD` at the directory passed to `noko work --store`. No dependency or gitlink changes.

Add only `verify:research-threads` and its dependency entry in the existing test aggregate. Preserve every other task. Verification owns these foreground commands.

```sh
git diff --check HEAD
mise exec -- odin check odin/cmd/noko -thread-count:1 -no-entry-point -vet
mise run --jobs 1 verify:research-threads
```

Record final exit status and complete log path for each command. The coordinator owns integrated `mise run test`. No checks have run for this design.
