use super::UnsafePolicy;
use crate::{ArchViolation, RuleId, violation};
use std::{collections::BTreeSet, fs, path::Path};

pub(super) fn check(root: &Path, policy: &UnsafePolicy) -> anyhow::Result<Vec<ArchViolation>> {
    const CEILING: [&str; 5] = [
        "noko-fsafe",
        "noko-flock",
        "noko-procrun",
        "noko-plugin-apple",
        "noko-desktop",
    ];
    const EXPECTED: [&str; 3] = ["noko-fsafe", "noko-flock", "noko-procrun"];
    // noko-desktop is present again (main's GPUI prototype) and inherits forbid.
    const ABSENT: [&str; 1] = ["noko-plugin-apple"];
    let metadata = cargo_metadata::MetadataCommand::new()
        .manifest_path(root.join("Cargo.toml"))
        .no_deps()
        .other_options(vec!["--offline".into()])
        .exec()?;
    let root_manifest: toml::Value = fs::read_to_string(root.join("Cargo.toml"))?.parse()?;
    let workspace_lint = root_manifest
        .get("workspace")
        .and_then(|v| v.get("lints"))
        .and_then(|v| v.get("rust"))
        .and_then(|v| v.get("unsafe_code"))
        .and_then(level);
    let mut deny = BTreeSet::new();
    let mut members = BTreeSet::new();
    for package in metadata
        .packages
        .iter()
        .filter(|p| metadata.workspace_members.contains(&p.id))
    {
        let manifest: toml::Value =
            fs::read_to_string(package.manifest_path.as_std_path())?.parse()?;
        let lints = manifest.get("lints");
        let inherited = lints
            .and_then(|v| v.get("workspace"))
            .and_then(toml::Value::as_bool)
            == Some(true);
        let lint = if inherited {
            workspace_lint
        } else {
            lints
                .and_then(|v| v.get("rust"))
                .and_then(|v| v.get("unsafe_code"))
                .and_then(level)
        };
        members.insert(package.name.to_string());
        if lint == Some("deny") {
            deny.insert(package.name.to_string());
        }
    }
    let ceiling: BTreeSet<_> = CEILING.into_iter().map(str::to_owned).collect();
    let expected: BTreeSet<_> = policy.expected.iter().cloned().collect();
    let recorded_expected: BTreeSet<_> = EXPECTED.into_iter().map(str::to_owned).collect();
    let absent: BTreeSet<_> = policy.absent.iter().cloned().collect();
    let recorded_absent: BTreeSet<_> = ABSENT.into_iter().map(str::to_owned).collect();
    let mut out = Vec::new();
    if !deny.is_subset(&ceiling) {
        out.push(violation(
            RuleId::UnsafeExactSet,
            "Cargo.toml",
            format!(
                "deny packages outside ceiling: {:?}",
                deny.difference(&ceiling).collect::<Vec<_>>()
            ),
        ));
    }
    if expected != recorded_expected
        || absent != recorded_absent
        || policy.reason.trim().is_empty()
        || expected.len() != policy.expected.len()
        || absent.len() != policy.absent.len()
    {
        out.push(violation(
            RuleId::UnsafeExactSet,
            "testdata/audit/policy-allowlist.toml",
            "invalid recorded unsafe policy",
        ));
    }
    if deny != expected {
        out.push(violation(
            RuleId::UnsafeExactSet,
            "Cargo.toml",
            format!("unsafe deny set mismatch: expected {expected:?}, actual {deny:?}"),
        ));
    }
    if !members.is_disjoint(&absent) {
        out.push(violation(
            RuleId::UnsafeExactSet,
            "Cargo.toml",
            "package recorded as absent is present",
        ));
    }
    Ok(out)
}

fn level(value: &toml::Value) -> Option<&str> {
    value
        .as_str()
        .or_else(|| value.get("level").and_then(toml::Value::as_str))
}
