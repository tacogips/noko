# Noko packages from GitHub

Design for slice `noko-package-github` (audit item N22), base commit `a7b0d28`. Rust reference: `3c7ee38`, read with `git show`.

Status: design. Nothing below has been built or run, except the look at `git archive` output in section 3.

## 1. Outcome

```
noko package checkout https://github.com/OWNER/REPO[/tree/REF/PATH]   # install, as in Rust
noko package install  https://github.com/OWNER/REPO[/tree/REF/PATH]   # the same, new spelling
noko package update   NAME | URL                                      # take the newest commit of REF
noko package ci [NAME], install --locked [NAME | URL]                 # replay the exact locked commit
```

Journey: a user installs a package that lives in a folder of a public repository. The lockfile records the address, the branch and the full commit. A colleague runs `noko package ci` later, after the branch has moved, and gets the same commit and the same files, or a refusal. `update` moves the pin forward.

## 2. Verified current gap

| Fact | Where |
| --- | --- |
| `install URL` is refused | `odin/pkgstore/local/verbs_darwin.odin:85` |
| `ci` and `update` refuse a locked `GitHub` entry | `verbs_darwin.odin:201-202` (`reacquire`) |
| `checkout URL` is refused; `checkout NAME` copies an installed tree | `verbs_darwin.odin:324` |
| The lockfile reader already admits kind `GitHub`, but the store never reads or writes `gitRevision` or `branch` | `lock_darwin.odin:154`, `new_entry` |
| `list` and `status` already admit `branch`, `gitRevision` and kind `GitHub`, and fingerprint them | `odin/pkgcli/installed_darwin.odin:17-19`, `:91` |
| `Pin` has no revision | `odin/pkgstore/decide.odin`, `Pin` |
| The ZIP reader accepts only archives Noko wrote (fixed date, one method, no comment) | `odin/pkgarchive/read.odin:38`, `:62-66` |
| No package code uses the network | no import of `connectors/transport` in `odin/pkg*` |
| `--source` without a name compares every locked package, so it refuses any lockfile with two packages. Rust picks the unique match | `verbs_darwin.odin:216-238`; Rust `package/local.rs`, `ci` |
| Two suites run the shipped binary with a valid GitHub address and expect a refusal. **They would contact GitHub after this change and must be edited** | `tests/package_store/cli.py:138`, `:280`; `tests/package_lifecycle/cli.py:29` |

What Rust did (`crates/core/noko-pkg/src/github.rs`, `materialize.rs:561`, `src/commands/work/package/local.rs`):

- strict address grammar, no URL normalization;
- `git clone --depth 1 --filter=blob:none [--sparse] [--branch REF]`, or fetch of the exact commit for a replay;
- `rev-parse HEAD` must be a full commit ID and equal the requested one;
- links and special files inside the package, and links in its path, are refused;
- lock source `{"kind":"GitHub","reference":"https://github.com/O/R.git[/tree/REF/PATH]","gitRevision":"<40 or 64 hex>"}`, entry field `branch`.

## 3. Decision: one HTTPS snapshot instead of the `git` program

Noko downloads `https://github.com/O/R/archive/<ref>.zip` through `connectors/transport`. GitHub answers with a redirect to `codeload.github.com`. The file is the output of `git archive`, which stores the commit ID as the archive comment. So one request gives both the files and the commit they belong to. No API call, no rate-limited endpoint and no race between "which commit" and "which files".

| Wanted | `<ref>` |
| --- | --- |
| locked commit | the full commit ID |
| no branch in the address | `HEAD` |
| `/tree/REF/…` | `refs/heads/REF`; only after a 404, `refs/tags/REF` |

`git clone --branch` accepts branches and tags in the same order.

Checked locally with git 2.56 (`git archive --format=zip` on an annotated tag): the comment is the peeled commit; ordinary files have creator 0 and external attributes 0; executables and links have creator 3 with `0100755` and `0120777`; directories have DOS bit 16; there is a 9-byte time field in `extra`; small files use method 0, others method 8.

**Not verified, because checks use no network:** that the live service still sends the comment, accepts `HEAD`, and redirects only to `codeload.github.com`. Every one of these fails closed with a message if it is wrong.

### Differences from Rust

| Topic | Rust | Here | Why |
| --- | --- | --- | --- |
| Transport | `git` program with the user's configuration, hooks and helpers | connector transport | Owner rule: one HTTP and TLS client. No foreign program runs |
| Private repositories | worked through the user's git credentials | refused; GitHub answers 404 | There is no GitHub sign-in in the credential store. Open item |
| `tools.git_executable` | selects git | not used | No program runs |
| Amount downloaded | only the package folder | the whole snapshot, at most 1 GiB | GitHub has no folder archive |
| `export-ignore`, `export-subst`, Git LFS | working tree content | archive content | Content of `git archive`. A package whose digest depends on them is refused by its digest |
| `install URL` | looked up as a registry name, never found | installs | The slice asks for it |
| Dependencies of `checkout URL` | refused when missing | resolved like `install`, from local registries, else refused | One code path |
| `checkout NAME` | invalid address | keeps the current copy operation | Existing Odin behaviour with tests |
| Output of `checkout URL` | nothing | the report `install` prints; JSON adds `revision` | Same as the other verbs |
| Same address already locked, no `--overwrite` | refused after the clone | refused before the download | Saves a download |
| Links elsewhere in the repository | ignored | ignored | Same |

## 4. Invariants

- **G1** Only `https://github.com/` and `https://codeload.github.com/` are contacted, over the connector transport, without a credential.
- **G2** An address outside the grammar causes no request.
- **G3** The locked revision is the commit named inside the downloaded archive, never the text the user typed.
- **G4** `ci` commits only if name, version, digest, kind, reference **and revision** all equal the lockfile. The lockfile bytes do not change.
- **G5** Nothing outside the package folder is written, and no link is ever created. A link or special file in the package, or a link or file in its path, refuses the whole package.
- **G6** Download, entry count, file size, total size, depth and archive directory all have limits.
- **G7** The store guard is never held during a download. A store that changed meanwhile is refused by the existing byte comparison in `commit`.
- **G8** Every refusal leaves store, lockfile, receipts and database as they were, and removes the staging folder. One refusal keeps it: a published download, because nothing tells whether its name still holds that file. The command names the folder (`an unverified directory was left at PATH`) and requires recovery.
- **G9** No message contains response text or a redirect target.

## 5. Packages and API

| Package | New work | Must not import |
| --- | --- | --- |
| `odin/pkgregistry` | `github.odin`: address grammar. Pure | connectors, vendor, cmd |
| `odin/pkgarchive` | `git.odin`: reader of `git archive` ZIP files. Pure over `Source` | connectors, vendor, cmd |
| `odin/connectors/registry` | `family_github.odin` | transport, vendor |
| `odin/connectors/github` (`connector_github`) | `github.odin`: the download | `pkgstore`, `pkgcli`, `connectors/auth`, `odin/cmd` |
| `odin/pkgstore` | `Pin.revision` | effects |
| `odin/pkgstore/local` | acquisition through an injected service | `connectors/github`, `connectors/registry`, `connectors/auth`, `pkgcli`, `odin/cmd` |
| `odin/cmd/noko/package_store_darwin.odin` | wires the service | - |

`pkgstore/local` gets the download as a service, as it already gets validation, and the test driver can pass a loopback client.
The compiler closure under `odin/connectors` must contain exactly `odin/connectors/secret`
and `odin/connectors/transport`, reached through `runhost` and `pluginexec/local`.
Every direct import from `odin/pkgstore/local` into `odin/connectors` is forbidden.

### 5.1 `pkgregistry/github.odin`

```odin
// branch and path are both set or both empty. All fields borrow the address.
Github_Source :: struct { owner, repository, branch, path: string }

parse_github     :: proc(url: string) -> (s: Github_Source, ok: bool)
github_reference :: proc(s: Github_Source, allocator := context.allocator) -> string
valid_revision   :: proc "contextless" (s: string) -> bool // 40 or 64 bytes of [0-9a-f]
```

Grammar: the exact prefix `https://github.com/`, then parts split at `/`: either 2 parts, or at least 5 with the third equal to `tree`. Every part is 1 to 120 bytes of `[A-Za-z0-9._-]` and is not `.` or `..`. From the fifth part on, `.git` in any letter case is refused. One `.git` suffix of the repository is removed, and the rest must still be a valid part. The path is at most `view.MAX_PATH_BYTES`. A branch name with `/` is not expressible, as in Rust.

Reference: `https://github.com/O/R.git`, plus `/tree/REF/PATH` when set.

### 5.2 `pkgarchive/git.odin`

```odin
MUTANT :: #config(PKGARCHIVE_MUTANT, "")

Git_Status :: enum u8 { Invalid, Ok, Unsafe, Too_Large, Memory } // the zero value is a refusal

Git_Entry :: struct {
	name:                         string, // relative to the package, owned
	directory, executable, stored: bool,
	size, compressed, offset:     u64,    // offset of the local record
	crc:                          u32,
	wire:                         int,    // bytes of the name in the archive
}

Git_Archive :: struct {
	revision: string, // owned
	entries:  [dynamic]Git_Entry, // only those below the package folder, archive order
}

// path "" selects the repository root. On any status but Ok the result is empty.
// An absent folder is Ok with no entries.
read_git_archive    :: proc(source: Source, path: string, max_entries: int, allocator, scratch: mem.Allocator) -> (Git_Archive, Git_Status)
git_archive_destroy :: proc(a: ^Git_Archive)
extract_git         :: proc(source: Source, e: Git_Entry, to: Consumer) -> bool
```

`GIT_DIRECTORY_LIMIT :: 64 * 1024 * 1024` bounds the central directory, which is read once into `scratch` and freed before the return.

### 5.3 `connectors/github`

```odin
MUTANT :: #config(GITHUB_MUTANT, "")
ARCHIVE_LIMIT :: u64(1) << 30

Status :: enum u8 { Failed, Ok, Not_Found, Limited, Http, Refused, Network, Timeout, Tls, Too_Large, File, Cancelled, Memory, Unsupported }
// wait: seconds, -1 when unknown. published: a File result whose file is at path.
Result :: struct { status: Status, http_status: int, wait: i64, published: bool }

// Fills c in place; do not move it. allocator must be thread safe. test is nil in every command.
open_public :: proc(c: ^transport.Client, allocator := context.allocator) -> bool
// Writes one snapshot to the new file path. revision "" follows the branch.
fetch   :: proc(c: ^transport.Client, s: reg.Github_Source, revision, path: string, cancel: ^transport.Cancel = nil) -> Result
message :: proc(r: Result, allocator := context.allocator) -> string
```

### 5.4 `pkgstore` and `pkgstore/local`

- `Pin` gets a last field `revision: string`. `pin_matches` stays plain equality.
- `Services` gets a last field `github: proc(ctx: rawptr, source: reg.Github_Source, revision, path: string) -> string`. `""` means the file at `path` is complete. nil means unavailable.
- `Candidate` and `Entry` get `revision, branch: string`.

## 6. Ownership and failure

- Everything in `pkgstore/local` lives in the arena of `run`. Staging folders belong to `Work` and are removed by `work_destroy` on every return.
- The client belongs to `Package_Store_Host` in `package_store_main`. It is opened on the first download with `runtime.heap_allocator()`, because the transport starts a guard thread and the arena ends earlier. The host is a local of `package_store_main`, is never copied and outlives `pkglocal.run`.
- `read_git_archive` owns its partial entries until it returns Ok. Each failure path destroys them.
- Ctrl-C ends the process as for every other package verb: the store is untouched and a folder may remain in TMPDIR. Rust passed a token that never fires here.

| Situation | Text after `package: ` |
| --- | --- |
| address outside the grammar, any other `scheme://`, `git@…` | `invalid GitHub package URL` |
| 404 (after both refs) | `GitHub repository, branch or commit not found, or it is private` |
| `Rate_Limited`, or final status 429 | `GitHub is limiting requests; try again later`, or `…; try again in N seconds` |
| other status | `GitHub answered with HTTP N` |
| redirect to another host, too many redirects, refused address | `GitHub sent an unexpected answer` |
| resolution, connect, lost connection | `cannot reach GitHub` |
| timeout | `the GitHub download took too long` |
| certificate or TLS | `the connection to GitHub is not trusted` |
| more than 1 GiB | `the GitHub repository is too large` |
| part file, nothing published | `cannot write the GitHub download` |
| file renamed into place, folder not synced (`published`) | `the GitHub download was saved but its folder was not synced; it may be lost in a crash`. The file and its staging folder stay; nothing opens, caches, retries or removes them. The store learns this from `Download.published` of the `github_download` service, not from the message |
| cancelled / memory / unsupported / anything else | `the GitHub download was cancelled` / `out of memory` / `GitHub packages need macOS` / `the GitHub download failed` |
| archive not readable, no commit, bad CRC | `invalid GitHub archive` |
| folder absent, link, special file, unsafe name | `unsafe or missing package directory` |
| over a package limit | `package is too large` |
| `ci` pin differs, a selector disagrees with the selected package, or the entry has no valid revision or a non-canonical reference | `package ci lock mismatch for NAME` |
| `--source` matches no package or several | `locked source does not uniquely match the lockfile` |
| `checkout URL --destination` | `--destination needs the name of an installed package` |

All exit 1.

## 7. Lean and Quint

No new model. The slice adds no state and no transition. `decide`, `commit` and sync are unchanged, and the revision only widens the equality behind the existing `pin` input, which `Pkgstore.lean` (`stale_pin_refused`) and `model.qnt` (`stalePin`) already cover. `verify:package-store-sync` keeps proving and replaying them with the new `Pin`.

The only new arithmetic is the bound of a file record: `offset + 30 + name + compressed <= start of the directory`. Offset and compressed come from 32-bit fields and the name from a 16-bit field, so the sum is below 2^34 and cannot wrap in `u64`. In memory, every length is compared with the rest of the buffer before it is added. The byte-change test in section 8 exercises this over a whole archive.

## 8. Acceptance tests

### Unit tests

`odin/pkgarchive/testdata/git_archive.zip` is a real `git archive` output: 897 bytes, made with git 2.56, decoded from Appendix A. Expected values come from Python's `zipfile`, not from the reader.

| Package | Test | Expectation |
| --- | --- | --- |
| `pkgregistry` | `github_addresses_follow_the_literal_grammar` | Accepts `…/owner/repo`, `…/repo.git/tree/main/pkg/sub` (fields `owner`, `repo`, `main`, `pkg/sub`). Refuses the ten bad addresses of Rust `github_contract.rs::strict_url_grammar`, a trailing `/`, a 121-byte part, `…/tree/main/a/.GIT`, `git@github.com:o/r`, `https://gitlab.com/o/r` |
| `pkgregistry` | `github_references_and_revisions_are_canonical` | `…/o/r` and `…/o/r.git` both give `https://github.com/o/r.git`; the long form gives `https://github.com/owner/repo.git/tree/main/pkg/sub`; parsing a reference gives the same source. Revisions: 40 `a` and 64 `b` pass; 41, 39, empty and 64 `A` fail (Rust `revision_length_tests`) |
| `pkgarchive` | `git_archive_selects_one_folder` | Path `pkg/sub`: revision `658473b8500678b22c5bf25978573e379c074f8b`; entries `a.txt` (41 bytes, deflated, not executable) and `run` (10 bytes, stored, executable); contents are 40 `a` plus newline, and `#!/bin/sh` plus newline. Path `pkg`: `sub`, `sub/a.txt`, `sub/run`. Path `absent` and `pkg/su`: Ok, none |
| `pkgarchive` | `git_archive_refuses_links_and_foreign_layouts` | Unsafe: the empty path (repository root), `other`, `other/l/x`, `pkg/sub/run/x`. Too_Large: `pkg/sub` with `max_entries` 1. Invalid, one changed byte each: a comment digit to `G`, comment length 39, the encryption flag, method 9, a second wrapper name in the last central record, a wrong end signature. A wrong CRC in the entry makes `extract_git` false |
| `pkgarchive` | `git_archive_survives_every_damage` | Every truncation is refused. Every byte changed by `0x01`, `0x80`, `0xff`: no bounds failure and no leak; when Ok, a successful extraction delivers exactly `size` bytes |
| `pkgstore` | `pins_compare_every_field` (extended, count stays 5) | A sixth row that differs only in revision does not match |
| `pkgstore/local` | `github_entries_record_branch_and_revision` | `canonical(entry.raw)` equals the hand-written text in Appendix B; `lock_entry` reads revision and branch back; an entry without them has no `gitRevision` and no `branch` key; `names_source` accepts both spellings of the address and refuses another branch |
| `connector_github` | `archive_addresses_name_one_ref` | The four address forms of section 3, written out |
| `connector_github` | `every_failure_has_its_own_text` | Each row of the table in section 6; `wait` 7 gives `…in 7 seconds` |
| `connector_github` | `the_family_reaches_two_hosts_without_a_credential` | `registry.find("github")`: hosts `github.com`, `codeload.github.com`, empty credential hosts and header |

New counts: `pkgregistry` 4, `pkgarchive` 6, `pkgstore` 5, `pkgstore/local` 4, `connectors/github` 3. The counts in `tests/local_package_contracts/gate.sh`, `tests/package_lifecycle/gate.sh` and `tests/package_store/gate.sh` change with them.

### Loopback journeys

`tests/package_github/check.py` starts two TLS servers on 127.0.0.1 with private certificates for `github.com` and `codeload.github.com`. It builds repositories with the real `git` program in a private folder, serves `git archive` output, and uses the package digest encoder of `tests/local_package_contracts/cli.py`. The driver reaches the servers through transport test grants; every other name has no address. After each successful driver run the **shipped** `noko` must admit the store with `package list`.

| Case | What must hold |
| --- | --- |
| `whole_repository` | `install …/owner/repo` asks `github.com` for `/owner/repo/archive/HEAD.zip`, then `codeload.github.com` once. Lock entry equals the literal in Appendix B without branch. The workflow is in the database. No `Authorization` or `Cookie`; `User-Agent: noko-package/1`. The shipped `package run` succeeds |
| `one_folder` | `checkout …/tree/main/pkg/sub`: only that folder is installed, the executable bit is kept, a link elsewhere does no harm, the lock entry equals Appendix B, JSON output has `command` `checkout` and `revision` |
| `tag` | requests for `refs/heads/v1` (404), then `refs/tags/v1`; an annotated tag records the commit |
| `update` | after a new commit, `update NAME --dry-run` prints the new version and writes nothing; `update URL` moves digest and `gitRevision`, keeps `branch`; the requests use `refs/heads/main` |
| `replay` | after the branch moved, `ci` asks for the locked commit only, restores a deleted tree, and the lockfile bytes are equal; two packages of one commit cause one download; `install --locked URL` with another package in the lockfile selects the right one. With `tool` depending on `lib`, both from GitHub at different addresses, and an unrelated `other`: after both trees are deleted, `install --locked URL-of-tool` restores `lib` and `tool`, reports exactly these two, and leaves the lockfile bytes equal; with `--no-dependencies` it reports only `tool`. The same `install --locked` with the path of a local package that has a dependency succeeds. `ci tool --source URL-of-lib` is `package ci lock mismatch for tool` with zero requests |
| `revision_pinned` | the server answers the locked request with an equal tree under another commit: `package ci lock mismatch for tool` |
| `digest_pinned` | the right comment with changed content: refused, mismatch |
| `links` | a link inside the package, whose digest covers the link as an executable file: `unsafe or missing package directory`; the package folder reached through a link: the same |
| `damaged` | no comment, truncated file with a correct HTTP length, wrong CRC, `..` in a package name, two wrapper folders, a duplicate name: each refused with the text of section 6 |
| `answers` | 404, 403, 500, 429 with `Retry-After: 3600`, a redirect to `evil.test` (that name is never dialed), a body cut short on the first attempt and complete on the second (succeeds) |
| `conflicts` | same address without `--overwrite` is refused with zero requests; `--overwrite` works; a missing dependency is refused; `install --no-dependencies` passes; an interrupted transaction is refused with zero requests |
| `shipped` | the shipped binary, with no server and only requests that end before the network: bad addresses, `--destination` with an address, a locked entry without `gitRevision` in `ci`, the already locked address |

Every refusal compares lockfile, store inventory and database before and after, and checks that TMPDIR has no `noko-package.*`.

### Mutation controls

A clean run comes before and after. Each mutant must fail exactly its case.

| Define | Defect | Fails only |
| --- | --- | --- |
| `PKGSTORE_MUTANT=any_revision` | `pin_matches` ignores the revision | `revision_pinned` |
| `PKGARCHIVE_MUTANT=link_as_file` | a link in the package is read as a file | `links` |
| `GITHUB_MUTANT=heads_only` | no second request for a tag | `tag` |

## 9. The mise task

Add it after `verify:web-fetch` and append `"verify:package-github"` to `[tasks.test] depends`.

```toml
[tasks."verify:package-github"]
description = "Verify packages from GitHub: package boundaries, address grammar, git archive reader, pins, TLS loopback install, checkout, update and replay, the shipped command without network, and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
d="$RAVEN_RUN_DIR"
root="$(pwd -P)"
suite=tests/package_github
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/pkgregistry --require odin/pkgview --forbid odin/connectors --forbid odin/pkgarchive --forbid odin/cmd --forbid vendor
python -B "$deps" odin/pkgarchive --forbid odin/connectors --forbid odin/pkgregistry --forbid odin/cmd --forbid vendor
python -B "$deps" odin/connectors/registry --forbid odin/connectors/transport --forbid odin/connectors/github --forbid vendor --forbid odin/cmd
python -B "$deps" odin/connectors/github --require odin/connectors/transport --require odin/connectors/registry --require odin/pkgregistry --forbid odin/connectors/auth --forbid odin/pkgstore --forbid odin/pkgcli --forbid odin/cmd --forbid vendor/miko --forbid vendor/raven
# Require exactly secret and transport under odin/connectors in the closure,
# and forbid all direct imports from pkgstore/local into odin/connectors.
python -B "$deps" odin/pkgstore/local --require odin/pkgregistry --require odin/pkgarchive --require odin/renameexcl --forbid odin/connectors/github --forbid odin/connectors/registry --forbid odin/connectors/auth --forbid odin/pkgcli --forbid odin/cmd
python -B "$deps" odin/cmd/noko --require odin/connectors/github --require odin/pkgstore/local
for mode in $check_modes; do
  mkdir "$d/$mode"
  for row in pkgregistry:4 pkgarchive:6 pkgstore:5 pkgstore/local:4 connectors/github:3 connectors/registry:2; do
    package="${row%:*}"; count="${row#*:}"
    fixture=$(mktemp -d "$d/$mode/fixture.XXXXXXXX")
    out=$(cd "$fixture" && TMPDIR="$fixture" odin test "$root/odin/$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$fixture/tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests"
  done
  odin build "$suite/driver" -vet -o:"$mode" -out:"$d/$mode/driver"
  python -B "$suite/check.py" run "$d/$mode/driver" "$check_noko" "$d/$mode/run"
done
python -B "$suite/mutants.py" "$check_noko" "$d/mutants"
'''
```

## 10. Implementation instructions

Read `shared/odin-safety/SKILL.md` first. Change nothing in `flowplan`, `flowrun`, `runhost`, `runstore`, `planhost`, `vendor` or `main.odin`.

1. **`odin/pkgregistry/github.odin`.** Implement 5.1. Walk the parts once without allocation. `path` is the rest of the address after the fourth `/`-separated part, so it borrows. Import `view "../pkgview"` for the length limit.

2. **`odin/pkgarchive/read.odin`.** Two refactors without a change of behaviour:
   - `read_end(source, comment: u64 = 0)`: refuse when `source.size < END_SIZE + comment`; `end_at = source.size - END_SIZE - comment`; the field at 20 must equal `comment`.
   - Move the body of `extract` after the offset computation to `@(private) expand(source, at, compressed, size: u64, crc: u32, to: Consumer) -> bool`. `extract` calls it.

3. **`odin/pkgarchive/git.odin`.** `read_git_archive`:
   1. For `n` in 40, 64: `read_end(source, n)`. The first success wins; none is `Invalid`. Read the last `n` bytes; each must be `0-9a-f`.
   2. Directory size 0 is `Invalid`, above `GIT_DIRECTORY_LIMIT` is `Too_Large`. Allocate it with `scratch`, check the error, `defer delete` with `scratch`, read it.
   3. For each of `count` records: at least `CENTRAL_SIZE` bytes left, right signature, disk 0; name, extra and comment lengths fit in the rest. Flags may only contain bits 1, 2, 3 and 11. Method is 0 or 8. The name is not empty and has no NUL. After the last record the position must equal the buffer length.
   4. A trailing `/` means directory. Unix mode is `external >> 16` when the creator byte (offset 5) is 3, else 0. Kind by mode type: `0100000` file, `0040000` directory, `0120000` link, 0 by the slash, anything else other. A directory kind without a slash or a slash without a directory kind is `Invalid`. Executable is mode bit `0100`.
   5. The first name up to and including its first `/` is the wrapper (no `/` is `Invalid`). Every name must start with it. `rest` is the name without wrapper and without the trailing `/`; empty means the wrapper itself: skip.
   6. With a path: `rest == path`, or `path` starts with `rest + "/"`: must be a directory, else `Unsafe`; skip it. `rest` starts with `path + "/"`: the entry name is what follows. Anything else: skip. Without a path the entry name is `rest`.
   7. For a selected entry: a link or other kind is `Unsafe`. Under `MUTANT == "link_as_file"` a link counts as a file here, and only here. A size, compressed size or offset of `CLASSIC32` is `Too_Large`. A directory has size 0. Method 0 needs `size == compressed`. The bound of section 7 must hold. `len(entries) == max_entries` before the append is `Too_Large`. Clone the name, append, check both errors and free the name if the append fails.
   8. Build in a local variable; destroy it on every status but Ok. Publish the cloned revision last.

   `extract_git`: refuse directories; read 30 bytes at `offset`; check the signature, the method and the name length against `wire`; data starts at `offset + 30 + wire + extra`, checked against `source.size`. Stored entries are copied in `CHUNK` pieces with a CRC and length check; deflated ones go to `expand`.

4. **Test data.** Decode Appendix A to `odin/pkgarchive/testdata/git_archive.zip` and check its size of 897 bytes. Tests use `#load`, and copy the bytes before changing them.

5. **`odin/connectors/registry/family_github.odin`.** Id `github`, title `GitHub`, the two hosts, no credential, one operation `{"archive", .Read, "public_repository"}`.

6. **`odin/connectors/github/github.odin`.**
   - `open_public`: `registry.find("github")`; absent is false. `transport.client_open(c, {hosts = family.hosts}, allocator) == .None`. There is no other opener and no test parameter.
   - `archive_url(s, revision, tag: bool, allocator)`, private. The parts need no escaping because the grammar allows only unreserved bytes.
   - `fetch`: refuse a non-empty revision that is not `valid_revision`, and a source that does not survive `parse_github(github_reference(s))`, with `Failed`. Call `transport.download` with GET, the headers `User-Agent: noko-package/1` and `Accept: */*`, the cancel, and limits `body = ARCHIVE_LIMIT`, `connect 10 s`, `head 60 s`, `idle 30 s`, `total 15 min`, `redirects 3`, `attempts 3`. A 404 for `refs/heads` with a branch and no revision is followed by one request for `refs/tags`, except under `heads_only`. A 404 leaves no file, so the same path is free.
   - Map `Failure.code` in one exhaustive `switch` without a default. `Rate_Limited` carries `retry_after`; status 429 has `wait = -1`.
   - No URL, header or body reaches a message.

7. **`odin/pkgstore/decide.odin`.** Add `Pin.revision` and `MUTANT_ANY_REVISION :: "any_revision"`: with it `pin_matches` compares copies whose revision is empty. Fix the positional literals in `replay/main.odin:123` and `pkgstore_test.odin:69-72` with a sixth field, and add the sixth row.

8. **`lock_darwin.odin`.** `Entry` gets `revision, branch`. `lock_entry` reads `source.gitRevision` and `branch`. `new_entry` gets the trailing parameters `revision := ""` and `branch := ""`, writes each key only when it is not empty, and sets the fields. Its return literal is positional: extend it in field order.

9. **`source_darwin.odin`.**
   - `Candidate` gets `revision, branch`. `Work` gets `fetched: [dynamic]Fetched`, `Fetched :: struct {owner, repository, revision, path: string}`.
   - Split `extract_entry`: `open_output(root, name: string, executable: bool) -> i32` creates the parents and the new file; both extraction paths use it.
   - `github_archive(w, source, revision) -> (path, err)`: for a pinned revision return a file already fetched by this command for the same owner, repository and revision. Otherwise make a stage, call the service for `join(stage, "source.zip")`, and remember a pinned one.
   - `admit_github(w, source, revision) -> (Candidate, string)`: nil service is `GitHub package sources are not available`. Open the file as `admit_archive` does. `read_git_archive(…, source.path, ENTRY_LIMIT, context.allocator, runtime.heap_allocator())`. `Unsafe` or no entries is `unsafe or missing package directory`; `Too_Large` is `package is too large`; the rest is `invalid GitHub archive`. For each entry apply `view.safe_inventory_path` and the depth, file and total limits exactly as `admit_archive`, then extract into `join(new stage, "tree")`; a failure to create or extract is `invalid GitHub archive`. An existing directory is fine, an existing file is a failure. Then `admit_directory(w, tree, KIND_GITHUB, reference)`, and set `revision` from the archive and `branch` from the source.
   - `admit_github` does not compare the revision with the request. The pin does, so there is one place to get right.

10. **`verbs_darwin.odin`.**
    - `report` takes `revision` from the entry and adds the JSON member only when it is not empty. Text output is unchanged.
    - `install` gets `command: string` (`"install"` or `"checkout"`) for the report. For a remote target, before anything else: parse the address; refuse a pending journal; read the lockfile; refuse when an entry has kind `GitHub` and the same reference without `--overwrite`, with the existing text. `root_candidate` then calls `admit_github` for a remote target. The later lockfile read and checks stay as they are.
    - Pass `c.revision, c.branch` to both `new_entry` calls.
    - `names_source(w, e, typed) -> bool`: for `GitHub`, parse `typed` and compare its reference with `e.reference`; otherwise the present `lexical` comparison. `selectors_agree` uses it.
    - `ci` without a name and with `o.source`: exactly one entry must satisfy `names_source`, else the text of section 6; then continue as if its name had been given. As with a name, dependencies are added only when `with_dependencies` is true (`install --locked` without `--no-dependencies`).
    - `ci`: run `selectors_agree` in its own loop before the first `reacquire`. When one package was selected, by name or by `o.source`, check **only the entry with that name** and skip its dependencies: the selectors describe the requested package, and a dependency has its own source and registry. Without a selected package (`ci`, `ci --registry ID`) check every entry. This is Rust `src/commands/work/package/local.rs`, the loop with `selected_name`. The present loop checks each entry, so it would refuse `install --locked URL` for every package with a dependency. The pin comparison after `reacquire` still covers all entries, dependencies included.
    - `reacquire` gets `pinned: bool` (`ci` true, `update` false). Case `KIND_GITHUB`: parse `e.reference`, else `invalid GitHub package URL`. When pinned, an invalid revision or a reference that is not canonical is `package ci lock mismatch for NAME` without a request. Then `admit_github` with the revision when pinned, `""` otherwise. The final `case:` stays a refusal.
    - Both `Pin` literals in `ci` get the revision.
    - `update` with a remote target: parse it and find the entry with kind `GitHub` whose parsed reference is equal; not found is `package URL is not installed`. After that use `old.name` everywhere.
    - `dispatch`, `.Checkout`: a remote target with `o.destination` is refused, otherwise it runs `install(w, o, paths, "checkout")`. Remove the refusal inside `checkout`.

11. **`types_darwin.odin`.** Add `Services.github` with its contract in the comment, and correct "Offline" comments in this file and in `source_darwin.odin`.

12. **`odin/cmd/noko/package_store_darwin.odin`.** `Package_Store_Host` gets `client: transport.Client` and `connected: bool`. `package_github_service` opens on first use with `runtime.heap_allocator()`, calls `fetch`, and returns `""` or `message`. State the owner in a `// lifetime:` comment. `package_store_main` closes the client with `defer` when connected. The `Services` and host literals become named. Add the address form to `install`, `checkout` and `update` in `PACKAGE_STORE_USAGE`. In `package_store_darwin_test.odin` extend the three existing tests with an address as the operand of `install`, `checkout` and `update`; add no test, so the count of 3 stays.

13. **`tests/package_github/driver/main.odin`.** Copy the setup of `tests/web_fetch/driver/main.odin`. Usage: `driver CONFIG VERB [TARGET] [flags]`, flags `--overwrite --dry-run --json --no-dependencies --locked --source S`. The config has `cwd`, `home`, `db`, `grants`, `roots`. It calls `pkglocal.run` with `validate` and `verify_scope` through `pkgcli.run`, as the command does, and `github` through `connector_github.fetch` over a client that the driver opens itself with `transport.client_open` and its `Test_Setup`. The injected resolver returns no address. It writes both streams, each dial to stderr as `dialed …`, and exits with the code; its own errors exit 70.

14. **`tests/package_github/check.py`, `mutants.py`.** Structure of `tests/web_fetch`. Use `Pki.generate(home, domain=…)`, and `Server(..., script=function)` keyed on the request path. Create repositories with `git` from `PATH`, `GIT_CONFIG_GLOBAL=/dev/null`, `GIT_CONFIG_NOSYSTEM=1`, `HOME` in the case folder, fixed author and dates. Hand-made archives for `damaged` come from `zipfile` with the comment set; damage bytes afterwards. In `links` compute the digest with the link target as content and the executable flag 1, so that the mutant really installs it. `shipped` is excluded from the mutant runs. Compile modes come from `scripts/check_modes.py`.

15. **Existing suites.** Replace the valid address in `tests/package_store/cli.py:138` and `:280` and `tests/package_lifecycle/cli.py:29` with `https://github.com/owner/repo/tree/main` and expect `invalid GitHub package URL`. Update the unit counts named in section 8. Search `tests` for other uses of a valid GitHub address with `install`, `checkout`, `update` or `ci`.

16. **`mise.toml`.** Section 9, nothing else.

17. **Documents.** One paragraph in `ODIN-PACKAGES.md` after `connectors/web`; a sentence under "Not there yet" in the connector guide that GitHub is anonymous; mark the first open item in `noko-legacy-package-store-sync.md` and the GitHub part of the open list in `noko-package-lifecycle.md` as done here.

18. Run the type check from the brief and repair every finding. **Precondition:** this checkout has no `vendor/odin-http-client/.raven/tls`, which the task `build:http-tls` prepares. Until it exists, `odin check` fails at the unchanged base commit with `Path does not exist: ../../.raven/tls` for every package that reaches the HTTP client: `odin/cmd/noko`, `odin/pkgstore/local`, `odin/connectors/github` and the driver. The workflow owner must prepare it; this is not a defect of the slice, and no import may be changed to avoid it. `pkgregistry`, `pkgarchive`, `pkgstore` and `connectors/registry` check without it. Write `notes/implementation.md` with every test marked NOT RUN. Likely build-phase trouble: the transport's request header rules for `Accept`, the unit counts, `deps.py` on the new package, and the exactness of the mutant cases.

## 11. Left open

- **Private repositories.** Needs a GitHub sign-in in `connectors/auth`. The transport already drops a credential on the redirect to `codeload.github.com`.
- **Registry archives and index refresh.** Rust also installs a registry record that has only `archiveURL` and `archiveSHA256` from a release, and refreshes `registry-index.json` from `raw.githubusercontent.com`. Both have another trust rule (a digest from the index) and other hosts. Today such a record is refused, and it stays refused.
- **Pre-install scan, plugin packages, skill projection.** As before.
- **Branch names with `/`.** Not expressible in Rust either.
- **The live service.** See section 3. The first real download needs the owner's consent.
- **Gekko gaps.** None; this slice has no user interface.

## Appendix A: `git_archive.zip`

Folder `r-1/`, with `other/l` (link to `../pkg`), `pkg/sub/a.txt` and `pkg/sub/run`. Base64:

```
UEsDBAoAAAAAAIIYIlwAAAAAAAAAAAAAAAAEAAkAci0xL1VUBQABpTVXaVBLAwQKAAAAAACCGCJcAAAAAAAAAAAAAAAACgAJAHIt
MS9vdGhlci9VVAUAAaU1V2lQSwMECgAAAAAAghgiXC/F6gsGAAAABgAAAAsACQByLTEvb3RoZXIvbFVUBQABpTVXaS4uL3BrZ1BL
AwQKAAAAAACCGCJcAAAAAAAAAAAAAAAACAAJAHItMS9wa2cvVVQFAAGlNVdpUEsDBAoAAAAAAIIYIlwAAAAAAAAAAAAAAAAMAAkA
ci0xL3BrZy9zdWIvVVQFAAGlNVdpUEsDBAoAAAAIAIIYIlxeiRp5BwAAACkAAAARAAkAci0xL3BrZy9zdWIvYS50eHRVVAUAAaU1
V2lLTCQOcAEAUEsDBAoAAAAAAIIYIlwdnfsECgAAAAoAAAAPAAkAci0xL3BrZy9zdWIvcnVuVVQFAAGlNVdpIyEvYmluL3NoClBL
AQIAAAoAAAAAAIIYIlwAAAAAAAAAAAAAAAAEAAkAAAAAAAAAEAAAAAAAAAByLTEvVVQFAAGlNVdpUEsBAgAACgAAAAAAghgiXAAA
AAAAAAAAAAAAAAoACQAAAAAAAAAQAAAAKwAAAHItMS9vdGhlci9VVAUAAaU1V2lQSwECFwMKAAAAAACCGCJcL8XqCwYAAAAGAAAA
CwAJAAAAAAABAAAA/6FcAAAAci0xL290aGVyL2xVVAUAAaU1V2lQSwECAAAKAAAAAACCGCJcAAAAAAAAAAAAAAAACAAJAAAAAAAA
ABAAAACUAAAAci0xL3BrZy9VVAUAAaU1V2lQSwECAAAKAAAAAACCGCJcAAAAAAAAAAAAAAAADAAJAAAAAAAAABAAAADDAAAAci0x
L3BrZy9zdWIvVVQFAAGlNVdpUEsBAgAACgAAAAgAghgiXF6JGnkHAAAAKQAAABEACQAAAAAAAQAAAAAA9gAAAHItMS9wa2cvc3Vi
L2EudHh0VVQFAAGlNVdpUEsBAhcDCgAAAAAAghgiXB2d+wQKAAAACgAAAA8ACQAAAAAAAQAAAO2BNQEAAHItMS9wa2cvc3ViL3J1
blVUBQABpTVXaVBLBQYAAAAABwAHAM4BAAB1AQAAKAA2NTg0NzNiODUwMDY3OGIyMmM1YmYyNTk3ODU3M2UzNzljMDc0Zjhi
```

Layout: local records from 0, central directory at 373 (462 bytes), end record at 835, comment at 857.

## Appendix B: lock entry

`D` is the package digest, `R` the 40-digit commit. One line, keys sorted:

```
{"branch":"main","dependencies":[],"integrity":{"algorithm":"sha256","digest":"D","format":"noko-pkg-sha256-v1"},"kind":"workflow","name":"tool","plugins":[],"source":{"gitRevision":"R","kind":"GitHub","reference":"https://github.com/owner/repo.git/tree/main/pkg/sub"},"version":"1.0.0"}
```

For a whole repository there is no `branch` and the reference is `https://github.com/owner/repo.git`.
