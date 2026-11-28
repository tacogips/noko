use crate::error::KitError;
use serde_json::Value;
use std::{collections::BTreeSet, fmt, str::FromStr};

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum OperationKind {
    Query,
    Mutation,
    Command,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum DefinitionKind {
    Query,
    Mutation,
    Command,
    Object,
    InputObject,
    Enumeration,
    Scalar,
}
impl DefinitionKind {
    #[must_use]
    pub const fn order(self) -> u8 {
        self as u8
    }
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TypeRef {
    Named(String),
    List(Box<Self>),
    NonNull(Box<Self>),
}
impl TypeRef {
    pub fn parse(value: &str) -> Result<Self, KitError> {
        value.parse()
    }
    #[must_use]
    pub fn named(&self) -> &str {
        match self {
            Self::Named(n) => n,
            Self::List(v) | Self::NonNull(v) => v.named(),
        }
    }
    #[must_use]
    pub const fn is_required(&self) -> bool {
        matches!(self, Self::NonNull(_))
    }
}
impl fmt::Display for TypeRef {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Named(n) => f.write_str(n),
            Self::List(t) => write!(f, "[{t}]"),
            Self::NonNull(t) => write!(f, "{t}!"),
        }
    }
}
impl FromStr for TypeRef {
    type Err = KitError;
    fn from_str(s: &str) -> Result<Self, Self::Err> {
        fn parse(bytes: &[u8], i: &mut usize) -> Option<TypeRef> {
            let mut t = if bytes.get(*i) == Some(&b'[') {
                *i += 1;
                let x = parse(bytes, i)?;
                if bytes.get(*i) != Some(&b']') {
                    return None;
                }
                *i += 1;
                TypeRef::List(Box::new(x))
            } else {
                let start = *i;
                if !bytes
                    .get(*i)
                    .is_some_and(|b| b.is_ascii_alphabetic() || *b == b'_')
                {
                    return None;
                }
                *i += 1;
                while bytes
                    .get(*i)
                    .is_some_and(|b| b.is_ascii_alphanumeric() || *b == b'_')
                {
                    *i += 1;
                }
                TypeRef::Named(std::str::from_utf8(&bytes[start..*i]).ok()?.to_owned())
            };
            if bytes.get(*i) == Some(&b'!') {
                *i += 1;
                t = TypeRef::NonNull(Box::new(t));
            }
            Some(t)
        }
        let mut i = 0;
        let t = parse(s.as_bytes(), &mut i);
        if i == s.len() {
            t.ok_or_else(|| KitError::InvalidTypeRef(s.into()))
        } else {
            Err(KitError::InvalidTypeRef(s.into()))
        }
    }
}
#[derive(Debug, Clone, PartialEq)]
pub struct ArgDef {
    pub name: String,
    pub description: Option<String>,
    pub ty: TypeRef,
    pub default_value: Option<Value>,
}
#[derive(Debug, Clone, PartialEq)]
pub struct FieldDef {
    pub name: String,
    pub description: Option<String>,
    pub ty: TypeRef,
    pub args: Vec<ArgDef>,
}
#[derive(Debug, Clone, PartialEq)]
pub enum NamedTypeKind {
    Object { fields: Vec<FieldDef> },
    InputObject { input_fields: Vec<ArgDef> },
    Enumeration { values: Vec<String> },
    Scalar,
}
#[derive(Debug, Clone, PartialEq)]
pub struct NamedType {
    pub name: String,
    pub description: Option<String>,
    pub kind: NamedTypeKind,
}
#[derive(Debug, Clone, PartialEq)]
pub struct Operation {
    pub name: String,
    pub kind: OperationKind,
    pub description: Option<String>,
    pub args: Vec<ArgDef>,
    pub result_type: Option<TypeRef>,
}
#[derive(Debug, Clone, PartialEq)]
pub struct Catalog {
    pub provider: String,
    pub tier: String,
    pub operations: Vec<Operation>,
    pub types: Vec<NamedType>,
}
impl Catalog {
    #[must_use]
    pub fn operation(&self, kind: OperationKind, name: &str) -> Option<&Operation> {
        self.operations
            .iter()
            .find(|op| op.kind == kind && op.name == name)
    }
    #[must_use]
    pub fn named_type(&self, name: &str) -> Option<&NamedType> {
        self.types.iter().find(|ty| ty.name == name)
    }
    #[must_use]
    pub fn validate(&self) -> Vec<KitError> {
        fn check_type(c: &Catalog, ty: &TypeRef, errors: &mut Vec<KitError>) {
            let n = ty.named();
            if !matches!(n, "ID" | "String" | "Int" | "Float" | "Boolean" | "JSON")
                && c.named_type(n).is_none()
            {
                errors.push(KitError::InvalidCatalog(format!("unknown type '{n}'")));
            }
        }
        fn check_args(c: &Catalog, args: &[ArgDef], errors: &mut Vec<KitError>) {
            let mut names = BTreeSet::new();
            for arg in args {
                if !names.insert(&arg.name) {
                    errors.push(KitError::InvalidCatalog(format!(
                        "duplicate argument '{}'",
                        arg.name
                    )));
                }
                check_type(c, &arg.ty, errors);
                if arg.ty.is_required() && arg.default_value.is_some() {
                    errors.push(KitError::InvalidCatalog(format!(
                        "required argument '{}' has a default",
                        arg.name
                    )));
                }
            }
        }
        let mut errors = Vec::new();
        let mut ops = BTreeSet::new();
        for op in &self.operations {
            if !ops.insert((op.kind, &op.name)) {
                errors.push(KitError::InvalidCatalog(format!(
                    "duplicate operation '{}'",
                    op.name
                )));
            }
            check_args(self, &op.args, &mut errors);
            if let Some(ty) = &op.result_type {
                check_type(self, ty, &mut errors);
            } else if op.kind != OperationKind::Command {
                errors.push(KitError::InvalidCatalog(format!(
                    "operation '{}' has no result type",
                    op.name
                )));
            }
        }
        let mut types = BTreeSet::new();
        for ty in &self.types {
            if !types.insert(&ty.name) {
                errors.push(KitError::InvalidCatalog(format!(
                    "duplicate type '{}'",
                    ty.name
                )));
            }
            match &ty.kind {
                NamedTypeKind::Object { fields } => {
                    if fields.is_empty() {
                        errors.push(KitError::InvalidCatalog(format!(
                            "empty object '{}'",
                            ty.name
                        )));
                    }
                    let mut names = BTreeSet::new();
                    for field in fields {
                        if !names.insert(&field.name) {
                            errors.push(KitError::InvalidCatalog(format!(
                                "duplicate field '{}'",
                                field.name
                            )));
                        }
                        check_type(self, &field.ty, &mut errors);
                        check_args(self, &field.args, &mut errors);
                    }
                }
                NamedTypeKind::InputObject { input_fields } => {
                    check_args(self, input_fields, &mut errors)
                }
                NamedTypeKind::Enumeration { values } if values.is_empty() => errors.push(
                    KitError::InvalidCatalog(format!("empty enumeration '{}'", ty.name)),
                ),
                _ => {}
            }
        }
        errors
    }
}
pub fn check_variable(value: &Value, ty: &TypeRef, catalog: &Catalog) -> Result<(), KitError> {
    fn check(v: &Value, t: &TypeRef, c: &Catalog) -> bool {
        match t {
            TypeRef::NonNull(t) => !v.is_null() && check(v, t, c),
            _ if v.is_null() => true,
            TypeRef::List(t) => v
                .as_array()
                .map_or_else(|| check(v, t, c), |a| a.iter().all(|x| check(x, t, c))),
            TypeRef::Named(n) => match n.as_str() {
                "Int" => v.as_i64().is_some_and(|i| i32::try_from(i).is_ok()),
                "Float" => v.as_f64().is_some_and(f64::is_finite),
                "Boolean" => v.is_boolean(),
                "String" => v.is_string(),
                "ID" => v.is_string() || v.as_i64().is_some(),
                "JSON" => true,
                _ => c.named_type(n).is_some_and(|t| match &t.kind {
                    NamedTypeKind::Scalar => true,
                    NamedTypeKind::Enumeration { values } => {
                        v.as_str().is_some_and(|s| values.iter().any(|x| x == s))
                    }
                    NamedTypeKind::InputObject { input_fields } => v.as_object().is_some_and(|o| {
                        o.keys().all(|k| input_fields.iter().any(|f| &f.name == k))
                            && input_fields.iter().all(|f| {
                                o.get(&f.name)
                                    .map_or(!f.ty.is_required() || f.default_value.is_some(), |v| {
                                        check(v, &f.ty, c)
                                    })
                            })
                    }),
                    NamedTypeKind::Object { .. } => false,
                }),
            },
        }
    }
    if check(value, ty, catalog) {
        Ok(())
    } else {
        Err(KitError::VariableTypeMismatch(ty.to_string()))
    }
}
