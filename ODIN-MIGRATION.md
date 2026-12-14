# Noko migration to Odin dev-2026-12

Use the Rust tree at 3c7ee38 as a capability inventory. The 60 entries
under bins are workloads to assess, not a required number of binaries.
Change command names, wire formats, layouts and ownership wherever useful.
Record dropped behavior and its replacement in each design.

## Parallel work

Riela runs noko-adapter and noko-cliargs independently. Claude Fable 5.2
designs the contract. Claude Opus 5.5 reviews the design, writes Lean
proofs and checks them with Raven. The implementation gate requires
a written approval and a fresh theorem audit via scripts/verify-design.sh.
Sonnet implements and tests the approved design. Gemini 4 Neon reviews
the implementation and checks its correspondence with the proofs. The coordinator owns integration, failure triage and the test gate.

* odin/adapter owns authorization, single dispatch, cancellation, completion
  and cleanup. Use the Miko agent and Claude driver from vendor/miko.
  Resolve lifecycle questions against Riela's AgentGatewayACPV2Turn.swift.
  Never treat an acknowledgement as a completed turn. Keep provider
  implementations in Miko. Test with offline fixtures.
* odin/cliargs owns Noko remote selection and argument boundaries. Borrow
  immutable argv slices, report errors without logging sensitive values,
  and keep the tail after a terminator opaque. Validate conflicting
  selectors before any process or network effect.

## CLI library decision

Odin core:flags covers typed parsing. Third-party rivethorn/reflags
at 2b9a1fa0bb1a841efeec3b6ed968aa4fdc37acb3 also supports nested
commands. A local Unix-mode probe parsed ai run --model=demo -- --literal
and a Japanese positional argument. It rejected --model demo and its
quickstart and cargo_like examples failed type checking on dev-2026-12.
There is no need to create a generic Piko library for this work.
Use core facilities where appropriate and keep Noko-specific constraints
in Noko. No dependency on reflags.

## Integration sequence

1. Validate each contract with Raven Lean, Quint named runs and replay
   against production Odin transitions. Exercise allocation failures and
   run mise run test. Keep generated outputs under .raven.
2. Connect the two packages in a small executable. Verify that invalid
   requests cannot launch a process, a permitted request arrives once and
   a cancelled request cannot trigger a retry. Measure peak allocations
   and time per invocation before optimizing.
3. Audit the remaining Rust command families by capability. Separate
   read-only operations, writes and deletes. Reuse Soko for object
   storage where suitable. Cover each integration with deterministic
   fixtures before enabling live side effects. Pin external packages
   through Git submodules.

## Running the migration locally

Use a checkout with access to the private Miko repository. Initialize
the two direct dependencies and install the pinned toolchain.

```sh
git submodule update --init vendor/miko vendor/raven
mise install
mise run noko:raven
```

The application tests use local fixtures. They do not need provider
credentials. Run `mise run test:miko` for process termination and stream
redaction, and `mise run test:design-gate` for proof admission checks.
Run `mise run test` before delivery.

To author or rerun the adapter workflow, make the Rust baseline available
in Git and place the Riela checkout at `../riela`. The reference task
copies the adapter examples into `.raven/reference`. Both workflows write
only to their own packages. Run each in a separate terminal if desired.

```sh
mise run noko:references
riela workflow validate noko-adapter --workflow-definition-dir .riela/workflows
riela workflow run noko-adapter --workflow-definition-dir .riela/workflows --output jsonl
riela workflow validate noko-cliargs --workflow-definition-dir .riela/workflows
riela workflow run noko-cliargs --workflow-definition-dir .riela/workflows --output jsonl
```

After implementation, run `mise run test:adapter` and
`mise run test:cliargs`. Each checks the approved design and Lean theorems,
replays named Quint runs and 100 generated traces in a separate Odin
binary, samples another 1,000 executions, and runs native tests in debug
and optimized builds. Use `NOKO_RAVEN_DIR=../raven` to test a sibling Raven
change. The default uses the pinned Raven submodule. A passing model
does not establish equivalence to all native executions. The Neon review
must check implementation correspondence independently.

### Keeping the approved contract fixed

The first proof command records SHA-256 hashes of the approved design,
the review and the Lean source under `.raven` for that package and Riela
session. The second command compares those inputs and re-runs the audit
before Neon reviews the implementation. A missing snapshot or a changed
input stops the workflow. After a contract change, start a new run at
`design-review` so Opus can update the proof and review. Standalone
package tests verify the files without overwriting workflow snapshots.

Run `mise run test:adapter-consumer` to exercise the CLI parser and Miko
adapter together. A local fake child counts launches and checks inputs.
The test covers callback reentry, rejected routes, truncated replies,
late completion and literal arguments after `--`. It makes no provider
requests.

### Verifying drafts when Opus cannot launch the compiler

If the Opus shell cannot execute Raven, run `mise run noko:raven` first.
In a separate terminal for each active package, start the corresponding
coordinator before the design review.

```sh
sh scripts/watch-proof.sh adapter
sh scripts/watch-proof.sh cliargs
```

Each process checks stable revisions of its own Lean file, then publishes
the SHA-256 digest, command, diagnostics and exit status in
`.raven/noko-<package>/co-proof.log`. Stop it with Ctrl-C after Opus has
checked the final result. Add `--once` to verify one revision and exit.
Only Opus can author a workflow proof and approve the design. The watcher
does neither. Both workflow commands still verify the proof independently.
