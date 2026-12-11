use noko_surface::{Availability, SurfaceKind, catalog};

const CONSOLE_CITATION: &str =
    "Riela 0.3.13 Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:140-175 (desktop-app-owned)";
const WORK_CITATION: &str =
    "Riela 0.3.13 Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:440-485 (work-runtime P1/P5)";
const GENERIC_EVIDENCE: &str = "The upstream surface contract requires additional implementation";
const DISPOSITIONS: &str = "update design-docs/specs/design-p11-rest-dispositions.md";

const UPSTREAM_BLOCKED: &[(&str, SurfaceKind, &str)] = &[
    ("task.submit", SurfaceKind::Cli, WORK_CITATION),
    ("intent.create", SurfaceKind::Cli, WORK_CITATION),
    ("intent.list", SurfaceKind::Cli, WORK_CITATION),
    ("intent.show", SurfaceKind::Cli, WORK_CITATION),
    (
        "console.workflow-sources",
        SurfaceKind::GraphQl,
        CONSOLE_CITATION,
    ),
    (
        "console.instance-executions",
        SurfaceKind::GraphQl,
        CONSOLE_CITATION,
    ),
    (
        "console.instance-execution-detail",
        SurfaceKind::GraphQl,
        CONSOLE_CITATION,
    ),
    (
        "console.execution-detail",
        SurfaceKind::GraphQl,
        CONSOLE_CITATION,
    ),
    (
        "console.instance-create",
        SurfaceKind::GraphQl,
        CONSOLE_CITATION,
    ),
    (
        "console.instance-action",
        SurfaceKind::GraphQl,
        CONSOLE_CITATION,
    ),
    (
        "console.instance-environment",
        SurfaceKind::GraphQl,
        CONSOLE_CITATION,
    ),
    (
        "console.instance-run",
        SurfaceKind::GraphQl,
        CONSOLE_CITATION,
    ),
    (
        "console.instance-cancel-session",
        SurfaceKind::GraphQl,
        CONSOLE_CITATION,
    ),
    (
        "console.instance-cancel",
        SurfaceKind::GraphQl,
        CONSOLE_CITATION,
    ),
    (
        "console.instance-reload",
        SurfaceKind::GraphQl,
        CONSOLE_CITATION,
    ),
    ("task.run", SurfaceKind::GraphQl, WORK_CITATION),
    ("task.decide", SurfaceKind::GraphQl, WORK_CITATION),
    ("task.handovers", SurfaceKind::GraphQl, WORK_CITATION),
    ("task.reconcile", SurfaceKind::GraphQl, WORK_CITATION),
    ("task.serve", SurfaceKind::GraphQl, WORK_CITATION),
    ("task.submit", SurfaceKind::GraphQl, WORK_CITATION),
    ("task.list", SurfaceKind::GraphQl, WORK_CITATION),
    ("task.show", SurfaceKind::GraphQl, WORK_CITATION),
    ("intent.create", SurfaceKind::GraphQl, WORK_CITATION),
    ("intent.list", SurfaceKind::GraphQl, WORK_CITATION),
    ("intent.show", SurfaceKind::GraphQl, WORK_CITATION),
    ("task.run", SurfaceKind::Library, WORK_CITATION),
    ("task.decide", SurfaceKind::Library, WORK_CITATION),
    ("task.handover", SurfaceKind::Library, WORK_CITATION),
    ("task.takeover", SurfaceKind::Library, WORK_CITATION),
    ("task.answer", SurfaceKind::Library, WORK_CITATION),
    ("task.handovers", SurfaceKind::Library, WORK_CITATION),
    ("task.reconcile", SurfaceKind::Library, WORK_CITATION),
    ("task.serve", SurfaceKind::Library, WORK_CITATION),
    ("task.handover-query", SurfaceKind::Library, WORK_CITATION),
    (
        "task.awaiting-handover",
        SurfaceKind::Library,
        WORK_CITATION,
    ),
    ("task.heartbeat", SurfaceKind::Library, WORK_CITATION),
    ("task.report", SurfaceKind::Library, WORK_CITATION),
    ("task.submit", SurfaceKind::Library, WORK_CITATION),
    ("task.list", SurfaceKind::Library, WORK_CITATION),
    ("task.show", SurfaceKind::Library, WORK_CITATION),
    ("intent.create", SurfaceKind::Library, WORK_CITATION),
    ("intent.list", SurfaceKind::Library, WORK_CITATION),
    ("intent.show", SurfaceKind::Library, WORK_CITATION),
];

#[test]
fn upstream_blocked_cells_remain_unimplemented() {
    for &(id, surface, citation) in UPSTREAM_BLOCKED {
        let operation = catalog()
            .iter()
            .find(|operation| operation.id == id)
            .unwrap_or_else(|| {
                panic!("missing operation {id} ({surface:?}), {citation}; {DISPOSITIONS}")
            });
        let availability = operation
            .availability
            .iter()
            .find(|(kind, _)| *kind == surface)
            .unwrap_or_else(|| {
                panic!("missing cell {id} ({surface:?}), {citation}; {DISPOSITIONS}")
            });
        assert!(
            matches!(
                availability.1,
                Availability::Blocked { .. } | Availability::Excluded { .. }
            ),
            "{id} ({surface:?}) is implemented, {citation}; {DISPOSITIONS}"
        );
    }
}

#[test]
fn generic_upstream_blocked_cells_are_accounted_for() {
    for operation in catalog() {
        for &(surface, availability) in operation.availability {
            if matches!(
                availability,
                Availability::Blocked {
                    evidence: GENERIC_EVIDENCE
                }
            ) {
                assert!(
                    UPSTREAM_BLOCKED
                        .iter()
                        .any(|&(id, kind, _)| id == operation.id && kind == surface),
                    "unaccounted upstream-blocked cell {} ({surface:?}); {DISPOSITIONS}",
                    operation.id
                );
            }
        }
    }
}
