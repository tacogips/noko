# Local agent hook receipts

First design. Await explicit read-only design approval before implementation.
All acceptance checks remain open. The historical baseline is Rust
`a5e62e1aa6e2420f1a24de437dcba95ebf516340`. Use the surface catalog,
`noko-hook`, command hook, composition hook, `noko-redact` and CLI hook tests.

## Authority and ownership

Only `Cli.hook.claude`, `Cli.hook.codex` and `Cli.hook.cursor` count.
This is caller-supplied local data. Vendor names assert no provenance.
Never install hooks, run commands, start agents, bind sockets, contact services,
read credentials or open payload paths. Miko alone owns agent launches.
Grant no webhook, eventstore source, delivery or workflow authority.

Add one exact `hook` branch before fallback in `odin/cmd/noko/main.odin`.
Pass the tail to `odin/hookcli.process_main` and return its status after cleanup.
Keep operator tables, other spellings, proofs and gitlinks unchanged.

* `odin/agenthook` owns pure validation, normalization, projection and the
  decision before and after a sink result. Expose typed inputs, decisions and
  a closed receipt made of enums and presence bits. Keep JSON scanning private.
  Import no host, process, provider, store or test code.
* `odin/hookcli` owns `cliargs.classify`, bounded source reads, named environment
  lookups, rendering and the private Darwin journal adapter. Reuse the public
  `pdfcli` bounded JSON writer and checked output in the host. Keep file handles
  private. Existing runstore locks and eventstore frames belong to different
  stores. Never open either store or expose their private helpers.
* Borrow argv, environment and input for one call. Retain no JSON slices.
  Use fixed scan storage or checked caller allocation. Release buffers, locks
  and descriptors on every return. Check allocation and partial I/O failures.
  Compute remaining lengths in an int before unsigned conversion.

## Ordered decision

1. Accept `noko hook VENDOR [--dry-run | FILE]`. Match lowercase names exactly.
   Map `claude-code` to `claude`. Accept `gemini` as parser compatibility only.
   Require a positional vendor and at most one positional file. A lone `-`
   is a filename. Reject missing or unknown vendors, terminators, short flags,
   attached values including `--dry-run=`, repeated flags, extra files and
   either order of file plus flag. Exit 2 before input or storage.
2. A file replaces stdin even on open failure. Read only the named regular
   file without following links or blocking on special files. Otherwise use
   stdin. Read through EOF or 1,048,577 bytes. Over 1,048,576 is TooLarge.
   Open or read failure is Input. Dry run synthesizes session `dry-run`, event
   `SessionStart` and cwd `.` without any input or filesystem access.
3. Require one complete strict UTF-8 JSON value with only JSON whitespace
   around it. Check escapes, surrogate pairs, numbers, delimiters and trailing
   bytes even in discarded branches. Match decoded keys, last occurrence wins.
   Propose at most 127 open containers. Exact serde depth and numeric range
   parity remain unverified. Reject deeper input as InvalidJson. The Rust projection
   starts at depth zero and masks values deeper than 20. Never descend for
   capture past 20. Still validate the skipped syntax. Depth 22 alone is valid.
4. Read only named controls. Empty means absent. Ignore all `RIELA_*` aliases.
   `NOKO_HOOK_RECORDING` accepts `auto` by default, `off` or `required`.
   `NOKO_HOOK_CAPTURE_RAW` accepts `redacted` by default, `metadata-only` or
   `full`. Both enums are exact. Any other value gives InvalidControls even
   when off. Only ASCII case-insensitive `1`, `true` or `yes` enables
   `NOKO_HOOK_STRICT`. Input, TooLarge, InvalidJson and InvalidControls
   always exit 1. Off now skips even under strict, before shape or context.
5. Require nonempty top-level strings `session_id`, `hook_event_name` and
   `cwd` without trimming. Optional `transcript_path` accepts null or string.
   Optional `model` accepts only string. Other shapes give InvalidPayload.
6. Resolve nonempty `NOKO_WORKFLOW_ID`, `NOKO_WORKFLOW_EXECUTION_ID`,
   `NOKO_NODE_ID` and `NOKO_NODE_EXEC_ID`. Only the last two fall back,
   independently, to `NOKO_MANAGER_STEP_ID` and `NOKO_MANAGER_NODE_EXEC_ID`.
   Missing required values give MissingContext. Optional values come from
   `NOKO_MANAGER_SESSION_ID` and `NOKO_AGENT_BACKEND`. Payload fields never
   supply context, controls, vendor, root or input source.
7. Valid dry runs preview success without consulting a sink. Otherwise
   attempt one append. InvalidPayload, MissingContext and Sink exit 1 when
   strict or required. In ordinary auto they yield skipped. Never fall back
   to another store. Only a confirmed append can report real success.

## Public projection

Use the selected vendor for command and vendor. Rust uses the same comparison
for every vendor, including Gemini. Keep Unicode alphanumerics then lowercase
each and compare with the lowercase forms of these 34 names.

```text
SessionStart PreToolUse PostToolUse BeforeTool AfterTool UserPromptSubmit
BeforeAgent AfterAgent BeforeModel BeforeToolSelection AfterModel Notification
Stop PostToolUseFailure PermissionRequest PermissionDenied SubagentStart
SubagentStop InstructionsLoaded TaskCreated TaskCompleted ConfigChange
CwdChanged FileChanged StopFailure Elicitation ElicitationResult WorktreeCreate
WorktreeRemove PreCompress PreCompact PostCompact SessionEnd TeammateIdle
```

Thus `pre-tool-use` becomes `PreToolUse` even for Cursor. Keep `BeforeTool`
distinct. Unknown names remain valid but project to `[REDACTED]`.
Never echo an arbitrary string even if short or identifier-shaped.

Exit 0 writes one compact JSON line with `command`, `records`, `scope` equal
to `hook`, `status` and `target`. Target is `stdin`, `dry-run` or the fixed
file marker `[REDACTED]`. Status `skipped` always has an empty array.
Status `ok` has exactly three ordered strings as in this preview with context.

```json
{"command":"claude","records":["vendor=claude","event=SessionStart","agentSessionId=dry-run"],"scope":"hook","status":"ok","target":"dry-run"}
```

Use `agentSessionId=[REDACTED]` for all real inputs. Bound stdout to 1024
bytes including LF. On refusal emit no result and one fixed stderr line
within 128 bytes. Use static usage reasons or `hook error: InvalidJson` with
the applicable error name. Output failure exits 1 and never retries capture.

Persist sorted compact JSON plus LF. Keep `vendor`, `event`, `session_id`,
`context` and `payload`. Context keys are `workflow_id`, `workflow_execution_id`,
`node_id`, `node_execution_id`, `manager_session_id` and `agent_backend`.
Use null for absent optionals and the fixed redaction marker for all present
IDs and backend. Metadata-only payload is null. Redacted and full contain
only the projected `hook_event_name` and masked `session_id`.
No other input keys, values, paths, tool data or transcript bytes may reach
receipts, errors, logs or traces. Never enumerate environment secrets.

**Intentional gaps from Rust.** Rust retained unknown names, file paths and
IDs after registered-string filtering. It scrubbed sensitive keys and nested
values and could retain a depth marker. The smaller allowlist replaces those
outputs and raw usage metadata. Rust could append a dry run under the home
default and fail on its sink. Neither behavior is supported here. No extra
vendor mappings or inventory rows are evidenced.

## Durable boundary

Require an explicit absolute private app root for real capture. Use
`NOKO_HOOK_APP_ROOT` as a proposed new host setting. No discovery or home
fallback. Missing or unsafe root is Sink. Under the existing root create
only `hooks` and `captures.jsonl`. Walk by descriptor without symlinks,
dot traversal or link exceptions. Require effective owner and exactly 0700
on root and hooks. Require an owned regular single-link 0600 journal.
Check special bits too. Refuse unsafe existing objects without fixing them.
Use exclusive creation, no-follow opens and recheck descriptor identity
against the directory entry under exclusive journal flock.

Bound lock retries and fail Sink on timeout. Hold through size check,
append, sync and error recovery. Require an empty file or complete LF tail.
Proposed caps are 4096 bytes per line including LF and 16 MiB total.
Require positive line length within cap and old size at most total minus
line length. Never rotate or overwrite earlier bytes. Write all at locked
EOF and sync file and new directory entries before acknowledgement.
On partial failure truncate only this attempt back to saved EOF and sync
under lock. If restoration or durability is uncertain, exit 1 even in auto
and report no receipt. Never claim crash recovery or exactly-once retry.
Unsupported durable platforms fail explicitly. Assume cooperative writers
and stable private parents. Advisory locking cannot control hostile owners.

## Acceptance before closure

* Run the real pinned Noko CLI in debug and `-o:speed`. Independently decode
  results and reopen journal bytes after exit. Compare exact keys, order,
  modes, statuses, channels and line counts. Exercise `noko hook claude`,
  `noko hook codex` and `noko hook cursor` with actual piped stdin and
  named files with stdin held open. Vary event and vendor independently.
  Cover the alias, Gemini, all names, unknowns and malformed argv above.
* Port the Codex file SessionStart case with masked identifiers. Cover
  four off previews, unknown vendor exit 2, default recording with context
  and symlink refusal using real input. Test empty roots on off, missing
  context and preview. Check zero sink calls, including required preview.
  Cross strict, required, auto and off with bad shape, invalid controls,
  empty current values, ignored legacy values, fallback precedence and sink
  failure. Exercise nulls, escaped duplicates, nested impostors, malformed
  skipped data, depth 20/21/22 and 127/128, byte cap minus one, equal and
  plus one, short reads, unreadable file and malformed UTF-8.
* Plant distinct harmless sentinels in keys, nested arrays, output, prompts,
  transcript, tool data, unknown events, session, context, filename and bad
  args. Check every output and stored byte in all capture modes. Include a
  deliberately contaminated fixture to prove the detector rejects it.
  Check pure decisions and host effects with instrumented consumers.
  Audit dispatch and imports and observe zero child launches from the CLI.
* Hold a real lock through timeout, release and retry. Race foreground
  writers with distinct canonical events and verify each acknowledged line
  once and the old prefix unchanged. Probe directory and leaf links, hard
  links, FIFO, wrong modes, owner mismatch, stale identity, torn tail and
  capacity edges. Check outside canaries. Inject short writes, failed sync,
  rollback failure, allocation failure and broken output. Restore fixtures
  and repeat valid calls. Check leaks and descriptor release on both paths.
* From separate Odin packages import the public decision and host APIs.
  Check private access fails for the expected reason. Compare pinned
  `deps.py` compiler source lists before and after with existing collections
  and attributes. Require the production route and exclude adapters,
  eventstore, process and provider dependencies from the pure consumer.
  Check actual constants and table against independent fixtures.
* Prove in runnable warning-free Lean that guarded unsigned admission
  `0 < line ∧ line ≤ 4096 ∧ old ≤ 16777216 - line` equals positive bounded
  line and mathematical sum within capacity. Prove no overflow on acceptance.
  Compare the same production predicate at zero, exact edges, successors
  and u64 maximum. No placeholders or new axioms. This proves arithmetic
  only. Native tests own filesystem and parser claims.
* Model source selection, read, controls, shape, context, preview, lock,
  admission, commit, rollback, uncertainty and release in Quint. Record
  operation and inputs after each step. Track outcome, records, attempts,
  ownership, prior bytes and committed count. Check within model bounds that
  skips and previews never commit and only confirmed writes advance the
  acknowledged count. Use parenthesized action predicates and avoid
  `next` and `item`. Replay deterministic witnesses for every branch through
  public production decisions from init onward. Compare all observables
  from inputs alone. Require rejection of changed cap equality, off priority,
  strict failure, preview write, wrong vendor and early acknowledgement.
  Restore and replay originals. Retain seed and minimize real divergences
  under tests before calling them regressions.

## Integration handoff

After approval add exactly `verify:agent-hook-events` in `mise.toml` and
include it once in the release test aggregate. Preserve existing gates,
ODIN flags, Sonnet 5.6 and SQLite via Hako without Turso. Fail on missing
pinned tools, witnesses, unsupported checks or bad arguments.

Resolve `python3 -B scripts/odin_paths.py` before changing HOME. Create a
private run per AGENTS.md. Keep TMPDIR, TMP and TEMP there. Use separate
private Raven build, trace and fixture directories with synthetic HOME,
XDG, app roots and databases. No symlink roots, broad cleanup, live data,
shell execution by hooks, GUI, network or external agents. Reap every
fixture process and remove only owned artifacts.

Verification owns `git diff --check HEAD` and
`mise run --jobs 1 verify:agent-hook-events`. Record final status and full
log path for each. Incomplete logs leave the gate open. The coordinator
owns integrated `mise run test`. No execution or approval is claimed here.

## Implementation notes

The code is in `odin/agenthook` and `odin/hookcli`. The gate is
`tests/agenthook/gate.py`. These limits remain.

* A file argument refuses a symlink leaf. Parent links are followed.
  The journal root refuses a symlink in every component.
* Ancestors of the journal root have no owner or mode check.
* No test covers an owner mismatch. It needs a second user.
* The held and named journal comparison has a unit test. No test swaps the
  entry between open and lock during one append.
* Primary context values win over manager values by code only. Both project
  to the same marker, so output cannot show which one was used.
* The gate requires and forbids dependencies. It does not compare compiler
  source lists from before and after the change.
* Process launch is excluded by a source audit of both packages. No test
  observes processes at run time.
* Allocation failure is injected for the input buffer and the line writer.
* Event filtering uses Odin letter and number tables. A non-ASCII mark that
  Rust treats as alphabetic is dropped here and may still match a name.
  Only an allowlisted name can result.
* The command builds only for macOS.
