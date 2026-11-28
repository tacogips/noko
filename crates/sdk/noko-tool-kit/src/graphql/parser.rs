//! Parser for a single bounded operation.

use super::ast::{Document, Field, GqlValue, VariableDefinition};
use super::lexer::{Token, lex};
use super::{
    GraphqlError, LIMIT_CONTAINER_ENTRIES, LIMIT_DEPTH, LIMIT_ROOT_FIELDS, LIMIT_SELECTIONS,
};
use crate::catalog::{OperationKind, TypeRef};

pub fn parse(source: &str) -> Result<Document, GraphqlError> {
    let mut parser = Parser {
        tokens: lex(source)?,
        index: 0,
        selections: 0,
    };
    let (kind, explicit) = if parser.consume_name("query") {
        (OperationKind::Query, true)
    } else if parser.consume_name("mutation") {
        (OperationKind::Mutation, true)
    } else {
        (OperationKind::Query, false)
    };
    if explicit && matches!(parser.peek(), Some(Token::Name(_))) {
        parser.name()?;
    }
    let mut variables = Vec::new();
    if parser.consume('(') {
        while !parser.consume(')') {
            parser.expect('$')?;
            let name = parser.name()?;
            parser.expect(':')?;
            let ty = parser.type_ref(1)?;
            let default_value = if parser.consume('=') {
                Some(parser.value(1)?)
            } else {
                None
            };
            variables.push(VariableDefinition {
                name,
                ty,
                default_value,
            });
            if variables.len() > LIMIT_CONTAINER_ENTRIES {
                return Err(GraphqlError::syntax("too many variables"));
            }
        }
    }
    let fields = parser.fields(1)?;
    if fields.len() > LIMIT_ROOT_FIELDS {
        return Err(GraphqlError::syntax("too many root fields"));
    }
    if parser.peek().is_some() {
        return Err(GraphqlError::syntax("unexpected trailing tokens"));
    }
    Ok(Document {
        kind,
        variables,
        fields,
    })
}

struct Parser {
    tokens: Vec<Token>,
    index: usize,
    selections: usize,
}
impl Parser {
    fn peek(&self) -> Option<&Token> {
        self.tokens.get(self.index)
    }
    fn consume(&mut self, c: char) -> bool {
        if self.peek() == Some(&Token::Punct(c)) {
            self.index += 1;
            true
        } else {
            false
        }
    }
    fn consume_name(&mut self, name: &str) -> bool {
        if matches!(self.peek(), Some(Token::Name(value)) if value == name) {
            self.index += 1;
            true
        } else {
            false
        }
    }
    fn expect(&mut self, c: char) -> Result<(), GraphqlError> {
        if self.consume(c) {
            Ok(())
        } else {
            Err(GraphqlError::syntax("unexpected token"))
        }
    }
    fn name(&mut self) -> Result<String, GraphqlError> {
        match self.peek().cloned() {
            Some(Token::Name(value)) => {
                self.index += 1;
                Ok(value)
            }
            _ => Err(GraphqlError::syntax("expected name")),
        }
    }
    fn type_ref(&mut self, depth: usize) -> Result<TypeRef, GraphqlError> {
        if depth > LIMIT_DEPTH {
            return Err(GraphqlError::syntax("type depth exceeded"));
        }
        let mut ty = if self.consume('[') {
            let nested = self.type_ref(depth + 1)?;
            self.expect(']')?;
            TypeRef::List(Box::new(nested))
        } else {
            TypeRef::Named(self.name()?)
        };
        if self.consume('!') {
            ty = TypeRef::NonNull(Box::new(ty));
        }
        Ok(ty)
    }
    fn fields(&mut self, depth: usize) -> Result<Vec<Field>, GraphqlError> {
        if depth > LIMIT_DEPTH {
            return Err(GraphqlError::syntax("selection depth exceeded"));
        }
        self.expect('{')?;
        let mut fields = Vec::new();
        while !self.consume('}') {
            let first = self.name()?;
            let (alias, name) = if self.consume(':') {
                (Some(first), self.name()?)
            } else {
                (None, first)
            };
            if name.starts_with("__") {
                return Err(GraphqlError::syntax("introspection is unsupported"));
            }
            self.selections += 1;
            if self.selections > LIMIT_SELECTIONS {
                return Err(GraphqlError::syntax("too many selections"));
            }
            let mut arguments = Vec::new();
            if self.consume('(') {
                while !self.consume(')') {
                    let name = self.name()?;
                    self.expect(':')?;
                    arguments.push((name, self.value(1)?));
                    if arguments.len() > LIMIT_CONTAINER_ENTRIES {
                        return Err(GraphqlError::syntax("too many arguments"));
                    }
                }
            }
            let selection = if self.peek() == Some(&Token::Punct('{')) {
                self.fields(depth + 1)?
            } else {
                Vec::new()
            };
            fields.push(Field {
                name,
                alias,
                arguments,
                selection,
            });
        }
        if fields.is_empty() {
            return Err(GraphqlError::syntax("empty selection"));
        }
        Ok(fields)
    }
    fn value(&mut self, depth: usize) -> Result<GqlValue, GraphqlError> {
        if depth > LIMIT_DEPTH {
            return Err(GraphqlError::syntax("value depth exceeded"));
        }
        if self.consume('$') {
            return Ok(GqlValue::Variable(self.name()?));
        }
        if self.consume('[') {
            let mut values = Vec::new();
            while !self.consume(']') {
                values.push(self.value(depth + 1)?);
                if values.len() > LIMIT_CONTAINER_ENTRIES {
                    return Err(GraphqlError::syntax("too many list entries"));
                }
            }
            return Ok(GqlValue::List(values));
        }
        if self.consume('{') {
            let mut fields = Vec::new();
            while !self.consume('}') {
                let name = self.name()?;
                self.expect(':')?;
                fields.push((name, self.value(depth + 1)?));
                if fields.len() > LIMIT_CONTAINER_ENTRIES {
                    return Err(GraphqlError::syntax("too many object entries"));
                }
            }
            return Ok(GqlValue::Object(fields));
        }
        match self.peek().cloned() {
            Some(Token::String(value)) => {
                self.index += 1;
                Ok(GqlValue::String(value))
            }
            Some(Token::Number(value)) => {
                self.index += 1;
                serde_json::from_str(&value)
                    .map(GqlValue::Number)
                    .map_err(|_| GraphqlError::syntax("invalid number"))
            }
            Some(Token::Name(value)) => {
                self.index += 1;
                Ok(match value.as_str() {
                    "null" => GqlValue::Null,
                    "true" => GqlValue::Boolean(true),
                    "false" => GqlValue::Boolean(false),
                    _ => GqlValue::Enum(value),
                })
            }
            _ => Err(GraphqlError::syntax("expected value")),
        }
    }
}
