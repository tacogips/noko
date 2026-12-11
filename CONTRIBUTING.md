# Contributing

Install the pinned development tools with `mise install` and run commands through `mise exec --`. Do not override `CARGO_HOME`; the project toolchain is managed by mise.

For quiet Cargo and nextest output, set:

```sh
export CARGO_TERM_QUIET=true
export NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1
```

Use locked, offline checks where dependencies are already installed. Run `mise run archtest` for architectural boundaries. The formal tasks include `mise run formal:build`, `mise run formal:verify`, `mise run formal:oracle-build`, `mise run formal:vectors`, and `mise run formal:test`; run the tasks relevant to the change. Formal vector generation updates tracked evidence.

Keep every touched Rust source file below 1,000 lines; split larger files into modules. Library code must not use ambient `std::env`: capture environment at the executable boundary and pass it explicitly. Format only affected packages with `cargo fmt -p <crate>` and run relevant tests and strict Clippy checks.

Before committing, verify effective author and committer identities do not disclose private email addresses. Scan the final staged snapshot and exact message for private addresses, including encoded forms; after committing, inspect the raw commit object. Before pushing, inspect the destination and all outgoing reachable commits, snapshots and annotated tags. A match or incomplete check blocks the operation. See [AGENTS.md](AGENTS.md) for the full privacy gate. Never put secrets in commits. Commit messages must not contain AI attribution or co-authorship.
