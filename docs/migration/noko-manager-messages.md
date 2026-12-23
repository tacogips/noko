# Durable local manager messages

First design. Implementation waits for explicit approval by independent read-only Neon review. Preserve the [runtime](graphql-runtime.md), [control](noko-graphql-control.md) and [wait](noko-run-wait.md) contracts.

## Local boundary

At Rust revision `a5e62e1` the SQLite manager tests cover owner isolation, claim rollback, reopen and terminal requeue. The GraphQL tests count another resume on a matching replay and on repeated failed retry. They end with five publications. The resolver rejects nonempty actions and attachments. The CLI accepts both retry spellings. These are historical expectations, not evidence of Odin coverage.

Use a committed local run as the session. Deliver to its durable local inbox. A successful delivery means the exact linked message is readable there. It grants no resume, question answer, provider call or external delivery. Unlike the historical wake, a repeated success has no effect. Keep workflow continuation under its existing separate authorization. Exclude monitor queues, plugins, remote routes, arbitrary files, actions, family and parallel execution. Reject unsupported inputs explicitly.

On Darwin register only these new branches in `odin/cmd/noko`. Keep other parsers and service profiles unchanged.

```text
noko workflow manager ACTION --store ROOT --run-id ID --manager-session-id M [OPTIONS]
noko workflow serve --manager ID --store ROOT --once --allow read|send|replay|retry [--if-revision R]
```

| ACTION | GraphQL root | Result |
| --- | --- | --- |
| manager-session | managerSession | session and ordered messages |
| send-manager-message | sendManagerMessage | accepted, managerMessageId, createdCommunicationIds and binding |
| replay-communication | replayCommunication | sourceCommunicationId, replayedCommunicationId and status |
| retry-communication-delivery or retry-communication | retryCommunicationDelivery | communicationId, activeDeliveryAttemptId and status |

Require M on every request. Require `--workflow W --if-revision R --idempotency-key K` on writes. Require exactly one inline `--message` on send. Requeues require `--communication-id C` and allow one `--reason`. Reject duplicate, missing, unknown and mixed operands. Reject message-file and indirect JSON inputs. Use the same typed inputs under GraphQL `input` with workflowId, workflowExecutionId, managerSessionId, ifRevision and idempotencyKey. Read takes managerSessionId. Match write revision to launcher R. Read launches omit R. Use canonical decimal strings for positive run IDs, revisions and orders. W is the lowercase hex committed definition digest. Return W, ID and revision on reads. Keep the key mandatory even though Rust allowed omission.

Allow 1 to 128 ASCII letters, digits, dots, underscores or hyphens per opaque ID and up to 256 for K. `managerNodeExecId` is a separate typed node key with the encoding below. Compare exact bytes. Bound nonblank UTF-8 message to 4096 bytes and optional reason to 256. Reject controls, invalid encoding and overflow. Accept at most one typed attachment via `--attachment-revision` or attachmentRevision. It references only the same run's confirmed R. Resolve and store its immutable committed prefix identity. Reject missing proof, foreign links, paths, URLs, nonempty actions and all other attachment types. Revalidate stored links on use against the anchored prefix at their admitted R.

### Node execution key

The optional managerNodeExecId (`--manager-node-exec-id`) is exactly 208 lowercase hex characters. They encode the 104 bytes that `runstore.key_bytes` returns for one `runstate.Key`. Those bytes hold run ID, definition digest, policy digest, ticket and attempt in the existing record layout. The text equals the first 208 characters of a question ID for the same key. The 128 byte opaque ID bound does not apply. Any other length or alphabet is `INVALID_INPUT`.

At head R only these committed keys can match, whether the head is settled or parked.

* `Workspace.wait.park` when `wait.phase` is Pending or Answered. Public reads show this key for the question. A newer reservation attempt made by a takeover does not match.
* `Key{header.identity, ticket, attempt}` from each `Workspace.receipts` entry with disposition Success or Failure.

Other Reserved entries, Dispatched entries, Unlaunched or Uncertain receipts and superseded attempts do not match. Encode each committed key and compare all 208 characters. Never decode caller text into a key or infer a node from an ordinal. A well formed value outside this set is `INVALID_INPUT` with no effect.

## Owners and authority

* `odin/managerpolicy` owns pure typed admission, identity comparison, publication and delivery transitions. No SQL, transport, filesystem, CLI or provider imports. Replay calls this public API.
* Add a narrow synchronous borrow in runhost beside guarded control. Reuse open-existing ownership, bound rebuild and exact confirmed receipt checks. Pin the private root and existing owner lock through manager commit. Validate the selected durable runstore chain, header, binding, policy, receipt and current stamp together. A bare journal, detached SQLite row, copied receipt, uncommitted tail or CLI assertion cannot establish a session. Do no repair, run append or cancellation. Admit settled nonterminal heads for new writes, including a parked question. Refuse outstanding attempts, meaning any Dispatched active entry. Permit confirmed terminal inspection.
* `odin/managerjournal` owns one private SQLite ledger per run-store root and the run inbox. Follow eventstore and catalog for pinned Hako static SQLite, checked descriptors and bounded SQL. Keep handles and schema private. Bind the ledger to root identity and effective local owner. Use the verified local uid and private root identity as the host namespace across launches. Never use a bearer, request field or manager name as owner authority. Bind each execution to its immutable header and binding bytes. Verify prior anchored prefixes on reopen. Reject replacement, rollback, malformed links and identity drift. Never transfer claims to reused run IDs.
* Use a reserved private subdirectory under ROOT. Only an admitted first send may initialize an absent ledger in a fresh namespace. Publish initialization exclusively with sync. An existing incomplete namespace fails closed. Never reset a damaged ledger. Check ownership, local filesystem, modes, ACLs, inode continuity, links and SQLite sidecars before use. Assume cooperating private writers and working local locks and sync. No cross-file atomic commit is assumed. The run is held stable and only SQLite changes.
* Borrow arguments and verified evidence through the call. Copy retained keys, payloads and SQLite columns before release. Use checked fixed-width conversions. Allocate returned views with the caller allocator and provide one destroy operation. Roll back, finalize, close and release locks on every error.

## Checked transitions

1. Authenticate and validate shape and permission before opening resources. Check owner, run and workflow before looking up a claim or receipt. Within an owner, one M names at most one execution and each execution has at most one M. Only first send may install both directions. A foreign owner may independently use that spelling. Query by owner and M and cross-check ID in one snapshot. A miss returns null. CLI maps null to `SESSION_NOT_FOUND`.
2. Serialize under run ownership then SQLite `BEGIN IMMEDIATE`. Recheck identity, live grant and evidence before effects. Reject mismatched claims. Reject terminal replay and retry even for existing receipts. Look up (owner, execution binding, operation, K). Compare versioned length-framed bytes of all typed inputs including original R, M, W, optional presence, body, node, attachment, source and reason as applicable. Exclude generated IDs, clocks, aliases and selection. Changed intent conflicts. An exact hit returns the same immutable receipt even after head advance or source consumption. A terminal send hit is history only. Never use a stale hit to authorize new work.
3. On a miss require current R and validated origin and target from the bound run. Allocate the next positive signed 64-bit session order under lock. Start at one. Refuse exhaustion. Allocate a unique immutable communication ID and enforce unique order, claim, ID and receipt constraints. Commit claim, canonical request, receipt, message, links, counter and pending delivery together. Check affected counts. No gaps from rollback. Never evict older receipts or overwrite source bytes.
4. Replay requires a delivered source in this claim. Retry requires an outstanding recorded failure. Copy original body, origin, target and attachment. Record immediate source, operation and reason separately. Retry consumes exactly one failure in the publication transaction and links it to the new attempt. Preserve source history. A failed child becomes independently retryable. Concurrent different keys cannot consume the same failure. A duplicate never creates another child.
5. In a second guarded SQLite transaction insert the inbox entry keyed by publication ID and mark delivered together. Verify the full linked row. A confirmed local delivery refusal records failed and returns `CONTINUATION_FAILED` with the durable ID. Do not classify an uncertain commit as failed. On interruption inspect durable state under lock. An exact repeat may finish pending delivery once at the same live head. A failed repeat reports the same failure. Only explicit retry spends it. A stale or terminal pending item remains inspectable without dispatch. Lost replies cannot reverse either commit. Resolve ambiguous outcomes by verified reopen or report unavailable. Never blindly republish.

Expose receipt ID, order, operation, source, successor attempt, reason, body, validated references and pending, delivered or failed status. Include duplicate indication separately from immutable receipt fields. Support exclusive afterOrder and limit 1 through 2 on reads with CLI equivalents `--after-order` and `--limit`. Default to zero and two. Return hasMore and nextOrder. Read in ascending numeric publication order from one snapshot. Never expose keys, raw evidence, paths or credentials.

## Transport and errors

Reuse `oneshot_run`, `oneshot_identify` and pinned `serve_one_with_executor` as in control. Require synthetic launch secret format of 64 lowercase hex bytes, LF and EOF on non-tty stdin. Verify ephemeral IPv4 loopback, exact Host and one matching bearer. Announce only the URL. Spend one attempt even on denial or disconnect. Preserve 60 second lifetime, 61 second backstop, principal identity, generation checks, retirement and wiping. Mount only the launcher grant. Deny plugin and anonymous authority. Local CLI creates the equivalent scoped host request from local ownership.

Use pinned odin-graphql compiled selections. Enforce service budgets including 32 KiB body, 8 KiB document and 64 KiB reply. Mount with `limits.root_fields = 1` and call `gql.execute_json`. Do not use `execute_single_json` because it rejects every alias. The engine validates the whole document, variables, defaults, fragments, directives, arguments and nested fields before any resolver. It authorizes every merged root by original name, including skipped roots.

The pinned engine charges `root_fields` for every expanded root occurrence before it merges response keys. The count covers all operations in the document and includes skipped occurrences. A limit of 1 therefore admits exactly one root occurrence. Any second occurrence is refused with `RESOURCE_LIMIT` for `root_fields` before any authorization or resolver call. This includes identical duplicates, a fragment diamond that reaches the root twice, conflicting duplicates, hidden or skipped siblings and a second operation. Require exactly one resolver call per pass. A document whose only root is skipped makes no call and is refused. Honor root and nested aliases and emit only selected fields. Nested duplicates under the single root keep the engine merge rules. No copied parser or query matching.

A read uses one `execute_json` pass. Its resolver has no write effect. An oversized projection fails with no effect. A mutation uses these steps.

1. Probe with a resolver that opens no resource. Copy the typed arguments into owned memory. Return the complete receipt shape at maximum width. IDs use 128 bytes, digests 64, decimals 20 and status the longest allowed value. Every optional field is present. `accepted` is false. `createdCommunicationIds` has its one element. No placeholder needs JSON escaping. Require a `Data` outcome, `probe_calls == 1` and a body within 64 KiB. Destroy the probe response.
2. Preallocate the fixed error replies, then call the owner exactly once.
3. Project the committed receipt with one more `execute_json` call on the same body, schema and limits. Its resolver reads only the owned receipt and copied arguments. It cannot reach the owner, ledger, run or clock. Its authorizer admits only the principal and original field that the probe admitted. It spends no grant. Require a `Data` outcome and exactly one projection call.

Both passes compile the same plan. The real value has the same list lengths and no wider leaf encoding. The projection therefore cannot exceed the probe in bytes or engine counts. The probe cannot reserve memory for the projection pass. If that pass runs out of memory or otherwise fails after commit, discard its output and send the preallocated `SESSION_CONTROL_UNAVAILABLE` reply. The commit stands. Do not roll back or call the owner again. A new launch with the same typed inputs and K returns the same receipt under the hit rules above. A terminal head refuses replay and retry, so inspect with managerSession there.

The pinned engine cannot emit the service codes below. The host executor writes a fixed errors-only reply for each. It replaces an authorization refusal with `scope_insufficient` and a recorded owner refusal with its mapped code. A `CONTINUATION_FAILED` reply writes its durable ID into a maximum width buffer reserved before mutation. Other engine refusals keep their engine codes. CLI results do not pass through GraphQL.

Preserve transport errors and HTTP 401 for bad identity. Use fixed GraphQL extension codes and CLI diagnostics. Return no partial success. CLI JSON success and help exit 0, usage 2 and refusal 1. Keep one-shot handled exchange 0, setup or IO failure 1 and expiry 124.

| Condition | Code |
| --- | --- |
| Wrong grant | `scope_insufficient` |
| Invalid value or unsupported input | `INVALID_INPUT` |
| Foreign or absent execution, wrong workflow, missing source or spent failure | `SESSION_NOT_FOUND` |
| Wrong or absent required claim on requeue, conflicting claim | `MANAGER_SESSION_MISMATCH` |
| Changed intent, stale new write or undelivered replay | `IDEMPOTENCY_CONFLICT` |
| Terminal refusal | `SESSION_TERMINAL` |
| Busy, unsafe, corrupt, exhausted, uncertain or unavailable evidence | `SESSION_CONTROL_UNAVAILABLE` |

## Integration notes

The packages are `odin/managerpolicy` and `odin/managerjournal`. The host borrow is `odin/runhost/manager_borrow_darwin.odin`. The command adds the `manager_*` files in `odin/cmd/noko` and two branches in `main.odin`. No other operation changes.

Review and window runs are refused with `INVALID_INPUT`. A busy store owner is reported as `SESSION_CONTROL_UNAVAILABLE`. A crash during first initialization leaves a namespace that stays refused. Removing it is an operator decision.

A delivery fails only when SQLite refuses the inbox insert with a constraint error. Normal operation has no known way to cause that. Builds with `MANAGER_DRIVER=true` add an injected refusal and interruption points for the gate.

The ledger detects a replaced file, a changed run prefix and broken links. It cannot detect an in-place restore of an older ledger with the same inode.

The gate does not inject a failed sync, an allocation failure inside the journal or a cancellation between the two commits. Order exhaustion is covered by the pure tests only.

## Acceptance plan

After approval add `verify:manager-control` to mise.toml and the test aggregate beside graphql-control. Require pinned Raven, package checks, Hako and Noko builds. Fail on missing prerequisites, skipped witnesses or incomplete logs. Keep unrelated gates and gitlinks intact.

* Generate synthetic workflow data and a real parked run with the persistent CLI and existing offline fixture driver. Derive IDs and evidence from actual outputs and public committed reads. Use debug and `-o:speed` executables, a separate importing consumer and fresh authenticated one-request sockets against the same private run and ledger. Alternate writers and readers across modes and restarts. Inspect exact JSON, aliases, HTTP, exits, inbox rows, links and unchanged run receipt. Continue or cancel separately to exercise head advance and terminal fencing.
* Reproduce send, duplicate, changed body, wrong manager, escaped attachment, action, replay twice, failed send, failed retry twice and successful retry of that child. Require five publications, one inbox row per success and no duplicate wake. Test both retry names, changed source, reason and key scope, two owners, two runs, missing claim, cross-run node, the parked key, completed keys, a superseded attempt, Reserved and Dispatched keys, uppercase and wrong length keys, stale link, page boundaries, order exhaustion and old receipts after later writes.
* Race independent writers at first claim, identical key, conflicting key, different keys and failure consumption. Reopen after controlled interruption before and after each commit and after reply loss. Check exact prior receipts, rollback, pending recovery and single consumption. Inject busy, failed sync, invalid schema, missing binding, fabricated journal, stale receipt, replaced root, allocation failure and cancellation. Fail each allocation in the projection pass and prove one commit, no partial reply and the same receipt after reopen. Track leaks, handles and cleanup. Check full before and after state, including zero accidental claims or run effects.
* Deny bad Host, bearer, profile, principal, second client, wrong scope, invalid tail, malformed JSON, duplicate inputs, invalid variables, skipped or aliased forbidden siblings, bad nested fields and oversized projection. Assert zero owner calls on preflight denial. Test genuine partial and aliased selections. Cover root and nested aliases and merged nested duplicates with one dispatch. Require `RESOURCE_LIMIT` for `root_fields` and zero resolver calls on identical root duplicates, a root fragment diamond, conflicting duplicates, skipped siblings and multiple operations. Cover a skipped only root and aliased receipts on both sides of the reply limit. Check redaction with synthetic sentinels.
* Prove in runnable Lean by induction that accepted fresh steps extend the ordered prefix by exactly one unique identity and preserve all prior key mappings. Equal retries preserve ID and order. Conflict and overflow preserve state. Include the signed maximum guard. No admits or new axioms. This proves the abstract transition only.
* Check Quint with deterministic witnesses for both race orders, terminal hits, failure chains, stale authority, interruption and recovery. Record init and every input. Replay actual production decisions from decoded inputs only. Compare all outputs, errors, effects and full state after every step. Require specific divergence for mutants dropping owner, content, link or terminal checks, reissuing duplicates, reusing order, losing history or spending failure twice. A crash, missing trace or decode error fails the gate. Retain seeds and minimize genuine regressions under tests.
* Run the package design dependency helper on policy, journal and host. Check external visibility and forbidden transitive imports. Verify final native linkage to the pinned Hako archive only. Exclude system SQLite and Turso.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` and isolate HOME, TMPDIR, TMP and TEMP there. Clean only that run. Separate builds and traces under `.raven`. Use foreground synthetic fixtures only. No user data, real credentials, live providers, UI or external services.

Verification owns `git diff --check HEAD` and `mise run --jobs 1 verify:manager-control`. Record final exits and complete log paths. The coordinator runs `mise run test` on integrated sources. Independent Neon must trace both entry points to production decisions and durable effects, report missing behavior and find no P0 or P1 before acceptance. All checks remain open.
