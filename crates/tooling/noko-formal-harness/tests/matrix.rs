//! Inventory of integration tests corresponding to the O6 verification matrix.

use std::path::PathBuf;

// Paths are relative to this crate's tests directory; function names must be
// explicitly declared tests, so renaming or deleting one breaks the inventory.
const MATRIX: &[(&str, &[(&str, &str)])] = &[
    (
        "JSONL",
        &[
            ("protocol.rs", "protocol_and_canonical_numbers"),
            ("protocol.rs", "malformed_replies_are_rejected"),
            ("protocol.rs", "live_unknown_module_and_function"),
            ("protocol.rs", "canonical_compound_shapes"),
            ("worker_pool.rs", "recovers_after_crash"),
        ],
    ),
    (
        "Integrity",
        &[("matrix.rs", "integrity_selftest_is_available")],
    ),
    (
        "Differential",
        &[
            ("tier1.rs", "replay_available_vectors"),
            ("tier1.rs", "replay_rejects_invalid_vectors"),
            ("registry_exhaustive.rs", "registry_exhaustive"),
            ("worker_pool.rs", "concurrent_requests_respect_pool_bound"),
            ("worker_pool.rs", "timeout_and_bad_id_poison_and_replace"),
            ("manifest.rs", "mutation_is_detected"),
        ],
    ),
    (
        "Stores",
        &[
            ("storediff_work.rs", "seeded_live_work_sequences_shrink"),
            (
                "storediff_session.rs",
                "committed_payload_transcripts_replay_without_oracle",
            ),
            (
                "storediff_specialist.rs",
                "lease_transcript_replays_without_oracle",
            ),
            (
                "session_migration.rs",
                "historical_fixtures_record_admission_and_preserve_rows",
            ),
            (
                "session_migration.rs",
                "immutable_fixture_change_is_rejected",
            ),
        ],
    ),
    (
        "Interop",
        &[
            (
                "interop_session.rs",
                "captured_riela_stores_migrate_and_preserve_generation_13_rows",
            ),
            (
                "interop_registry.rs",
                "clean_registry_recovers_to_riela_tree",
            ),
            (
                "interop_history.rs",
                "captured_history_chunks_and_bundle_digest_replay",
            ),
            (
                "interop_history.rs",
                "provenance_requires_session_capture_script",
            ),
            (
                "interop_package.rs",
                "legacy_locks_use_fallback_and_captured_packages_inspect",
            ),
            (
                "interop_filecompat.rs",
                "retained_captured_files_decode_with_noko",
            ),
        ],
    ),
    (
        "Aeneas",
        &[
            ("aeneas_boundary.rs", "manifest_items_have_pure_bodies"),
            (
                "aeneas_boundary.rs",
                "boundary_checks_the_requested_impl_and_rejects_impure_tokens",
            ),
        ],
    ),
];

#[test]
fn matrix_test_paths_exist() {
    let tests = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests");
    for (row, entries) in MATRIX {
        assert!(!entries.is_empty(), "matrix row {row} has no tests");
        for (file, function) in *entries {
            let path = tests.join(file);
            let source = std::fs::read_to_string(&path)
                .unwrap_or_else(|error| panic!("{row}: cannot read {}: {error}", path.display()));
            let declaration = format!("fn {function}(");
            let mut has_test_attribute = false;
            let mut found = false;
            for line in source.lines().map(str::trim) {
                if line == "#[test]" {
                    has_test_attribute = true;
                } else if line.starts_with(&declaration) {
                    found = has_test_attribute;
                    break;
                } else if !line.starts_with("#[") && !line.is_empty() {
                    has_test_attribute = false;
                }
            }
            assert!(found, "{row}: test {file}::{function} is missing");
        }
    }
}

// ci:formal executes the script; normal replay only verifies its presence.
#[test]
fn integrity_selftest_is_available() {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..");
    assert!(root.join("formal/scripts/integrity-selftest.sh").is_file());
}
