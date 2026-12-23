# Local GraphQL documents

Revised design. Require explicit approval from independent read-only design review before implementation. No verification results are claimed.

## Recovered surface

At `a5e62e1aa6e2420f1a24de437dcba95ebf516340`, the surface catalog and Rust command parser agree on these bindings.

| Use case | Contract |
| --- | --- |
| `Cli.graphql.alias` | `noko gql` shares the `noko graphql` command family and help |
| `Cli.graphql.document` and `Cli.graphql.execute` | Same invocation. Exactly one of `--query TEXT`, `--document TEXT`, `--query-file PATH`, `--document-file PATH`. Optional `--operation-name NAME` and `--variables JSON`. No positionals. Variables default to an empty object |
| `Cli.graphql.schema` | No operands. Print SDL and a newline |
| `Library.graphql.document` | Catalog entry `executeGraphQLDocument`. Provide the Odin equivalent below |

Rust printed the serialized response even on GraphQL errors. Any errors meant failure. File and setup failures went to stderr. Its local owner schema had broader authority. Do not inherit that authority or initialize its stores.

Rust `session`, `inspect-session` and `workflow-session` selected `workflowSession(sessionId: $id)`. Health and progress used `session-health` and `session-progress` with `sessionHealth` and `sessionProgress`. Only progress accepted `--include-children`. Each took one ID and optional `--output json|jsonl|text`. Success unwrapped the field as one compact value or text key/value lines. Errors retained the envelope. None of those roots exists in the confirmed status profile. Reject these commands and the removed `--session-store`. Never substitute a receipt. Manager and communication commands remain outside this increment.

## Proposed local contract

Require exactly one explicit grant on execute and document. This extends the historical syntax. No implicit file, config, current session, environment, endpoint or token. Use the same grant for both command spellings.

* `--file FILE` selects the strict `workflow serve --once --file FILE` snapshot. Keep `--file` distinct from the GraphQL source. Use flowapi path validation, bounded regular file open, strict admission and snapshot creation once. No implicit agent check or execution consent. Expose only `metadata`, `nodes`, `steps`, `dependencies` and `diagnostics`. The four lists require non-null Int offset and limit. Preserve pagination checks and the existing index and metadata projections.
* `--runtime N --store ROOT` selects `workflow serve --runtime N --store ROOT --once`. Require runhost canonical positive u64 and absolute store spelling. Only argument-free `sessionStatus` is available. Return decimal string sessionId and revision with nullable terminal and its cause. Confirm through `runhost.session_read` and `session_status`, supplied by `graphdoc/local`. Never list, repair or resume. Unavailable is a resolver failure. Never invent an empty receipt.
* Bare `schema` prints the file profile. Add `schema --runtime` for status SDL only. Neither form grants access or reads data. Derive SDL from the same schema definitions used to mount each profile. Include reachable types, arguments, lists and nullability. No union of profiles, mutation or subscription. Help and empty family usage are offline.

Reject missing, repeated, mixed, unknown or misplaced options, empty names, extra operands and ambiguous values before opening files. Require one complete JSON object for variables. Reject trailing input and duplicate decoded keys at every depth before any lossy conversion. Bound source reads through EOF with the same regular file and no-follow safeguards. Reject invalid UTF-8. Encode exactly one JSON envelope with escaped query and optional operationName. Preserve variable types and enforce the encoded body bound. Never interpolate variables into GraphQL.

Use pinned `gql.execute_json` for files and `gql.execute_single_json` for status. Keep `flowapi.service_limits` including 32768 body bytes, 8192 document bytes and all complexity and response limits. Runtime reduces root_fields to one. Preserve whole-document validation and authorization including unselected operations. Without a name require exactly one operation. With a name require one exact case-sensitive match even for a singleton. Reject duplicate operation names, anonymous mixtures, unsupported kinds and undeclared roots. Resolve only included fields of the selected query. File aliases remain valid. Runtime requires exactly one root occurrence that is also included and forbids aliases even below it.

### Duplicate fields

Follow the pinned processor and both HTTP one-shot routes. Add no local validator.

* Reject one response key that names different fields or carries different arguments.
* Reject duplicate arguments and duplicate input object fields.
* Reject duplicate decoded JSON object keys at every depth, including escaped spellings.
* In the runtime profile reject a repeated root occurrence, even when identical. `execute_single_json` enforces this.
* Accept compatible selections that share a response key and merge them. This is standard GraphQL behavior and HTTP does the same. It covers repeated nested fields and fragment expansion in both profiles and repeated roots in the file profile. A merged field appears once in the data and adds no resolver call or runtime read.

The task asks to deny duplicate fields. This design reads that as ambiguous duplicates only. A compatible merge has one meaning.

## Ownership and effects

Add `odin/graphdoc` for synchronous `execute_graphql_document(target, request, allocator)`. Use a tagged file or runtime target and a typed request with borrowed UTF-8 document, optional name and variables JSON. A runtime target holds the store root, the session ID and a required confirmed status reader with its context. Return a tagged local failure or owned `gql.Response`. The caller destroys the latter once with `gql.destroy_response` and the same allocator. Give owned SDL equivalent explicit cleanup. Retain no caller slices. Unwind partial initialization, buffers, handles and request arenas on every exit. Test allocator failure and release after inputs expire.

`odin/runhost` imports `odin/flowrun`, which reaches `odin/adapter` and `vendor/miko`. So `odin/graphdoc` must never import `runhost`. Split as follows.

| Package | Owns |
| --- | --- |
| `odin/sessionstatus` | Only the `Session_Status` value struct with `session_id`, `revision`, `terminal` and `cause`. No imports. `runhost.Session_Status` becomes an alias of it. `session_read` and `session_status` stay in `runhost` unchanged |
| `odin/graphdoc/runtimestatus` | The runtime schema, limits, authorization, projection, resolver and `Runtime_Server` moved from `runtime_server_darwin.odin`. It takes the reader as a `Runtime_Read_Proc` |
| `odin/graphdoc` | The typed entrypoint, SDL derivation and both local profiles |
| `odin/graphdoc/local` | The production reader that calls `runhost.session_read` then `runhost.session_status`, and a constructor for a runtime target that uses it |
| `odin/cmd/noko` | Argv and output. Aliases keep the current `Runtime_*` and `runtime_*` names so both HTTP hosts and their tests stay unchanged |

A library caller that injects its own reader owns the truth of that data. The CLI and the end to end consumer use `graphdoc/local`. That adapter and its consumers carry the `runhost` closure. `odin/graphdoc` alone does not.

Keep argv, query file loading and printing in `odin/cmd/noko`. Keep strict loading, schema, principal, page authorization and resolvers in `flowapi`. Factor a local execution path over its mounted service. Existing `service_execute` checks HTTP credentials. Never relax it or fabricate headers. Both HTTP hosts and the library use `graphdoc/runtimestatus`, so there is one runtime schema and resolver. Preserve existing host interfaces and tests. Keep `runtimesession` pure. The library must not import main, provider drivers or other grant handlers.

One invocation consumes at most one attempt. Bind only the selected target and its private principal for the call. Drive existing prepare, bind, begin, identify, check, dispatch, settle where applicable, finish and release transitions. Local binding means an in-memory mount. Never listen or dial. No resolver before full admission. Snapshot preparation can read the granted file before document rejection. Runtime reads require successful `rs_dispatch` and number at most one even after failure. Settle a live read before finish. Release only after borrows end. No retries, writes, provider calls or workflow launches.

Print the processor body once plus LF. Data exits 0. Partial and rejected responses exit 1 with the intact envelope. Usage exits 2. Local I/O, setup, allocation and output failures exit 1. Use fixed stderr diagnostics for local errors and no fabricated data. Never echo paths, query text, variables, raw identifiers from errors or private diagnostics. Keep HTTP authentication, discovery, model settings and all other commands unchanged. Catalog, work, diff, control, events, models and every root outside the two lists remain unavailable locally.

## Acceptance after approval

1. Add `verify:graphql-document` to `mise.toml` and the test aggregate. Require pinned tools and fail on missing prerequisites, incomplete evidence or skipped cases. In debug and `-o:speed` run the real CLI, an external Odin consumer and both matching one-shot loopback routes. Compare parsed bodies, outcomes, exact stdout framing and exit codes against independent expectations. Compare shared semantics with HTTP, recording stricter local denials separately. Use only synthetic private files, receipts and ephemeral test credentials. Bound time and output, reap every child and close every socket.
2. Exercise both prefixes, actions and all four sources. Select the second of two named file queries. Include `query Page($o:Int!){ n: nodes(offset:$o,limit:1){index} }` with offset 2 on three nodes. Expect index 2 under n. Change the name, type, offset and limit independently. Test skipped and fragmented selections, malformed input, duplicate JSON escapes, same-key fields, excessive depth, aliases, identical and fragment-expanded merges, conflicting keys, budgets at and beyond limits, an unselected mutation, subscriptions and cross-profile roots. Check complete SDL against mounted definitions and query every advertised root.
3. Compare terminal and nonterminal results with confirmed CLI status. Test missing and inconsistent receipts, ID and store overrides, two aliases, repeated roots, repeated nested fields and re-entry after failure. Expect repeated runtime roots to be rejected with zero reads. Expect compatible nested repeats to succeed with one read and one output key. Count reads and resolver calls. Require zero on admission rejection. Test symlinks, FIFOs, oversize files, mixed grants, help and removed aliases. Check canaries in both streams, unchanged fixture trees, no unexpected connection, process or run creation and no extra grant. Retain existing flowapi and runtime regressions. Run tracking and failing allocators, public and negative private import probes and the package checks below.

The package checks use `.agents/skills/odin-package-design/scripts/deps.py`. In this table `graphql` means `vendor/odin-graphql/graphql`.

| Entry | `--require` | `--forbid` |
| --- | --- | --- |
| `odin/sessionstatus` | none | `odin/runhost`, `odin/flowrun`, `odin/adapter`, `odin/cmd`, `vendor` |
| `odin/graphdoc/runtimestatus` | `odin/sessionstatus`, `odin/runtimesession`, `odin/flowapi`, `graphql` | `odin/runhost`, `odin/runstore`, `odin/flowrun`, `odin/adapter`, `odin/aicli`, `odin/cmd`, `vendor/miko`, `vendor/raven` |
| `odin/graphdoc` | `odin/graphdoc/runtimestatus`, `odin/sessionstatus`, `odin/runtimesession`, `odin/flowapi`, `graphql` | `odin/graphdoc/local`, `odin/runhost`, `odin/runstore`, `odin/flowrun`, `odin/adapter`, `odin/aicli`, `odin/cmd`, `vendor/miko`, `vendor/raven` |
| `odin/graphdoc/local` | `odin/graphdoc`, `odin/sessionstatus`, `odin/runhost` | `odin/cmd` |
| `tests/graphdoc_consumer` | `odin/graphdoc`, `odin/graphdoc/local` | `odin/cmd` |
| `odin/cmd/noko` | `odin/graphdoc`, `odin/graphdoc/local`, `odin/graphdoc/runtimestatus` | none added |

4. Prove in Lean that every reachable dispatch implies a unique valid grant, exact selected query, current admitted principal and matching profile. Prove runtime read count never exceeds one and refusal cannot add a read. Run the theorem and axiom audit with concrete positive and negative evaluations. Parsing, I/O and receipt truth remain native test obligations.
5. Model init, grant, selection, admission, dispatch, failure, finish and retry independently in Quint. Record inputs and observables after each step. Require deterministic witnesses for both successes and each denial. Replay init and every step through production decisions from an external package. Compare grant, selection, admission, attempt, read count and outcome without copying expectations. Require targeted mutants for wrong-name fallback, mixed grants, bypassed admission and double read to fail on their intended mismatch. Build failure is no kill. Preserve seed and minimize real divergences under tests.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before HOME changes. Use a private `mktemp -d "$root/run.XXXXXXXX"` for isolated HOME, TMPDIR, TMP, TEMP and fixtures. Separate build and trace directories under `.raven`. Clean only owned scratch. Keep complete logs and final exit statuses for foreground verification.

Verification owns `git diff --check HEAD` and `mise run --jobs 1 verify:graphql-document`. The coordinator owns integrated `mise run test`. Merge only additive CLI dispatch and task entries alongside other lanes. Preserve gitlinks, independent gates, public APIs and reviewed proofs.

## Remaining gaps and integration notes

These items are outside this increment. Each needs its own reviewed design.

* `session`, `inspect-session` and `workflow-session` have no local `workflowSession` root.
* `session-health` and `session-progress` have no local `sessionHealth` or `sessionProgress` root. `--include-children`, `--output` and `--session-store` are not accepted.
* Manager and communication commands are not available.
* Catalog, work, diff, control, events and models roots are not available locally.
* Mutations and subscriptions are not available.
* The command family has no operator registry or root discovery entry. `noko graphql --help` is its only help.
* The public entrypoint and both adapters build on Darwin only.

Integration touches these shared places. `odin/cmd/noko/main.odin` gains one dispatch branch for `graphql` and `gql`. `odin/cmd/noko/runtime_server_darwin.odin` becomes aliases over `odin/graphdoc/runtimestatus`, so a lane that edits the runtime schema or resolver must apply that edit in the new package. `odin/runhost.Session_Status` becomes an alias of `odin/sessionstatus.Session_Status`. `odin/flowapi` gains the local service and the schema visitor and keeps its existing public behavior. `mise.toml` gains `verify:graphql-document` and one entry in the `test` task.
