use thiserror::Error;

#[derive(Debug, Error)]
pub enum CatalogError {
    #[error("{0}")]
    Validation(&'static str),
    #[error("model_unknown")]
    ModelUnknown,
    #[error("filesystem: {0}")]
    Filesystem(String),
    #[error("serialization: {0}")]
    Serialization(#[from] serde_json::Error),
}
