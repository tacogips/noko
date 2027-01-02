# D39 workflow catalog · final independent review

**Verdict:** Approved (no P0/P1 blockers).

## Scope and sources reviewed

- **Design and proof:** `odin/catalog/design.md`, `odin/catalog/design-review.md`, `odin/catalog/proofs/Catalog.lean` (501 declarations, 155 theorems, standard axioms only), `odin/catalog/model.qnt`, `odin/catalog/replay/`.
- **Catalog package (`odin/catalog/`):** `types.odin`, `decision.odin`, `change.odin`, `admission_darwin.odin`, `prepare_darwin.odin`, `apply_darwin.odin`, `owner_darwin.odin`, `sqlite_darwin.odin`, `authority_darwin.odin`, `identity_darwin.odin`, `binding_darwin.odin`, `pin_darwin.odin`, `guard_darwin.odin`, `candidate.odin`, `compare.odin`, `compare_darwin.odin`, `detail_darwin.odin`, `page_darwin.odin`, `receipt_darwin.odin`, `selection_darwin.odin`, `snapshot_darwin.odin`, `input_darwin.odin`, `cli_parse.odin`, `durability_probe_darwin.odin`.
- **Integration:** `odin/cmd/noko/main.odin`, `odin/cmd/noko/catalog_*.odin`, `odin/flowapi/catalog_*.odin`, `odin/planhost/cli/cli.odin`, `odin/planhost/cli/host_darwin.odin`, `odin/planhost/cli/cli_test.odin`.
- **Verification harnesses:** `odin/catalog/check.py`, `check_cli.py`, `check_init.py`, `check_commit.py`, `check_barrier.py`, `check_server.py`, `check_private_fanout.py`, `check_retry.py`, `check_consumer.py`, `odin/catalog/consumer/consumer_test.odin`.

## Review of critical invariants and capabilities

1. **D39 registry operations and compiler admission:**
   - All required operations are implemented through the common `planhost`/`flowplan` compiler (`init`, `import`, `export`, `list`, `versions`, `show`, `update`, `compare`, `restore`, `delete`, `receipt`, `inspect`, `validate`, `run`).
   - Conflicting edits are rejected by exact-head CAS in `decide` and conditional SQLite head updates (`WHERE id=?1 AND seq=?3` requiring 1 affected row).
   - Batch requests are validated and compiled completely before mutating durable state; receipt replay returns the original receipt for matching fingerprints and `Request_Conflict` for changed payloads under the same key.
2. **SQLite ownership, durability, and security boundaries:**
   - SQLite access is isolated behind a single `Owner` holding nonblocking exclusive `flock` locks (`catalog.authority.lock` and `catalog.lock`) through recovery and `sqlite3_close`.
   - Uses macOS system `libsqlite3` with fixed prepared SQL and bound scalars/blobs (`SQLITE_TRANSIENT`), defensive mode, `foreign_keys=ON`, `trusted_schema=OFF`, `synchronous=FULL`, `fullfsync=ON`, `busy_timeout=0`, and extension loading disabled. No database input is executed as a command.
   - Authority binding is published atomically via temp file + `fsync` + `renameatx_np(..., RENAME_EXCL)` + directory `fsync` before SQLite schema creation; reopen verifies project/store binding, file device/inode identity, `application_id`, schema tables, absence of triggers/views, receipt high-water consistency, and `meta.authority`.
   - CLI file inputs walk relative components via `openat(..., O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_NOCTTY)` and verify `S_ISREG` and local filesystem (`fstatfs`), rejecting FIFOs without blocking.
3. **Execution pin and deletion fence:**
   - `select_head_plan`/`select_plan` checks exact live head, verifies compiled digests, acquires a shared per-ordinal `flock` pin, and registers the selection in a process-local slot with a non-wrapping serial.
   - `catalog_run` closes the SQLite `Owner` before invoking `planhost/cli.run_admitted_main`, allowing concurrent updates while fencing deletion (`In_Use`) until drain.
4. **CLI and GraphQL server integration:**
   - `noko workflow catalog` routes before the workflow fallback; `noko workflow serve --catalog` is strictly opt-in, default-deny on grants, authenticates a 64-hex stdin secret in constant time, binds loopback `127.0.0.1`, validates exact `Host` and single `Authorization: Bearer` headers, and runs `flowapi.catalog_execute` admission before resolver dispatch.
   - Durable catalog start/resume and P6 external package resolution remain explicitly out of scope for this stage as documented in `odin/catalog/design.md` (RC1/RC5 and RC4/RC6 stage boundaries preserved; no historical exclusions inherited).

## Authoritative verification evidence

- **Package, proof, model, replay, crash, CLI, and server gate (`.raven/noko-catalog-check.log`):**
  - `sh scripts/verify-design.sh catalog recheck`: exit 0 (501 declarations, 155 theorems, standard axioms only).
  - `odin test odin/catalog -vet` (`-o:none` and `-o:speed`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, `ODIN_TEST_THREADS=1`): 37/37 tests passed in both modes, exit 0.
  - `.raven/raven quint check odin/catalog/model.qnt`: exit 0.
  - `quint test odin/catalog/model.qnt --backend rust --match _run$`: 12/12 passing, exit 0.
  - `.raven/raven quint test odin/catalog/model.qnt safe 1000 60 12345`: 1000 traces replayed against production code (`leaks=0 bad_frees=0`), exit 0.
  - `python -B odin/catalog/check.py`: exit 0, covering retained retry traces and negative mutant control (`check_retry.py`), external consumer Fixture A/E and allocation-failure sweeps in `-o:none` and `-o:speed` (`check_consumer.py`, 5/5 tests each), real-process init crash cuts and identity/schema tampering (`.raven/catalog-init-check.log`), batch commit crash cuts (`.raven/catalog-commit-check.log`), CLI smoke and FIFO checks (`check_cli.py`), live loopback GraphQL server checks (`check_server.py`), ordinary-binary probe rejection (`check_private_fanout.py`), and paused fanout barrier/update/delete-fence/busy checks (`check_barrier.py`).
  - `mise run build:noko`: exit 0.
  - Post-build `sh scripts/verify-design.sh catalog recheck`: exit 0.
- **Full aggregate suite (`.raven/noko-catalog-complete.log`):**
  - Completed after package checks with `aggregate exit 0`.

## Findings

No P0 or P1 blockers found.
