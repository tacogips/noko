//! Validated, frozen required audit inventory.
use std::{fs, path::Path};

use serde::Deserialize;

use crate::AuditError;

/// Name of the frozen inventory within the ledger directory.
pub const FROZEN_INVENTORY_FILE: &str = "frozen-inventory.toml";

/// Historical required audit surface and its provenance.
#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FrozenInventory {
    pub schema: u32,
    pub decision: String,
    pub frozen_at: String,
    pub riela_revision: String,
    pub vemna_revision: String,
    pub ids: Vec<String>,
    pub addons: Vec<String>,
    pub surface_cli: Vec<String>,
}

fn parse_at(text: &str, path: &Path) -> Result<FrozenInventory, AuditError> {
    let invalid =
        |field: &str, message: &str| AuditError(format!("{}: {field}: {message}", path.display()));
    let inventory: FrozenInventory =
        toml::from_str(text).map_err(|error| invalid("TOML parse", &error.to_string()))?;
    if inventory.schema != 1 {
        return Err(invalid("schema", "expected 1"));
    }
    if inventory.decision != "D-AUDIT-NO-UPSTREAM" {
        return Err(invalid("decision", "expected D-AUDIT-NO-UPSTREAM"));
    }
    for (field, value) in [
        ("frozen_at", &inventory.frozen_at),
        ("riela_revision", &inventory.riela_revision),
        ("vemna_revision", &inventory.vemna_revision),
    ] {
        if value.len() != 40
            || !value
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err(invalid(
                field,
                "expected 40 lowercase hexadecimal characters",
            ));
        }
    }
    for (field, values, required) in [
        ("ids", &inventory.ids, true),
        ("addons", &inventory.addons, false),
        ("surface_cli", &inventory.surface_cli, true),
    ] {
        if required && values.is_empty() {
            return Err(invalid(field, "must not be empty"));
        }
        if values.windows(2).any(|pair| pair[0] == pair[1]) {
            return Err(invalid(field, "duplicate entries"));
        }
        if values.windows(2).any(|pair| pair[0] > pair[1]) {
            return Err(invalid(field, "entries must be sorted"));
        }
    }
    if inventory
        .surface_cli
        .iter()
        .any(|id| !id.starts_with("cli:"))
    {
        return Err(invalid("surface_cli", "entries must start with cli:"));
    }
    Ok(inventory)
}

/// Parse and validate a frozen inventory.
///
/// # Errors
/// Returns an error when the TOML or its inventory fields are invalid.
pub fn parse_frozen_inventory(text: &str) -> Result<FrozenInventory, AuditError> {
    parse_at(text, Path::new(FROZEN_INVENTORY_FILE))
}

/// Load and validate the frozen inventory from the ledger directory.
///
/// # Errors
/// Returns an error when the file cannot be read or its contents are invalid.
pub fn load_frozen_inventory(ledgers_dir: &Path) -> Result<FrozenInventory, AuditError> {
    let path = ledgers_dir.join(FROZEN_INVENTORY_FILE);
    let text = fs::read_to_string(&path)
        .map_err(|error| AuditError(format!("{}: {error}", path.display())))?;
    parse_at(&text, &path)
}

#[cfg(test)]
mod tests {
    use super::*;

    const VALID: &str = r#"
schema = 1
decision = "D-AUDIT-NO-UPSTREAM"
frozen_at = "ea2b03859149a0cd46abc4326803418ca1968ba8"
riela_revision = "53f3a229bb03d7950df28ec8749c1f98c2635b47"
vemna_revision = "515c89c129a340a0c0ff8cebf3b03c4577e4d6e8"
ids = ["a", "b"]
addons = ["addon"]
surface_cli = ["cli:version"]
"#;

    #[test]
    fn valid_inventory_preserves_fields() {
        let value = parse_frozen_inventory(VALID).unwrap();
        assert_eq!(value.schema, 1);
        assert_eq!(value.decision, "D-AUDIT-NO-UPSTREAM");
        assert_eq!(value.frozen_at, "ea2b03859149a0cd46abc4326803418ca1968ba8");
        assert_eq!(
            value.riela_revision,
            "53f3a229bb03d7950df28ec8749c1f98c2635b47"
        );
        assert_eq!(
            value.vemna_revision,
            "515c89c129a340a0c0ff8cebf3b03c4577e4d6e8"
        );
        assert_eq!(value.ids, ["a", "b"]);
        assert_eq!(value.addons, ["addon"]);
        assert_eq!(value.surface_cli, ["cli:version"]);
    }

    #[test]
    fn rejects_invalid_inventory_fields() {
        for (old, new, expected) in [
            ("schema = 1", "schema = 2", "schema"),
            ("D-AUDIT-NO-UPSTREAM", "X", "decision"),
            (
                "53f3a229bb03d7950df28ec8749c1f98c2635b47",
                "53f3a229",
                "riela_revision",
            ),
            (
                "ea2b03859149a0cd46abc4326803418ca1968ba8",
                "EA2b03859149a0cd46abc4326803418ca1968ba8",
                "frozen_at",
            ),
            ("ids = [\"a\", \"b\"]", "ids = []", "ids"),
            ("ids = [\"a\", \"b\"]", "ids = [\"b\", \"a\"]", "ids"),
            ("ids = [\"a\", \"b\"]", "ids = [\"a\", \"a\"]", "ids"),
            ("addons = [\"addon\"]", "addons = [\"b\", \"a\"]", "addons"),
            ("addons = [\"addon\"]", "addons = [\"a\", \"a\"]", "addons"),
            (
                "surface_cli = [\"cli:version\"]",
                "surface_cli = []",
                "surface_cli",
            ),
            (
                "surface_cli = [\"cli:version\"]",
                "surface_cli = [\"unit:x\"]",
                "surface_cli",
            ),
            (
                "surface_cli = [\"cli:version\"]",
                "surface_cli = [\"cli:b\", \"cli:a\"]",
                "surface_cli",
            ),
            (
                "surface_cli = [\"cli:version\"]",
                "surface_cli = [\"cli:a\", \"cli:a\"]",
                "surface_cli",
            ),
            ("surface_cli = [\"cli:version\"]", "", "surface_cli"),
        ] {
            let error = parse_frozen_inventory(&VALID.replace(old, new)).unwrap_err();
            assert!(error.0.contains(expected), "{error:?}");
        }
        assert!(
            parse_frozen_inventory(&format!("{VALID}\ntrees = 1\n"))
                .unwrap_err()
                .0
                .contains("unknown field")
        );
        assert!(
            parse_frozen_inventory("not toml = [")
                .unwrap_err()
                .0
                .contains("TOML parse")
        );
    }

    #[test]
    fn missing_file_names_path() {
        let directory = Path::new("nonexistent-frozen-inventory-test-directory");
        let error = load_frozen_inventory(directory).unwrap_err();
        assert!(
            error
                .0
                .contains(&directory.join(FROZEN_INVENTORY_FILE).display().to_string())
        );
    }
}
