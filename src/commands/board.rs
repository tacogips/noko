//! Local task board commands.
mod parse;
use super::{Invocation, Parsed, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::{Composition, stores},
};
use noko_tasks::{
    CommentId, CreateWorkItem, KanbanStatus, SqliteTaskStore, TaskError, TaskStore, TopicId,
    WorkItem, WorkItemId, WorkItemKind,
};
use std::{collections::BTreeMap, future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

struct Command {
    action: String,
    args: Vec<String>,
    flags: BTreeMap<String, String>,
}
pub(crate) fn parse(_top: TopLevel, argv: &[String]) -> Parsed {
    Ok(Box::new(parse::parse(argv)?))
}
pub(crate) fn help(_top: TopLevel) -> &'static str {
    "Usage: noko board <list|show|create|move|locate|unlocate|status|comment|promote|link|view> [arguments]\n  list: --parent --topic --status --output\n  show: --output\n  create: --title --parent --topic --kind --status\n  move: --parent --root\n  locate|unlocate: --parent\n  status: --expected-revision\n  comment: --body --reply-to\n  link: --drone --note\n  view: --output"
}
fn status(value: &str) -> Result<KanbanStatus, UsageError> {
    match value {
        "backlog" | "Backlog" => Ok(KanbanStatus::Backlog),
        "proposed" | "Proposed" => Ok(KanbanStatus::Proposed),
        "todo" | "Todo" => Ok(KanbanStatus::Todo),
        "in-progress" | "in_progress" | "InProgress" => Ok(KanbanStatus::InProgress),
        "waiting-user" | "waiting_user" | "WaitingUser" => Ok(KanbanStatus::WaitingUser),
        "review" | "Review" => Ok(KanbanStatus::PendingReview),
        "pending-review" | "pending_review" | "PendingReview" => Ok(KanbanStatus::PendingReview),
        "approved-for-merge" | "approved_for_merge" | "ApprovedForMerge" => {
            Ok(KanbanStatus::ApprovedForMerge)
        }
        "verifying-integration" | "verifying_integration" | "VerifyingIntegration" => {
            Ok(KanbanStatus::VerifyingIntegration)
        }
        "blocked" | "Blocked" => Ok(KanbanStatus::Blocked),
        "done" | "Done" => Ok(KanbanStatus::Done),
        "cancelled" | "Cancelled" => Ok(KanbanStatus::Cancelled),
        _ => Err(UsageError("invalid status".into())),
    }
}
fn status_text(value: KanbanStatus) -> &'static str {
    match value {
        KanbanStatus::Backlog => "backlog",
        KanbanStatus::Proposed => "proposed",
        KanbanStatus::Todo => "todo",
        KanbanStatus::InProgress => "in-progress",
        KanbanStatus::WaitingUser => "waiting-user",
        KanbanStatus::PendingReview => "pending_review",
        KanbanStatus::ApprovedForMerge => "approved-for-merge",
        KanbanStatus::VerifyingIntegration => "verifying-integration",
        KanbanStatus::Blocked => "blocked",
        KanbanStatus::Done => "done",
        KanbanStatus::Cancelled => "cancelled",
    }
}
fn id(value: &str) -> Result<WorkItemId, TaskError> {
    serde_json::from_value(serde_json::Value::String(value.into())).map_err(|_| TaskError::NotFound)
}
fn comment_id(value: &str) -> Result<CommentId, TaskError> {
    serde_json::from_value(serde_json::Value::String(value.into())).map_err(|_| TaskError::NotFound)
}
fn topic(store: &dyn TaskStore, slug: &str, create: bool) -> Result<WorkItemId, TaskError> {
    let name = if slug.starts_with("topic:") {
        slug.to_owned()
    } else {
        format!("topic:{slug}")
    };
    let topic = TopicId::new(name)?;
    if store.get_topic(&topic)?.is_none() {
        return Err(TaskError::NotFound);
    }
    if let Some(item) = store.find_topic_item(&topic)? {
        return Ok(item.id);
    }
    if !create {
        return Err(TaskError::InvalidInput(
            "topic has no board anchor yet; create it with board create --topic".into(),
        ));
    }
    let item = store.create_topic_item(
        CreateWorkItem {
            kind: WorkItemKind::Topic,
            title: slug.strip_prefix("topic:").unwrap_or(slug).into(),
            parent: None,
            status: KanbanStatus::Backlog,
        },
        &topic,
    )?;
    Ok(item.id)
}
fn item_json(store: &dyn TaskStore, item: &WorkItem) -> Result<serde_json::Value, TaskError> {
    Ok(
        serde_json::json!({"id": item.id.0.to_string(), "kind": item.kind, "title": item.title, "status": status_text(item.status), "revision": item.revision, "created_at": item.created_at.to_rfc3339(), "updated_at": item.updated_at.to_rfc3339(), "drone_links": store.list_drone_links(&item.id)?, "note_links": store.list_note_links(&item.id)?}),
    )
}
fn print(value: &serde_json::Value, json: bool) {
    if json {
        println!("{value}");
    } else if let Some(items) = value.as_array() {
        for item in items {
            print(item, false);
        }
    } else if let Some(object) = value.as_object() {
        if let Some(id) = object.get("id") {
            println!(
                "{} {} {} revision {}",
                id.as_str().unwrap_or_default(),
                object
                    .get("title")
                    .and_then(|v| v.as_str())
                    .unwrap_or_default(),
                object
                    .get("status")
                    .and_then(|v| v.as_str())
                    .unwrap_or_default(),
                object
                    .get("revision")
                    .and_then(|v| v.as_u64())
                    .unwrap_or_default()
            );
        } else {
            println!("{value}");
        }
    } else {
        println!("{value}");
    }
}
impl Command {
    fn flag(&self, name: &str) -> Option<&str> {
        self.flags.get(name).map(String::as_str)
    }
    fn parent(&self, store: &dyn TaskStore, create: bool) -> Result<Option<WorkItemId>, TaskError> {
        if let Some(v) = self.flag("parent") {
            Ok(Some(id(v)?))
        } else if let Some(v) = self.flag("topic") {
            Ok(Some(topic(store, v, create)?))
        } else {
            Ok(None)
        }
    }
    fn run(&self, store: &dyn TaskStore) -> Result<(), TaskError> {
        let json = self.flag("output") == Some("json");
        match self.action.as_str() {
            "list" => {
                let filter = self
                    .flag("status")
                    .map(status)
                    .transpose()
                    .map_err(|e| TaskError::InvalidInput(e.to_string()))?;
                let items = if let Some(parent) = self.parent(store, false)? {
                    let mut items = store.list_view(&parent)?;
                    if let Some(status) = filter {
                        items.retain(|item| item.status == status);
                    }
                    items
                } else {
                    store.list_items(filter)?
                };
                let rows = serde_json::Value::Array(
                    items
                        .iter()
                        .map(|item| item_json(store, item))
                        .collect::<Result<_, _>>()?,
                );
                if json {
                    print(&serde_json::json!({"items": rows}), true);
                } else {
                    print(&rows, false);
                }
            }
            "show" => {
                let item = store
                    .get_item(&id(&self.args[0])?)?
                    .ok_or(TaskError::NotFound)?;
                print(&item_json(store, &item)?, json);
            }
            "create" => {
                let kind = match self.flag("kind").unwrap_or("task") {
                    "folder" => WorkItemKind::Folder,
                    "project" => WorkItemKind::Project,
                    _ => WorkItemKind::Task,
                };
                let item = store.create_item(CreateWorkItem {
                    kind,
                    title: self.flag("title").unwrap_or_default().into(),
                    parent: self.parent(store, true)?,
                    status: status(self.flag("status").unwrap_or("backlog"))
                        .map_err(|e| TaskError::InvalidInput(e.to_string()))?,
                })?;
                print(&item_json(store, &item)?, false);
            }
            "move" => store.move_item(&id(&self.args[0])?, self.parent(store, false)?.as_ref())?,
            "locate" => store.add_location(
                &id(&self.args[0])?,
                &id(self.flag("parent").unwrap_or_default())?,
            )?,
            "unlocate" => store.remove_location(
                &id(&self.args[0])?,
                &id(self.flag("parent").unwrap_or_default())?,
            )?,
            "status" => {
                let item = store.set_status(
                    &id(&self.args[0])?,
                    status(&self.args[1]).map_err(|e| TaskError::InvalidInput(e.to_string()))?,
                    self.flag("expected-revision")
                        .unwrap_or_default()
                        .parse()
                        .map_err(|_| TaskError::InvalidInput("invalid revision".into()))?,
                )?;
                print(&item_json(store, &item)?, false);
            }
            "comment" => {
                let reply = self.flag("reply-to").map(comment_id).transpose()?;
                let comment = store.add_comment(
                    &id(&self.args[0])?,
                    self.flag("body").unwrap_or_default(),
                    reply.as_ref(),
                )?;
                println!("{}", comment.id.0);
            }
            "promote" => {
                let item = store.promote_comment_to_subtask(&comment_id(&self.args[0])?)?;
                print(&item_json(store, &item)?, false);
            }
            "link" => {
                let item = id(&self.args[0])?;
                if store.get_item(&item)?.is_none() {
                    return Err(TaskError::NotFound);
                }
                if let Some(drone) = self.flag("drone") {
                    store.link_drone(&item, drone)?;
                } else if let Some(note) = self.flag("note") {
                    store.link_note(&item, note)?;
                }
            }
            "view" => {
                let parent = if self.args[0].starts_with("topic:") {
                    topic(store, &self.args[0], false)?
                } else {
                    id(&self.args[0])?
                };
                let board = store.board_view(&parent)?;
                let lanes: Vec<_> = board
                    .lanes
                    .iter()
                    .map(|lane| {
                        let items = lane
                            .items
                            .iter()
                            .map(|item| item_json(store, item))
                            .collect::<Result<Vec<_>, _>>()?;
                        Ok(serde_json::json!({"status":status_text(lane.status), "items":items}))
                    })
                    .collect::<Result<_, TaskError>>()?;
                if json {
                    print(&serde_json::json!({"lanes":lanes}), true);
                } else {
                    for lane in &lanes {
                        let status = lane["status"].as_str().unwrap_or_default();
                        let items = lane["items"]
                            .as_array()
                            .map(Vec::as_slice)
                            .unwrap_or_default();
                        let entries: Vec<_> = items
                            .iter()
                            .map(|item| {
                                format!(
                                    "{} {}",
                                    item["id"].as_str().unwrap_or_default(),
                                    item["title"].as_str().unwrap_or_default()
                                )
                            })
                            .collect();
                        println!("{status}: {}", entries.join(", "));
                    }
                }
            }
            _ => return Err(TaskError::InvalidInput("unknown subcommand".into())),
        }
        Ok(())
    }
}
impl Invocation for Command {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let read_only = matches!(self.action.as_str(), "list" | "show" | "view");
            let result: Result<(), Box<dyn std::error::Error>> = if read_only {
                let path = stores::StorePaths::from(ctx).tasks;
                if !path.exists() {
                    if self.action == "list"
                        && self.flag("parent").is_none()
                        && self.flag("topic").is_none()
                    {
                        let json = self.flag("output") == Some("json");
                        print(
                            &if json {
                                serde_json::json!({"items": []})
                            } else {
                                serde_json::json!([])
                            },
                            json,
                        );
                        Ok(())
                    } else {
                        Err(TaskError::NotFound.into())
                    }
                } else {
                    SqliteTaskStore::open_read_only(&path, ctx.clock())
                        .and_then(|store| self.run(&store))
                        .map_err(Into::into)
                }
            } else {
                stores::open_tasks(ctx).and_then(|store| self.run(&store).map_err(Into::into))
            };
            match result {
                Ok(()) => ExitStatus::Success,
                Err(error) => {
                    eprintln!("{}", error.to_string().replace(['\n', '\r'], " "));
                    ExitStatus::Failure
                }
            }
        })
    }
}

#[cfg(test)]
mod review_alias_tests {
    use super::*;
    #[test]
    fn legacy_review_alias_prints_pending_review() {
        for alias in ["review", "Review"] {
            let parsed = status(alias).unwrap();
            assert_eq!(parsed, KanbanStatus::PendingReview);
            assert_eq!(status_text(parsed), "pending_review");
        }
    }
}
