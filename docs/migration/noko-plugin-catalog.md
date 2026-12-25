# Noko plugin catalog: installed nodes and HTTPS download

Design for slice `noko-plugin-catalog` (audit items N11 and N14), base commit `3d01fad`. Rust reference: `3c7ee38`, read with `git show`.

Status: implemented and type checked. Nothing here has been built, run or proved: the tests, the gate, the Quint replay and the mutation controls are all NOT RUN. The build-free phase allows only `odin check` and the type check script.

The slice has two separate parts. Part A (node list) comes first and does not depend on part B (download).

## 1. Outcome and user journeys

- **What can I use?** A person installs a plugin and runs `noko node list`. The workflow IDs of its actions appear next to the built-in kinds. Today the command fails as soon as any plugin store exists.
- **What does this checkout offer?** A registry checkout has a `packages/` folder and no index file. `noko node list --registry r1` lists the workflows of those packages. Today it is refused.
- **Install from a real catalog.** The user configuration enrolls a catalog at `https://...` with publisher keys. `noko plugin download acting --dry-run` prints ID, version and both digests and writes nothing. `noko plugin download acting` installs it, and `noko node list` shows its action.
- **Hostile catalog.** An archive that differs from its signed digest is not installed. A redirect to a private address opens no connection to it.

## 2. The gap, checked in the code

| Claim | Evidence |
| --- | --- |
| A detected store always fails the list | `odin/nodecatalog/catalog.odin:134-137`; message at `odin/cmd/noko/node_catalog.odin:149` |
| The rule for one record exists but no command uses it | `record_decision`, `catalog.odin:142`; its only callers are the unit test and the replay |
| Unpacked registries are refused | `odin/nodecatalog/local/registry_darwin.odin:246`; message at `node_catalog.odin:155` |
| Download speaks only plain HTTP to loopback | `odin/pluginexec/local/catalog_darwin.odin:17-19`; callers at `ops_darwin.odin:198, 222, 373, 489` |
| An HTTPS catalog can be enrolled but not used | `config_darwin.odin` `read_catalog` takes any URL text; `fetch` then refuses it |
| Only uncompressed ustar archives are read | `read_tar`, `catalog_darwin.odin:55`. Rust publishes ZIP with stored files (`publish/local.rs:420-441`) |
| Official names are not protected | Rust refuses 21 reserved plugin IDs outside registry `default`, and lets only the built-in key sign for `default` (`trust_root.rs`, `plugin_release.rs` `verify_item`). `odin/pluginexec/release.odin:168-215` has neither rule |

Already present and unchanged: the Ed25519 signature check, both SHA-256 pins, the serial watermark, the install transaction, and the store format.

`odin/pkgarchive` reads only deflated files (`read.odin`, the `method` test), so it cannot open an archive with stored files. Its public `extract` can still inflate one entry.

## 3. Behaviour

### Part A: `noko node list`

Output, arguments, scopes and exit codes stay as they are.

1. `list` reads the user store, then the project store, filtered by `--scope`. `search` never opens a store.
2. A store exists when `.noko/plugins` holds `.registry.lock` or `registry.json`. A directory with neither is not a store.
3. A store is read under a shared lock on the existing lock file. A missing `registry.json` then means an empty store.
4. A disabled record is skipped before its files are touched.
5. An enabled record must have a manifest whose SHA-256 equals the recorded digest and whose ID equals the record ID. The `workflow_ids` of all its actions are added with source `Store`.
6. One bad enabled record fails the whole command, as in Rust. No partial list is printed.
7. With `--registry`, a root without `registry-index.json` but with a `packages` directory is read as an unpacked registry (section 5).

### Part B: `noko plugin download`

The same transport serves `node install --registry`, and the automatic install of `plugin action` and `plugin exec`.

| Catalog address | Index | Archive address allowed | Archive request |
| --- | --- | --- | --- |
| `https://name/...`, port 443 | connector transport, only that host, no redirect | `https://name/...`, port 443 | connector transport, public hosts, at most 3 redirects |
| `http://127.0.0.1:port/...` or `[::1]` | existing plain client | loopback `http://` | existing plain client, as today |
| the same loopback catalog | the same | `https://...` | the catalog's own origin with the path and query of the archive address |

Anything else is refused before a connection opens. The record keeps the published archive address as `source_uri` in every row.

### Differences from Rust

| Topic | Rust | Here | Reason |
| --- | --- | --- | --- |
| Records without a trust tier | `node list` rewrites the store to migrate them | Read as they are | A listing must not write |
| Executables of listed plugins | Pinned during the list | Not checked | A listing starts nothing; `plugin exec` checks the bytes before launch |
| Owner checks of a store | Also layout folders and ACLs | Store directory, lock and index: owner, mode, link count | The list reads only those files |
| Data-only manifests (`plugin install`) | Refused | Accepted, no IDs | Odin's own `plugin install` creates them |
| Unpacked packages | Hash the whole tree, decode every field | Read the manifest and selected workflow files only | The digest was only reported as unverified |
| Plugin manifest in an unpacked package | Decoded | Not read | It contributes no workflow ID |
| Limits of unpacked registries | 100,000 packages, 16 MiB per file | 1,024 names per folder, 1 MiB per file, 16 MiB per request | The limits this command already has |
| Archive redirects | None | At most 3, to public HTTPS hosts | GitHub release files always redirect; the signed digest pins the bytes |
| HTTPS port and host | Any port, public IP literals | Port 443, DNS names | Rule of the connector transport |
| Loopback `http://` archive address | Refused | Kept | Existing Odin behaviour and tests |
| Index size | 16 MiB | 4 MiB, unchanged | Command discovery parses the index once per package |
| Archive size | About 8 GiB | 16 MiB packed, 32 MiB and 1,024 files unpacked, unchanged | Archives are held in memory |

## 4. Invariants

- **P1** `node list` and `node search` change no file. They create no lock file.
- **P2** A disabled record contributes nothing and cannot fail the list.
- **P3** An enabled record contributes only IDs from bytes that match its recorded digest.
- **P4** A failed query prints no ID.
- **P5** Below a root, no symbolic link is followed.
- **P6** Every HTTPS byte comes through `odin/connectors/transport`. There is no second TLS client.
- **P7** An HTTPS catalog never leads to a plain HTTP request.
- **P8** Nothing is written before the signature, the archive digest and the manifest digest have been checked, in that order.
- **P9** Every connected address of an HTTPS request is public, including after a redirect. No credential is sent.
- **P10** Registry `default` trusts only the built-in key list, which is empty as in Rust, so its releases are refused.
- **P11** No command fills the test transport. The gate checks this.

## 5. Packages and API

### `odin/nodecatalog` (pure, still imports only `flowplan`)

- Rename `Error.Store_Unsupported` to `Invalid_Store`.
- Rename `Error.Registry_Unsupported` to `Invalid_Package`.
- `store_decision :: proc(action: Action, unreadable: bool) -> Error` returns `.Invalid_Store` for `.List` with an unreadable store, else `.None`.
- `record_decision` is unchanged. Remove "for a future store reader" from its comment.

### `odin/nodecatalog/local`

New imports: `../../pluginregistry`, `../../pluginexec`, `../../pkgview`. All three are free of vendor code. The public API is unchanged: `load`, `Roots`.

New file `store_darwin.odin`, all private:

```odin
MUTANT :: #config(NODECATALOG_MUTANT, "")

// dir is the open .noko/plugins directory and base its owner's path.
load_store :: proc(c: ^nc.Collector, dir: posix.FD, base: string, total: ^int) -> nc.Error
```

New file `unpacked_darwin.odin`, all private:

```odin
load_unpacked :: proc(c: ^nc.Collector, registry: string, root: posix.FD, total: ^int) -> nc.Error
```

`read_file` gains a last parameter `limit := MAX_FILE_BYTES`.

Rules of `load_unpacked`:

1. `packages` must be a directory. List it with `list_dir`, which sorts. Skip names that start with `.`.
2. For each name use `stat_name`: a regular file is skipped, a directory is a candidate, anything else is `Unsafe_Path`.
3. A directory is a package root when it holds `noko-package.json`, `riela-package.json` or `noko-plugin.toml`. The root is the candidate itself or its `workflow` child. Both is `Invalid_Package`.
4. A name starting with `@` that is not itself a package is a scope. Apply rules 1 to 3 to its children.
5. The package directory is `packages/<relative>`, with `/workflow` when wrapped.
6. Both JSON manifests present is `Invalid_Package`. Only `noko-plugin.toml` contributes nothing.
7. From the JSON manifest read `name` (`pkgview.valid_package_name`), `version`, `kind`, `workflowDirectory`, `workflow` and `workflows`. A wrong type or an invalid name is `Invalid_Package`. A missing or blank version is `Invalid_Package` for `noko-package.json`. `kind` is `workflow` when absent, else `workflow`, `plugin` or `node-addon`.
8. For kind `workflow`, each string in `workflow` and `workflows` selects a directory below `workflowDirectory`. A trailing `workflow.json` component is dropped, `.` means the base. Without a string selection the base is selected. Paths must pass `pkgview.safe_relative(path, true)`. Equal directories count once.
9. Each selected directory must hold a `workflow.json` object with exactly one of `id` or `workflowId`, valid by `pkgview.valid_workflow_id` and distinct within the package. Anything else is `Invalid_Package`.
10. A manifest counts as native when a member of `plugins` or `addons` has `execution.kind` equal to `native-bundle`, or a member of `dependencies[].plugins` or `dependencies[].addons` has `executionKind` equal to it. Native is `Invalid_Package` for `noko-package.json`. For `riela-package.json` it drops the IDs of rule 9.
11. A Riela manifest without a version also drops the IDs of rule 9. The definitions are still read.
12. When no ID is left, use `base_name(workflowDirectory)` if it is not empty. It must pass `nc.valid_id`.
13. Call `nc.add_package(c, registry, name, directory, ids)`.

`JSON null` counts as absent for the optional members.

### `odin/pluginexec` (pure, `release.odin`)

- `RESERVED_IDS` (private): `anydoc`, `gmail`, `google-analytics`, `google-calendar`, `google-document-ocr`, `google-documents`, `google-marketing`, `google-service`, `instagram`, `meta-marketing`, `notion`, `pdf`, `resend`, `s3`, `thread`, `tiktok-business`, `web`, `webhooky`, `wrike`, `x`, `youtube`.
- In `read_release`: a version over 64 bytes is `Invalid`. A reserved ID outside registry `default` is `Registry_Mismatch`. For registry `default` the caller's keys are replaced by an empty list, so the result is `Untrusted`.

### `odin/pluginexec/local`

`types.odin`, one new field at the end of `Env`:

```odin
transport: ^transport.Test_Setup, // Test only. No command fills it; the gate checks this.
```

New file `https_darwin.odin`, all private:

```odin
LOCAL_MUTANT :: #config(PLUGINEXEC_MUTANT, "")

Route :: enum u8 {Refused, Loopback, Https}

route_of :: proc(url: string) -> Route
archive_address :: proc(catalog_url, archive_url: string) -> (url: string, route: Route)

// The body is owned by context.allocator. problem is a complete message.
fetch_index :: proc(s: ^Session, catalog: Catalog) -> (body: []u8, problem: string)
fetch_archive :: proc(s: ^Session, offer: ^Offer) -> (body: []u8, problem: string)
```

New file `zip_darwin.odin`, all private:

```odin
read_archive :: proc(data: []u8) -> (files: []Tree_File, ok: bool) // "PK" selects ZIP, else ustar
read_zip :: proc(data: []u8) -> (files: []Tree_File, ok: bool)
```

New imports: `../../connectors/transport`, `../../pkgarchive`, `core:hash`.

### Messages

| Case | Text |
| --- | --- |
| Unreadable store | `noko node: the installed plugin store is unsafe or invalid` |
| Bad enabled record | `noko node: invalid installed plugin record` (unchanged) |
| Bad unpacked package | `noko node: invalid package in an unpacked registry` |
| Catalog address refused | `invalid plugin catalog endpoint` |
| Archive address refused | `invalid release archive address` |
| Index request failed | `plugin catalog request failed: <reason>` |
| Archive request failed | `plugin archive request failed: <reason>` |

`<reason>` is `transport.code_text(code)`, or `HTTP <status>`, or `loopback request failed` for the plain client. No address, header or body appears.

## 6. Ownership and failure

- **List.** `load` binds a request arena to `context.allocator` and to the temporary allocator. Decoded registry text, file bytes and paths live there. `nc.add` copies each ID into the collector. `destroy_document` is not needed. `px.parse_manifest` owns a separate arena, so call `px.destroy_manifest` on every path after a successful parse.
- **Lock.** `load_store` opens the lock read-only and closes it with a `defer`. Closing releases it. Waiting is at most 2,000 tries of 5 ms, then `.Io`.
- **Client.** One `transport.Client` per request, a local variable that never moves, opened with `runtime.heap_allocator()`. That allocator is thread safe, as the transport requires. Declare the `defer` for `client_close` before the one for `response_destroy`, so the response is freed first. Copy the body into `context.allocator` before returning.
- **Slices.** `Options.hosts` borrows a local array that outlives the client. Say so in a `// lifetime:` comment.
- **ZIP.** A stored file's `data` views the archive bytes, as `read_tar` does. An inflated file has its own buffer. The archive bytes live in the operation arena until `install` returns.
- **Failures.** Every refusal of part B happens before `install`, which holds the only writes. No lock is held during a request.
- There is no thread, no foreign callback and no new global state.

## 7. Files

| File | Change |
| --- | --- |
| `odin/nodecatalog/catalog.odin`, `catalog_test.odin`, `model.qnt` | Renames of section 5 |
| `odin/nodecatalog/local/store_darwin.odin`, `unpacked_darwin.odin` | New |
| `odin/nodecatalog/local/load_darwin.odin`, `registry_darwin.odin`, `files_darwin.odin` | Call the readers, `limit` parameter |
| `odin/cmd/noko/node_catalog.odin` | Two messages |
| `odin/pluginexec/release.odin`, `pluginexec_test.odin` | Reserved IDs, `default`, version bound, one test |
| `odin/pluginexec/local/https_darwin.odin`, `zip_darwin.odin`, `catalog_darwin_test.odin` | New |
| `odin/pluginexec/local/types.odin`, `catalog_darwin.odin`, `ops_darwin.odin` | New field, renamed plain fetch, four call sites |
| `tests/nodecatalog/check.py`, `mutants.py` | Old refusals become the new behaviour |
| `tests/plugin_catalog/check.py`, `mutants.py`, `driver/main.odin` | New |
| `mise.toml` | New task, one entry in `[tasks.test] depends` |
| `docs/migration/noko-node-catalog-queries.md`, `noko-legacy-plugin-exec-acquire.md` | One pointer line each |

`odin/cmd/noko/main.odin`, `odin/operator` and `odin/connectors` are not edited.

## 8. Models and proofs

- **Quint.** `odin/nodecatalog/model.qnt` already covers store refusal, record decisions, ordering and rollback. Only the refusal name changes from `Store_Unsupported` to `Invalid_Store`, in `advance` and in `store_refusal_run`. The replay needs no edit: it passes `a.b == 1`, which now means unreadable. All traces and invariants stay.
- **Lean.** No new proof. `Nodecatalog.lean` does not mention the renamed errors. The address rule and the redirect limit are proved in `odin/connectors/transport/proofs`. ZIP offsets are at most 16 MiB in 64-bit integers.
- **Acquisition model.** `odin/pluginexec/model.qnt` is unchanged: signature, serial and hook decisions are the same.

## 9. Acceptance tests

Expected values are written by hand or come from an independent tool: Python `zipfile` and `tarfile` build archives, `hashlib` computes digests, and the loopback server records what was requested. `tests/plugin_exec/signer` signs with its fixed synthetic key.

`tests/plugin_catalog/check.py` uses `Pki` and `Server` as `tests/web_fetch/check.py` does. Names: `catalog.plugin.test`, `assets.plugin.test`, `files.plugin.test`, `private.plugin.test`.

### Part A cases (run `tests/nodecatalog/consumer`)

| Case | Fixture | Expected |
| --- | --- | --- |
| `records` | User store: `acting` with IDs `acting/report` and `acting/second`; `asleep` disabled, with no files. Project store: linked plugin `linked` with `linked/run` | Auto: 4 built-ins and 3 IDs. User: without `linked/run`. Project: only `linked/run` added. The IDs have source `Store` and support `Metadata`. All files unchanged |
| `drifted` | `# drift` appended to the manifest of `acting` | `error Invalid_Record rows=0` |
| `bad_records` | One at a time: manifest with another ID and a matching digest; manifest missing; manifest that is not valid TOML with a matching digest | `error Invalid_Record rows=0` |
| `data_only` | Manifest with only `id`, `name`, `version` and one `[[actions]]` name | Success, no ID added |
| `stores` | Private store with only the lock and no index | Built-ins only |
| `bad_stores` | One at a time: directory mode 0755; index mode 0644; no lock; lock is a link; journal file present; `version` 2; `root_path` outside the store | `error Invalid_Store rows=0`; `search` succeeds each time |
| `unpacked` | `packages/mail` (Noko manifest, ID `mail-send` in `flows/mail-flow`); `packages/@acme/post/workflow` (Riela manifest without version, `workflowDirectory` `w/inferred-post`, definition ID `ignored-id`); `packages/multi` (two selections, `id` `multi-a` and `workflowId` `multi-b`); `packages/tool` (only `noko-plugin.toml`); broken `packages/.hidden`; file `packages/README.md` | Built-ins, `inferred-post`, `mail-send`, `multi-a`, `multi-b` |
| `bad_packages` | One at a time: both JSON manifests; direct and wrapped root; missing definition; `workflowDirectory` `../x`; name `Bad Name`; the same ID twice; `id` and `workflowId` together | `error Invalid_Package rows=0`. A linked package folder gives `Unsafe_Path` |

### Part B cases (run the driver)

| Case | Fixture | Expected |
| --- | --- | --- |
| `journey` | HTTPS catalog, archive on `assets`, ZIP with stored files, serial 5 | Dry run prints `acting\t1.0.0\tsha256:<archive>\tsha256:<manifest>\n` and creates no store. Download exits 0. `source_uri` is the published address and the serial file holds 5. No request has an `Authorization` or `Cookie` header. The real `noko node list` then shows `acting/report` |
| `formats` | Deflated ZIP; ZIP with one top folder; ustar | Each installs `run.sh` with the original bytes and mode 0700 |
| `archive_redirect` | `assets` answers 302 to `files` | Installs; one request at each host |
| `redirect_private` | 302 to `private`, which resolves to 127.0.0.1 without a grant | `plugin archive request failed: address refused`; the two granted connections are the only ones |
| `index_redirect` | Index answers 302 to a valid index on `assets` | `plugin catalog request failed: HTTP 302`; no request at `assets` |
| `tampered_archive` | Archive with a changed `run.sh`, signed digest of the original | `archive digest mismatch`, no store |
| `bad_addresses` | Catalog `http://catalog...`, `https://127.0.0.1/i`, port 8443, user information, fragment. Then an HTTPS catalog with a loopback `http://` archive | `invalid plugin catalog endpoint`, no connection. Then `invalid release archive address`, only the index request |
| `bad_archives` | Correctly signed ZIP files with: name `../x`; a link entry; one name twice; a wrong CRC; the encryption flag; bytes after the end record | `plugin archive is invalid`, no store |
| `sizes` | Index of 4 MiB + 1; archive of 16 MiB + 1 | `...failed: too large` |
| `answers` | Index answers 404; server certificate from a CA that is not trusted | `HTTP 404`; `certificate validation failed` |
| `trust` | Registry `default` with the enrolled key; plugin `gmail` in another registry | `no trusted signature`; `registry identity mismatch` |

### Real binary (`check_noko`)

| Case | Expected |
| --- | --- |
| `loopback_origin` | A loopback HTTP catalog publishes `https://published.example.test/pkg/a.nokopkg?x=1`. The server sees `GET /pkg/a.nokopkg?x=1`, and `source_uri` is the published address |
| `shipped` | `node list mail --registry r1` on the `unpacked` fixture prints `mail-send`. The two new `noko node` messages appear with exit 1. A catalog at `https://127.0.0.1/` is refused as an invalid endpoint |

### Source rules (`check.py rules`)

- `Test_Setup` occurs in `odin/pluginexec` only in `types.odin`, and nowhere in `odin/cmd`.
- No file in `odin/cmd/noko` assigns a `transport` field of `Env`.
- In `odin/pluginexec/local`, `http.perform` occurs once, in `catalog_darwin.odin`.

### Unit tests

- `odin/pluginexec`: `official_names_are_reserved`. Total 8.
- `odin/pluginexec/local`: `archive_addresses_follow_the_catalog` (the table of section 3) and `zip_bounds_are_checked` (every prefix of one valid ZIP is refused). Total 5.
- `odin/nodecatalog`: `test_store_and_record_decisions` expects `Invalid_Store`. Total stays 10.

### Mutation controls

Each defect must fail exactly the named case. A clean run comes before and after.

| Define | Defect | Failing case |
| --- | --- | --- |
| `PLUGINEXEC_MUTANT=skip_archive_digest` | The archive digest is not compared | `tampered_archive` |
| `PLUGINEXEC_MUTANT=follow_index` | The index follows redirects to any public host | `index_redirect` |
| `CONNECTOR_MUTANT=address_unchecked` | The address check is off (existing defect) | `redirect_private` |
| `NODECATALOG_MUTANT=skip_record_digest` | The record digest is not compared | `drifted` |
| `NODECATALOG_MUTANT=list_disabled` | Disabled records are read | `records` |

`private` resolves to 127.0.0.1, so the address defect can only reach this machine. The existing mutant `skipped_error` keeps working with the new name.

## 10. The mise task

Add after `verify:sandbox-run`, and add `"verify:plugin-catalog"` at the end of `[tasks.test] depends`.

```toml
[tasks."verify:plugin-catalog"]
description = "Verify installed nodes and HTTPS plugin download: package boundaries, source rules, counted native tests, plugin stores and unpacked registries, signed downloads over TLS loopback, the real command and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
d="$RAVEN_RUN_DIR"
root="$(pwd -P)"
suite=tests/plugin_catalog
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/nodecatalog/local --require odin/nodecatalog --require odin/pluginregistry --require odin/pluginexec --require odin/pkgview --forbid odin/pluginexec/local --forbid odin/connectors --forbid odin/cmd --forbid vendor
python -B "$deps" odin/pluginexec --forbid odin/pluginexec/local --forbid odin/connectors --forbid odin/cmd --forbid vendor
python -B "$deps" odin/pluginexec/local --require odin/connectors/transport --require odin/pkgarchive --forbid odin/connectors/auth --forbid odin/connectors/registry --forbid odin/cmd --forbid odin/runhost
python -B "$suite/check.py" rules
for row in pluginexec:8 pluginexec/local:5 nodecatalog:10; do
  package="${row%:*}"; count="${row#*:}"
  name=$(echo "$package" | tr / -)
  fixture=$(mktemp -d "$d/$name.XXXXXXXX")
  out=$(cd "$fixture" && TMPDIR="$fixture" odin test "$root/odin/$package" -vet -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$name-tests" 2>&1) || { echo "$out"; exit 1; }
  echo "$out"
  echo "$out" | grep -Eq "Finished $count tests"
done
odin build tests/plugin_exec/signer -vet -vet-packages:main -o:none -out:"$d/signer"
odin build tests/nodecatalog/consumer -vet -vet-packages:main,nodecatalog,nodecataloglocal -o:none -out:"$d/consumer"
odin build "$suite/driver" -vet -vet-packages:main,pluginexec,pluginexec_local -o:none -out:"$d/driver"
python -B "$suite/check.py" run "$d/consumer" "$d/driver" "$d/signer" "$check_noko" "$d/run"
python -B "$suite/mutants.py" "$d/signer" "$check_noko" "$d/mutants"
'''
```

`verify:node-catalog` and `verify:plugin-exec-acquire` stay as they are and must still pass.

## 11. Implementation instructions

Work in this order. After steps 5 and 10 run the type check script.

1. **Core renames.** In `catalog.odin` rename the two errors and the parameter of `store_decision`. Update `catalog_test.odin`, the two places in `model.qnt`, and `skipped_error` in `tests/nodecatalog/mutants.py` (`"return .Invalid_Store"`). That text must occur exactly once in `catalog.odin`.
2. **`read_file`.** Add the `limit` parameter. The size test becomes `size > limit || size > MAX_TOTAL_BYTES - total^`.
3. **`store_darwin.odin`.** Write `load_store`:
   1. Resolve `base` with `posix.realpath` into a `[posix.PATH_MAX + 1]u8` buffer, clone it, and append `/.noko/plugins`. For `/` append to an empty string. This is the spelling the writer recorded.
   2. `fstat` the directory: owner `geteuid`, permission bits exactly 0700. Else the store is unreadable.
   3. Open `.registry.lock` with `NOFOLLOW`, `CLOEXEC` and `NONBLOCK`. It must be a regular file of the owner, mode 0600, one link. Absent or different: unreadable. Take `LOCK_SH | LOCK_NB` (1 | 4) through a private foreign `flock`, declared like `pxl_flock` in `pluginexec/local/fs_darwin.odin`, with another prefix.
   4. If `.installed-transaction.json` exists, the store is unreadable.
   5. Check `registry.json` with `stat_name` by the same file rules, then read it with `limit = reg.MAX_DOCUMENT_BYTES`. Absent means no records. Pass a `Limit`, `Io` or `Out_Of_Memory` result on as it is.
   6. `reg.decode(text, store, context.allocator)`. `.Memory` is `.Out_Of_Memory`, `.Limit` is `.Limit`, any other failure is unreadable.
   7. Return `nc.store_decision(c.request.action, true)` for every unreadable store.
   8. For each record: if it is not enabled, `record_decision(true, false, false, false)` and continue. The mutant `list_disabled` treats it as enabled.
   9. Open the plugin root: `open_chain(dir, {"installed", record.id})` for `Installed`; for `Linked`, open `/` and pass the split components of `root_path` to `open_chain`. Close each descriptor in a helper that handles one record, not in a loop-level `defer`.
   10. Read `noko-plugin.toml`. A missing root or file, `Unsafe_Path` or a digest different from `record.digest` is stale. Compute the digest with `reg.digest_hex`. The mutant `skip_record_digest` skips only this comparison.
   11. Parse with `px.parse_manifest`. If it fails, accept a data-only manifest: `reg.inspect_manifest` returns `.Ok`. In both cases the ID must equal `record.id`. The result is `admitted`.
   12. Call `record_decision(true, stale, true, admitted)`. When it contributes, `nc.add` each `workflow_ids` entry with `.Store`. A failed `add` returns `c.error`.
4. **Call it.** In `load_side`, for `.List`, open the plugins directory as `detect_store` does. When a store file exists, call `load_store` before the workflow bundles. Merge `detect_store` into this path; keep `nc.store_decision` in production use. `load_side` needs `base`, which it already has.
5. **`unpacked_darwin.odin`.** Write `load_unpacked` by the 13 rules. Use `stat_name` for the three marker files; do not list a package root. Map `Invalid` JSON to `Invalid_Package` through `load_document`. In `load_registry`, a `packages` directory calls it and adds one to `sources`; a non-directory stays `Invalid_Registry_Index`. Replace the two messages in `node_catalog.odin`.
6. **`tests/nodecatalog/check.py`.** In `stores`, set the new message and `plugins.chmod(0o755)` after `mkdir`, so both files are refused for a known reason. In `registry`, the empty `packages` folder now succeeds: expect `sorted(BUILTINS + ["later/mail", "managed/mail"])`, because the first root no longer hides the sibling package.
7. **`release.odin`.** Add the reserved list and the three rules. Put the reserved check directly after the `out.registry_id != registry_id` test. Choose the keys just before `verified_signature`. Add `official_names_are_reserved`: `gmail` in `local` is `Registry_Mismatch` although the signature list is empty, and a correctly signed release in `default` is `Untrusted`. Move the index builder of the existing test into a file-private helper with registry and plugin parameters.
8. **`https_darwin.odin`.**
   1. `route_of`: `http.parse_uri(url, true)`. With TLS, only kind `.Dns` and port 443 is `Https`. Without TLS, only a loopback literal is `Loopback`. All else, including any error, is `Refused`. The parser already refuses `@`, `#`, spaces and non-ASCII bytes.
   2. `archive_address` by the table in section 3. For the last row return `"http://" + catalog authority + archive origin`, both from `parse_uri`.
   3. A private helper performs the HTTPS GET: `attempts = 1`, connect 10 s, head 30 s, idle 30 s, `body = limit`. Index: `hosts` holds the lower-case catalog host, `redirects = 0`, total 30 s. Archive: `any_host = true`, `redirects = 3`, total 120 s. `options.test = s.env.transport`. Send no credential and no extra header.
   4. Check `failure.code` first, then status 200, then for the archive that `transport.header(&resp, "Content-Range")` is absent (reason `protocol violation`).
   5. The mutant `follow_index` sets `any_host = true`, `hosts = nil` and `redirects = 3` for the index.
9. **`zip_darwin.odin`.** `read_zip` accepts this shape only:
   1. A 22-byte end record at the very end with no comment, disk numbers 0, equal counts of at most 4,096, and directory start + size equal to the position of the end record. No ZIP64.
   2. Central entries: flags 0 or 0x0800, method 0 or 8, no extra field, no comment, disk 0. The Unix type in the external attributes is a directory or a regular file.
   3. Local headers are contiguous from offset 0 and agree with the central entry in flags, method, CRC, sizes and name, with no extra field. The last one ends where the directory starts.
   4. A directory name ends in `/`, has method 0 and size 0. Every name passes `px.valid_relative_path`, without the slash for directories. File names are distinct.
   5. Before allocating, check the file count against `MAX_TREE_FILES` and the size against what is left of `MAX_TREE_BYTES`.
   6. Method 0: both sizes are equal and `hash.crc32(payload)` equals the CRC. Method 8: `pkgarchive.extract` with a `Source` over the whole archive slice and an `Entry` filled from the central record; the consumer appends to a buffer of exactly `size` bytes and refuses more.
   7. If the root holds none of the three marker files and all files share one first component, remove that component.
   8. Compare every offset by subtraction from the remaining length, never by adding an unchecked size.
10. **`ops_darwin.odin` and `catalog_darwin.odin`.** Rename the old `fetch` to `fetch_loopback` and keep its body. `Offer` gains `archive: string` and `route: Route`, set in `offer_of` from `archive_address(catalog.url, release.archive_url)`. A refused address releases both the manifest and the release and returns `invalid release archive address`, so a dry run reports it too. Use `fetch_index` at three call sites and `fetch_archive` in `materialize`. In `materialize`, the mutant `skip_archive_digest` skips only the archive comparison, and `read_archive` replaces `read_tar`. `install` still receives `offer.release.archive_url`.
11. **Driver.** `tests/plugin_catalog/driver/main.odin` takes `<config.json> <plugin arguments>...`. Copy the grant, root, resolver and `dialed` code of `tests/web_fetch/driver/main.odin`. Fill `Env` from `HOME`, `XDG_CONFIG_HOME`, the working directory and its own path, set `transport`, call `run_plugin`, and write both texts and the exit code. Setup errors exit 70.
12. **`check.py` and `mutants.py`.** Subcommands `rules`, `run <consumer> <driver> <signer> <noko> <dir>`. Build the signed index as `World.publish` in `tests/plugin_exec/check.py` does. Every process gets a cleared environment with private `HOME`, `XDG_CONFIG_HOME` and `TMPDIR` below `<dir>`. `mutants.py` builds the driver or the consumer with one define each, runs only the cases of that binary, and requires exactly the named failure. Take the structure from `tests/web_fetch/mutants.py`.
13. **Task and pointers.** Add the task of section 10. In the two older designs add one line at the top: "Installed stores, unpacked registries and HTTPS catalogs: see `noko-plugin-catalog.md`, which replaces the limits below."
14. **Checks of this phase.** Run the type check script and the safety script with base `3d01fad9e148bbdbf075a8d060888d11e9f42806`. In `notes/noko-plugin-catalog/implementation.md` list every test, model and proof as NOT RUN. Name these as most likely to need attention: the exact failing case of each mutant, the ZIP layout Python writes, the `dialed` count of `redirect_private`, and the unit test counts.

## 12. Left open

- `node list --refresh` and `node search` without a local source would need a registry download. Both stay refused, as today.
- A GitHub address as `--registry` value, which Rust also accepts.
- `plugin download` without an enrolled catalog. Rust can list a dry run from local registries; here it stays refused.
- `min_noko_version` in a plugin manifest is still parsed and not compared.
- An official key for registry `default`. The owner must supply it.
- Proxy settings, other ports and private catalogs. The connector transport does not offer them.
- A fetch from a real public catalog has never been made. The checks use loopback only.

Gekko gaps: none.
