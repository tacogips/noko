# Optional Rust verification

Run these commands from the project root.

```sh
mise -E aeneas install
mise -E aeneas run formal:aeneas:setup
mise -E aeneas run formal:aeneas:smoke
```

Setup installs Charon's pinned Rust nightly with `rustup` and fetches the
Mathlib dependencies that the bundled Lean backend imports. The upstream
bundle supports Apple Silicon macOS, ARM64 Linux, and x86-64 Linux. See the
[Aeneas release](https://github.com/AeneasVerif/aeneas/releases/tag/nightly-2026.11.28-b434e6e).

The smoke task extracts a selected Rust function with Charon, translates it to
Lean with Aeneas, and checks the proofs in [Proof.lean](Proof.lean) with
warnings treated as errors. Each run writes its LLBC and generated Lean files
under `target/aeneas/`. Regular Cargo and Lean tasks use the base mise
configuration.

The current smoke check proves that the translated `noko-retry::cap_delay_ms`
returns the minimum of the requested delay, the configured cap when present,
and the formal maximum for every input.
The five-kernel verification plan is tracked in
[Phase 9](../../impl-plans/active/p9-lean-oracle-differential-tests.md).
