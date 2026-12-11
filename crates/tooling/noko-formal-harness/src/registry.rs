//! Snapshot of the oracle's exported function registry.

use std::collections::BTreeSet;
use std::path::Path;
use std::process::Command;

use serde::{Deserialize, Serialize};
use thiserror::Error;

/// One exported oracle function and its named parameters.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RegistryEntry {
    pub group: String,
    pub module: String,
    #[serde(rename = "fn")]
    pub function: String,
    pub args: Vec<String>,
    pub examples: u64,
}

/// Versioned snapshot of the complete registry.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RegistrySnapshot {
    pub version: u64,
    pub entries: Vec<RegistryEntry>,
}

/// Failure to read, validate, or compare a registry snapshot.
#[derive(Debug, Error)]
pub enum RegistryError {
    #[error("registry I/O: {0}")]
    Io(#[from] std::io::Error),
    #[error("invalid registry JSON: {0}")]
    Json(#[from] serde_json::Error),
    #[error("invalid registry: {0}")]
    Invalid(String),
    #[error("oracle registry command failed: {0}")]
    Command(String),
    #[error("oracle registry differs from snapshot")]
    Mismatch,
}

impl RegistrySnapshot {
    /// Load and validate a snapshot from disk.
    pub fn load(path: &Path) -> Result<Self, RegistryError> {
        let snapshot: Self = serde_json::from_reader(std::fs::File::open(path)?)?;
        snapshot.validate()?;
        Ok(snapshot)
    }

    /// Validate the version, entries, uniqueness, and sorted argument names.
    pub fn validate(&self) -> Result<(), RegistryError> {
        if self.version != 1 || self.entries.is_empty() {
            return Err(RegistryError::Invalid(
                "unsupported version or empty entries".into(),
            ));
        }
        let mut names = BTreeSet::new();
        for entry in &self.entries {
            if entry.group.is_empty()
                || entry.module.is_empty()
                || entry.function.is_empty()
                || entry.examples == 0
                || entry.args.iter().any(String::is_empty)
                || entry.args.windows(2).any(|pair| pair[0] >= pair[1])
                || !names.insert((&entry.module, &entry.function))
            {
                return Err(RegistryError::Invalid(format!(
                    "invalid or duplicate entry {}/{}",
                    entry.module, entry.function
                )));
            }
        }
        Ok(())
    }

    /// Read and validate the oracle registry in its canonical export order.
    pub fn from_oracle(oracle: &Path, version: u64) -> Result<Self, RegistryError> {
        let output = Command::new(oracle)
            .env_clear()
            .arg("--registry-json")
            .output()?;
        if !output.status.success() {
            return Err(RegistryError::Command(
                String::from_utf8_lossy(&output.stderr).into_owned(),
            ));
        }
        let entries = output
            .stdout
            .split(|b| *b == b'\n')
            .filter(|line| !line.is_empty())
            .map(serde_json::from_slice)
            .collect::<Result<Vec<RegistryEntry>, _>>()?;
        let snapshot = Self { version, entries };
        snapshot.validate()?;
        Ok(snapshot)
    }

    /// Write the canonical pretty-printed snapshot, ending with a newline.
    pub fn write(&self, path: &Path) -> Result<(), RegistryError> {
        self.validate()?;
        // Entry maps sort keys while the root retains its established field order.
        let mut entries = serde_json::to_value(&self.entries)?;
        entries.sort_all_objects();
        let entries = serde_json::to_string_pretty(&entries)?;
        let indented = entries.replace('\n', "\n  ");
        let content = format!(
            "{{\n  \"version\": {},\n  \"entries\": {}\n}}\n",
            self.version, indented
        );
        std::fs::write(path, content)?;
        Ok(())
    }

    /// Compare the snapshot with the oracle's JSONL registry output.
    pub fn compare_live(&self, oracle: &Path) -> Result<(), RegistryError> {
        self.validate()?;
        let actual = Self::from_oracle(oracle, self.version)?;
        if *self != actual {
            return Err(RegistryError::Mismatch);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn snapshot_write_is_deterministic() {
        let snapshot = RegistrySnapshot {
            version: 1,
            entries: vec![RegistryEntry {
                group: "Group".into(),
                module: "Group.Module".into(),
                function: "f".into(),
                args: vec!["a".into()],
                examples: 1,
            }],
        };
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("registry.json");
        snapshot.write(&path).unwrap();
        let first = std::fs::read(&path).unwrap();
        snapshot.write(&path).unwrap();
        assert_eq!(first, std::fs::read(&path).unwrap());
        assert_eq!(RegistrySnapshot::load(&path).unwrap(), snapshot);
        assert_eq!(
            first,
            b"{\n  \"version\": 1,\n  \"entries\": [\n    {\n      \"args\": [\n        \"a\"\n      ],\n      \"examples\": 1,\n      \"fn\": \"f\",\n      \"group\": \"Group\",\n      \"module\": \"Group.Module\"\n    }\n  ]\n}\n"
        );
    }
}
