use crate::{Document, GqlValue, TypeRef, VariableDefinition};
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_tool_kit::graphql::{coerce, parser};
use serde_json::{Map, Value};

pub const MAX_DOCUMENT_BYTES: usize = 64 * 1024;
pub const MAX_NESTING: usize = 16;

#[derive(Debug, Clone, Copy)]
pub struct GqlLimits {
    pub max_bytes: usize,
    /// Maximum combined nesting of selection sets, arguments, and list values.
    pub max_nesting: usize,
}
impl Default for GqlLimits {
    fn default() -> Self {
        Self {
            max_bytes: MAX_DOCUMENT_BYTES,
            max_nesting: MAX_NESTING,
        }
    }
}
fn syntax(message: &str) -> AppleError {
    AppleError::coded(ErrorCode::GraphqlSyntaxError, message)
}
fn validation(message: &str) -> AppleError {
    AppleError::coded(ErrorCode::GraphqlValidationError, message)
}

/// Parse a bounded single operation using the shared parser.
pub fn parse_document(source: &str, limits: &GqlLimits) -> Result<Document, AppleError> {
    if source.len() > limits.max_bytes.min(MAX_DOCUMENT_BYTES) {
        return Err(syntax("document is too large"));
    }
    // Mask strings and comments before inspecting punctuation and keywords.
    let mut plain = String::with_capacity(source.len());
    let mut string = false;
    let mut escaped = false;
    let mut comment = false;
    for c in source.chars() {
        if comment {
            if c == '\n' || c == '\r' {
                comment = false;
                plain.push(c);
            } else {
                plain.extend(std::iter::repeat_n(' ', c.len_utf8()));
            }
            continue;
        }
        if string {
            if escaped {
                escaped = false;
            } else if c == '\\' {
                escaped = true;
            } else if c == '"' {
                string = false;
            }
            plain.extend(std::iter::repeat_n(' ', c.len_utf8()));
            continue;
        }
        if c == '#' {
            comment = true;
            plain.push(' ');
        } else if c == '"' {
            string = true;
            plain.push(' ');
        } else {
            plain.push(c);
        }
    }
    let mut depth = 0usize;
    for c in plain.chars() {
        match c {
            '{' | '[' | '(' => {
                depth += 1;
                if depth > limits.max_nesting.min(MAX_NESTING) {
                    return Err(syntax("nesting limit exceeded"));
                }
            }
            '}' | ']' | ')' => {
                depth = depth.saturating_sub(1);
            }
            _ => {}
        }
    }
    if let Ok(doc) = parser::parse(source) {
        return Ok(doc);
    }
    // Split only at top-level selection boundaries, leaving nested input objects intact.
    let mut chunks = Vec::new();
    let (mut start, mut braces, mut parens) = (0, 0usize, 0usize);
    for (i, c) in plain.char_indices() {
        match c {
            '(' => parens += 1,
            ')' => parens = parens.saturating_sub(1),
            '{' if parens == 0 => braces += 1,
            '}' if parens == 0 => {
                braces = braces.saturating_sub(1);
                if braces == 0 {
                    chunks.push((start, i + 1));
                    start = i + 1;
                }
            }
            _ => {}
        }
    }
    if !plain[start..].trim().is_empty() || chunks.is_empty() {
        return Err(syntax("invalid document"));
    }
    static SPREAD: std::sync::LazyLock<Result<regex::Regex, regex::Error>> =
        std::sync::LazyLock::new(|| {
            regex::Regex::new(
                r"\.\.\.\s*(?:on\s+([_A-Za-z][_0-9A-Za-z]*)|([_A-Za-z][_0-9A-Za-z]*))",
            )
        });
    static FRAGMENT: std::sync::LazyLock<Result<regex::Regex, regex::Error>> =
        std::sync::LazyLock::new(|| {
            regex::Regex::new(
                r"^\s*fragment\s+[_A-Za-z][_0-9A-Za-z]*\s+on\s+[_A-Za-z][_0-9A-Za-z]*\s*",
            )
        });
    static SUBSCRIPTION: std::sync::LazyLock<Result<regex::Regex, regex::Error>> =
        std::sync::LazyLock::new(|| regex::Regex::new(r"^\s*subscription\b"));
    let spread = SPREAD.as_ref().map_err(|_| syntax("invalid document"))?;
    let fragment = FRAGMENT.as_ref().map_err(|_| syntax("invalid document"))?;
    let subscription = SUBSCRIPTION
        .as_ref()
        .map_err(|_| syntax("invalid document"))?;
    let mut unsupported = chunks.len() > 1;
    for (start, end) in chunks {
        let masked = &plain[start..end];
        let mut substitutions = Vec::new();
        if let Some(m) = fragment.find(masked) {
            substitutions.push((m.start(), m.end(), "query ".to_string()));
            unsupported = true;
        } else if let Some(m) = subscription.find(masked) {
            substitutions.push((m.start(), m.end(), "query".to_string()));
            unsupported = true;
        }
        for captures in spread.captures_iter(masked) {
            if let Some(m) = captures.get(0) {
                let name = captures
                    .get(1)
                    .or_else(|| captures.get(2))
                    .map_or("", |v| v.as_str());
                substitutions.push((m.start(), m.end(), name.to_string()));
                unsupported = true;
            }
        }
        let mut rewritten = source[start..end].to_string();
        for (begin, end, replacement) in substitutions.into_iter().rev() {
            rewritten.replace_range(begin..end, &replacement);
        }
        if parser::parse(&rewritten).is_err() {
            return Err(syntax("invalid document"));
        }
    }
    if unsupported {
        Err(validation("unsupported GraphQL document"))
    } else {
        Err(syntax("invalid document"))
    }
}

fn matches_type(value: &Value, ty: &TypeRef) -> bool {
    if let TypeRef::NonNull(inner) = ty {
        return !value.is_null() && matches_type(value, inner);
    }
    if value.is_null() {
        return true;
    }
    match ty {
        TypeRef::NonNull(_) => false,
        TypeRef::List(inner) => value
            .as_array()
            .is_some_and(|v| v.iter().all(|v| matches_type(v, inner))),
        TypeRef::Named(name) => match name.as_str() {
            "Int" => value.as_i64().is_some() || value.as_u64().is_some(),
            "Float" => value.is_number(),
            "Boolean" | "Bool" => value.is_boolean(),
            "String" | "ID" => value.is_string(),
            _ => true,
        },
    }
}

/// Coerce supplied variables without changing their JSON scalar types.
pub fn coerce_variables(
    defs: &[VariableDefinition],
    raw: &Map<String, Value>,
) -> Result<Map<String, Value>, AppleError> {
    let mut out = Map::new();
    for def in defs {
        let value = match raw.get(&def.name) {
            Some(value) => Some(value.clone()),
            None => match &def.default_value {
                Some(value) => Some(
                    coerce::value_to_json(value, &Map::new())
                        .map_err(|_| validation("invalid variable default"))?,
                ),
                None => None,
            },
        };
        if let Some(value) = value {
            if !matches_type(&value, &def.ty) {
                return Err(validation("variable type mismatch").with_detail("variable", &def.name));
            }
            out.insert(def.name.clone(), value);
        } else if matches!(def.ty, TypeRef::NonNull(_)) {
            return Err(validation("missing required variable").with_detail("variable", &def.name));
        }
    }
    Ok(out)
}

pub(crate) fn argument_value(
    value: &GqlValue,
    variables: &Map<String, Value>,
) -> Result<Value, AppleError> {
    coerce::value_to_json(value, variables).map_err(|e| validation(&e.message))
}

/// Validate nested input objects against schema-provided field definitions.
pub(crate) fn valid_schema_type(
    value: &Value,
    ty: &TypeRef,
    schema: &dyn crate::SchemaView,
    depth: usize,
) -> bool {
    if depth > MAX_NESTING {
        return false;
    }
    if let TypeRef::NonNull(inner) = ty {
        return !value.is_null() && valid_schema_type(value, inner, schema, depth + 1);
    }
    if value.is_null() {
        return true;
    }
    match ty {
        TypeRef::NonNull(_) => false,
        TypeRef::List(inner) => value.as_array().is_some_and(|values| {
            values
                .iter()
                .all(|value| valid_schema_type(value, inner, schema, depth + 1))
        }),
        TypeRef::Named(name) => match schema.named_input_type(name) {
            Some(crate::NamedInputType::InputObject(fields)) => {
                value.as_object().is_some_and(|object| {
                    object.keys().all(|key| fields.contains_key(key))
                        && fields.iter().all(|(key, ty)| {
                            object.get(key).map_or(!ty.is_required(), |child| {
                                valid_schema_type(child, ty, schema, depth + 1)
                            })
                        })
                })
            }
            Some(crate::NamedInputType::Enum(values)) => value
                .as_str()
                .is_some_and(|value| values.iter().any(|candidate| candidate == value)),
            Some(crate::NamedInputType::Scalar) => true,
            None => {
                matches!(
                    name.as_str(),
                    "Int" | "Float" | "Boolean" | "Bool" | "String" | "ID"
                ) && matches_type(value, ty)
            }
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn float_accepts_integer_json() {
        let ty = TypeRef::Named("Float".into());
        assert!(matches_type(&serde_json::json!(42), &ty));
        let defs = [VariableDefinition {
            name: "x".into(),
            ty,
            default_value: None,
        }];
        let raw = Map::from_iter([("x".into(), serde_json::json!(42))]);
        assert!(coerce_variables(&defs, &raw).is_ok());
    }

    #[test]
    fn schema_free_coercion_preserves_unknown_named_values() {
        let doc = parse_document("query($x: Custom!) { first }", &GqlLimits::default()).unwrap();
        for value in [
            serde_json::json!("ASC"),
            serde_json::json!({"nested": true}),
        ] {
            let raw = Map::from_iter([("x".to_string(), value)]);
            assert_eq!(coerce_variables(&doc.variables, &raw).unwrap(), raw);
        }
    }
}
