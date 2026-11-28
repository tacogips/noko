use crate::catalog::{Catalog, NamedTypeKind, OperationKind};
fn ident(s: &str) -> String {
    s.chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '_' {
                c
            } else {
                '_'
            }
        })
        .collect()
}
fn description(out: &mut String, text: Option<&str>, indent: &str) {
    if let Some(text) = text {
        let escaped = text.replace("\"\"\"", "\\\"\"\"");
        out.push_str(indent);
        out.push_str("\"\"\"\n");
        for line in escaped.lines() {
            out.push_str(indent);
            out.push_str(line);
            out.push('\n');
        }
        out.push_str(indent);
        out.push_str("\"\"\"\n");
    }
}
fn default_value(value: Option<&serde_json::Value>) -> String {
    value.map_or_else(String::new, |v| format!(" = {v}"))
}
impl Catalog {
    #[must_use]
    pub fn sdl(&self) -> String {
        self.sdl_fragment()
    }
    #[must_use]
    pub fn sdl_fragment(&self) -> String {
        let mut out = String::new();
        for class in 0..4 {
            let mut types: Vec<_> = self
                .types
                .iter()
                .filter(|t| {
                    matches!(
                        (&t.kind, class),
                        (NamedTypeKind::Scalar, 0)
                            | (NamedTypeKind::Enumeration { .. }, 1)
                            | (NamedTypeKind::InputObject { .. }, 2)
                            | (NamedTypeKind::Object { .. }, 3)
                    )
                })
                .collect();
            types.sort_by(|a, b| a.name.cmp(&b.name));
            for ty in types {
                description(&mut out, ty.description.as_deref(), "");
                match &ty.kind {
                    NamedTypeKind::Scalar => {
                        out.push_str(&format!("scalar {}\n\n", ident(&ty.name)))
                    }
                    NamedTypeKind::Enumeration { values } => {
                        out.push_str(&format!("enum {} {{\n", ident(&ty.name)));
                        for v in values {
                            out.push_str(&format!("  {}\n", ident(v)));
                        }
                        out.push_str("}\n\n");
                    }
                    NamedTypeKind::InputObject { input_fields } => {
                        out.push_str(&format!("input {} {{\n", ident(&ty.name)));
                        for f in input_fields {
                            description(&mut out, f.description.as_deref(), "  ");
                            out.push_str(&format!(
                                "  {}: {}{}\n",
                                ident(&f.name),
                                f.ty,
                                default_value(f.default_value.as_ref())
                            ));
                        }
                        out.push_str("}\n\n");
                    }
                    NamedTypeKind::Object { fields } => {
                        out.push_str(&format!("type {} {{\n", ident(&ty.name)));
                        for f in fields {
                            description(&mut out, f.description.as_deref(), "  ");
                            out.push_str(&format!("  {}", ident(&f.name)));
                            if !f.args.is_empty() {
                                out.push('(');
                                out.push_str(
                                    &f.args
                                        .iter()
                                        .map(|a| {
                                            format!(
                                                "{}: {}{}",
                                                ident(&a.name),
                                                a.ty,
                                                default_value(a.default_value.as_ref())
                                            )
                                        })
                                        .collect::<Vec<_>>()
                                        .join(", "),
                                );
                                out.push(')');
                            }
                            out.push_str(&format!(": {}\n", f.ty));
                        }
                        out.push_str("}\n\n");
                    }
                }
            }
        }
        for (kind, name) in [
            (OperationKind::Query, "Query"),
            (OperationKind::Mutation, "Mutation"),
            (OperationKind::Command, "Command"),
        ] {
            let ops: Vec<_> = self.operations.iter().filter(|o| o.kind == kind).collect();
            if ops.is_empty() {
                continue;
            }
            out.push_str(&format!("type {name} {{\n"));
            for op in ops {
                description(&mut out, op.description.as_deref(), "  ");
                out.push_str(&format!("  {}", ident(&op.name)));
                if !op.args.is_empty() {
                    out.push('(');
                    out.push_str(
                        &op.args
                            .iter()
                            .map(|a| {
                                format!(
                                    "{}: {}{}",
                                    ident(&a.name),
                                    a.ty,
                                    default_value(a.default_value.as_ref())
                                )
                            })
                            .collect::<Vec<_>>()
                            .join(", "),
                    );
                    out.push(')');
                }
                if let Some(t) = &op.result_type {
                    out.push_str(&format!(": {t}"));
                }
                out.push('\n');
            }
            out.push_str("}\n\n");
        }
        out
    }
}
