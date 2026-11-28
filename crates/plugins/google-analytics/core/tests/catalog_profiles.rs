use noko_plugin_ganalytics_core::{
    profiles::profile_ids_are_unique,
    tiers::{ADMIN_MUTATIONS, ADMIN_QUERIES, Tier, WRITER_MUTATIONS, known_tier},
};

#[test]
fn registry_contains_the_privileged_reference_names() {
    assert_eq!(WRITER_MUTATIONS.len(), 110);
    assert_eq!(ADMIN_MUTATIONS.len(), 59);
    assert_eq!(ADMIN_QUERIES.len(), 8);
    assert_eq!(known_tier("gaCreateProperty", true), Some(Tier::Writer));
    assert_eq!(known_tier("gaCreateProperty", false), None);
    for name in ADMIN_MUTATIONS {
        assert_eq!(known_tier(name, true), Some(Tier::Admin));
    }
    for name in ADMIN_QUERIES {
        assert_eq!(known_tier(name, false), Some(Tier::Admin));
    }
}

#[test]
fn profile_collisions_are_detected_without_io() {
    assert!(!profile_ids_are_unique(["team-prod", "team_prod"]));
    assert!(!profile_ids_are_unique(["same", "same"]));
    assert!(profile_ids_are_unique(["one", "two"]));
}
