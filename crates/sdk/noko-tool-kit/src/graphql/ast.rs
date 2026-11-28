//! Parsed representation of the supported GraphQL document subset.

use crate::catalog::{OperationKind, TypeRef};

#[derive(Debug, Clone, PartialEq)]
pub enum GqlValue {
    Null,
    Boolean(bool),
    Number(serde_json::Number),
    String(String),
    Enum(String),
    Variable(String),
    List(Vec<GqlValue>),
    Object(Vec<(String, GqlValue)>),
}

impl GqlValue {
    #[must_use]
    pub fn node_count(&self) -> usize {
        match self {
            Self::Variable(_) => 0,
            Self::List(values) => 1 + values.iter().map(Self::node_count).sum::<usize>(),
            Self::Object(fields) => {
                1 + fields
                    .iter()
                    .map(|(_, value)| value.node_count())
                    .sum::<usize>()
            }
            _ => 1,
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct VariableDefinition {
    pub name: String,
    pub ty: TypeRef,
    pub default_value: Option<GqlValue>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Field {
    pub name: String,
    pub alias: Option<String>,
    pub arguments: Vec<(String, GqlValue)>,
    pub selection: Vec<Field>,
}

impl Field {
    #[must_use]
    pub fn response_key(&self) -> &str {
        self.alias.as_deref().unwrap_or(&self.name)
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Document {
    pub kind: OperationKind,
    pub variables: Vec<VariableDefinition>,
    pub fields: Vec<Field>,
}
