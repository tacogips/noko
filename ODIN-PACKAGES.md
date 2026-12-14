# Noko package decisions

The first executable should compose two independent packages. The CLI
package borrows argv and caller-owned option storage. It resolves a target
without opening files, contacting providers or printing input. The adapter
checks authority and invokes the chosen Miko driver. It owns worker outcome
mapping and cleanup. A parser error or help request must cause zero dispatches.
Copy borrowed inputs before work outlives argv.

Keep provider protocols in the pinned Miko submodule. Keep the shared
agent contract independent of provider packages. Add service packages
by capability and authority when porting the Rust binaries. Avoid a package
per binary if several commands exercise one API and lifetime.

Run `mise run verify:packages` for Miko and CLI isolation and to verify the
adapter imports Miko without importing the parser. Exercise dispatch with
offline fixtures.
