# noko

Noko is migrating to Odin on macOS. Install Xcode command line tools and mise.
Run from the project root. Review the configuration before trusting it.

```text
git submodule update --init --recursive
mise trust
mise install
mise run build:cli
mise run test
```

The first model check downloads Apalache and TLC through Quint. Use
`mise run verify` for model checking, replay and native proof integration.
`mise run test` also checks failure handling. The native Raven commands under ignored bin/ are on the
mise PATH. Prefix commands with `mise exec --` outside an activated shell.

## Workflow review

Use [the review gate](odin/planhost/review-gate.md) for plans that require a
current verification and an explicit review before acceptance. Run
`mise run test:review-gate` to exercise the controller and the budget limits
without contacting a provider.

## Build output

For a fresh checkout, `mise run build:cli` and tasks that depend on it prepare
two local links. `.raven` points to `~/.builds/raven/<directory>-<hash>/` and
`_apalache-out` points to its `_apalache-out` subdirectory. The hash is
the first 16 hex digits of SHA-256 of the canonical checkout path. Same-name
clones and worktrees have distinct paths. Switching branches in place
reuses the same directory. Set `RAVEN_BUILD_ROOT` before the first run to
choose another parent. The CLI binaries stay in ignored `bin/`.
Without an explicit storage policy, an existing local `.raven` directory is
preserved and preparation does not create the paired `_apalache-out` link.

The CLI sources follow the pinned Raven submodule. Initialize submodules
before building. With explicit storage settings, a local output directory
or a mismatched link stops the build. Compare `raven home` with
`raven builds path` and stop writers before `mise run builds:migrate`.
Migration refuses to combine two nonempty output trees.

Use `raven builds run -- PROGRAM [ARG...]` for disposable test output.
Write temporary files to the child process’s `RAVEN_RUN_DIR`. Raven keeps
failed runs and removes this directory on success. Keep durable reports
outside the run directory. See `raven skill prompt` for usage. The Lean-specific `RAVEN_LEAN_OUT` and `RAVEN_LEAN_OLEAN` settings
still override their respective defaults.

## Odin build output

Use the `odin` mise task for standalone Odin packages. It sends executables,
test binaries, and libraries to `~/.builds/odin/<package>-<path-hash>/`. The hash
comes from the absolute package path so separate checkouts and same-named
packages get separate directories. Set `ODIN_BUILD_ROOT` to use another root.

```text
mise run odin build replay
mise run odin test path/to/package
mise run odin build path/to/library -build-mode:static
mise run odin build path/to/library -build-mode:shared
```

Use `mise run odin run path/to/package` to run a program, or
`mise run odin -- run path/to/package -- arg1` to pass it an argument.
Odin removes executables from `run` and `test` after they finish unless you pass
`-keep-executable`. Raven verification uses `.raven/` for its integration
outputs and traces.

## From Odin to Quint and Lean

Start with a pure Odin package or an explicit state transition. Use the
compiler check and inspect the reported arithmetic obligations.

```text
raven-ir check examples/gate_controller
raven-ir obligations examples/gate_controller
raven-ir extract-quint examples/gate_controller -o .raven/gate.qnt
raven-quint check .raven/gate.qnt
raven-ir extract-lean examples/gate_controller -o .raven/Gate.lean
raven-lean olean .raven/Gate.lean
```

The extraction is restricted to the supported verification fragment. Keep
independent Quint invariants and Lean proofs in separate files. Use
`raven-ir check-quint SOURCE OUTPUT` and `raven-ir check-lean SOURCE OUTPUT`
to detect stale generated models. Typechecking generated definitions alone
does not establish a property of your implementation.

### Checked array updates

The advanced fragment supports fixed arrays, slices, concrete generic
instances and restricted mutable borrows. Try the grid example with
checked indexing and arithmetic.

```text
raven-ir check --fragment=advanced examples/fixed_arrays
raven-ir extract-quint --fragment=advanced examples/fixed_arrays -o .raven/grid.qnt
raven-quint check .raven/grid.qnt
raven-ir extract-lean --fragment=advanced examples/fixed_arrays -o .raven/Grid.lean
raven-lean olean .raven/Grid.lean
```

Quint requires finite bounds for loops and recursion. Check
`raven-ir bounds --fragment=advanced PACKAGE` and supply
`--quint-bound PROC=K` where needed. Treat a bound failure as a distinct
outcome and prove the bound separately if the application requires it.

## Quint to Odin

```text
raven-quint check specs/counter.qnt
raven-quint verify specs/counter.qnt --backend tlc --invariant safe
raven-quint simulate specs/counter.qnt safe 10 30 42
raven-quint test specs/counter.qnt safe 10 30 42
```

The last three arguments select trace count, step bound and seed. Each run
prints a fresh directory. Use `raven-quint replay PATH.itf.json` to repeat a
trace or `raven-quint shrink PATH.itf.json NEW.itf.json` to save the shortest
failing prefix of a deterministic step mismatch. The original stays intact.

The counter saturates at ten and resets to zero. In replay/main.odin, register
callbacks in a quint-odin Model parameterized by your state type. The selector
names a string field of each ITF state. The first operation must be init.
Callbacks consume inputs from the current row. The comparator checks the
independently computed state on every row. Use q.integer for signed 64-bit
integers including ITF #bigint. Other values are raw Odin JSON unions.
Set RAVEN_RUNNER to select another runner package. TLC checks the model.
Replay checks only the sampled executions of the implementation.

## Lean to Odin

```text
raven-lean prove proofs/Verified.lean
raven-lean bindings
raven-lean build
raven-lean run
```

The example proves an upper bound and preservation below the limit for UInt32
clamp. Odin calls the compiled function after Lean initialization. The ABI
generator accepts raven_ exports with supported fixed-width scalar C types.
Review generated lean-odin/lean.odin when signatures change. Build rejects
stale bindings. Use relative alphanumeric module paths and a single standalone
Lean module. The local executable uses the project library and pinned Lean
runtime. Rebuild after moving the checkout. The proof covers the Lean function.
The host, compiler, FFI and memory management remain trusted.

Use `raven quint` and `raven lean` as aliases, or `raven verify` to run both.

## Inspect a saved workflow in the terminal

Run `mise run build:noko`, then `.raven/bin/noko tui --store ROOT --run-id 1`
with an existing private store and the decimal ID of a saved run.
Use j and k to select receipts, r to refresh, and q or Ctrl-C to quit.
Redirect stdout for a plain snapshot. This view reads workflow status and
does not start new work. Run `mise run test:tui` for a local fanout and
pseudo-terminal test. [Neko](https://github.com/tacogips/neko) owns the
terminal, layout, scrolling list and frame diff. Noko owns the run data.
