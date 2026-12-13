#![forbid(unsafe_code)]
//! Search local knowledge and tasks.
use super::{Invocation, Parsed, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::{
        Composition,
        relevance::{RelevanceMode, TypeSafeRelevanceFilter},
        stores,
    },
};
use noko_knowledge::KnowledgeStore;
use noko_tasks::TaskStore;
use std::{future::Future, pin::Pin, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

struct Command {
    text: String,
    scope: noko_search::retrieve::SearchScope,
    topic: Option<String>,
    classes: Vec<String>,
    limit: usize,
    jev: bool,
    threshold: i32,
    mode: RelevanceMode,
    json: bool,
}

enum ManagementAction {
    Index,
    Reindex { allow_omitted_sources: bool },
    Status,
}

struct Management {
    action: ManagementAction,
    json: bool,
}

fn parse_management(name: &str, args: &[String]) -> Parsed {
    let mut json = false;
    let mut allow_omitted_sources = false;
    let mut it = args.iter();
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "--allow-omitted-sources" if name == "reindex" => allow_omitted_sources = true,
            "--output" => {
                json = match it.next().map(String::as_str) {
                    Some("json") => true,
                    Some("text") => false,
                    Some(_) => return Err(UsageError("invalid output format".into())),
                    None => return Err(UsageError("missing value for --output".into())),
                };
            }
            _ => return Err(UsageError(format!("unknown argument: {arg}"))),
        }
    }
    let action = match name {
        "index" => ManagementAction::Index,
        "reindex" => ManagementAction::Reindex {
            allow_omitted_sources,
        },
        _ => ManagementAction::Status,
    };
    Ok(Box::new(Management { action, json }))
}

pub(crate) fn parse(_top: TopLevel, argv: &[String]) -> Parsed {
    if let Some(name @ ("index" | "reindex" | "status")) = argv.first().map(String::as_str) {
        return parse_management(name, &argv[1..]);
    }
    let mut c = Command {
        text: String::new(),
        scope: noko_search::retrieve::SearchScope::All,
        topic: None,
        classes: Vec::new(),
        limit: 20,
        jev: false,
        threshold: 650,
        mode: RelevanceMode::Noul,
        json: false,
    };
    let mut it = argv.iter();
    let mut positional_only = false;
    while let Some(arg) = it.next() {
        if !positional_only && arg == "--" {
            positional_only = true;
            continue;
        }
        if positional_only || !arg.starts_with('-') {
            if !c.text.is_empty() {
                c.text.push(' ');
            }
            c.text.push_str(arg);
            continue;
        }
        if arg == "--jev-filter" {
            c.jev = true;
            continue;
        }
        let value = it
            .next()
            .ok_or_else(|| UsageError(format!("missing value for {arg}")))?;
        match arg.as_str() {
            "--scope" => {
                c.scope = match value.as_str() {
                    "all" => noko_search::retrieve::SearchScope::All,
                    "knowledge" => noko_search::retrieve::SearchScope::Knowledge,
                    "tasks" => noko_search::retrieve::SearchScope::Tasks,
                    _ => return Err(UsageError("invalid scope".into())),
                }
            }
            "--topic" => {
                c.topic = Some(if value.starts_with("topic:") {
                    value.clone()
                } else {
                    format!("topic:{value}")
                })
            }
            "--class" => c.classes.push(value.clone()),
            "--limit" => {
                c.limit = value
                    .parse::<usize>()
                    .ok()
                    .filter(|n| (1..=50).contains(n))
                    .ok_or_else(|| UsageError("limit must be between 1 and 50".into()))?
            }
            "--jev-threshold" => {
                let n = value
                    .parse::<f64>()
                    .ok()
                    .filter(|n| (0.0..=1.0).contains(n))
                    .ok_or_else(|| UsageError("invalid Jev threshold".into()))?;
                c.threshold = (n * 1000.0).round() as i32;
            }
            "--jev-mode" => {
                c.mode = match value.as_str() {
                    "noul" => RelevanceMode::Noul,
                    "score" => RelevanceMode::Score,
                    _ => return Err(UsageError("invalid Jev mode".into())),
                }
            }
            "--output" => {
                c.json = match value.as_str() {
                    "json" => true,
                    "text" => false,
                    _ => return Err(UsageError("invalid output format".into())),
                }
            }
            _ => return Err(UsageError(format!("unknown argument: {arg}"))),
        }
    }
    if c.text.is_empty() {
        return Err(UsageError("missing search query".into()));
    }
    Ok(Box::new(c))
}
pub(crate) fn help(_top: TopLevel) -> &'static str {
    "Usage: noko search <query> [--scope all|knowledge|tasks] [--topic <slug>] [--class <tag-class>]... [--limit 1..=50] [--jev-filter] [--jev-threshold 0..=1] [--jev-mode noul|score] [--output text|json]\n       noko search index [--output text|json]\n       noko search reindex [--allow-omitted-sources] [--output text|json]\n       noko search status [--output text|json]"
}

fn management_value(
    action: &ManagementAction,
    ctx: &Composition,
) -> Result<serde_json::Value, Box<dyn std::error::Error>> {
    if matches!(action, ManagementAction::Status) {
        return Ok(serde_json::to_value(stores::inspect_search_status(ctx)?)?);
    }
    let tasks = stores::open_tasks(ctx)?;
    let notes = stores::open_knowledge(ctx)?;
    let root = stores::local_memory_root(ctx);
    let clock = ctx.clock();
    let memory = noko_memory::store::MemoryStore::new(&root, clock.as_ref());
    let report = match action {
        ManagementAction::Index => {
            let mut index = stores::open_search(ctx)?;
            stores::index_local_stores(&mut index, &tasks, &notes, &memory)?
        }
        ManagementAction::Reindex {
            allow_omitted_sources,
        } => stores::reindex_local_stores(
            ctx,
            &tasks,
            &notes,
            &memory,
            noko_search::ReindexOptions {
                allow_omitted_memory_sources: *allow_omitted_sources,
            },
        )?,
        ManagementAction::Status => unreachable!(),
    };
    Ok(serde_json::to_value(report)?)
}

impl Invocation for Management {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let mut output = match management_value(&self.action, ctx) {
                Ok(value) => value,
                Err(error) => {
                    eprintln!(
                        "{}",
                        ctx.redactor()
                            .redact_str(&error.to_string())
                            .replace(['\n', '\r'], " ")
                    );
                    return ExitStatus::Failure;
                }
            };
            output.sort_all_objects();
            if self.json {
                println!("{output}");
            } else if let Some(fields) = output.as_object() {
                for (key, value) in fields {
                    println!("{key}: {value}");
                }
            }
            ExitStatus::Success
        })
    }
}
struct Row {
    id: String,
    title: String,
    snippet: String,
}
fn retrieve(c: &Command, ctx: &Composition) -> Result<Vec<Row>, Box<dyn std::error::Error>> {
    let tasks = stores::open_tasks(ctx)?;
    let notes = stores::open_knowledge(ctx)?;
    let mut index = stores::open_search(ctx)?;
    stores::sync_index(&mut index, &tasks, &notes)?;
    let q = noko_search::retrieve::RetrievalQuery {
        text: c.text.clone(),
        topic: c.topic.clone(),
        allowed_topics: stores::local_owner_scope(&tasks)?,
        classes: c.classes.clone(),
        limit: if c.jev { 50 } else { c.limit },
        expand_graph: true,
        scope: c.scope,
    };
    let mut rows = Vec::new();
    for hit in index.retrieve_from_stores(&q, &tasks, &notes)? {
        let Some((kind, id)) = hit.doc_key.split_once(':') else {
            continue;
        };
        let content = match kind {
            "item" => tasks
                .get_item(&serde_json::from_value::<noko_tasks::WorkItemId>(
                    serde_json::json!(id),
                )?)?
                .map(|item| {
                    let links = tasks.list_drone_links(&item.id)?;
                    Ok::<_, noko_tasks::TaskError>((
                        item.title.clone(),
                        format!("{} {}", item.title, links.join(" ")),
                    ))
                })
                .transpose()?,
            "note" => notes
                .get_note(serde_json::from_value::<noko_knowledge::NoteId>(
                    serde_json::json!(id),
                )?)?
                .map(|note| (note.title, note.body_markdown)),
            _ => None,
        };
        if let Some((title, snippet)) = content {
            rows.push(Row {
                id: hit.doc_key,
                title,
                snippet: snippet.chars().take(200).collect(),
            });
        }
    }
    Ok(rows)
}
async fn grant(
    ctx: &Composition,
    cancel: CancellationToken,
) -> Option<noko_server::builtin_execution::typesafe_binding::TypeSafeGrant> {
    let providers = noko_modelcatalog::FileProviderRegistry::open(&ctx.app_root)
        .ok()?
        .list()
        .ok()?;
    let mut matching = providers.iter().filter(|p| {
        matches!(
            p.kind,
            noko_modelcatalog::ProviderKind::DecisionEngine {
                engine: noko_modelcatalog::DecisionEngine::TypeSafe,
                ..
            }
        )
    });
    let provider = matching.next()?;
    if matching.next().is_some() {
        return None;
    }
    let executable = ctx.env.get("PATH").and_then(|paths| {
        paths
            .split(':')
            .map(std::path::Path::new)
            .filter(|p| p.is_absolute())
            .map(|p| p.join("kinko"))
            .find(|p| p.is_file())
    })?;
    let kinko =
        noko_kinko::KinkoClient::new(executable, Arc::new(noko_procrun::SystemProcessRunner));
    crate::composition::grants::typesafe_grant(
        provider,
        &kinko,
        50,
        Duration::from_secs(20),
        cancel,
    )
    .await
}
impl Invocation for Command {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let mut rows = match retrieve(&self, ctx) {
                Ok(rows) => rows,
                Err(e) => {
                    eprintln!(
                        "{}",
                        ctx.redactor()
                            .redact_str(&e.to_string())
                            .replace(['\n', '\r'], " ")
                    );
                    return ExitStatus::Failure;
                }
            };
            if self.jev {
                let Some(grant) = grant(ctx, cancel.clone()).await else {
                    eprintln!("Jev is not configured");
                    return ExitStatus::Failure;
                };
                let filter = TypeSafeRelevanceFilter::new(
                    grant,
                    Arc::new(noko_ai_agents::driver::httpturn::HttpxTransport),
                    self.mode,
                    ctx.redactor(),
                );
                let candidates = rows
                    .iter()
                    .map(|r| (r.id.clone(), format!("{}\n{}", r.title, r.snippet)))
                    .collect();
                let scores = match filter
                    .filter_checked(&self.text, candidates, self.threshold, &cancel)
                    .await
                {
                    Ok(v) => v,
                    Err(e) => {
                        eprintln!("{e}");
                        return ExitStatus::Failure;
                    }
                };
                rows = scores
                    .into_iter()
                    .filter_map(|item| {
                        rows.iter()
                            .position(|r| r.id == item.id)
                            .map(|i| rows.remove(i))
                    })
                    .collect();
                rows.truncate(self.limit);
            }
            if self.json {
                let values: Vec<_> = rows.iter().enumerate().map(|(i,r)| serde_json::json!({"rank":i+1,"doc_key":r.id,"title":r.title,"snippet":r.snippet})).collect();
                let mut output = serde_json::json!({"results": values});
                output.sort_all_objects();
                println!("{output}");
            } else {
                for (i, r) in rows.iter().enumerate() {
                    println!(
                        "{}\t{}\t{}\t{}",
                        i + 1,
                        r.id,
                        r.title,
                        r.snippet.replace(['\n', '\r'], " ")
                    );
                }
            }
            ExitStatus::Success
        })
    }
}
