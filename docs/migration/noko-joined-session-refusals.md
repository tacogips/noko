# Joined session refusals and descriptor release

Design for the frozen 2,011-file join on `8560d038`. The reported unfiltered CLI run passed 353 of 355 tests. The reader, proof and model failures came from separate controls. Independent Neon design approval is pending and precedes implementation.

## Health selection

The pinned planner coerces root arguments before descending. A missing object field returns `.Unknown_Field` before selection-shape checks. A bare object or a scalar with children returns `.Validation`. The current typed-first retry therefore misses all twelve unknown keys and retries unrelated validation failures.

In `activity_server_execute_proc` keep the frozen progress delegation. For health, try the historical scalar schema first with the original body, limits and authorization. Only its pre-authorization shape rejection (`.Validation` with no admission or read) may proceed to the stricter typed schema. A scalar cannot execute a nested selection. Typed results are final. Translate typed planning `.Unknown_Field` here to a matching `.Validation` code and wire body via `gql.error_response`. Release each replaced response with its allocator and propagate allocation failure. Preserve other errors, revocation and missing-session handling.

Record raw engine and host codes separately. For each key beyond `PROGRESS_DURABLE_KEYS` require rejection before authorization, zero resolver entries, zero reads and zero fake calls. Include a valid sibling and a fragment control. Check one authorized read and exact projection for sessionId, revision, terminal, status, engine with attempts and latestBackendEventAgeMs. Keep all eighteen bare keys, bare aliases, malformed argument and wrong-principal controls.

## Restricted task host

Only in `task_serve_darwin.odin`, replace unrestricted execution in `task_server_execute_proc` with public `gql.execute_single_json` on the same mount. The pin plans and coerces arguments, authorizes all roots, then requires one root occurrence, one included root and no aliases before resolver dispatch. Authorization may run on refusal. The host keeps its one-root limit, so a repeated root returns `RESOURCE_LIMIT` for `root_fields` during planning, while aliases return `VALIDATION`. Preserve identity, profile, session and task binding checks. Leave attempts and other hosts unchanged.

Through that production entry with fresh identified sessions, require `x: taskHandover` to return `VALIDATION` and zero calls. Cover same-name, nested, skipped and fragment aliases, repeated roots and missing, duplicate or mistyped arguments. Retain domain refusals. Pair with unaliased literal and variable lookups against a local store, checking the expected packet and one call each. Argument colons and alias-like text in comments must remain valid. Never scan query text.

## File ownership

Returning −1 overwrites the named result before deferred close. In `session_open_file` own the successful open in a stable local independent of that result. Close it exactly once on every binding, metadata, size, read or final recheck failure. Preserve each reason. Transfer the live descriptor only after final validation for caller release.

Keep the positive open control and original final `held_below(root)` equality. Assert baseline immediately after each bad-mode policy refusal, both read and scan, before restoring permissions. Check restored success and release. Check counts immediately after corrupt and stale confirmations against the pre-drift count with the same owner alive. Exercise a size mismatch and successful transfer with one live pin until close.

## Proof and model

In `fold_from` specialize both filter reductions to `fun b : Nat × List α => decide (b.1 = key)` using the branch equality or disequality. Preserve the suffix theorem for arbitrary initial history and batches without admits or new axioms. In bootstrap use `effectiveEnabled` for display and `requestedEnabled` for the commit parameter and nondeterministic choice. Preserve `inp.enabled`, stored state, restart logic and ITF keys. Replay every transition against production with existing mutant controls.

## Acceptance

After review, capture focused before and after evidence under pinned mise, including Lean with warnings fatal and Quint typecheck. Independent verification owns the frozen inventory and source checks, counted unfiltered CLI in one process, all report tests, production replay, package and memory checks, checked and speed builds, full test, launch, model-switch and durable window and progress gates. Account for all 355 original names plus additions. Compare isolated and aggregate codes, admission and call counts. Investigate any order dependence in session state and allocator lifetimes before acceptance.

Keep SQLite, Hako, Miko, storage doctor, GraphQL pin, tasks, index and vendor unchanged. Use local isolated data only. Retain fresh command lines, compiled evidence, counts, final exits and complete log paths under `.raven`. Incomplete runs stay open. Neon independently reviews the whole candidate for correctness, omissions, unexplained constants and readability.
