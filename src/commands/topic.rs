//! Local topic management.
use super::{Invocation, Parsed, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::{Composition, stores},
};
use noko_procrun::{CommandSpec, ProcessRunner, SystemProcessRunner};
use noko_tasks::{
    TaskStore, TopicConfig, TopicId, TopicKind, TopicSandboxCeiling, WorkspaceSyncMode,
};
use std::{future::Future, path::PathBuf, pin::Pin};
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct Policy {
    tags: Vec<String>,
    nodes: Vec<String>,
    local: bool,
    sync: Option<String>,
    workflows: Vec<String>,
}
struct Command {
    action: String,
    id: Option<TopicId>,
    repo: Option<PathBuf>,
    project: Option<Option<PathBuf>>,
    policy: Policy,
    json: bool,
}

pub(crate) fn parse(_top: TopLevel, argv: &[String]) -> Parsed {
    let action = argv
        .first()
        .ok_or_else(|| UsageError("missing topic command".into()))?
        .clone();
    if !["list", "show", "create", "set-policy"].contains(&action.as_str()) {
        return Err(UsageError("unknown topic command".into()));
    }
    let mut c = Command {
        action,
        id: None,
        repo: None,
        project: None,
        policy: Policy::default(),
        json: false,
    };
    let mut i = 1;
    while i < argv.len() {
        let arg = &argv[i];
        if !arg.starts_with('-') && c.id.is_none() && c.action != "list" {
            let name = if arg.starts_with("topic:") {
                arg.clone()
            } else {
                format!("topic:{arg}")
            };
            c.id = Some(TopicId::new(name).map_err(|_| UsageError("invalid topic slug".into()))?);
        } else if arg == "--local-only" && matches!(c.action.as_str(), "create" | "set-policy") {
            c.policy.local = true;
        } else if arg == "--project" && c.action == "create" {
            if c.project.is_some() {
                return Err(UsageError("duplicate --project".into()));
            }
            let path = if argv.get(i + 1).is_some_and(|s| !s.starts_with('-')) {
                i += 1;
                Some(PathBuf::from(&argv[i]))
            } else {
                None
            };
            c.project = Some(path);
        } else {
            i += 1;
            let v = argv
                .get(i)
                .filter(|v| !v.starts_with('-'))
                .ok_or_else(|| UsageError(format!("missing value for {arg}")))?;
            match (c.action.as_str(), arg.as_str()) {
                ("create", "--repo") if c.repo.is_none() => c.repo = Some(v.into()),
                ("create" | "set-policy", "--allow-delegate-tag") => c.policy.tags.push(v.clone()),
                ("create" | "set-policy", "--allow-node") => c.policy.nodes.push(v.clone()),
                ("create" | "set-policy", "--preferred-workflow") => {
                    c.policy.workflows.push(v.clone())
                }
                ("create" | "set-policy", "--sync-mode")
                    if c.policy.sync.is_none()
                        && ["bundle", "presynced", "remote-ref"].contains(&v.as_str()) =>
                {
                    c.policy.sync = Some(v.clone())
                }
                ("list", "--output") if ["text", "json"].contains(&v.as_str()) => {
                    c.json = v == "json"
                }
                _ => return Err(UsageError(format!("invalid argument: {arg}"))),
            }
        }
        i += 1;
    }
    if (c.action != "list" && c.id.is_none())
        || (c.repo.is_some() && c.project.is_some())
        || (c.policy.local && !c.policy.nodes.is_empty())
        || (c.action == "create" && c.policy.sync.is_some() && c.repo.is_none())
    {
        return Err(UsageError("invalid topic arguments".into()));
    }
    Ok(Box::new(c))
}
pub(crate) fn help(_top: TopLevel) -> &'static str {
    "Usage:\n  noko topic list [--output text|json]\n  noko topic show <slug>\n  noko topic create <slug> [--repo <path> | --project [<path>]] [--allow-delegate-tag <tag>]... [--allow-node <env>]... [--local-only] [--sync-mode bundle|presynced] [--preferred-workflow <id>]...\n  noko topic set-policy <slug> [--allow-delegate-tag <tag>]... [--allow-node <env>]... [--local-only] [--sync-mode bundle|presynced] [--preferred-workflow <id>]...\n\n  set-policy replaces the delegate tags, allowed nodes, and preferred workflows; omitted fields are cleared. An omitted sync mode is retained."
}

async fn repo_root(
    ctx: &Composition,
    path: &std::path::Path,
    cancel: CancellationToken,
) -> Result<PathBuf, Box<dyn std::error::Error>> {
    let git = ctx
        .env
        .get("PATH")
        .and_then(|p| {
            std::env::split_paths(p)
                .filter(|p| p.is_absolute())
                .map(|p| p.join("git"))
                .find(|p| p.is_file())
        })
        .ok_or("git executable not found")?;
    let dir = if path.is_absolute() {
        path.to_path_buf()
    } else {
        ctx.cwd.join(path)
    };
    let mut spec = CommandSpec::new(git);
    spec.args = vec![
        "-c".into(),
        "core.hooksPath=/dev/null".into(),
        "rev-parse".into(),
        "--show-toplevel".into(),
    ];
    spec.dir = Some(dir);
    spec.inherit_env = false;
    spec.env = ctx
        .env
        .iter()
        .filter(|(k, _)| matches!(k.as_str(), "PATH" | "HOME" | "TMPDIR" | "SYSTEMROOT"))
        .map(|(k, v)| (k.clone(), v.clone()))
        .collect();
    spec.stdout_limit = Some(65536);
    spec.stderr_limit = Some(65536);
    spec.deadline = Some(chrono::Utc::now() + chrono::Duration::seconds(30));
    let result = SystemProcessRunner.run(spec, cancel).await?;
    if result.exit_code != 0 || result.signaled || result.truncated {
        return Err("path is not a git repository".into());
    }
    Ok(PathBuf::from(
        std::str::from_utf8(&result.stdout)?.trim_end(),
    ))
}
impl Invocation for Command {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let result: Result<(), Box<dyn std::error::Error>> = async {
                if self.policy.sync.as_deref() == Some("remote-ref") {
                    return Err("remote-ref sync mode is unsupported in this build".into());
                }
                let store = stores::open_tasks(ctx)?;
                match self.action.as_str() {
                    "list" => {
                        let topics = store.list_topics()?;
                        if self.json {
                            let mut value = serde_json::json!({"topics": topics});
                            value.sort_all_objects();
                            println!("{value}");
                        } else {
                            for t in topics {
                                println!("{}", t.id);
                            }
                        }
                    }
                    "show" => {
                        let topic = store
                            .get_topic(self.id.as_ref().ok_or("missing topic")?)?
                            .ok_or("topic not found")?;
                        println!("{}", serde_json::to_string_pretty(&topic)?);
                    }
                    "create" => {
                        let id = self.id.as_ref().ok_or("missing topic")?;
                        let kind = if let Some(path) = &self.repo {
                            TopicKind::GitRepo {
                                root_path: repo_root(ctx, path, cancel).await?,
                                default_remote: None,
                                sync_mode: if self.policy.sync.as_deref() == Some("presynced") {
                                    WorkspaceSyncMode::PreSyncedCheckout
                                } else {
                                    WorkspaceSyncMode::GitBundleDelta
                                },
                            }
                        } else if let Some(path) = &self.project {
                            TopicKind::Project {
                                root_path: path.as_ref().map(|p| {
                                    if p.is_absolute() {
                                        p.clone()
                                    } else {
                                        ctx.cwd.join(p)
                                    }
                                }),
                            }
                        } else {
                            TopicKind::Project { root_path: None }
                        };
                        let config = TopicConfig {
                            id: id.clone(),
                            kind,
                            memory_id: format!("topic-{}", &id.as_str()[6..]),
                            delegatable_tags: self.policy.tags.clone(),
                            allow_delegate_nodes: if self.policy.local {
                                Some(vec![])
                            } else if self.policy.nodes.is_empty() {
                                None
                            } else {
                                Some(self.policy.nodes.clone())
                            },
                            sandbox_ceiling: TopicSandboxCeiling::default(),
                            preferred_workflows: self.policy.workflows.clone(),
                            autonomous_pool: None,
                        };
                        store.create_topic(config)?;
                        println!("{id}");
                    }
                    "set-policy" => {
                        let (mut config, revision) = store
                            .get_topic_versioned(self.id.as_ref().ok_or("missing topic")?)?
                            .ok_or("topic not found")?;
                        config.delegatable_tags = self.policy.tags.clone();
                        config.allow_delegate_nodes = if self.policy.local {
                            Some(vec![])
                        } else if self.policy.nodes.is_empty() {
                            None
                        } else {
                            Some(self.policy.nodes.clone())
                        };
                        config.preferred_workflows = self.policy.workflows.clone();
                        if let Some(sync) = &self.policy.sync {
                            match &mut config.kind {
                                TopicKind::GitRepo { sync_mode, .. } => {
                                    *sync_mode = if sync == "presynced" {
                                        WorkspaceSyncMode::PreSyncedCheckout
                                    } else {
                                        WorkspaceSyncMode::GitBundleDelta
                                    }
                                }
                                _ => return Err("sync mode requires a repository topic".into()),
                            }
                        }
                        store.update_topic(config, revision)?;
                    }
                    _ => unreachable!(),
                }
                Ok(())
            }
            .await;
            match result {
                Ok(()) => ExitStatus::Success,
                Err(e) => {
                    eprintln!(
                        "{}",
                        ctx.redactor()
                            .redact_str(&e.to_string())
                            .replace(['\n', '\r'], " ")
                    );
                    ExitStatus::Failure
                }
            }
        })
    }
}
