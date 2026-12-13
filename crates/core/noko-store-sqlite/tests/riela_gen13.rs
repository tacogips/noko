//! Riela 0.3.13 (generation-13) stores are outside the Turso greenfield contract.
//!
//! Captured Riela schemas rely on `GENERATED ALWAYS AS (...) STORED` columns and
//! indexed `WITHOUT ROWID` tables, neither of which Turso `0.8.4` supports
//! (D41 section 3 rows 12-13). The store must therefore fail closed: the
//! captures cannot be materialized, and nothing is migrated or mutated.
#![cfg(unix)]
mod support;
use support::TestDb;

const CAPTURES: [&str; 3] = [
    include_str!("../../../../testdata/golden/interop/a-session/gen13.sql"),
    include_str!("../../../../testdata/golden/interop/b-resume/suspended.sql"),
    include_str!("../../../../testdata/golden/interop/b-resume/killed.sql"),
];

#[test]
fn captured_riela_gen13_schemas_are_refused_by_the_engine() {
    for sql in CAPTURES {
        let conn = TestDb::open_in_memory().unwrap();
        let error = conn
            .execute_batch(sql)
            .expect_err("Riela generation-13 schema must not be materialized");
        let message = error.to_string();
        assert!(
            message.contains("Generated columns") || message.contains("WITHOUT ROWID"),
            "{message}"
        );
    }
}
