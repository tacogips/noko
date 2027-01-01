# Versioned local connector host

First design for stages 1 and 2 of [connectors](connectors.md). Open pending explicit approval by read-only design review. No implementation or verification is claimed.

## Contract and ownership

One successful invocation runs exactly one linked handler on the approved snapshot. It returns one matching result and receipt. No resolution, plan, receipt or registration grants access. A refused admission runs zero handlers.

At Rust revision `a5e62e1aa6e2420f1a24de437dcba95ebf516340`, under `crates/services/noko-plugin/src`, `approval.rs` matches release, digest and approval kind. `invocation.rs` checks activity with strict expiry. `invocation/entry.rs` intersects scopes. `launcher/action.rs` rechecks the winning store, enabled record, executable and version. Preserve those distinctions locally. Replace executable selection with a closed dispatch switch. Leave launcher environments, credentials and workers out.

| Exact operation | Typed input and result | Existing implementation |
| --- | --- | --- |
| `noko.document.detect` | Detect_Request to Classification | Anydoc detect on the bounded head |
| `noko.document.convert` | Convert_Request to Markdown | Anydoc detect, magic check and convert_textual on CSV, text, Markdown or RTF |
| `noko.pdf.info` | Info_Request to PDF info | pdfcli info with native load, page count, version and close |

All three read one private local file synchronously on Darwin. Return untrusted data only to the caller. Limit host detection to the textual formats above and PDF. Reject EPUB and unsupported conversions explicitly. Keep broader direct document and PDF behavior intact.

* Keep `odin/connectors/catalog` pure. Preserve VERSION, count, at, lookup, resolve, document tags and proofs. Add a separate closed registration view over the existing descriptors and a typed PDF variant. Never encode PDF as an Anydoc operation. Validate the whole table before selection. Require one row per exact ID and release pair, consistent schema, platform, scope, effect, delivery, limits and unique handler mapping. Reject unknown bits, holes and collisions. Use catalog.resolve for document plans.
* `odin/connectors/host` owns public pure decisions, private storage, grant checks, snapshot, dispatch and receipts in separate files. Bind each private handler tag to a fixed call site. Use a narrow pdfcli entry over the existing info path with an owned snapshot and bounded capture. Keep native quieting, header checks, machine limits and cleanup. Never reopen a caller path in a handler.
* Compose `noko connector` in `odin/cmd/noko`. Parse closed verbs and fields before IO. Append only explicit supported capabilities through operator discovery after coverage lands. Help and static enumeration need no store. Preserve old ordering, output, exit codes and routes. No workflow or GraphQL exposure in this slice.

Keep schema version 1 separate from implementation release. Ship two real linked revisions per route. Release 1 admits up to 500,000 input bytes and release 2 up to 1,000,000 through distinct bounded adapters. Both call the same underlying handler. Pin SHA-256 over a domain-separated canonical manifest with fixed-width integers and length-prefixed bytes. Include ID, release, schema pair, handler revision, policy, limits and reviewed source fingerprints for adapter and implementation including relevant vendor revision. Check fingerprints against linked sources at build verification. Recompute manifest digest against immutable pins on use. Require exact operator pin and stored pin agreement. Never accept a supplied table, pointer, executable or digest as proof. This identifies reviewed code within a trusted build. It does not attest the running binary.

## State and authority

Use an explicit absolute private store per owner. Derive owner from effective UID and checked directory identity. Bind records and requests to that identity and a fresh public store incarnation. Never trust an owner argument alone. Only the local owner may manage it. Use a fixed slot per ID. Require expected store identity, slot generation and exact current pin for changes to existing records. Start at generation zero. Advance once per confirmed change with checked u64 arithmetic. Never wrap or reset.

| Verb | Required transition |
| --- | --- |
| install | Explicit create in an empty new store or install into an absent slot. Verify selected release and digest. Publish inactive without a grant. |
| inspect | Reopen and validate. Return bounded identity, pin, generation, state and expiry summary. Report expired authority as unusable. |
| activate | From inactive or revoked only. Require separate explicit operator read approval for one target and finite future expiry. Bind the grant to the resulting generation. |
| resolve | Require live active grant and exact request. Return bounded metadata only. Never dispatch. |
| invoke | Recompute resolution under lock even after successful resolve. Dispatch once and confirm below. |
| revoke | From active including expired. Clear authority immediately on publication. |
| upgrade | From any installed state. Stage a strictly newer linked revision with matching new pin. Atomically replace with inactive and clear grant. |
| remove | Clear installation and grant. Keep a tombstone with generation and highest release. Reinstall at or above that floor with a fresh generation. |

Reject every other transition. Revoke and remove need no readable target. Serialize admission through completion against lifecycle changes. A contender gets busy or observes the new generation. Never let a pre-upgrade approval follow a release or survive remove and reinstall.

Activation alone accepts `--authorize-read`, an absolute private directory, exact leaf, expected content digest and UTC expiry. Verify before binding. Store directory and regular file device and inode, canonical names, size, change metadata and digest with owner, store, operation, release, pin, generation, tags and fixed caps. Resolve and invoke must match the complete binding. Reject copied grants across stores even for the same file. Check trusted time at admission, before dispatch and at completion. Require issue time ≤ now < expiry. Reject unavailable clocks, observed rollback and overflow. A read earlier than the stored watermark, or earlier than a previous read of the same resolve or invoke, is a rollback; inspect applies the watermark check too. No ambient defaults, environment lookup, secrets or caller clock.

Reject missing, duplicate, unknown or irrelevant fields, aliases, extra operands, wrong tags, widened scopes, changed limits and effect overrides before target IO. Require exactly local read and private directory scope. Enforce the document leaf rules, one file, stop policy and JSON only. Cap paths at 1023 bytes and leaves at 255. Bound reads to 16,384 calls, Anydoc work to its default ceiling, Markdown to 1,000,000 bytes and complete encoded output to 8,000,000 bytes. Preserve stricter handler bounds including PDF page limits. Check lengths and arithmetic before allocation, reads and encoding. Refuse truncation.

Follow document host confinement. Walk exact components without links. Check private ownership, modes, ACLs, device, stored spelling and single-link regular file before reading. Keep store and input disjoint. Compare named and opened identity before and after bounded exact read through EOF. Hash the same bytes passed to the handler. Reject replacement, in-place change, short read or growth. Recheck binding before release. Assume exclusive operator custody and a trusted local clock. No defense against privileged edits, whole-store rollback or hostile code in process.

## Persistence and completion

Reuse the Darwin confined publication protocol in `odin/localconfig/fs_darwin.odin` for a dedicated store. Keep settings untouched. Lock the pinned 0700 directory exclusively with bounded contention before reading. Validate identity again under lock. Use a single 0600 snapshot capped at 64 KiB with exact format version, length, canonical ordered slots and checksum. Reject trailing bytes, inconsistent states, unknown revisions and missing or unsafe files. Never repair by default. Only explicit initial creation may bootstrap. A replacement store cannot satisfy an old incarnation.

Stage exclusively in the same directory. Write fully, sync, verify candidate and recheck directory, stage and expected head before atomic rename. Use exclusive publication for creation. Sync the directory and validate readback before acknowledging. Pre-publication failure preserves the old head. Clean only proven owned staging files. Never promote leftovers. Any ambiguous publication returns unknown with no success or automatic retry. Require locked reopen, successful sync and validation of the winning head against the expected old or new identity before further use. Stop on unresolved ambiguity.

Borrow argv and probes through return only. Copy validated fields into bounded attempt storage. Use the supplied allocator and deferred cleanup for buffers, locks, descriptors and native handles. Return owned results with explicit release. Copy before arena reset. Check cancellation and deadline before IO, between reads, before dispatch and after synchronous return. Latch cancellation, wait for native completion and discard output. No hard preemption or native heap guarantee.

Validate actual handler status, tag, size and complete encoding before success. Return one envelope with a confirmed receipt binding attempt ID, owner, store, generation, operation, release, pin, input digest and result digest and length. Hash canonical result bytes alone. A receipt confirms local completion only. No durable delivery guarantee. Map invalid request, denied, stale, expired, busy, corrupt, limit, cancelled, allocation, handler and IO failures to distinct bounded reasons and nonzero CLI status. Never echo paths or data in errors. Late failure may follow one call. Never retry it. Partial output or failed write means unknown delivery. Require a complete envelope and successful exit.

Signal handlers and stream flags are process state, so overlapping calls in one process are coordinated (`output_darwin.odin`). Handlers are shared by reference count: the first holder installs them, the last restores the original, also after an earlier restoration failed. One write at a time changes a stream's flags, because two descriptor numbers may name one open file description; a second writer waits inside its own budget and a stopped result does not wait. `list` hashes each shared source fingerprint once per call. The entry point installs no handler of its own, so the caller's SIGPIPE disposition is unchanged. A verb that needs a store does not run when SIGINT cannot be latched, and a failed restoration turns a success into exit 1; an earlier failure keeps its code.

## Acceptance before closure

Use synthetic private fixtures only. No live services, network, credentials, user workspaces, GUI, downloads, external converters or provider changes. No remote discovery. Use deterministic clocks and barriers in tests only.

1. Run real debug and `-o:speed` Noko binaries across fresh processes. Enumerate pins, install, inspect, activate, resolve and invoke each row. Check CSV classification and exact converted table, then a generated two-page PDF and its version. Change fixtures and reapprove to prove input dependence. Compare with direct commands and independently recompute receipts. Exercise both releases with a file just beyond release 1. Check revoke, upgrade, fresh activation, remove and reinstall. Compare existing discovery and help with only the allowed additions.
2. Show zero dispatch on wrong store with identical target, swapped operation or schema, fabricated grant, stale plan, digest mismatch, equal expiry, changed leaf or bytes, link, replacement, oversized input and cancellation before entry. Check cap minus one, cap and cap plus one, overflow, malformed PDF, invalid CSV, cancellation during work, expiry on return and short output writes. Assert actual call counts, no false confirmation and no leaks under tracking and failing allocators.
3. Race two real writers at one generation and invoke against revoke. Check one winning mutation and no stale dispatch. Cut at stage, sync, rename and acknowledgement. Reopen independently. Check old or new complete state, uncertain status, no replay and no fallback on missing, truncated, corrupt, wrong-owner or substituted heads.
4. Add a runnable Lean theorem beside the owner. For arbitrary generations and times prove successful admission implies exact owner, store, capability, target and generation equality, active state, strict expiry and all requested bounds within grant and linked ceilings. Derive stale-generation exclusion. Include a positive witness. Check pristine, targeted relaxed expiry failure at that theorem and restored success without proof holes. This covers the pure predicate only.
5. Model lifecycle and invocation in Quint. Record init and each operation with all inputs. Check grant invalidation, monotone generations, no dispatch on refusal and confirmation only after matching completion. Generate deterministic Rust simulator witnesses for every edge including stale races, expiry equality, cancellation and unknown publication. Replay decoded inputs through public production Odin decisions from a separate consumer. Compare state, grant, generation, refusal, call count and receipt after init and every step. Require named divergences for mutants dropping owner, target, pin or generation checks, admitting equal expiry or downgrade, retaining grants and confirming cancellation or uncertainty. Compilation failures do not count. Minimize real regressions under tests.
6. Exercise the public API externally. Check compiler dependency closures with the package design helper before and after. Catalog may import pure Anydoc only among project packages. Require host to reach catalog and real handlers. Exclude providers, workers and network clients from both closures. Check CLI linkage separately. Preserve existing proof and import gates.

## Integration handoff

After approval add `verify:connector-host` to `mise.toml` and the test aggregate following `verify:document-operator` and its Raven shell conventions. Require pinned prerequisites and every check above. Keep dependency gitlinks and unrelated lanes untouched. Resolve `root=$(python3 -B scripts/odin_paths.py)` before HOME changes. Use `mktemp -d "$root/run.XXXXXXXX"` for isolated HOME, TMPDIR, TMP, TEMP and fixtures. Separate binaries, traces and proof scratch under distinct owned `.raven` paths. Clean only owned scratch and run paths. Retain evidence.

Verification owns `git diff --check HEAD` and `mise run --jobs 1 verify:connector-host ::: verify:document-operator`. The coordinator owns integrated `mise run test`. Record revision, per-route results, mutant witnesses, exit statuses and complete log paths. Missing evidence leaves acceptance open. Require independent final review.

## Implementation status

The host, catalog registration, tests, Quint model, Lean theorem, replay, oracle and gate are written. `verify:connector-host` is wired into `mise.toml` and the test aggregate. Nothing here has been compiled or run. No check result exists yet and acceptance stays open.

Retry notes for the next attempt:

- The pins step recomputes and checks `odin/connectors/host/pins.lock`. Changes to fingerprinted adapter or handler sources, or to the PDF revision, require updated pins. Retain a superseded pin as an `old` line so existing stores remain readable and the slot cannot authorize execution.
- Root discovery in the operator was not extended. `noko connector list` is the only place the three operations appear. The root help check asserts that no connector text leaks into it.
- The store protocol reimplements the localconfig confined protocol for this package. It does not reuse that code.
- Gmail, providers and dependency gitlinks are untouched.
