use noko_plugin_apple_core::{
    AppleCapabilityKind, AppleRole, ErrorCode, GateResult, TargetOs, evaluate_platform_gate,
};
use noko_plugin_apple_gql::{GqlLimits, OperationKind, SchemaView, parse_document, validate};
use noko_plugin_apple_schema::{AppleSchema, describe_operation, print_sdl, search_schema};

#[test]
fn sdl_is_stable_and_role_filtered() {
    let full = print_sdl(AppleRole::Full);
    assert_eq!(full, print_sdl(AppleRole::Full));
    assert_eq!(full, include_str!("fixtures/full.graphql"));
    let reader = print_sdl(AppleRole::Reader);
    assert!(!reader.contains("type Mutation"));
    for entry in AppleSchema::for_role(AppleRole::Full).entries() {
        assert!(full.contains(&format!("  {}", entry.name)));
        if entry.kind == OperationKind::Mutation {
            assert!(!reader.contains(&format!("  {}", entry.name)));
        }
    }
}

#[test]
fn search_and_describe_obey_roles() {
    let hits = search_schema(AppleRole::Full, "NOTE");
    assert_eq!(hits[0].name, "note");
    assert!(hits.iter().any(|entry| entry.name == "createNote"));
    assert!(
        search_schema(AppleRole::Full, "calendar event")
            .iter()
            .any(|entry| entry.name == "calendarEvents")
    );
    assert!(
        search_schema(AppleRole::Reader, "note")
            .iter()
            .all(|e| e.kind == OperationKind::Query)
    );
    for entry in AppleSchema::for_role(AppleRole::Full).entries() {
        assert_eq!(
            describe_operation(AppleRole::Full, &entry.name).unwrap(),
            *entry
        );
        let result = describe_operation(AppleRole::Reader, &entry.name);
        if entry.kind == OperationKind::Mutation {
            assert_eq!(result.unwrap_err().code(), ErrorCode::WriteDisabledInReader);
        } else {
            assert_eq!(result.unwrap(), *entry);
        }
    }
    assert_eq!(
        describe_operation(AppleRole::Reader, "missing")
            .unwrap_err()
            .code(),
        ErrorCode::NotFound
    );
}

#[test]
fn every_operation_validates_without_native_access() {
    assert_eq!(
        evaluate_platform_gate(TargetOs::Linux, AppleCapabilityKind::PureSchemaValidation),
        GateResult::Allowed
    );
    let schema = AppleSchema::for_role(AppleRole::Full);
    for entry in schema.entries() {
        assert!(!entry.description.to_lowercase().contains("gateway"));
        let args = entry
            .arguments
            .iter()
            .filter(|a| a.ty.is_required())
            .map(|a| {
                let value = match a.ty.named() {
                    "ID" | "String" => "\"sample\"",
                    "JSON" => "{}",
                    _ => "[\"sample\"]",
                };
                format!("{}: {}", a.name, value)
            })
            .collect::<Vec<_>>();
        let args = if args.is_empty() {
            String::new()
        } else {
            format!("({})", args.join(", "))
        };
        let keyword = if entry.kind == OperationKind::Mutation {
            "mutation"
        } else {
            "query"
        };
        let source = format!("{keyword} {{ {}{args} }}", entry.name);
        let document = parse_document(&source, &GqlLimits::default()).unwrap();
        validate(AppleRole::Full, &document, &schema).unwrap();
        assert!(schema.root_field(entry.kind, &entry.name).is_some());
    }
}
