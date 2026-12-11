//! Catalog definitions currently implemented by the reader.
use noko_tool_kit::catalog::{
    ArgDef, Catalog, FieldDef, NamedType, NamedTypeKind, Operation, OperationKind, TypeRef,
};

/// Return the account lookup definition and its response shape.
#[must_use]
pub fn account_catalog() -> Catalog {
    let string = || TypeRef::Named("String".into());
    let fields = [
        "name",
        "displayName",
        "createTime",
        "updateTime",
        "regionCode",
        "deleted",
        "gmpOrganization",
    ]
    .into_iter()
    .map(|name| FieldDef {
        name: name.into(),
        description: None,
        args: vec![],
        ty: if name == "deleted" {
            TypeRef::Named("Boolean".into())
        } else if name == "name" {
            TypeRef::NonNull(Box::new(string()))
        } else {
            string()
        },
    })
    .collect();
    let mut catalog = Catalog {
        provider: "google-analytics".into(),
        tier: "reader".into(),
        operations: vec![Operation {
            name: "gaAccount".into(),
            kind: OperationKind::Query,
            description: Some("Lookup for a single Account.".into()),
            args: vec![ArgDef {
                name: "name".into(),
                description: None,
                ty: TypeRef::NonNull(Box::new(string())),
                default_value: None,
            }],
            result_type: Some(TypeRef::Named("GAAccount".into())),
        }],
        types: vec![NamedType {
            name: "GAAccount".into(),
            description: None,
            kind: NamedTypeKind::Object { fields },
        }],
    };
    catalog.operations.push(Operation {
        name: "gaDataSharingSettings".into(),
        kind: OperationKind::Query,
        description: Some("Get account data sharing settings.".into()),
        args: vec![ArgDef {
            name: "name".into(),
            description: None,
            ty: TypeRef::NonNull(Box::new(string())),
            default_value: None,
        }],
        result_type: Some(TypeRef::Named("GADataSharingSettings".into())),
    });
    let fields = [
        "name",
        "sharingWithGoogleSupportEnabled",
        "sharingWithGoogleAssignedSalesEnabled",
        "sharingWithGoogleAnySalesEnabled",
        "sharingWithGoogleProductsEnabled",
        "sharingWithOthersEnabled",
    ]
    .into_iter()
    .map(|name| FieldDef {
        name: name.into(),
        description: None,
        args: vec![],
        ty: if name == "name" {
            TypeRef::NonNull(Box::new(string()))
        } else {
            TypeRef::Named("Boolean".into())
        },
    })
    .collect();
    catalog.types.push(NamedType {
        name: "GADataSharingSettings".into(),
        description: None,
        kind: NamedTypeKind::Object { fields },
    });
    catalog
}

/// Catalog for the reader binary, including Analytics Data reports.
#[must_use]
pub fn reader_catalog() -> Catalog {
    let mut catalog = account_catalog();
    crate::reports::add_report_catalog(&mut catalog);
    crate::singles::add_single_catalog(&mut catalog);
    crate::lists::add_list_catalog(&mut catalog);
    crate::gtm_special::add_catalog(&mut catalog);
    crate::unsupported::add_unsupported_catalog(&mut catalog);
    crate::models::add_models(&mut catalog);
    catalog
}
