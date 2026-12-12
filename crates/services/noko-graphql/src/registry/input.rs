use async_graphql::{
    Enum, InputObject, InputValueError, InputValueResult, Scalar, ScalarType, Value as GraphqlValue,
};
use serde_json::Value;

use super::{RegistryPrincipal, WorkflowRegistryErrorCode};

const MAX_DEFINITION_BYTES: usize = 512 * 1024;
const MAX_DEFINITION_DEPTH: usize = 10;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Enum)]
pub enum WorkflowBundleReferenceKind {
    LocalPath,
    ManagedReference,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Enum)]
pub enum WorkflowRegistryScope {
    Auto,
    Project,
    User,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Enum)]
#[graphql(name = "WorkflowSourceKind")]
pub enum WorkflowRegistrySourceKind {
    Workflow,
    Package,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Enum)]
pub enum WorkflowProvenance {
    Mutable,
    Immutable,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Enum)]
pub enum WorkflowActivationState {
    Active,
    Deactivated,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Enum)]
pub enum WorkflowRetireMode {
    Deactivate,
    Delete,
}

#[derive(Debug, Clone, PartialEq, Eq, InputObject)]
pub struct WorkflowBundleReferenceInput {
    pub kind: WorkflowBundleReferenceKind,
    pub value: String,
}

impl WorkflowBundleReferenceInput {
    pub(crate) fn validate(
        &self,
        principal: &RegistryPrincipal,
    ) -> Result<(), WorkflowRegistryErrorCode> {
        if self.value.trim().is_empty()
            || self.value.contains('\0')
            || (self.kind == WorkflowBundleReferenceKind::LocalPath && !principal.locally_trusted)
        {
            return Err(WorkflowRegistryErrorCode::UnsupportedBundleReference);
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, InputObject)]
pub struct WorkflowTargetInput {
    pub workflow_id: String,
    #[graphql(default_with = "Some(WorkflowRegistryScope::Auto)")]
    pub scope: Option<WorkflowRegistryScope>,
    pub origin_id: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, InputObject)]
pub struct WorkflowFilter {
    pub query: Option<String>,
    pub description: Option<String>,
    pub scope: Option<WorkflowRegistryScope>,
    pub source_kind: Option<WorkflowRegistrySourceKind>,
    pub provenance: Option<WorkflowProvenance>,
    pub mutable: Option<bool>,
    pub activation_state: Option<WorkflowActivationState>,
}

#[derive(InputObject)]
pub struct RegisterMutableWorkflowInput {
    pub bundle: Option<WorkflowBundleReferenceInput>,
    pub definition: Option<WorkflowJsonObject>,
    #[graphql(default_with = "Some(false)")]
    pub overwrite: Option<bool>,
    pub activation_state: Option<WorkflowActivationState>,
}

impl RegisterMutableWorkflowInput {
    pub(crate) fn admit(
        self,
        principal: &RegistryPrincipal,
    ) -> Result<RegisterWorkflow, WorkflowRegistryErrorCode> {
        let source = match (self.definition, self.bundle) {
            (Some(definition), None) => {
                RegistrySource::Definition(WorkflowDefinition::new(definition.0)?)
            }
            (None, Some(bundle)) => {
                bundle.validate(principal)?;
                RegistrySource::Bundle(bundle)
            }
            _ => return Err(WorkflowRegistryErrorCode::InvalidWorkflow),
        };
        Ok(RegisterWorkflow {
            source,
            overwrite: self.overwrite,
            activation_state: self.activation_state,
        })
    }
}

#[derive(InputObject)]
pub struct UpdateMutableWorkflowInput {
    pub target: WorkflowTargetInput,
    pub bundle: Option<WorkflowBundleReferenceInput>,
    pub definition: Option<WorkflowJsonObject>,
    pub expected_definition_revision: Option<String>,
}

impl UpdateMutableWorkflowInput {
    pub(crate) fn admit(
        self,
        principal: &RegistryPrincipal,
    ) -> Result<UpdateWorkflow, WorkflowRegistryErrorCode> {
        match (
            self.definition,
            self.bundle,
            self.expected_definition_revision,
        ) {
            (Some(definition), None, Some(expected_revision))
                if !expected_revision.trim().is_empty() =>
            {
                Ok(UpdateWorkflow::Definition {
                    target: self.target,
                    expected_revision,
                    definition: WorkflowDefinition::new(definition.0)?,
                })
            }
            (None, Some(bundle), None) => {
                bundle.validate(principal)?;
                Ok(UpdateWorkflow::Bundle {
                    target: self.target,
                    bundle,
                })
            }
            _ => Err(WorkflowRegistryErrorCode::InvalidWorkflow),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, InputObject)]
pub struct DeleteMutableWorkflowInput {
    pub target: WorkflowTargetInput,
    pub expected_definition_revision: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, InputObject)]
pub struct SetWorkflowActivationInput {
    pub target: WorkflowTargetInput,
    pub expected_definition_revision: Option<String>,
    pub expected_activation_state: Option<WorkflowActivationState>,
}

#[derive(Debug, Clone, PartialEq, Eq, InputObject)]
pub struct ConsolidateWorkflowsInput {
    pub sources: Vec<WorkflowTargetInput>,
    pub replacement: WorkflowBundleReferenceInput,
    pub retire_mode: WorkflowRetireMode,
    #[graphql(default_with = "Some(true)")]
    pub activate_replacement: Option<bool>,
}

/// An object-shaped JSON value on the GraphQL wire.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorkflowJsonObject(Value);

impl WorkflowJsonObject {
    /// Create a JSON object for a provider response.
    #[must_use]
    pub fn new(value: Value) -> Option<Self> {
        value.is_object().then_some(Self(value))
    }
}

#[Scalar(name = "JSONObject")]
impl ScalarType for WorkflowJsonObject {
    fn parse(value: GraphqlValue) -> InputValueResult<Self> {
        let invalid = || InputValueError::custom("expected a JSON object");
        let value = value.into_json().map_err(|_| invalid())?;
        Self::new(value).ok_or_else(invalid)
    }

    fn to_value(&self) -> GraphqlValue {
        GraphqlValue::from_json(self.0.clone()).unwrap_or_default()
    }
}

/// A byte- and nesting-bounded inline definition. Retain handles remain intact.
pub struct WorkflowDefinition(Vec<u8>);

impl WorkflowDefinition {
    fn new(mut value: Value) -> Result<Self, WorkflowRegistryErrorCode> {
        fn fits(value: &Value, depth: usize) -> bool {
            depth <= MAX_DEFINITION_DEPTH
                && match value {
                    Value::Array(items) => items.iter().all(|item| fits(item, depth + 1)),
                    Value::Object(items) => items.values().all(|item| fits(item, depth + 1)),
                    _ => true,
                }
        }

        let error = WorkflowRegistryErrorCode::InvalidWorkflow;
        if !value.is_object() || !fits(&value, 1) {
            return Err(error);
        }
        value.sort_all_objects();
        let encoded = serde_json::to_vec(&value).map_err(|_| error)?;
        if encoded.len() > MAX_DEFINITION_BYTES {
            return Err(error);
        }
        Ok(Self(encoded))
    }

    /// Serialized JSON object for the registry's validated inline-definition path.
    #[must_use]
    pub fn as_bytes(&self) -> &[u8] {
        &self.0
    }
}

pub enum RegistrySource {
    Definition(WorkflowDefinition),
    Bundle(WorkflowBundleReferenceInput),
}

pub struct RegisterWorkflow {
    pub source: RegistrySource,
    pub overwrite: Option<bool>,
    pub activation_state: Option<WorkflowActivationState>,
}

pub enum UpdateWorkflow {
    Definition {
        target: WorkflowTargetInput,
        definition: WorkflowDefinition,
        expected_revision: String,
    },
    Bundle {
        target: WorkflowTargetInput,
        bundle: WorkflowBundleReferenceInput,
    },
}

#[cfg(test)]
mod definition_order_tests {
    #[test]
    fn nested_inline_definition_uses_feature_off_bytes() {
        let value = serde_json::from_str(r#"{"z":3,"a":{"z":1,"b":2}}"#).unwrap();
        let definition = super::WorkflowDefinition::new(value).unwrap();
        assert_eq!(definition.as_bytes(), br#"{"a":{"b":2,"z":1},"z":3}"#);
    }
}
