//! Validation of the wire deliverable records used by reports and sealed packets.

use chrono::{DateTime, Utc};
use serde::Deserialize;
use serde_json::Value;

use super::TransitionError;
use crate::task::HandoverSinkKind;

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
enum Deliverable {
    Repository {
        repository: Repository,
    },
    Document {
        document: Document,
    },
    ArtifactBundle {
        #[serde(rename = "artifactBundle")]
        artifact_bundle: Bundle,
    },
    LocalOnly {
        #[serde(rename = "localOnly")]
        local_only: Local,
    },
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Repository {
    root: String,
    remote: String,
    branch: String,
    base_revision: String,
    head_commit: Option<String>,
    state: PublicationState,
    dirty_paths: Vec<String>,
}

#[derive(Deserialize)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
enum PublicationState {
    Published,
    CheckpointFailed { reason: String },
    Unpublished { last_known: Option<String> },
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Document {
    store: String,
    instance: Option<String>,
    ids: Vec<String>,
    produced_by_step_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Bundle {
    files: Vec<Artifact>,
    location: Location,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Artifact {
    path: String,
    sha256: String,
    bytes: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Location {
    #[serde(rename = "kind")]
    _kind: HandoverSinkKind,
    locator: String,
    digest: String,
    #[serde(rename = "writtenAt")]
    _written_at: DateTime<Utc>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Local {
    kind: String,
    path: String,
    #[serde(rename = "bytes")]
    _bytes: Option<u64>,
}

impl Deliverable {
    fn validate(&self) -> bool {
        match self {
            Self::Repository { repository } => {
                [
                    &repository.root,
                    &repository.remote,
                    &repository.branch,
                    &repository.base_revision,
                ]
                .into_iter()
                .all(|value| nonblank(value))
                    && optional(repository.head_commit.as_deref())
                    && repository.dirty_paths.iter().all(|value| nonblank(value))
                    && match &repository.state {
                        PublicationState::CheckpointFailed { reason } => nonblank(reason),
                        PublicationState::Unpublished { last_known } => {
                            optional(last_known.as_deref())
                        }
                        PublicationState::Published => true,
                    }
            }
            Self::Document { document } => {
                nonblank(&document.store)
                    && optional(document.instance.as_deref())
                    && document
                        .ids
                        .iter()
                        .chain(&document.produced_by_step_ids)
                        .all(|value| nonblank(value))
            }
            Self::ArtifactBundle { artifact_bundle } => {
                let mut bytes = 0_u64;
                artifact_bundle.files.len() <= crate::handover::model::ARTIFACT_MAX_FILES
                    && artifact_bundle.files.iter().all(|file| {
                        bytes = bytes.saturating_add(file.bytes);
                        nonblank(&file.path) && sha256(&file.sha256)
                    })
                    && bytes <= crate::handover::model::ARTIFACT_MAX_BYTES as u64
                    && nonblank(&artifact_bundle.location.locator)
                    && sha256(&artifact_bundle.location.digest)
            }
            Self::LocalOnly { local_only } => {
                nonblank(&local_only.kind) && nonblank(&local_only.path)
            }
        }
    }

    fn checkpoint_failed(&self) -> bool {
        matches!(
            self,
            Self::Repository {
                repository: Repository {
                    state: PublicationState::CheckpointFailed { .. },
                    ..
                }
            }
        )
    }
}

fn nonblank(value: &str) -> bool {
    !value.trim().is_empty()
}

fn optional(value: Option<&str>) -> bool {
    value.is_none_or(nonblank)
}

fn sha256(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

pub(super) fn checkpoint_failed(values: &[Value]) -> Result<bool, TransitionError> {
    let mut failed = false;
    for value in values {
        let deliverable =
            Deliverable::deserialize(value).map_err(|_| TransitionError::InvalidInput)?;
        if !deliverable.validate() {
            return Err(TransitionError::InvalidInput);
        }
        failed |= deliverable.checkpoint_failed();
    }
    Ok(failed)
}
