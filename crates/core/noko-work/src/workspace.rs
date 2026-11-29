//! Injected repository workspace operations.
use crate::{
    enums::RepositoryIsolation,
    error::WorkError,
    ids::{AttemptId, TaskId},
};
use serde::{Deserialize, Serialize};
use std::{
    future::Future,
    path::{Path, PathBuf},
    pin::Pin,
};

/// Repository context associated with a task.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum ContextBinding {
    Repository {
        root: PathBuf,
        base_revision: Option<String>,
        isolation: RepositoryIsolation,
        write_scopes: Vec<String>,
    },
}

/// A prepared repository workspace.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct IsolationRef {
    pub path: PathBuf,
    pub branch: Option<String>,
    pub base_revision: Option<String>,
}

/// When the caller asks the workspace to checkpoint.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub enum CheckpointPolicy {
    None,
    StepBoundary,
    EveryMs { interval_ms: u64 },
}

/// Publication result carried by a repository deliverable.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum PublicationState {
    Published,
    CheckpointFailed { reason: String },
    Unpublished,
}

/// A branch and its publication state.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PublishedBranch {
    pub branch: String,
    pub state: PublicationState,
}

/// Future returned by an object-safe workspace implementation.
pub type WorkspaceFuture<'a, T> = Pin<Box<dyn Future<Output = Result<T, WorkError>> + Send + 'a>>;

/// Injectable, shell-free workspace operations.
pub trait WorkspaceRuntime: Send + Sync {
    #[allow(clippy::too_many_arguments)]
    fn ensure_branch<'a>(
        &'a self,
        root: &'a Path,
        attempt: &'a AttemptId,
        task: &'a TaskId,
        generation: u64,
        base: Option<&'a str>,
        isolation: RepositoryIsolation,
        template: &'a str,
    ) -> WorkspaceFuture<'a, IsolationRef>;
    fn checkpoint<'a>(
        &'a self,
        isolation: &'a IsolationRef,
        message: &'a str,
        trailer: &'a str,
        paths: &'a [PathBuf],
    ) -> WorkspaceFuture<'a, Option<String>>;
    fn publish<'a>(
        &'a self,
        isolation: &'a IsolationRef,
        remote: &'a str,
        allow_create: bool,
        branch_allowlist: &'a str,
    ) -> WorkspaceFuture<'a, PublishedBranch>;
    fn materialize<'a>(
        &'a self,
        deliverable: &'a PublishedBranch,
        into_dir: &'a Path,
        worktree: bool,
        attempt: &'a AttemptId,
    ) -> WorkspaceFuture<'a, IsolationRef>;
    fn dirty_paths<'a>(&'a self, isolation: &'a IsolationRef) -> WorkspaceFuture<'a, Vec<PathBuf>>;
}
