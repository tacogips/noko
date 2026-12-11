use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_tasks::{CreateWorkItem, KanbanStatus, SqliteTaskStore, TaskStore, WorkItemKind};
use serde_json::{Value, json};
use std::{collections::BTreeMap, sync::Arc};

fn allow_note_mutation(args: &Value) -> Result<Value, AdapterError> {
    use noko_knowledge::{NoteCategory, NoteId, NoteRecord, Provenance};
    crate::canon::exact_keys(args, &["existing", "actor", "expectedRev", "kind"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let existing = &args["existing"];
    crate::canon::exact_keys(
        existing,
        &[
            "noteId",
            "ownerTopicId",
            "category",
            "provenance",
            "readOnly",
            "revision",
        ],
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let provenance = |v: &Value| -> Result<Provenance, AdapterError> {
        crate::canon::exact_keys(v, &["kind", "fields"])
            .map_err(|e| AdapterError::Decode(e.to_string()))?;
        crate::canon::exact_keys(&v["fields"], &[])
            .map_err(|e| AdapterError::Decode(e.to_string()))?;
        match v["kind"].as_str() {
            Some("human") => Ok(Provenance::Human),
            Some("ai") => Ok(Provenance::Ai),
            Some("system") => Ok(Provenance::System),
            _ => Err(AdapterError::Decode("provenance".into())),
        }
    };
    let read_only = existing["readOnly"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("readOnly".into()))?;
    let category = match existing["category"]["kind"].as_str() {
        Some("knowledge") => NoteCategory::Knowledge,
        Some("chatLog") if read_only => NoteCategory::ChatLog,
        Some("chatLog") => {
            return Err(AdapterError::Domain(
                "chat logs must be read-only in production".into(),
            ));
        }
        _ => return Err(AdapterError::Decode("category".into())),
    };
    let revision = crate::canon::decode_u64(&existing["revision"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let expected = crate::canon::decode_u64(&args["expectedRev"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let record = NoteRecord {
        id: NoteId(uuid::Uuid::nil()),
        library: String::new(),
        notebook: String::new(),
        title: String::new(),
        body_markdown: String::new(),
        provenance: provenance(&existing["provenance"])?,
        read_only,
        category,
        revision,
        topic: None,
        tags: vec![],
    };
    Ok(json!(
        noko_knowledge::formal_hooks::authorize(
            &record,
            Some(expected),
            provenance(&args["actor"])?,
            false
        )
        .is_ok()
    ))
}

const fn hook(crate_name: &'static str, item: &'static str, why: &'static str) -> AdapterKind {
    AdapterKind::Exempt(Exemption::NeedsHook {
        crate_name,
        item,
        why,
    })
}
pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Services.TaskKnowledgeModel",
        function: "reachable",
        kind: hook(
            "noko-tasks",
            "tree::check_edge",
            "The cycle check is a recursive SQL query over stored edges inside tree::check_edge; a model-controlled bounded reachability predicate requires separating graph traversal from database reads and the other edge validation checks.",
        ),
    },
    AdapterEntry {
        module: "Services.TaskKnowledgeModel",
        function: "addWorkEdge",
        kind: AdapterKind::Relational {
            call: add_edge,
            relation: accepted_edge,
            why: "The store returns errors or enumerates children by parent, so compare edge sets rather than list order after replaying the valid graph.",
        },
    },
    AdapterEntry {
        module: "Services.TaskKnowledgeModel",
        function: "allowNoteMutation",
        kind: AdapterKind::Direct {
            call: allow_note_mutation,
        },
    },
    AdapterEntry {
        module: "Services.TaskKnowledgeModel",
        function: "authorizedCorpus",
        kind: hook(
            "noko-search",
            "retrieve::SearchIndex::retrieve",
            "retrieve::SearchIndex::retrieve performs authorization inline in Tantivy facet query construction and execution; a pure corpus predicate requires separating query planning from index I/O",
        ),
    },
    AdapterEntry {
        module: "Services.TaskKnowledgeModel",
        function: "filterValidatedJev",
        kind: AdapterKind::Direct {
            call: filter_validated_jev,
        },
    },
    AdapterEntry {
        module: "Services.TaskKnowledgeModel",
        function: "parentCount",
        kind: AdapterKind::Relational {
            call: parent_count,
            relation: parent_count_relation,
            why: "The store enumerates children per parent; count matching parents and encode the natural number as a string.",
        },
    },
    AdapterEntry {
        module: "Services.TaskKnowledgeModel",
        function: "commitAndAdvanceWatermark",
        kind: hook(
            "noko-search",
            "indexer::SearchIndex::sync_with_commit",
            "indexer::SearchIndex::sync_with_commit interleaves the transition with Tantivy commit, index reload, and durable watermark persistence; a pure hook requires separating those effects from the state transition",
        ),
    },
    AdapterEntry {
        module: "Services.TaskKnowledgeModel",
        function: "maxLocations",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "addWorkEdge",
        }),
    },
    AdapterEntry {
        module: "Services.TaskKnowledgeModel",
        function: "maxJevScoreMilli",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "filterValidatedJev",
        }),
    },
];
fn filter_validated_jev(args: &Value) -> Result<Value, AdapterError> {
    use noko_search::relevance::{RelevanceItem, validate_jev_output};
    crate::canon::exact_keys(args, &["authorizedIds", "minScoreMilli", "jevOut"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let ids = args["authorizedIds"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("authorizedIds".into()))?
        .iter()
        .map(|v| number(v).map(|n| n.to_string()))
        .collect::<Result<_, _>>()?;
    // Values above i32::MAX are all above the accepted score ceiling.
    let score = |v: &Value| number(v).map(|n| i32::try_from(n).unwrap_or(i32::MAX));
    let min = score(&args["minScoreMilli"])?;
    let items = args["jevOut"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("jevOut".into()))?
        .iter()
        .map(|item| {
            crate::canon::exact_keys(item, &["docId", "scoreMilli"])
                .map_err(|e| AdapterError::Decode(e.to_string()))?;
            Ok(RelevanceItem {
                id: number(&item["docId"])?.to_string(),
                score_milli: score(&item["scoreMilli"])?,
            })
        })
        .collect::<Result<Vec<_>, AdapterError>>()?;
    Ok(Value::Array(
        validate_jev_output(&ids, min, items)
            .into_iter()
            .map(|item| json!({"docId":item.id, "scoreMilli":item.score_milli.to_string()}))
            .collect(),
    ))
}

fn accepted_edge(_: &Value, rust: &Value, oracle: &Value) -> bool {
    fn edge_set(value: &Value) -> Option<std::collections::BTreeSet<(String, String)>> {
        value
            .as_array()?
            .iter()
            .map(|e| {
                Some((
                    e["parent"].as_str()?.to_owned(),
                    e["child"].as_str()?.to_owned(),
                ))
            })
            .collect()
    }
    if rust.is_null() || oracle.is_null() {
        return rust.is_null() && oracle.is_null();
    }
    match (edge_set(rust), edge_set(oracle)) {
        (Some(a), Some(b)) => a == b,
        _ => false,
    }
}
struct Fixture {
    _dir: tempfile::TempDir,
    path: std::path::PathBuf,
}
impl Fixture {
    fn new() -> Result<Self, AdapterError> {
        let dir =
            tempfile::TempDir::new().map_err(|error| AdapterError::Rust(error.to_string()))?;
        let path = dir
            .path()
            .canonicalize()
            .map_err(|error| AdapterError::Rust(error.to_string()))?;
        Ok(Self { _dir: dir, path })
    }
}
fn number(v: &Value) -> Result<u64, AdapterError> {
    v.as_str()
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| AdapterError::Decode("expected u64 string".into()))
}
fn add_edge(args: &Value) -> Result<Value, AdapterError> {
    let edges = args["edges"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("edges".into()))?;
    if edges.len() > 20 {
        return Err(AdapterError::Domain("at most 20 initial edges".into()));
    }
    let parent = number(&args["parent"])?;
    let child = number(&args["child"])?;
    let edges: Vec<_> = edges
        .iter()
        .map(|e| Ok((number(&e["parent"])?, number(&e["child"])?)))
        .collect::<Result<_, AdapterError>>()?;
    if edges
        .iter()
        .copied()
        .collect::<std::collections::BTreeSet<_>>()
        .len()
        != edges.len()
    {
        return Err(AdapterError::Domain(
            "initial graph must not contain duplicate edges".into(),
        ));
    }
    let mut nodes = BTreeMap::new();
    for (p, c) in edges.iter().copied().chain([(parent, child)]) {
        nodes.insert(p, ());
        nodes.insert(c, ());
    }
    if nodes.len() > 42 {
        return Err(AdapterError::Domain("at most 42 vertices".into()));
    }
    let fixture = Fixture::new()?;
    let clock = noko_clock::FakeClock::new(chrono::DateTime::UNIX_EPOCH);
    let store = SqliteTaskStore::open(&fixture.path.join("tasks.sqlite"), Arc::new(clock))
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let mut ids = BTreeMap::new();
    for n in nodes.keys() {
        let item = store
            .create_item(CreateWorkItem {
                kind: WorkItemKind::Folder,
                title: format!("fixture-{n}"),
                parent: None,
                status: KanbanStatus::Backlog,
            })
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        ids.insert(*n, item.id);
    }
    for (p, c) in &edges {
        store
            .add_location(&ids[c], &ids[p])
            .map_err(|e| AdapterError::Domain(format!("invalid initial graph: {e}")))?;
    }
    let result = store.add_location(&ids[&child], &ids[&parent]);
    match result {
        Ok(()) => {
            let mut result = Vec::new();
            for (p, id) in &ids {
                for child_item in store
                    .list_view(id)
                    .map_err(|e| AdapterError::Rust(e.to_string()))?
                {
                    let c = ids
                        .iter()
                        .find_map(|(n, id)| (*id == child_item.id).then_some(*n))
                        .ok_or_else(|| AdapterError::Rust("unexpected child".into()))?;
                    result.push(json!({"parent":p.to_string(), "child":c.to_string()}));
                }
            }
            Ok(json!(result))
        }
        Err(
            noko_tasks::TaskError::CycleDetected | noko_tasks::TaskError::LocationLimitExceeded,
        ) => Ok(Value::Null),
        Err(e) => Err(AdapterError::Rust(e.to_string())),
    }
}

fn parent_count(args: &Value) -> Result<Value, AdapterError> {
    let edges = args["edges"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("edges".into()))?;
    if edges.len() > 20 {
        return Err(AdapterError::Domain("at most 20 initial edges".into()));
    }
    let item = number(&args["item"])?;
    let edges: Vec<_> = edges
        .iter()
        .map(|e| Ok((number(&e["parent"])?, number(&e["child"])?)))
        .collect::<Result<_, AdapterError>>()?;
    if edges
        .iter()
        .copied()
        .collect::<std::collections::BTreeSet<_>>()
        .len()
        != edges.len()
    {
        return Err(AdapterError::Domain(
            "initial graph must not contain duplicate edges".into(),
        ));
    }
    let mut nodes = BTreeMap::new();
    nodes.insert(item, ());
    for (p, c) in &edges {
        nodes.insert(*p, ());
        nodes.insert(*c, ());
    }
    let fixture = Fixture::new()?;
    let store = SqliteTaskStore::open(
        &fixture.path.join("tasks.sqlite"),
        Arc::new(noko_clock::FakeClock::new(chrono::DateTime::UNIX_EPOCH)),
    )
    .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let mut ids = BTreeMap::new();
    for n in nodes.keys() {
        let work = store
            .create_item(CreateWorkItem {
                kind: WorkItemKind::Folder,
                title: format!("fixture-{n}"),
                parent: None,
                status: KanbanStatus::Backlog,
            })
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        ids.insert(*n, work.id);
    }
    for (p, c) in &edges {
        store
            .add_location(&ids[c], &ids[p])
            .map_err(|e| AdapterError::Domain(format!("invalid initial graph: {e}")))?;
    }
    let mut count = 0;
    for id in ids.values() {
        let children = store
            .list_view(id)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        count += children
            .iter()
            .filter(|child| child.id == ids[&item])
            .count();
    }
    Ok(json!(count.to_string()))
}
fn parent_count_relation(_: &Value, rust: &Value, oracle: &Value) -> bool {
    rust == oracle
}
