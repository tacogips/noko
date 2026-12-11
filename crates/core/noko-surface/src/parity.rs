//! Catalog integrity and surface enumeration checks.
use std::collections::{BTreeMap, BTreeSet};

use crate::{Availability, Binding, Operation, ParityViolation, SurfaceKind, catalog};

const SURFACES: [SurfaceKind; 4] = [
    SurfaceKind::Cli,
    SurfaceKind::GraphQl,
    SurfaceKind::WebApi,
    SurfaceKind::Library,
];

fn violation(
    out: &mut Vec<ParityViolation>,
    surface: Option<SurfaceKind>,
    subject: &str,
    reason: &str,
) {
    out.push(ParityViolation {
        surface,
        subject: subject.to_owned(),
        reason: reason.to_owned(),
    });
}

fn inspect_text(out: &mut Vec<ParityViolation>, op: &Operation, text: &str) {
    let lower = text.to_ascii_lowercase();
    for forbidden in [
        "gateway",
        "addon",
        "add-on",
        "kaiba",
        "monja",
        "swiftdeletionreadiness",
        "swiftpackagingreadiness",
    ] {
        if lower.contains(forbidden) {
            violation(out, None, op.id, &format!("forbidden text: {forbidden}"));
        }
    }
    if (op.family.eq_ignore_ascii_case("plugin") && lower.contains("apple"))
        || lower.contains("noko/apple")
        || lower.contains("noko-apple")
    {
        violation(out, None, op.id, "excluded Apple workflow plugin");
    }
}

/// Check catalog identity, availability, binding and exclusion invariants.
#[must_use]
pub fn invariant_violations(catalog: &[Operation]) -> Vec<ParityViolation> {
    let mut out = Vec::new();
    let mut ids = BTreeSet::new();
    let mut identities = BTreeSet::new();
    for op in catalog {
        if !ids.insert(op.id) {
            violation(&mut out, None, op.id, "duplicate operation id");
        }
        for (name, value) in [
            ("id", op.id),
            ("family", op.family),
            ("summary", op.summary),
        ] {
            if value.trim().is_empty() {
                violation(&mut out, None, op.id, &format!("empty {name}"));
            }
            inspect_text(&mut out, op, value);
        }
        let mut bindings = BTreeSet::new();
        for binding in op.bindings {
            let (surface, identity, strings): (Option<SurfaceKind>, Vec<&str>, Vec<&str>) =
                match binding {
                    Binding::Cli { path, options } => (
                        Some(SurfaceKind::Cli),
                        vec![path],
                        std::iter::once(*path)
                            .chain(options.iter().copied())
                            .collect(),
                    ),
                    Binding::GraphQl { root, field } => (
                        Some(SurfaceKind::GraphQl),
                        vec![root, field],
                        vec![root, field],
                    ),
                    Binding::WebApi { method, path } => (
                        Some(SurfaceKind::WebApi),
                        vec![method, path],
                        vec![method, path],
                    ),
                    Binding::Library { entry_point } => (
                        Some(SurfaceKind::Library),
                        vec![entry_point],
                        vec![entry_point],
                    ),
                    Binding::Skill { name } => (None, vec![], vec![name]),
                };
            for text in strings {
                inspect_text(&mut out, op, text);
            }
            if let Some(surface) = surface {
                bindings.insert(surface);
                if !identities.insert((surface, identity)) {
                    violation(&mut out, Some(surface), op.id, "duplicate binding identity");
                }
            }
        }
        let mut availability = BTreeMap::new();
        for (surface, value) in op.availability {
            if availability.insert(*surface, *value).is_some() {
                violation(&mut out, Some(*surface), op.id, "duplicate availability");
            }
            match value {
                Availability::Implemented => {}
                Availability::Blocked { evidence }
                | Availability::Excluded { reason: evidence } => {
                    inspect_text(&mut out, op, evidence);
                    if evidence.trim().is_empty() {
                        violation(&mut out, Some(*surface), op.id, "empty evidence or reason");
                    }
                }
            }
        }
        for surface in SURFACES {
            match availability.get(&surface) {
                None => violation(&mut out, Some(surface), op.id, "missing availability"),
                Some(Availability::Implemented) if !bindings.contains(&surface) => violation(
                    &mut out,
                    Some(surface),
                    op.id,
                    "implemented surface has no binding",
                ),
                Some(Availability::Blocked { .. } | Availability::Excluded { .. })
                    if bindings.contains(&surface)
                        && !(surface == SurfaceKind::Cli
                            && availability.get(&surface)
                                == Some(&Availability::Excluded {
                                    reason: "Retired by D25",
                                })) =>
                {
                    violation(
                        &mut out,
                        Some(surface),
                        op.id,
                        "unavailable surface has binding",
                    )
                }
                _ => {}
            }
        }
    }
    out.sort_by(|a, b| (&a.subject, &a.reason, a.surface).cmp(&(&b.subject, &b.reason, b.surface)));
    out
}

/// Compare an enumerated surface against the static catalog.
#[must_use]
pub fn check_surface(surface_kind: SurfaceKind, enumerated_ids: &[&str]) -> Vec<ParityViolation> {
    check_surface_against(catalog(), surface_kind, enumerated_ids)
}

/// Compare an enumerated surface against a supplied catalog.
#[must_use]
pub fn check_surface_against(
    catalog: &[Operation],
    surface_kind: SurfaceKind,
    enumerated_ids: &[&str],
) -> Vec<ParityViolation> {
    let expected: BTreeSet<&str> = catalog
        .iter()
        .filter(|op| {
            op.availability.iter().any(|(kind, availability)| {
                *kind == surface_kind && *availability == Availability::Implemented
            })
        })
        .map(|op| op.id)
        .collect();
    let mut actual = BTreeSet::new();
    let mut out = Vec::new();
    for id in enumerated_ids {
        if !actual.insert(*id) {
            violation(&mut out, Some(surface_kind), id, "duplicate enumerated id");
        }
    }
    for id in expected.difference(&actual) {
        violation(&mut out, Some(surface_kind), id, "missing implemented id");
    }
    for id in actual.difference(&expected) {
        violation(
            &mut out,
            Some(surface_kind),
            id,
            "extra or unimplemented id",
        );
    }
    out.sort_by(|a, b| (&a.subject, &a.reason).cmp(&(&b.subject, &b.reason)));
    out
}
