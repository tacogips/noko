# IMPL-03B-CONT Wave 2: Apple GraphQL Engine, Schema Catalog & Shared CLI Core

**Plan ID**: `p3b-13b-apple-gql-schema-cli-core`
**Status**: In Progress
**Parent Plan**: `impl-plans/active/p3b-13-apple-macos.md`
**Depends On**: `["p3b-13a-apple-foundation"]`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§6.1–§6.2)

---

## 1. Intent, Context, and Non-Goals

Implement the pure-Rust synchronous GraphQL subset engine (`crates/plugins/apple/gql`), schema catalog & SDL export (`crates/plugins/apple/schema`), and shared tier-neutral CLI argument parsing and common local commands (`crates/plugins/apple/cli`) that run identically on macOS and Linux.

**Non-Goals**:
- Do NOT put write mutations or hidden `__phone-audio-player`/`__phone-audio-listener` dispatch in `crates/plugins/apple/cli` (mutations belong in `write`/`cli-full`; hidden audio commands belong strictly in `cli-full`).
- Do NOT edit `Cargo.toml`, `Cargo.lock`, or pull external GraphQL crates.
- Do NOT call `std::env::var*` in any library crate.
- Keep every Rust source file strictly under 1,000 lines and inherit workspace `unsafe_code = "forbid"`.

### Write Ownership

- **writePaths**: `crates/plugins/apple/gql/src`, `crates/plugins/apple/gql/tests`, `crates/plugins/apple/schema/src`, `crates/plugins/apple/schema/tests`, `crates/plugins/apple/cli/src`, `crates/plugins/apple/cli/tests`, `impl-plans/active/p3b-13b-apple-gql-schema-cli-core.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/sdk/noko-tool-kit/src/graphql.rs` and `crates/plugins/notion/cli/src/lib.rs`.

1. **`crates/plugins/apple/gql/src/` (`noko-plugin-apple-gql`)**:
   - Synchronous hand-written GraphQL subset engine:
     - Lexer + recursive-descent parser supporting `query` and `mutation` operations, variable definitions, nested selection sets, inline arguments, aliases; explicitly REJECTING fragments, fragment spreads (`...`), subscriptions, and multi-operation documents with `ErrorCode::GraphqlSyntaxError` / `GraphqlValidationError`.
     - Variable coercion strictly preserving `Int` vs `Float` vs `Bool` vs `String` vs `Null` vs `List`/`Object` (never silently coercing bool to int or int to string).
     - Validator enforcing `AppleRole`: when `AppleRole::Reader`, ANY `mutation` operation fails validation with `ErrorCode::WriteDisabledInReader` before touching any resolver.
     - Serial root executor (`ResolverRegistry` trait + response field projection matching requested selection set & aliases) and canonical SDL printer.
2. **`crates/plugins/apple/schema/src/` (`noko-plugin-apple-schema`)**:
   - Complete GraphQL schema catalog covering all 7 Apple domains (Permissions, Calendar/Reminders, Notes, Mail, Notifications, Clock Alarms, Phone Calls) for both `AppleRole::Reader` (queries only) and `AppleRole::Full` (queries + mutations).
   - `print_sdl(role: AppleRole) -> String`, `search_schema(role: AppleRole, query: &str) -> Vec<SchemaEntry>`, `describe_operation(role: AppleRole, name: &str) -> Result<OperationDoc, AppleError>`.
3. **`crates/plugins/apple/cli/src/` (`noko-plugin-apple-cli`)**:
   - Global flag scanner supporting `--config <path>`, `--pretty`, `--version`, `--help`/`-h` at ANY position in `args` (respecting `--` terminator).
   - Shared command parsing & dispatch helpers for: `version`, `config validate`, `graphql`, `graphql operation <name>`, `permissions status|request`, `file download`, `cache prune`, `schema print`, `schema search <query>`.
   - Zero `"gateway"` in `--help`, `--version`, or error output (D12).

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Detect `--help`/`-h`/`--version`/`--pretty`/`--config` even when placed after subcommands. Preserve exact JSON number types (`Int` vs `Float`) during variable coercion. Reject fragments (`fragment F on ...`, `...F`, `... on ...`), `subscription`, and multiple operations in one document.
- **Required Tests**:
  - GraphQL parser accepts valid query/mutation with variables and aliases; rejects fragments, inline spreads, subscriptions, and 2-operation documents.
  - Variable coercion preserves `Int` vs `Float` vs `Bool` and rejects type mismatches.
  - Validator under `AppleRole::Reader` rejects mutations with `ErrorCode::WriteDisabledInReader`; under `AppleRole::Full` accepts valid mutations.
  - `schema print` (reader vs full) excludes mutation fields in reader SDL; `schema search` and `graphql operation` return deterministic structured results on both macOS and Linux (`PureSchemaValidation` allowed on Linux).
  - Global `--help`, `--version`, `--pretty`, `--config` parsed cleanly at leading, middle, and trailing positions; zero `"gateway"` in help/version text.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-apple-gql -p noko-plugin-apple-schema -p noko-plugin-apple-cli -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-apple-gql -p noko-plugin-apple-schema -p noko-plugin-apple-cli --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-apple-gql -p noko-plugin-apple-schema -p noko-plugin-apple-cli --locked` -> exit 0.

- [ ] `gql`, `schema`, and `cli` implemented (`< 1000` lines/file, `unsafe_code = "forbid"`, zero ambient `std::env`).
- [ ] All GraphQL subset, coercion, role-gate, schema, and CLI-parsing tests pass under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B-CONT` Wave 2.

### Session: 2026-12-03 (P11 Apple schema)
- **GraphQL**: Existing subset parser, validator, executor, and role gate are exercised alongside the schema; this slice does not modify the GraphQL engine.
- **Schema**: Added the role-filtered Apple operation catalog, deterministic SDL and golden fixture, search, operation descriptions, and platform-independent validation tests. Complex operation payloads use the declared JSON scalar.
- **Remaining**: Shared CLI and full plan completion remain separate; verification results are recorded in `target/IMPL-07/evidence/P11-PLUG-APPLE-SCHEMA/`.
