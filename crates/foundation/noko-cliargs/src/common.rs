//! Common CLI output and scope choices.

use crate::CliArgsError;
use serde::{Deserialize, Serialize};
use std::str::FromStr;

/// Output encoding or presentation.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum OutputFormat {
    /// Newline-delimited JSON.
    Jsonl,
    /// JSON.
    Json,
    /// Plain text.
    Text,
    /// Tabular output.
    Table,
}

impl FromStr for OutputFormat {
    type Err = CliArgsError;
    fn from_str(value: &str) -> Result<Self, Self::Err> {
        match value {
            "jsonl" => Ok(Self::Jsonl),
            "json" => Ok(Self::Json),
            "text" => Ok(Self::Text),
            "table" => Ok(Self::Table),
            _ => Err(CliArgsError::InvalidOutputFormat(value.to_owned())),
        }
    }
}

/// Resource scope.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Scope {
    /// Choose the scope automatically.
    Auto,
    /// Project scope.
    Project,
    /// User scope.
    User,
    /// All scopes.
    All,
}

impl FromStr for Scope {
    type Err = CliArgsError;
    fn from_str(value: &str) -> Result<Self, Self::Err> {
        match value {
            "auto" => Ok(Self::Auto),
            "project" => Ok(Self::Project),
            "user" => Ok(Self::User),
            "all" => Ok(Self::All),
            _ => Err(CliArgsError::InvalidScope(value.to_owned())),
        }
    }
}
