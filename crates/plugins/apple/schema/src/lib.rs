#![forbid(unsafe_code)]
//! Static, platform-independent catalog of Apple operations.

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

use noko_plugin_apple_core::{AppleError, AppleRole, ErrorCode};
use noko_plugin_apple_gql::{FieldShape, NamedInputType, OperationKind, SchemaView, TypeRef};
use std::collections::BTreeMap;

mod operations;

/// An argument accepted by an operation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ArgumentDoc {
    pub name: String,
    pub ty: TypeRef,
}

/// Metadata for a root operation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SchemaEntry {
    pub name: String,
    pub kind: OperationKind,
    pub description: String,
    pub arguments: Vec<ArgumentDoc>,
    pub return_type: TypeRef,
    pub destructive: bool,
}

/// Documentation for a named operation.
pub type OperationDoc = SchemaEntry;

/// A role-filtered view of the static catalog.
#[derive(Debug, Clone)]
pub struct AppleSchema {
    entries: Vec<SchemaEntry>,
}

impl AppleSchema {
    #[must_use]
    pub fn for_role(role: AppleRole) -> Self {
        let mut entries = operations::catalog();
        if role == AppleRole::Reader {
            entries.retain(|entry| entry.kind == OperationKind::Query);
        }
        entries.sort_by(|a, b| a.name.cmp(&b.name));
        Self { entries }
    }

    #[must_use]
    pub fn entries(&self) -> &[SchemaEntry] {
        &self.entries
    }
}

impl SchemaView for AppleSchema {
    fn root_field(&self, kind: OperationKind, name: &str) -> Option<FieldShape> {
        self.entries
            .iter()
            .find(|e| e.kind == kind && e.name == name)
            .map(|e| FieldShape {
                arguments: e
                    .arguments
                    .iter()
                    .map(|a| (a.name.clone(), a.ty.clone()))
                    .collect(),
                fields: BTreeMap::new(),
            })
    }

    fn named_input_type(&self, name: &str) -> Option<NamedInputType> {
        match name {
            "JSON" => Some(NamedInputType::Scalar),
            "CalendarFilter" => Some(NamedInputType::InputObject(
                ["source", "start", "end"]
                    .into_iter()
                    .map(|name| (name.to_string(), TypeRef::Named("String".into())))
                    .collect(),
            )),
            _ => None,
        }
    }
}

/// Print a stable SDL representation for the selected role.
#[must_use]
pub fn print_sdl(role: AppleRole) -> String {
    let schema = AppleSchema::for_role(role);
    let mut output = String::from(
        "scalar JSON\n\ninput CalendarFilter {\n  end: String\n  source: String\n  start: String\n}\n",
    );
    for (kind, title) in [
        (OperationKind::Query, "Query"),
        (OperationKind::Mutation, "Mutation"),
    ] {
        let entries: Vec<_> = schema.entries.iter().filter(|e| e.kind == kind).collect();
        if entries.is_empty() {
            continue;
        }
        output.push_str(&format!("\ntype {title} {{\n"));
        for entry in entries {
            output.push_str(&format!("  \"{}\"\n  {}", entry.description, entry.name));
            if !entry.arguments.is_empty() {
                let args = entry
                    .arguments
                    .iter()
                    .map(|a| format!("{}: {}", a.name, a.ty))
                    .collect::<Vec<_>>()
                    .join(", ");
                output.push_str(&format!("({args})"));
            }
            output.push_str(&format!(": {}\n", entry.return_type));
        }
        output.push_str("}\n");
    }
    output
}

/// Search operation names and descriptions, case-insensitively.
#[must_use]
pub fn search_schema(role: AppleRole, query: &str) -> Vec<SchemaEntry> {
    let needle = query.to_lowercase();
    let mut entries: Vec<_> = AppleSchema::for_role(role)
        .entries
        .into_iter()
        .filter(|e| {
            e.name.to_lowercase().contains(&needle)
                || e.description.to_lowercase().contains(&needle)
        })
        .collect();
    entries.sort_by(|a, b| {
        let score = |e: &SchemaEntry| {
            let name = e.name.to_lowercase();
            if name == needle {
                0
            } else if name.starts_with(&needle) {
                1
            } else if name.contains(&needle) {
                2
            } else {
                3
            }
        };
        score(a).cmp(&score(b)).then_with(|| a.name.cmp(&b.name))
    });
    entries
}

/// Describe an operation, enforcing the selected role.
pub fn describe_operation(role: AppleRole, name: &str) -> Result<OperationDoc, AppleError> {
    let entry = AppleSchema::for_role(AppleRole::Full)
        .entries
        .into_iter()
        .find(|e| e.name == name)
        .ok_or_else(|| AppleError::coded(ErrorCode::NotFound, "operation not found"))?;
    if role == AppleRole::Reader && entry.kind == OperationKind::Mutation {
        return Err(AppleError::coded(
            ErrorCode::WriteDisabledInReader,
            "mutation is disabled for reader",
        ));
    }
    Ok(entry)
}
