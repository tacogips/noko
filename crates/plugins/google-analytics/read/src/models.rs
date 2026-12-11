//! Typed GraphQL result models for reader operations.
use crate::{input_data, model_data_0, model_data_1, model_data_2, model_data_3, model_operations};
use noko_tool_kit::catalog::{ArgDef, Catalog, FieldDef, NamedType, NamedTypeKind, TypeRef};

fn field(name: &str, ty: &str) -> FieldDef {
    FieldDef {
        name: name.into(),
        description: None,
        args: vec![],
        ty: TypeRef::parse(ty).unwrap_or_else(|_| TypeRef::Named("JSON".into())),
    }
}
/// Populate reader object types and attach operation result shapes.
pub fn add_models(catalog: &mut Catalog) {
    for (name, fields) in model_data_0::MODELS
        .iter()
        .chain(model_data_1::MODELS)
        .chain(model_data_2::MODELS)
        .chain(model_data_3::MODELS)
    {
        if catalog.types.iter().any(|item| item.name == *name) {
            continue;
        }
        catalog.types.push(NamedType {
            name: (*name).into(),
            description: None,
            kind: NamedTypeKind::Object {
                fields: fields.iter().map(|(name, ty)| field(name, ty)).collect(),
            },
        });
    }
    catalog.types.push(NamedType {
        name: "PageInfo".into(),
        description: None,
        kind: NamedTypeKind::Object {
            fields: vec![field("nextPageToken", "String")],
        },
    });
    for (name, fields) in input_data::INPUTS {
        catalog.types.push(NamedType {
            name: (*name).into(),
            description: None,
            kind: NamedTypeKind::InputObject {
                input_fields: fields
                    .iter()
                    .map(|(name, ty)| ArgDef {
                        name: (*name).into(),
                        description: None,
                        ty: TypeRef::parse(ty).unwrap_or_else(|_| TypeRef::Named("JSON".into())),
                        default_value: None,
                    })
                    .collect(),
            },
        });
    }
    for (name, values) in input_data::ENUMS {
        catalog.types.push(NamedType {
            name: (*name).into(),
            description: None,
            kind: NamedTypeKind::Enumeration {
                values: values.iter().map(|value| (*value).into()).collect(),
            },
        });
    }
    for (operation, input) in input_data::OPERATIONS {
        if let Some(op) = catalog
            .operations
            .iter_mut()
            .find(|op| op.name == *operation)
            && let Some(arg) = op.args.iter_mut().find(|arg| arg.name == "request")
        {
            arg.ty = TypeRef::NonNull(Box::new(TypeRef::Named((*input).into())));
        }
    }
    for (operation, kind, model) in model_operations::OPERATIONS {
        let ty = match *kind {
            "single" => (*model).to_owned(),
            "list" => format!("[{model}!]!"),
            "connection" => {
                let name = format!("{model}Connection");
                if !catalog.types.iter().any(|item| item.name == name) {
                    catalog.types.push(NamedType {
                        name: name.clone(),
                        description: None,
                        kind: NamedTypeKind::Object {
                            fields: vec![
                                field("nodes", &format!("[{model}!]!")),
                                field("pageInfo", "PageInfo!"),
                            ],
                        },
                    });
                }
                name
            }
            _ => continue,
        };
        if let Some(op) = catalog
            .operations
            .iter_mut()
            .find(|op| op.name == *operation)
        {
            op.result_type = TypeRef::parse(&ty).ok();
        }
    }
}
