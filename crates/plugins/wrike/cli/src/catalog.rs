use noko_tool_kit::catalog::{
    ArgDef, Catalog, FieldDef, NamedType, NamedTypeKind, Operation, OperationKind, TypeRef,
};

fn arg(s: &str) -> Result<ArgDef, String> {
    let (name, ty) = s.trim().split_once(':').ok_or("Invalid schema")?;
    Ok(ArgDef {
        name: name.trim().into(),
        description: None,
        ty: TypeRef::parse(ty.trim()).map_err(|_| "Invalid schema")?,
        default_value: None,
    })
}
fn field(s: &str) -> Result<FieldDef, String> {
    let (name, rest) = if let Some((name, rest)) = s.split_once('(') {
        let (args, ty) = rest.split_once(')').ok_or("Invalid schema")?;
        (
            name,
            (args, ty.trim().strip_prefix(':').ok_or("Invalid schema")?),
        )
    } else {
        let (name, ty) = s.split_once(':').ok_or("Invalid schema")?;
        (name, ("", ty))
    };
    Ok(FieldDef {
        name: name.trim().into(),
        description: None,
        ty: TypeRef::parse(rest.1.trim()).map_err(|_| "Invalid schema")?,
        args: if rest.0.is_empty() {
            vec![]
        } else {
            rest.0.split(',').map(arg).collect::<Result<_, _>>()?
        },
    })
}
pub fn parse(schema: &str, tier: &str) -> Result<Catalog, String> {
    let mut catalog = Catalog {
        provider: "wrike".into(),
        tier: tier.into(),
        operations: vec![],
        types: vec![],
    };
    let mut lines = schema.lines();
    while let Some(line) = lines.next() {
        let line = line.trim();
        let Some((kind, name)) = line.strip_suffix(" {").and_then(|s| s.split_once(' ')) else {
            continue;
        };
        if !["type", "input", "enum"].contains(&kind) {
            continue;
        }
        let mut entries = Vec::new();
        for line in lines.by_ref() {
            let line = line.trim();
            if line == "}" {
                break;
            }
            if line.is_empty() || line.starts_with('#') || line.starts_with("\"\"\"") {
                continue;
            }
            entries.push(line.to_owned());
        }
        if name == "Query" || name == "Mutation" {
            let opkind = if name == "Query" {
                OperationKind::Query
            } else {
                OperationKind::Mutation
            };
            for entry in entries {
                let f = field(&entry)?;
                catalog.operations.push(Operation {
                    name: f.name,
                    kind: opkind,
                    description: None,
                    args: f.args,
                    result_type: Some(f.ty),
                });
            }
        } else {
            let kind = match kind {
                "type" => NamedTypeKind::Object {
                    fields: entries.iter().map(|s| field(s)).collect::<Result<_, _>>()?,
                },
                "input" => NamedTypeKind::InputObject {
                    input_fields: entries.iter().map(|s| arg(s)).collect::<Result<_, _>>()?,
                },
                _ => NamedTypeKind::Enumeration { values: entries },
            };
            catalog.types.push(NamedType {
                name: name.into(),
                description: None,
                kind,
            });
        }
    }
    Ok(catalog)
}

#[cfg(test)]
mod tests {
    #[test]
    fn parses_tier_schemas() {
        for schema in [
            include_str!("../../../../../bins/noko-wrike-reader/src/schema.graphql"),
            include_str!("../../../../../bins/noko-wrike-writer/src/schema.graphql"),
            include_str!("../../../../../bins/noko-wrike-admin/src/schema.graphql"),
        ] {
            let catalog = super::parse(schema, "test").unwrap();
            assert!(!catalog.operations.is_empty());
            assert!(catalog.validate().is_empty(), "{:?}", catalog.validate());
        }
    }
}
