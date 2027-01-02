# Newest Odin libraries in Noko

Status: implemented, verification in progress. Base `d668bf66`, which already moves the nine pins. No pin moves here and nothing below `vendor` is edited.

## What is really broken

The brief says the base does not compile. Measured, it does type check: all 336 packages that reach one of these
libraries, and the 106 of them with tests, give no new error under `odin check -vet`. Six faults remain that a check cannot show.

| | Fault at the base | Evidence |
|---|---|---|
| G1 | Nothing with SQLite links. Hako now builds its archive in `lib/`, not `.raven/` (`vendor/hako/scripts/sqlite.py:12`). 47 Odin files still name the old place, e.g. `odin/cache/sqlite_darwin.odin:10` | `odin test odin/sqlitefile`: `clang: error: no such file … vendor/hako/.raven/libhako_sqlite.a` |
| G2 | 31 scripts name the old places of that archive or of the HTTP client's TLS package, now `odin/tls`. `scripts/noko_artifact.py:61` skips an absent tree silently, so its key would leave out the prepared files it is meant to cover | list in step 2 |
| G3 | `odin/connectors/host/pins.lock:6` names PDF revision `06a826fc`, already stale before this update (the pin was `8bc88789` since `d20a54ec`). `verify:connector-host` and `verify:office-read` refuse it | `tests/connectorhost/check.py:101-106` |
| G4 | `tests/provider_transport/loopback_tls/adapter-manifest.json` holds digests of the old HTTP client: 11 of its 16 `vendor_http` files differ, `cancel.odin` and `cancel_test.odin` are missing. `verify:provider-transport` refuses that. The other groups match | `check.py:194-203` beside it |
| G5 | `build:noko-storage` compares Soko with the literal `10d55f2f`, already stale before this update (the pin was `2596ef55`). `build:noko`, `release:cli`, and `build:noko-check` with `ODIN_CHECK_RELEASE=1`, stop there | `mise.toml:3477`, called from `310`, `332`, `7081` |
| G6 | `test:miko` supplies the old three process cases. The pinned process harness takes those and five conversation cases. | `vendor/miko/tests/process/main.odin:13`, first runtime attempt |

Repairing G3 alone would destroy stored data: the PDF revision is part of the pin of `noko.pdf.info`, a store keeps that
pin, and `slot_consistent` (`odin/connectors/host/codec.odin:218`) calls the **whole** store `Corrupt` when it differs.
Document connectors in the same store would be lost too.

## Libraries

| Library | Changed interface | Files here |
|---|---|---|
| Hako | archive moved from `.raven/` to `lib/`; the search API is unchanged | 47 `.odin`, 30 scripts |
| HTTP client | TLS package moved to `odin/tls`; new `Cancel`, `Limits.cancel`; `Error.Cancelled` also means a cancelled request | `noko_artifact.py`, its check, `tests/dynamic_fanout/boundary.py`, `adapter-manifest.json` |
| PDF | no API change; its revision is part of two connector pins | `pins.lock`, `pins.odin`, `codec.odin`, oracle |
| Miko | `Conversation_*` moved to `agent` (aliases stay in `claude`); new options default to the old behaviour; `connect` is new; the process fixture takes five conversation scenarios | `mise.toml` (`test:miko`) |
| Emaki, Gekko | `list_nav`, `ui`, `scene_paint`, `text`, `status_item`: no product source change. `window`: full screen, title, minimum size, activation once per process | none |
| Soko | `s3` can be cancelled; `objectfs`, `sigv4`, `s3xml` unchanged in product code | `mise.toml:3477` |
| Neko, EPUB, GraphQL | tests, proofs, comments | none |

New facilities looked at and **not** taken:
- `http.Cancel` for `connector_transport.Cancel` (`odin/connectors/transport/transport.odin:18`). The library's signal stays
  requested by contract. Noko sets its own back to 0 (`odin/cmd/noko/registry_acquisition_darwin.odin:46`,
  `web_model_darwin.odin:24`), and about 20 places read the field. Twelve lines saved do not pay for that.
- `Limits.cancel`. `hop_clock` must stay, because it also carries the revocable admission and the total time. With both, a
  response completed just before a cancel would turn from a success into a failure.
- `window.Config.min_width`, full screen, `ime.command_key`: new behaviour, not an adaptation (see Left open).
- The typed-response socket in `odin/httpturns/decision_socket_darwin.odin` stays: `Conn.close` still returns no result.

## Journey

A person who installed the PDF connector with an older Noko opens the store with the new one. `inspect` shows the slot with
`pinVerified` false and every other connector works. `invoke`, `resolve` and `activate` answer `Substituted`. The person runs
`remove`, then `install` with the pin from `connector list`. Release 1 can also go to release 2 with `upgrade`.

## Invariants

1. Every foreign import into `vendor` names exactly the file that Hako's own build script writes.
2. `pins.lock` equals the table that the independent oracle computes for the recorded PDF revision.
3. A stored slot is readable if its pin is the present one, or an `old` line names the same ID, release and pin. Any other pin is `Corrupt`.
4. An old pin never verifies, never activates and never starts a handler. `verified_pin` does not read `old` lines.
5. The stored bytes do not change: `encode` and `STORE_VERSION` are untouched.

## Boundaries, API, ownership

No package, import or public declaration is added. `superseded_pin(id: string, release: u32, pin: Digest) -> bool` is private to
`connector_host`. It reads the embedded lock, allocates nothing and returns false for a malformed line. New lock line:
`old ID RELEASE HEX64`. `locked_vendor` and `locked_pin_in` already ignore it. No thread, handle or allocation is involved.

Lean and Quint: nothing new. The rule is membership in a table of two rows. `model.qnt` and `Admission.lean` already cover
"a different pin is refused", and that decision does not change.

Gekko gaps: none. Nothing in the app needed a missing primitive.

## Acceptance

| Check | Expectation and its source |
|---|---|
| `odin/sqlitefile` tests | fail to link before step 1, 3 pass after |
| New test in `odin/connectors/host/old_pin_darwin_test.odin` | uses the two literal pins of the lock of 2026-12-26 (`604dc737`), not values computed by the code under test |
| `scripts/check_vendor_adoption.py` | archive place from Hako's script, pins from `cli_oracle.expected_lock`, no literal library revision in `mise.toml` |
| Link of the product | `mise run build:noko-check`, and `odin build odin/cmd/noko-app` inside `verify:app-shell` |

Mutation controls, in `UNIT_CONTROLS` of `tests/connectorhost/check.py`: `old_pin_unread` (old pins are corrupt again) and
`any_stored_pin` (every pin is readable). Each must fail `a_store_with_a_superseded_pin_opens_and_never_runs`.
Controls inside the new script: one import set back to the old place, a lock with the old vendor line, a lock without an `old` line, a literal Soko revision.

Tried in a scratch copy: 45 host tests pass, and each of the two mutants fails only the new test. `odin/sqlitefile` links and passes.

Tasks that cover the change, and the only ones to run: `verify:check-modes`, `verify:native-raven-paths`, `verify:packages`,
`verify:connector-host`, `verify:office-read`, `verify:connector-base`, `verify:provider-transport`, `verify:http-turns`,
`test:miko`, `test:adapter`, `verify:storage-soko`, `verify:noko-build-reuse`, `verify:service-records`,
`verify:dynamic-fanout`, `verify:app-shell`. The other tasks of the edited scripts wait for the whole test.
`verify:native-raven-paths` also needs the workflow bundles, which `0e1bb7ab` untracked (`.gitignore:23`). A fresh checkout has to restore them first: `git archive 0e1bb7ab^ .riela/workflows | tar -x`. They stay ignored and are never committed.
For G5 run the new `test` line alone. The optimized product build behind it waits for the whole test; the notes say so.

### Task `verify:packages`

`depends` and all present lines stay. Append one line as the last entry of `run`:

```toml
  "python -B scripts/check_vendor_adoption.py",
```

It takes well under a second and needs no built archive.
## Instructions

1. In every tracked `.odin` file outside `vendor`, replace `vendor/hako/.raven/libhako_sqlite.a` by
   `vendor/hako/lib/libhako_sqlite.a`. Expect 47 files, one line each. Change nothing else in them.
2. Replace `vendor/hako/.raven` by `vendor/hako/lib` in the scripts that `git grep -lE 'vendor/hako/\.raven|http-client/\.raven|HAKO / "\.raven|"hako" / "\.raven'  -- '*.py'`
   lists (31). Written differently, so edit by hand: `HAKO / ".raven/libhako_sqlite.a"` in `tests/retrieval/check.py:166`,
   `tests/searchcli/check.py:84`, `tests/searchindex/check.py:246`; the joined paths in `tests/service_records/integrity.py:24`
   and `tests/noko_artifact/check.py:449,486`. Do not touch Noko's own `.raven`.
3. `scripts/noko_artifact.py:61`: `PREPARED_TREES = ("vendor/hako/lib", "vendor/odin-http-client/odin/tls")`. Keep the constant: the
   ordinary walk leaves out the build stamp. Change the same two names in `tests/noko_artifact/check.py:289`.
4. `tests/dynamic_fanout/boundary.py`: delete `generated`, `tls` and the first branch of `local`. The TLS package is now
   inside `vendor`, and the `vendor` branch names it `vendor/odin-http-client/odin/tls`. Search for other uses first.
   G4: read `git -C vendor/odin-http-client diff 24915080 0018bdf2 -- odin/http`, then run
   `python -B tests/provider_transport/loopback_tls/make_manifest.py`. Only `vendor_http` may change: 11 digests, 2 new files.
5. `mise.toml`: the descriptions of `build:hako-sqlite` and `build:http-tls` say "under its lib" and "under its odin/tls".
   `ODIN-MIGRATION.md:384`: the new archive path. Leave the historical documents in `docs/migration` alone.
   `mise.toml:3477`: compare with the recorded gitlink, as line 1208 does for Miko, so that the next pin needs no edit:
   `test "$(git -C vendor/soko rev-parse HEAD)" = "$(git ls-files --stage -- vendor/soko | awk '$1 == 160000 {print $2}')"`
6. `odin/connectors/host/pins.lock`: set these lines, and say in the head comment that an `old` line makes a stored slot
   readable, never runnable, and that an update of a `pin` line keeps the previous one as `old`.
   ```text
   vendor odin-pdf 23e50903416eb4a8b8ac2c85f95e26b5d1266c2e
   pin noko.pdf.info 1 f80ca7ba4f298ff788ec3f3a15366290589e6a40b46cabdd46a054a0a9863afb
   pin noko.pdf.info 2 56d5019253de8ec117d6297ae47a694e76fd0bd7a7f170ffc09d0eef9ff49979
   old noko.pdf.info 1 c3b2be1e2e4474cfac536f61907de80286fad04cfe5912784075760cbf3b7eca
   old noko.pdf.info 2 cf9b3845f145524ac499524c6cbd8f4f6931745219165d35410f4801c956b448
   ```
7. `pins.odin`: add `superseded_pin` beside `locked_pin_in`, with the same loop over `PINS_LOCK`, for `f[0] == "old"`.
   `codec.odin:218`: refuse if `computed_pin` fails. If the pins differ, refuse unless `superseded_pin` accepts
   the slot's ID, release and pin. Put the two mutants there through the existing `MUTANT`. Correct the comment above `slot_consistent`.
8. Add the test file. For both releases: bring up a CSV and a PDF connector, publish the image with the PDF slot's pin set to
   the old literal, reopen, then expect: `inspect` not verified; `invoke` with the old and with the new pin `Substituted`; no handler
   call (`observe`); the CSV connector still works; `remove` and `install` end at the present pin. The same
   image with one changed pin bit must give `Publish.Failed`, `Corrupt`.
9. `tests/connectorhost/cli_oracle.py`: `expected_lock` appends the two `old` lines from literals of its own. Add both mutants to `UNIT_CONTROLS`.
10. Write `scripts/check_vendor_adoption.py` (standard library, no build): load `vendor/hako/scripts/sqlite.py` as a module and
    compare its `archive` with every resolved foreign import into `vendor` (at least one must exist); refuse the retired
    spellings of step 2 in tracked `.py`, `.sh`, `.toml` and `.odin` files outside `vendor` and `docs`, building the searched words from parts so that it
    does not find itself; compare `pins.lock` with `expected_lock(git rev-parse HEAD:vendor/odin-pdf)`. Refuse a line of `mise.toml` that compares `rev-parse HEAD` of a library with 40 hex digits. Run the four controls on copies in memory.
11. Append the line to `verify:packages`. Add one sentence on `old` lines to `docs/migration/noko-connector-host.md`.
12. Run the type check of the slice, the safety check, then the tasks above, at most two heavy ones at a time. `build:hako-sqlite`
    takes about a minute once. It calls `cc`, which is a mise shim, so set `MISE_TRUSTED_CONFIG_PATHS` to the checkout for that
    process where `vendor/hako/mise.toml` is not trusted.

## Left open

- Stores written before 2026-12-26 hold PDF pins `3f5bd433…` and `65cb9252…`. They were already unreadable at the base. Two more `old` lines would open them: owner's decision.
- Resolved. App shortcut letters follow Command characters through
  `shortcut_letter` in `odin/appshell/input.odin`. Digits retain their
  physical positions. See [Input in the app shell](noko-app-shell.md).
- Cancelling a kept Miko conversation, `connect`, a minimum window size and full screen are features for later slices.
- `verify:native-raven-paths` cannot pass in a fresh clone, because its bundles are untracked. This was so at the base. Track fixtures or generate them: owner's decision.
- The whole test runs later with the next Raven.
