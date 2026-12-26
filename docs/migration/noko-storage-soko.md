# Noko storage through Soko

First design. Implementation requires explicit approval from the independent read-only design reviewer. All checks below are pending.

## Integration on 8560d038

After independent approval, resolve all six conflicting files under `odin/operator` and `tests/operator_consumer/main.odin`. Keep `integrated` as the current CLI, use `base` only to identify changes and append the reviewed `sokobridge` entries. Preserve every identifier, ordinal and behavior at 0..118, including rerun at 96, lineage at 97 and worker classify, resume, cancel and inspect at 115..118. Append `Storage` after `Worker` and `Store_Read` after `Loopback_Store_Launch`. Require exactly 124 distinct operations in both lookup directions.

| Ordinal | ID | Grant | Exact effects in enum order | Result | Required verb effect |
| --- | --- | --- | --- | --- | --- |
| 119 | noko.storage.put | Store_Write | Reads_Local,Reads_Store,Writes_Store | Line | write |
| 120 | noko.storage.get | Store_Read | Reads_Store | Stream | read |
| 121 | noko.storage.head | Store_Read | Reads_Store | Line | metadata |
| 122 | noko.storage.list | Store_Read | Reads_Store | Report | enumerate |
| 123 | noko.storage.delete | Store_Write | Reads_Store,Writes_Store | Line | remove |

Check storage order against immutable `storagecli.VERB_NAMES` and catalog descriptors against `clispec.TABLE`. Independently compare every entry field, including label, syntax, both examples, effect text, grant condition, offline guidance and full limit. Preserve all help links including service key and managed serve, then add storage. Require byte-exact root and operation help, ordered unique blocks, exact-fit rendering and no partial output on short buffers.

Extend `odin/operator/discovery.qnt`, `replay/main.odin` and `tests/quint_check.py` together. Keep the 11 fields in order `op key idx hit id ordinal group grant effects result bound`. Restrict the Worker invariant to 115..118. Pin every Storage observable including the full limit without wildcards. Require independent Python expectations and named Quint witnesses for lookup and selection of each row. Replay from `init` through public `operator.lookup` and `operator.at` using only recorded inputs. Compare every answer, including exact storage limits and canonical misses. Require hits at 118, 119, 120 and 123 and misses at −1, 124 and 125, bare storage, case variants, trailing spaces and unknown verbs.

Retain every original test, malformed trace and mutant. Add controls for shifted storage IDs, a writable get and a wrong grant or limit. Require baseline success, a specific mismatch from each compiled mutant and clean replay afterward. Check CLI refusals without dispatch, worker recovery and reruns, wrong verb effects, prefix siblings, links, interrupted publication and authorized reopen using only controlled offline fixtures. Keep live transport disabled.

Verification owns the supplied inventory and preflight checks and `mise run --jobs 1 verify:storage-soko ::: verify:packages ::: verify:discovery`. Retain Lean proofs, Quint witnesses, production replay, public consumer and dependency checks, memory checks and both build modes. Keep transferred tasks, index and pins unchanged, including Soko `10d55f2`. Record final exits and complete log paths. Leave missing evidence open for independent review.

## Scope and authority

Follow the S3 row in [Connectors](connectors.md). Add only `noko storage <verb>` on macOS. Use one local operation per process. Keep live S3 disabled. Reject endpoint, credential and transport overrides before launch. A later review must establish credential authority, TLS, cancellation and retry policy before activation. Exclude servers, SMB, upstream adapters, multipart transfers, ranges and conditional writes.

The trusted caller supplies an open private directory and a separate bounded grant on inherited descriptors. Require both explicitly. Never derive authority from request fields, cwd, environment or a worker reply. The grant binds directory device and inode, owner, generation, bucket, slash-terminated prefix, allowed verbs, byte ceiling and deadline. Match the request owner and generation exactly. Keep the grant channel open for revocation. EOF, invalid control data or expiry closes authority. This assumes a trusted launcher and exclusive control of a dedicated tree during the call. It provides no sandbox against the launcher or concurrent external writers.

| Verb | Required effect | Input and successful output | Soko objectfs |
| --- | --- | --- | --- |
| put | write | Key and bounded binary stdin yield size and ETag | object_put_bytes |
| get | read | Key yields exact binary stdout | object_stream |
| head | metadata | Key yields size and ETag | object_head |
| list | enumerate | Prefix, limit and optional cursor yield one ordered page and optional next cursor | object_list |
| delete | remove | Key yields success even when absent | object_delete |

Require the exact bucket and a valid Soko bucket name. Accept only canonical lowercase ASCII segments made of letters, digits, dot, underscore and hyphen. Reject empty, dot, dot-dot and reserved staging segments, absolute names, escapes, backslashes, controls and aliases. Never decode or repair paths. Require nonempty grant and list prefixes ending in one slash. Compare canonical bytes including that slash. A grant for `a/` excludes `ab/x` and `a`. Bound keys and prefixes to 1024 bytes and 64 components. Reject file and directory collisions without replacing either.

Use a 1 MiB content ceiling reduced by the grant. Check lengths before narrowing, adding or allocating. Probe one byte beyond the limit on put. Stop the get sink on excess and withhold partial output. Limit pages to 1 through 100 entries. Bind the local continuation to the full grant identity, requested prefix and limit. Validate the enclosed Soko marker as an in-scope key. Treat it as an untrusted seek position with no authority. Require strict progress, ordered in-prefix rows and a matching final marker on truncated pages. Reject inconsistent tokens. Recheck each page independently. Concurrent pages have no snapshot guarantee.

## Ownership and decisions

* `odin/cmd/noko` routes the exact command to `odin/storagecli` using the existing streams pattern. The latter owns parsing, descriptor checks, child lifetime and rendering. Help and malformed input dispatch nothing.
* `odin/storage` owns typed grants, requests, replies, bounded framing and pure decisions shared by host, worker and replay. Keep process, filesystem, HTTP and provider imports out. Keep representation helpers private.
* `odin/cmd/noko-storage` is a separate Odin executable. Only this build graph may import Soko. Use its objectfs adapter for every local effect. Compile its S3 fixture path only in test builds. Keep the host HTTP revision out of the worker and Soko's nested HTTP revision out of the host.

Pass only the checked directory descriptor and required pipes to a fixed packaged sibling. Never search PATH or invoke a shell. Verify directory type, ownership, private mode and identity at both ends. Use the pinned descriptor as `Trusted_Dir`. Never reopen a request path. Use `store_open` with a fixed relative child and exact default bucket. Use read-only mode for reads and listing. Call `store_scope` only for the bound bucket. Allow initialization only on authorized put. Handle absent stores without creating them.

Reject symlinks, multiply linked files, special nodes, mount crossings and incompatible spellings throughout the managed tree. Use descriptor-relative no-follow checks under the exclusive-tree assumption. Bound preflight before Soko can walk or hash files. Count all entries including off-page entries and staging files. Cap the tree at 4096 entries and 64 MiB total regular data. Check projected growth including staging. Fail closed on overflow or unreadable state. A page limit alone cannot bound Soko's walk.

Use one versioned length-prefixed frame per direction with fixed-width unsigned lengths and a 2 MiB frame cap. Carry raw bytes separately from typed metadata within the frame. Bind replies to attempt ID, generation, operation and target. Reject unknown or duplicate fields, invalid variants, mismatched sizes, truncation, trailing data and extra frames. Drain bounded pipes under a finite deadline. Expose only validated success after EOF and clean exit. Emit structured metadata for non-binary results and stable redacted errors on stderr.

The host checks the complete grant before launch. The worker validates again and waits for a single start decision. Serialize start against revocation, timeout and cancellation. A stopped generation stays closed. Require a fresh grant for a new generation. Denial before start permits no storage call. After start stop further work, suppress late results and reap the child. Use cooperative sink refusal where possible and bounded termination otherwise. A lost acknowledgement after mutation starts means outcome unknown. Never retry automatically or promise rollback. Reconcile by authorized head or get after reopen.

Distinguish invalid input, denied, missing object, limit, cancellation, timeout, unavailable worker, protocol failure, storage failure, cleanup failure and unknown mutation. Failures exit nonzero. Preserve the underlying cause when reporting unknown or cleanup failure. Never forward child diagnostics, paths, payloads or signing material. Borrow argv and frames only through dispatch. Keep bucket bytes alive through scope use. Copy retained results before arena reset. Pair each Soko allocation with its matching destroy procedure and allocator. Defer store and descriptor closure. Close pipes and join every child on every exit.

## Offline regression evidence

Run real host and sibling pairs in debug and `-o:speed`. Use only synthetic fixtures under the private run directory. Check exit, bytes, diagnostics, child reaping and disk state independently. Run allocator tracking and failure injection across successful and failed decode, transfer and cleanup paths. Require no leaks or invalid frees.

* Port the intent of Rust `crates/plugins/s3/backend-posix/tests/backend.rs`. Round-trip empty, binary, multichunk and exact-limit bodies. Reject limit plus one without partial disclosure or replacement. Exercise head, absent get, repeated delete, close and fresh-process reopen. Page across siblings with no duplicates or gaps. Test deep and wide bounds, oversized off-page files, intermediate and leaf links and both orders of `a/x` versus `a/x/y`. Ordinary files cannot preserve managed-key collisions.
* From `backend-posix/tests/commit.rs`, test failed sync and interrupted publication. Inject Soko short writes, EINTR, zero progress, sync and rename failures. Verify old bytes before publication and complete new bytes on success. Interrupt a real worker during staging and after publication before acknowledgement. Reopen and require only whole old or new content. Check normal stage removal and forced `Cleanup_Failed` with its primary cause. Inspect nested stage locations directly. Exclude remnants from listings and report unresolved debris. Never sweep unrelated files. Make no crash durability or automatic orphan removal claim.
* From `app/tests/pipeline.rs`, change grant prefix between pages and reject the old cursor. Swap directory, bucket, owner, generation, verb and reply binding independently. Exercise traversal, reserved names, prefix siblings and missing effects. Keep outside sentinels unchanged. Synchronize revoke and cancel before start and during transfer. Test stale success, missing sibling, hang, nonzero exit and malformed frames with isolated fixture workers. Verify no fallback or private telemetry.
* Exercise the worker's real `s3.Client` against a one-run HTTP fixture bound only to literal `127.0.0.1` on an assigned port. Pin the endpoint to that listener. Disable redirects, proxies, discovery and retries. Use test-only plaintext and fixed synthetic credentials and time. Let Soko alone sign. Check captured method, encoded path, query, payload and signed headers against fixed expectations. Exercise put, head, get, two ListObjectsV2 pages, delete, missing object, malformed XML, truncated body and redirect refusal. Join the fixture and close its socket. No DNS, account lookup, credential retrieval, external traffic or live compatibility claim.

## Proof and integration gate

Prove in Lean that every admitted start has a live matching generation, exact bucket, owned segment prefix, required effect and bounded length. Prove that stopping a generation prevents later starts in it. Define ownership on segment lists independently of the executable decision. Ownership is strict for files; a list alone may name the grant prefix itself. Run the theorem and boundary examples with pinned Lean. Reject proof holes and new axioms. This covers the abstract decision only. Test byte parsing, descriptor confinement and process ordering separately.

Model grant, request, start, stop, completion and renewal in Quint. Record each action and inputs in the post-state from `init`. Check no unauthorized start, at most one start per attempt and no stale success. Require deterministic witnesses for each verb, sibling denial, exact and excess bounds, revoke before start, cancel after start and stale completion after renewal. Replay typed ITF inputs through the production decision from initialization. Compare phase, generation, decision, dispatch count and visible outcome at every step. Fail on absent witnesses or schema drift. Require successful baseline replay and specific mismatches from compiled mutants dropping the prefix boundary, effect or generation check, accepting excess bytes or publishing late success. A build error cannot kill a mutant.

After approval, wire scoped build, test, proof, model and replay tasks into `mise.toml` under `verify:storage-soko` and the test aggregate. Have `build:noko` build and package the sibling alongside the host. Prepare nested HTTP TLS with Soko's pinned helper for S3 builds. Keep existing host prerequisites. Extend `verify:packages` with transitive dependency checks for both binaries and the pure package. Compile an importing consumer and require a targeted private-access probe to fail.

Preserve all gitlinks and `.gitmodules`. Keep `vendor/soko` at `10d55f2f41fc92ea4d7319364c2d5d9b7e1368f5`. Update fixed clone counts in the scripts/migration parallel clone checks where affected. Compare complete recursive path and commit sets against the pinned source tree. Test missing, extra and wrong nested links. Preserve the independent index, URL, clean checkout and recursive status checks.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for isolated HOME, TMPDIR, TMP, TEMP and fixtures. Separate build outputs, verification binaries, traces and logs under scoped `.raven` paths. Clean only owned scratch and build paths. Retain seeds and minimized failing traces for regression promotion under tests. Fail on missing pinned tools or incomplete evidence.

Verification owns `git diff --check HEAD`, the supplied exact Soko pin check and `mise run --jobs 1 verify:storage-soko ::: verify:packages`. The coordinator owns integrated `mise run test`. Record final exit status and complete log path for each command. Attach per-verb evidence with entry point, effect, historical case, Odin owner, replacement rationale, commit, command and result. Leave unsupported paths and unrun gates open.

`tests/storage_soko/proofs/check.py` owns each of its commands in the foreground, with its own log of command line, output and exit status; a timeout, an unconfirmed exit or a log that cannot be written fails the gate whatever the status. An interrupted or failed wait still ends the command's group, waits at most 30 seconds and finishes the log before it is raised, and no stage follows a command that may still run. Each replay must print the one report for its number of traces with no leak and no bad free. Each damaged trace and compiled mutant must show its own first divergence: step, action, kind and fields or decoder reason. Each of the 17 witnesses is compared state by state with its run, written out from the model.
