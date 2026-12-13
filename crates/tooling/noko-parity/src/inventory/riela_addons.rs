//! Parser for literal Swift addon descriptors, without executing upstream code.
use crate::{Comparison, InventoryRow, ParityError};
use std::collections::BTreeSet;

/// Extract every descriptor literal from the pinned Swift catalog. Reject duplicate names.
pub fn parse(source: &str) -> Result<BTreeSet<String>, ParityError> {
    let re = regex::Regex::new(r#"\.init\(name:\s*"([^"]+)"\s*,\s*version:\s*"[^"]+"\s*\)"#)
        .map_err(|e| ParityError::Invalid(e.to_string()))?;
    let catalog = source
        .split("public enum RielaBuiltinAddonCatalog")
        .nth(1)
        .ok_or_else(|| ParityError::Invalid("missing RielaBuiltinAddonCatalog".into()))?;
    let mut names = BTreeSet::new();
    for cap in re.captures_iter(catalog) {
        let name = cap[1].to_owned();
        if !names.insert(name.clone()) {
            return Err(ParityError::Invalid(format!("duplicate addon {name}")));
        }
    }
    if names.is_empty() {
        return Err(ParityError::Invalid("empty addon catalog".into()));
    }
    Ok(names)
}

// Explicit D16 Apple-workflow exclusions, as recorded in
// design-verification-cutover.md sections 2.1 and 2.3. These are not D25
// supersessions or deferred work. Keep each name explicit so catalog drift fails.
/// The pinned descriptors explicitly excluded by decision D16.
pub const EXCLUDED: &[&str] = &[
    "riela/apple-clock-alarm-create",
    "riela/apple-clock-alarm-delete",
    "riela/apple-clock-alarm-toggle",
    "riela/apple-clock-alarm-update",
    "riela/apple-clock-alarms-list",
    "riela/apple-gateway-cache-prune",
    "riela/apple-gateway-config-validate",
    "riela/apple-gateway-file-download",
    "riela/apple-gateway-graphql",
    "riela/apple-gateway-permissions-request",
    "riela/apple-gateway-permissions-status",
    "riela/apple-gateway-schema",
    "riela/apple-mail-list",
    "riela/apple-mail-message",
    "riela/apple-note-create",
    "riela/apple-note-delete",
    "riela/apple-note-get",
    "riela/apple-note-move",
    "riela/apple-note-update-body",
    "riela/apple-notes-list",
    "riela/apple-notification-post",
    "riela/apple-notifications-dismiss",
    "riela/apple-notifications-list",
    "riela/apple-reminder-alarms-set",
    "riela/apple-reminder-complete",
    "riela/apple-reminder-create",
    "riela/apple-reminder-delete",
    "riela/apple-reminder-get",
    "riela/apple-reminder-list-create",
    "riela/apple-reminder-lists",
    "riela/apple-reminder-update",
    "riela/apple-reminders-list",
    "riela/calendar-list",
    "riela/event-alarms-set",
    "riela/event-create",
    "riela/event-delete",
    "riela/event-get",
    "riela/event-search",
    "riela/event-update",
];

/// Check the architect's deferral for Kaiba descriptors outside the D20 partition.
pub fn kaiba_deferral_error(row: &InventoryRow) -> Option<String> {
    if row.id.0.starts_with("addon:kaiba/")
        && (row.comparison != Comparison::Deferred
            || row.difference.as_ref().map(|id| id.0.as_str()) != Some("DIFF-0056"))
    {
        return Some(format!("row {} must defer Kaiba with DIFF-0056", row.id.0));
    }
    None
}
/// Reconcile the D20 partition with the checked-in catalog data and Swift source.
/// The D20 decision and design-verification-cutover section 2.4 anchor this partition;
/// catalog/data.rs records its 66 retained built-ins and 29 external descriptors.
/// Kiro, Muse, OpenCode, and Pi SDK workers and typesafe decision are later Noko-only additions.
pub fn reconcile_d20(
    names: &BTreeSet<String>,
    data: &str,
) -> Result<(BTreeSet<String>, BTreeSet<String>), ParityError> {
    let builtins = data
        .split("pub const BUILTIN_WORKFLOW_IDS:")
        .nth(1)
        .and_then(|s| s.split("];").next())
        .ok_or_else(|| ParityError::Invalid("D20 gap: built-in source missing".into()))?;
    let retained = data
        .split("const RETAINED:")
        .nth(1)
        .and_then(|s| s.split("];").next())
        .ok_or_else(|| ParityError::Invalid("D20 gap: external source missing".into()))?;
    let builtin_re =
        regex::Regex::new(r#""noko/([^"]+)""#).map_err(|e| ParityError::Invalid(e.to_string()))?;
    let external_re =
        regex::Regex::new(r#"\(\s*"([^"]+)"\s*,\s*(?:binding\s*\(|OfficialBinding\s*\{)"#)
            .map_err(|e| ParityError::Invalid(e.to_string()))?;
    let all: BTreeSet<_> = builtin_re
        .captures_iter(builtins)
        .map(|c| format!("riela/{}", &c[1]))
        .collect();
    let external: BTreeSet<_> = external_re
        .captures_iter(retained)
        .map(|c| format!("riela/{}", &c[1]))
        .collect();
    let additions = BTreeSet::from([
        "riela/kiro-sdk-worker".to_owned(),
        "riela/muse-sdk-worker".to_owned(),
        "riela/opencode-sdk-worker".to_owned(),
        "riela/pi-sdk-worker".to_owned(),
        "riela/typesafe-decision".to_owned(),
    ]);
    let baseline: BTreeSet<_> = all.difference(&additions).cloned().collect();
    if all.len() != 71
        || !additions.is_subset(&all)
        || baseline.len() != 66
        || external.len() != 29
        || !baseline.is_subset(names)
        || !external.is_subset(names)
    {
        return Err(ParityError::Invalid("D20 gap: 66 built-ins and 29 external descriptors do not reconcile with pinned Swift and catalog sources".into()));
    }
    let excluded: BTreeSet<_> = EXCLUDED.iter().map(|name| (*name).to_owned()).collect();
    if excluded.len() != 39 || !excluded.is_subset(names) {
        return Err(ParityError::Invalid(
            "D20 gap: recorded D16 exclusions differ from pinned Swift catalog".into(),
        ));
    }
    let partition: BTreeSet<_> = baseline.union(&external).cloned().collect();
    if !partition.is_disjoint(&excluded) {
        return Err(ParityError::Invalid(
            "D20 gap: excluded descriptor also retained".into(),
        ));
    }
    let classified: BTreeSet<_> = partition.union(&excluded).cloned().collect();
    // The architect deferred remaining Kaiba descriptors to the Phase 7 native
    // store extension waves. They remain required inventory rows and must each
    // reference the recorded deferred difference; other gaps still fail closed.
    let unclassified: Vec<_> = names
        .difference(&classified)
        .filter(|name| !name.starts_with("kaiba/"))
        .cloned()
        .collect();
    if !unclassified.is_empty() {
        return Err(ParityError::Invalid(format!(
            "D20 gap: Swift descriptors have no recorded disposition: {}",
            unclassified.join(", ")
        )));
    }
    Ok((baseline, external))
}
