# Legacy memory compatibility for default root and input output

This document specifies the integration design for legacy `noko memory` record and version defaults, payload file input, absent database metadata, and version output flags. Implementation waits for independent review approval of this design. The historical Rust reference is `a5e62e1a:src/commands/maintenance/memory.rs` and `a5e62e1a:src/composition/env.rs`. The active storage backend is pinned Hako SQLite in `vendor/hako/.raven/libhako_sqlite.a` with no Turso and no system SQLite library.

## Scope and limitations

This design restores legacy caller compatibility for twelve record and version verbs (`save`, `update`, `load`, `search`, `tags`, `related-ids`, `metadata`, `history`, `show-version`, `restore-version`, `undo`, `redo`) while preserving the existing explicit-root safety contract on `retire-history` and the existing raw `memorycli` surface.

The following items remain explicitly out of scope and continue to refuse with no silent fallback.

* Legacy Rust SQLite v7 and v8 database migration, backfill, or automatic conversion remain refused as incompatible.
* `--output text` human-formatted rendering remains refused with usage exit 2 on all version verbs.
* `--all-workflows`, `--registered-at`, `--history-retention`, `--offset`, `--sort`, `--diff-against`, non-literal regex search patterns, and floating-point JSON numbers remain refused.
* Non-Darwin store implementations are not added here.

## Package boundaries and ownership

All existing packages keep their current dependency graph and invariants. `odin/memoryrecords/types.odin`, `odin/memoryrecords/versions.odin`, `odin/memoryrecords/json.odin`, `odin/memoryrecords/proofs/Records.lean`, `odin/memoryrecords/proofs/Versions.lean`, `odin/memoryrecords/model.qnt`, `odin/memoryrecords/versions.qnt`, and `odin/memorycli/` remain untouched.

* `odin/cmd/noko/memory_records_darwin.odin` (new) isolates `HOME` environment capture at the binary boundary via `posix.getenv("HOME")` and invokes `memoryrecordcli.run_with_home`. `odin/cmd/noko/main.odin` delegates its `.Record` dispatch branch to this helper while keeping raw `memorycli.run` and `memoryrecordcli.reject` intact.
* `odin/memoryrecordcli/parse.odin` stays strictly IO-free and free of `getenv`. It keeps public `parse :: proc(args: []string, allocator := context.allocator) -> (cmd: mr.Command, usage: Usage)` and `route :: proc(args: []string, allocator := context.allocator) -> Route` intact. It adds an internal `parse_request` taking an explicit `allow_version_output: bool` parameter and returning `cmd: mr.Command`, `meta: Request_Meta` (carrying `has_explicit_root: bool` and `payload_file: string`), and `usage: Usage`, plus the pure policy decision `decide_legacy_policy` used by both production dispatch and formal replay. Legacy public `parse()` wraps `parse_request(args, false, allocator)` so existing unit contracts stay intact, while `route()` and `run_with_home()` pass `allow_version_output = true`.
* `odin/memoryrecordcli/run_darwin.odin` stays free of `getenv`. It keeps public `run :: proc(args: []string, out_fd, err_fd: i32) -> int` intact by forwarding to `run_with_home(args, "", out_fd, err_fd)`. It reads bounded regular `--payload-file` inputs before calling `mr.canonicalize` and before touching any storage directory or database.
* `odin/memoryrecords/store/store_darwin.odin` and `odin/memoryrecords/store/fs_darwin.odin` stay free of `getenv`. Public `execute :: proc(cmd: ^mr.Command, allocator := context.allocator) -> (out: []u8, err: Error)` remains unchanged for direct callers and explicit `--memory-root` requests. New public `execute_ambient :: proc(cmd: ^mr.Command, home: string, allocator := context.allocator) -> (out: []u8, err: Error)` handles ambient `$HOME/.noko/nokoapp/memory` resolution, `O_NOFOLLOW` component walking, mode `0700` verification, and save-only directory creation.

All memory allocations in CLI parsing, payload file reading, and store execution use scoped `virtual.Arena` allocators released on exit, and store output ownership remains a single caller-allocated `[]u8` freed with `store.destroy_output`.

## Ambient root resolution and explicit precedence

For the twelve non-retire verbs (`save`, `update`, `load`, `search`, `tags`, `related-ids`, `metadata`, `history`, `show-version`, `restore-version`, `undo`, `redo`), `--memory-root` is optional in `allowed(verb)`.

* When `--memory-root` is present, it must be an absolute path (`len >= 1`, `len <= mr.MAX_ROOT_BYTES`, `value[0] == '/'`) or `parse` returns `.Bad` (exit 2). Explicit `--memory-root` always takes precedence over `HOME`, even if `HOME` is unset, relative, or unsafe. Explicit roots are never auto-created and continue through `open_root` with existing canonical `realpath`, mode `0700`, ownership, and `flock` checks.
* When `--memory-root` is absent on `retire-history` (or relative on `retire-history`), `parse` returns `Usage.Incomplete` (exit 1) before any environment or filesystem access. `retire-history` never uses ambient `HOME`.
* When `--memory-root` is absent on any of the twelve non-retire verbs, `run_with_home` calls `store.execute_ambient(&cmd, home)`.

`execute_ambient` rejects disallowed verbs, validates `home` and the resolved command, and walks `home`, `.noko`, `nokoapp`, and `memory` without following symlinks.

1. Immediately refuse `cmd.verb == .Retire_History` with `.Invalid` before any environment or filesystem access so direct callers cannot bypass the explicit-root requirement.
2. Reject empty `home`, relative `home`, NUL bytes, trailing slash, or any path where `len(home) + len("/.noko/nokoapp/memory") > mr.MAX_ROOT_BYTES` with `.Unsafe` (exit 1).
3. Copy `cmd^` into a local command with `root` set to `<home>/.noko/nokoapp/memory` and validate it with `mr.valid_command` before creating any directories or emitting absent-DB responses, returning `.Invalid` on failure. Reject any database path where `len(root) + 1 + len(db_name) > MAX_PATH` with `.Unsafe`.
4. Verify `posix.realpath(home)` equals `home` so symlinked or non-canonical `HOME` fails closed with `.Unsafe`.
5. Open `home` with `posix.open(chome, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})` and verify via `posix.fstat` that `st.st_uid == posix.geteuid()`, it is a directory, and group/other write bits are clear (`(sys_mode(st) & 0o022) == 0`). Refuse otherwise with `.Unsafe`.
6. Walk each relative component `".noko"`, `"nokoapp"`, `"memory"` from the current directory descriptor using `posix.openat(parent, part, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})`.
7. If a component exists, verify via `posix.fstat` that `sys_mode(st) == 0o040700` and `u32(st.st_uid) == u32(posix.geteuid())`. Any symlink (`ELOOP`), non-directory (`ENOTDIR`), wrong mode, or foreign owner fails closed with `.Unsafe`. Never call `posix.fchmod` on a pre-existing directory.
8. If a component is missing (`ENOENT`), behavior depends strictly on the verb.
   * For `.Save`, first check `len(resolved_cmd.related) > 0` and refuse `.Link` without creating any directory. Otherwise create each missing component with `mkdirat(parent, part, 0o700)`. When `mkdirat` succeeds, open the new component with `{.DIRECTORY, .NOFOLLOW, .CLOEXEC}`, apply `posix.fchmod(fd, 0o700)`, and verify `fstat` mode `0o040700` and `geteuid()` ownership before advancing. If `mkdirat` fails with `EEXIST` from a concurrent race, do not call `posix.fchmod`, open the existing entry with `{.DIRECTORY, .NOFOLLOW, .CLOEXEC}`, and verify existing `0o040700` mode and `geteuid()` ownership (failing closed with `.Unsafe` otherwise). Once the leaf `memory` directory is open and verified, acquire the cooperating `flock` on it and enter the shared `serve` body (`check_sidecars`, `stat_private`, then `create` if `!found` or `check_header`/`open_db`/`dispatch` if `found`).
   * For `.Metadata`, close descriptors without creating anything and emit `{"databasePath":"<home>/.noko/nokoapp/memory/<id>.sqlite","memoryId":"<id>"}\n`.
   * For `.Load`, `.Search`, `.Tags`, `.Related_Ids`, close descriptors without creating anything and emit the empty query JSON (`{"records":[]}\n`, `{"tags":[]}\n`, or `{"relatedIds":[]}\n`).
   * For `.Update`, `.History`, `.Show_Version`, `.Restore_Version`, `.Undo`, `.Redo`, close descriptors without creating anything and return `.Not_Found` (exit 1).
9. When all three ambient components already exist and pass `0700` and ownership checks, acquire `flock` on the `memory` directory descriptor and enter the same shared `serve` body (`check_sidecars`, `stat_private`, then `create` if `!found` or `check_header`/`open_db`/`dispatch` if `found`) with the resolved command identically to an explicit root.

## Payload file input on save and update

`odin/memoryrecordcli/parse.odin` adds `Flag.Payload_File` mapped to `"--payload-file"` (singleton, not in `REPEATED`).

* `allowed(.Save)` and `allowed(.Update)` include both `.Payload_Json` and `.Payload_File` in `all` and require neither unconditionally in `required`. After scanning arguments, `parse_request` requires `(.Payload_Json in seen) != (.Payload_File in seen)` for `.Save` and `.Update`. Supplying both or neither returns `Usage.Bad` (exit 2).
* All other eleven verbs omit `.Payload_File` from `all`, so passing `--payload-file` on `load`, `search`, `tags`, `related-ids`, `metadata`, or version verbs continues to exit 2.
* `--payload-file` values must be non-empty valid UTF-8 without NUL bytes and at most `mr.MAX_FILE_BYTES` (1024 bytes). Both relative and absolute file paths are accepted. `parse` and `route` never open or stat the file.
* In `run_darwin.odin`, when `meta.payload_file != ""`, `read_payload_file` opens the path with `posix.open(cpath, {.RDONLY, .NOFOLLOW, .NONBLOCK, .CLOEXEC})`, verifies via `posix.fstat` that it is a regular file (`(sys_mode(st) & 0o170000) == 0o100000`) with `st.st_size >= 0 && st.st_size <= mr.MAX_JSON_BYTES`, and reads bounded bytes up to `mr.MAX_JSON_BYTES + 1` while retrying `EINTR`.
* File open failure, symlink (`ELOOP`), non-regular file (directory, FIFO, `/dev/null`), read error, or size above `mr.MAX_JSON_BYTES` exits 1 with a bounded diagnostic (`"noko: error: reading payload file failed\n"`) without leaking file bytes and before any store or directory call.
* Loaded bytes pass through `mr.canonicalize(raw_text, arena_allocator)` which validates strict UTF-8, Unicode strings and surrogate pairs, JSON syntax, integer bounds, depth, value count, and recursive UTF-8 key sorting. Invalid JSON or UTF-8 exits 2 with `"noko: error: invalid memory record arguments\n"` before any store or directory call.

## Absent database metadata

In `odin/memoryrecords/store/store_darwin.odin`, when `stat_private(dir, &file)` reports `!found` (absent `<id>.sqlite` inside an already verified private explicit or ambient root, with `check_sidecars` passing), the store behaves as follows.

* `.Metadata` emits `{"databasePath":"<root>/<id>.sqlite","memoryId":"<id>"}\n` and exits 0 without creating any file.
* When `<id>.sqlite` exists (`found == true`), `.Metadata` continues to run `check_header`, `open_db`, and `validate(db, cmd.memory_id, a)` inside a transaction so unsafe permissions, symlinks, foreign schemas, identity mismatches, and corrupt databases continue to fail with their existing error codes and diagnostics.
* `tests/memory_records/cli_check.py` line 277 is updated from expecting `.Not_Found` on an empty explicit root to asserting the exact absent-DB metadata JSON line while confirming `os.listdir(empty) == []`.

## Version output flag and raw coexistence

In `odin/memoryrecordcli/parse.odin`, `allowed(verb, allow_version_output)` adds `.Output` to `all` for `.History`, `.Show_Version`, and `.Restore_Version` alongside `.Undo` and `.Redo` when `allow_version_output` is `true`.

* `route()` and `run_with_home()` call `parse_request(args, true, allocator)` so `noko memory history`, `show-version`, `restore-version`, `undo`, and `redo` accept `--output json` and `--output=json` end-to-end.
* Public `parse()` calls `parse_request(args, false, allocator)` so existing direct callers and `tests/memory_versions/unit/versions_test.odin` keep their legacy contract where `show-version --output json` returns `Usage.Bad`.
* `--output text` and any other value remain rejected with `Usage.Bad` (exit 2) in both modes.
* `VERB_HELP` strings in `run_darwin.odin` are updated to show optional `[--memory-root DIR]`, `(--payload-json JSON | --payload-file FILE)` on `save`/`update`, and `[--output json]` on all five version verbs while preserving the `Usage: noko memory <verb> ID` prefix.
* Raw `memorycli` coexistence on `update` and `history` remains strictly disjoint in `route()`. Raw `update` and `history` reject positional arguments and require `--store`, `--scope`, and `--key`. Record `update` and `history` require one positional `ID` and `--record-id` even when `--memory-root` is omitted. Standalone `update --help`, `history --help`, and bare `history` stay owned by `.Raw`, and mixed or incomplete forms stay `.Reject`.

## Formal verification and negative controls

Existing proofs (`Records.lean`, `Versions.lean`) and Quint models (`model.qnt`, `versions.qnt`) remain unchanged and intact. A focused pure decision model is added for the new policy surface.

* Production policy function `decide_legacy_policy` in `odin/memoryrecordcli/parse.odin` encodes the typed decision over `(verb, root_arg, home_state, db_exists, has_links, payload_src, output_fmt)` returning `(outcome, root_choice, dir_effect, db_effect, payload_mode)`. It supports compile-time `#config(LEGACY_MEMORY_MUTANT, "")` (empty in all shipped builds) for negative controls.
* `tests/memory_defaults/proofs/Defaults.lean` proves seven theorems without holes (`sorry`, `admit`, `axiom`, `native_decide`, `unsafe`, `implemented_by`, `opaque` banned) covering explicit root precedence, `retire-history` explicit-root requirement, save-only ambient auto-creation, fail-closed unsafe/missing `HOME`, `--payload-json`/`--payload-file` mutual exclusion, absent-DB metadata and zero-creation reads, and `--output json` versus `--output text` rules.
* `tests/memory_defaults/defaults.qnt` models the state machine over ambient/explicit invocations with invariant `safe` (verifying `ambient_dirs_created` and `db_created` only transition on valid ambient `save` without links). Seven deterministic `_run$` witnesses (`--seed=12345`) plus ten fixed-seed random traces (`--seed 1..10`, `--max-steps 25`) are generated and replayed through `tests/memory_defaults/replay/main.odin` calling production `memoryrecordcli.decide_legacy_policy`.
* Four targeted negative-control mutants (`auto_create_metadata`, `retire_ambient`, `allow_both_payloads`, `allow_output_text`) must fail replay on their respective witnesses and shrink cleanly via `vendor/raven/quint-odin/shrink.py`.

## Verification gate and regression coverage

A new task `verify:legacy-memory` is added to `mise.toml` with `depends = ["noko:raven", "verify:packages", "build:hako-sqlite"]` and added to `[tasks.test].depends`. It runs `python -B tests/memory_defaults/check.py` under `.raven/raven builds run` with evidence logs under `.raven/legacy-memory-check.*`.

`tests/memory_defaults/check.py` performs the complete verification sequence.

1. Package boundary checks (`deps.py`) for `odin/memoryrecordcli`, `odin/memoryrecords/store`, `odin/cmd/noko`, and `tests/memory_defaults/replay`, plus source guards confirming no `getenv` in `memoryrecordcli` or `memoryrecords/store` and pinned Hako SQLite linkage only.
2. Lean proof verification via `.raven/raven lean prove tests/memory_defaults/proofs/Defaults.lean` with banned-keyword check.
3. Counted unit tests in `odin/memoryrecordcli` under both `-o:none` and `-o:speed` with `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` and `-define:ODIN_TEST_THREADS=1` (updating `UNIT_COUNTS["cli"]` in `tests/memory_records/check.py` to match the new exact test count).
4. Quint check, deterministic witnesses, fixed-seed runs, production Odin replay (`-o:speed`), and mutant negative controls with shrink verification.
5. Real `noko` builds in `-o:none -debug` and `-o:speed` via `scripts/noko_artifact.py` with `-vet -vet-packages:main,memorycli,memoryrecords,memoryrecordstore,memoryrecordcli`, verifying linkage (`otool -L` and `nm`), followed by `tests/memory_defaults/cli_check.py`.

`tests/memory_defaults/cli_check.py` exercises real `noko memory` processes against isolated fixture `HOME` directories under `RAVEN_RUN_DIR` (never touching real user memory).

* End-to-end round trips of all twelve non-retire verbs without `--memory-root`, verifying persistence in `$HOME/.noko/nokoapp/memory/<id>.sqlite` (mode `0600`, private `0700` parent directories, Hako SQLite schema, `versions`, and `heads` via independent Python `sqlite3`).
* Explicit `--memory-root` precedence over both valid and invalid/unset `HOME`, verifying ambient storage is untouched.
* `retire-history` refusal when `--memory-root` is omitted or relative even with a valid `HOME`.
* Unicode `--payload-file` on `save` and `update` (multi-byte UTF-8, `\uXXXX` escapes, key sorting), mutual exclusion with `--payload-json`, rejection on non-write verbs, and fail-closed refusal on missing, symlinked, directory, `/dev/null`, oversized, invalid UTF-8, and invalid JSON files with zero directory or DB creation.
* Absent-DB `metadata` returning `{"databasePath":"...","memoryId":"..."}` with zero creation on both absent ambient roots and empty explicit roots, plus retained refusals for unsafe permissions, symlinks, foreign schemas, wrong identity, and corrupt databases.
* Zero-creation checks on absent ambient root for `load`, `search`, `tags`, `related-ids`, `update`, `history`, `show-version`, `restore-version`, `undo`, `redo`, and `save --related-id`.
* Fail-closed refusals on unset, empty, relative, symlinked, group/world-writable `HOME`, and symlinked, non-`0700`, or non-directory `.noko`/`nokoapp`/`memory` components.
* `--output json` and `--output=json` acceptance and `--output text` refusal on `history`, `show-version`, `restore-version`, `undo`, and `redo` (also covered in `tests/memory_versions/cli_check.py`).
* Raw `memorycli` coexistence on `update` and `history` alongside ambient record `update` and `history`.
