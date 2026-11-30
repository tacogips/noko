//! Whole-document admission for the restricted machine Routine surface.
use std::collections::HashSet;

use async_graphql::{ErrorExtensions, Pos, ServerError, Variables};
use async_graphql_parser::types::{
    ExecutableDocument, OperationDefinition, OperationType, Selection,
};
use async_graphql_value::{ConstValue, Value};

use crate::routine::RoutinePrincipal;

pub(crate) fn authorize_routine_document(
    document: &ExecutableDocument,
    variables: &Variables,
    principal: &RoutinePrincipal,
) -> Result<(), ServerError> {
    if !principal.machine {
        return Ok(());
    }
    let mut has_routine = false;
    let mut unavailable = false;
    let mut supplied_root = false;
    for (_, operation) in document.operations.iter() {
        let operation = &operation.node;
        visit_root_selections(document, operation, |item| {
            let Selection::Field(field) = item else {
                return;
            };
            let field = &field.node;
            let name = field.name.node.as_str();
            if !matches!(
                name,
                "routines"
                    | "routine"
                    | "createRoutine"
                    | "completeRoutine"
                    | "setRoutineStatus"
                    | "setRoutineOverlapPolicy"
                    | "deleteRoutine"
            ) {
                return;
            }
            has_routine = true;
            if operation.ty != OperationType::Mutation || name != "createRoutine" {
                unavailable = true;
                return;
            }
            for (argument, value) in &field.arguments {
                if argument.node.as_str() != "input" {
                    continue;
                }
                supplied_root |= match &value.node {
                    Value::Object(input) => input.keys().any(|key| is_store_root(key.as_str())),
                    Value::Variable(name) => variables
                        .get(name.as_str())
                        .or_else(|| {
                            operation
                                .variable_definitions
                                .iter()
                                .find(|definition| definition.node.name.node == *name)
                                .and_then(|definition| definition.node.default_value.as_ref())
                                .map(|value| &value.node)
                        })
                        .is_some_and(|input| match input {
                            ConstValue::Object(input) => {
                                input.keys().any(|key| is_store_root(key.as_str()))
                            }
                            _ => false,
                        }),
                    _ => false,
                };
            }
        });
    }

    if has_routine && !principal.authenticated {
        return Err(error(
            "UNAUTHENTICATED",
            "Routine creation requires a valid client credential",
        ));
    }
    if unavailable {
        return Err(error(
            "ROUTINE_UNAVAILABLE",
            "Only routine creation is available on this transport",
        ));
    }
    if supplied_root {
        return Err(error(
            "INVALID_ROUTINE",
            "Remote routines use server-managed stores",
        ));
    }
    Ok(())
}

fn is_store_root(name: &str) -> bool {
    matches!(name, "eventRoot" | "routineStoreRoot")
}

// Fragment expansion is bounded by the number of distinct named fragments per operation.
fn visit_root_selections(
    document: &ExecutableDocument,
    operation: &OperationDefinition,
    mut visit: impl FnMut(&Selection),
) -> usize {
    let mut visited = HashSet::new();
    let mut stack = vec![&operation.selection_set.node];
    while let Some(selection) = stack.pop() {
        for item in &selection.items {
            match &item.node {
                Selection::Field(_) => visit(&item.node),
                Selection::InlineFragment(fragment) => {
                    stack.push(&fragment.node.selection_set.node)
                }
                Selection::FragmentSpread(spread) => {
                    let name = &spread.node.fragment_name.node;
                    if visited.insert(name)
                        && let Some(fragment) = document.fragments.get(name)
                    {
                        stack.push(&fragment.node.selection_set.node);
                    }
                }
            }
        }
    }
    visited.len()
}

fn error(code: &str, message: &str) -> ServerError {
    async_graphql::Error::new(message)
        .extend_with(|_, extensions| extensions.set("code", code))
        .into_server_error(Pos::default())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Scope;
    use async_graphql_value::Name;

    fn principal(machine: bool, authenticated: bool) -> RoutinePrincipal {
        RoutinePrincipal {
            scope: Scope::Operate,
            machine,
            authenticated,
        }
    }

    #[test]
    fn fragments_are_visited_once_per_operation_and_nonselected_is_denied() {
        let document = async_graphql_parser::parse_query(
            "mutation Selected { ...A ...A } mutation Other { ...A ...B deleteRoutine } \
             fragment A on Mutation { ...B ...B } \
             fragment B on Mutation { ...C ...C } \
             fragment C on Mutation { createRoutine }",
        )
        .unwrap();
        for (_, operation) in document.operations.iter() {
            let mut fields = 0;
            assert_eq!(
                visit_root_selections(&document, &operation.node, |_| fields += 1),
                3
            );
            assert!(fields == 1 || fields == 2);
        }
        let error =
            authorize_routine_document(&document, &Variables::default(), &principal(true, true))
                .unwrap_err();
        assert_eq!(
            error.message,
            "Only routine creation is available on this transport"
        );
    }

    #[test]
    fn operation_defaults_null_presence_and_error_precedence_are_preserved() {
        let document = async_graphql_parser::parse_query(
            "mutation Selected($input: RoutineInput = {}) { ...Create } \
             mutation Other($input: RoutineInput = {eventRoot: null}) { ...Create } \
             fragment Create on Mutation { createRoutine(input: $input) }",
        )
        .unwrap();
        let variables = Variables::default();
        let error =
            authorize_routine_document(&document, &variables, &principal(true, true)).unwrap_err();
        assert_eq!(error.message, "Remote routines use server-managed stores");
        let error =
            authorize_routine_document(&document, &variables, &principal(true, false)).unwrap_err();
        assert_eq!(
            error.message,
            "Routine creation requires a valid client credential"
        );
        assert!(
            authorize_routine_document(&document, &variables, &principal(false, false)).is_ok()
        );

        let mut variables = Variables::default();
        variables.insert(Name::new("input"), ConstValue::Null);
        assert!(authorize_routine_document(&document, &variables, &principal(true, true)).is_ok());
        let literal = async_graphql_parser::parse_query(
            "mutation { createRoutine(input: {routineStoreRoot: null}) deleteRoutine }",
        )
        .unwrap();
        let error =
            authorize_routine_document(&literal, &variables, &principal(true, true)).unwrap_err();
        assert_eq!(
            error.message,
            "Only routine creation is available on this transport"
        );
    }
}
