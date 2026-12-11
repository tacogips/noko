#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks;

pub mod resolvers;

use http::Method;
use serde_json::{Map, Value, json};

/// A provider request relative to the Notion v1 base URL.
#[derive(Debug, PartialEq)]
pub struct RequestPlan {
    pub method: Method,
    pub path: String,
    pub body: Option<Value>,
}

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum ReadError {
    #[error("invalid argument: {0}")]
    InvalidArgument(String),
    #[error("unknown read operation")]
    UnknownOperation,
}

fn text<'a>(args: &'a Map<String, Value>, key: &str) -> Result<&'a str, ReadError> {
    args.get(key)
        .and_then(Value::as_str)
        .filter(|v| !v.is_empty())
        .ok_or_else(|| ReadError::InvalidArgument(key.into()))
}

fn id(args: &Map<String, Value>) -> Result<String, ReadError> {
    let value = text(args, "id")?;
    uuid::Uuid::parse_str(value).map_err(|_| ReadError::InvalidArgument("id".into()))?;
    Ok(value.to_owned())
}

fn encode_segment(input: &str) -> String {
    let mut encoded = String::new();
    for b in input.bytes() {
        if b.is_ascii_alphanumeric() {
            encoded.push(char::from(b));
        } else {
            use std::fmt::Write as _;
            let _ = write!(encoded, "%{b:02X}");
        }
    }
    encoded
}

fn decode_property(input: &str) -> Result<String, ReadError> {
    let bytes = input.as_bytes();
    let mut output = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] == b'%' {
            if index + 2 >= bytes.len() {
                return Err(ReadError::InvalidArgument("propertyId".into()));
            }
            let digit = |b: u8| (b as char).to_digit(16);
            let (Some(high), Some(low)) = (digit(bytes[index + 1]), digit(bytes[index + 2])) else {
                return Err(ReadError::InvalidArgument("propertyId".into()));
            };
            output.push((high * 16 + low) as u8);
            index += 3;
        } else {
            output.push(bytes[index]);
            index += 1;
        }
    }
    String::from_utf8(output).map_err(|_| ReadError::InvalidArgument("propertyId".into()))
}

/// Validate and build a single direct provider read request.
pub fn build_request(operation: &str, args: &Map<String, Value>) -> Result<RequestPlan, ReadError> {
    let allowed: &[&str] = match operation {
        "searchPages" => &["query", "startCursor", "pageSize"],
        "pageProperty" => &["id", "propertyId", "startCursor", "pageSize"],
        "blockChildren" => &["id", "startCursor", "pageSize"],
        "page" | "pageMarkdown" | "block" | "fileUpload" | "downloadBlockImage"
        | "downloadBlockFile" => &["id"],
        _ => return Err(ReadError::UnknownOperation),
    };
    let mut unknown: Vec<_> = args
        .keys()
        .filter(|key| !allowed.contains(&key.as_str()))
        .collect();
    unknown.sort();
    if let Some(key) = unknown.first() {
        return Err(ReadError::InvalidArgument((*key).clone()));
    }
    let page_size = args
        .get("pageSize")
        .filter(|v| !v.is_null())
        .map(|v| {
            v.as_u64()
                .filter(|n| (1..=100).contains(n))
                .ok_or_else(|| ReadError::InvalidArgument("pageSize".into()))
        })
        .transpose()?;
    let cursor = args
        .get("startCursor")
        .filter(|v| !v.is_null())
        .map(|v| {
            v.as_str()
                .filter(|s| !s.is_empty())
                .ok_or_else(|| ReadError::InvalidArgument("startCursor".into()))
        })
        .transpose()?;
    if operation == "searchPages" {
        let query = args
            .get("query")
            .filter(|v| !v.is_null())
            .map(|v| {
                v.as_str()
                    .ok_or_else(|| ReadError::InvalidArgument("query".into()))
            })
            .transpose()?;
        let mut body = json!({"filter": {"property": "object", "value": "page"}});
        if let Some(query) = query {
            body["query"] = json!(query);
        }
        if let Some(size) = page_size {
            body["page_size"] = json!(size);
        }
        if let Some(cursor) = cursor {
            body["start_cursor"] = json!(cursor);
        }
        return Ok(RequestPlan {
            method: Method::POST,
            path: "search".into(),
            body: Some(body),
        });
    }
    let identifier = id(args)?;
    let mut path = match operation {
        "page" => format!("pages/{identifier}"),
        "pageMarkdown" => format!("pages/{identifier}/markdown"),
        "pageProperty" => format!(
            "pages/{identifier}/properties/{}",
            encode_segment(&decode_property(text(args, "propertyId")?)?)
        ),
        "blockChildren" => format!("blocks/{identifier}/children"),
        "fileUpload" => format!("file_uploads/{identifier}"),
        _ => format!("blocks/{identifier}"),
    };
    if page_size.is_some() || cursor.is_some() {
        let mut query = url::form_urlencoded::Serializer::new(String::new());
        if let Some(size) = page_size {
            query.append_pair("page_size", &size.to_string());
        }
        if let Some(cursor) = cursor {
            query.append_pair("start_cursor", cursor);
        }
        path.push('?');
        path.push_str(&query.finish());
    }
    Ok(RequestPlan {
        method: Method::GET,
        path,
        body: None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn plans_search_and_validates_pagination() {
        let args = json!({"query":"hello", "pageSize": 10, "startCursor":"a+b"})
            .as_object()
            .unwrap()
            .clone();
        let request = build_request("searchPages", &args).unwrap();
        assert_eq!(request.method, Method::POST);
        assert_eq!(request.body.unwrap()["start_cursor"], "a+b");
        let bad = json!({"pageSize": 101}).as_object().unwrap().clone();
        assert!(build_request("searchPages", &bad).is_err());
    }
    #[test]
    fn property_id_is_decoded_once_and_encoded_as_one_segment() {
        let args = json!({"id":"00000000-0000-4000-8000-000000000000", "propertyId":"a%2Fb"})
            .as_object()
            .unwrap()
            .clone();
        assert!(
            build_request("pageProperty", &args)
                .unwrap()
                .path
                .ends_with("/a%2Fb")
        );
        let bad = json!({"id":"00000000-0000-4000-8000-000000000000", "propertyId":"%XX"})
            .as_object()
            .unwrap()
            .clone();
        assert!(build_request("pageProperty", &bad).is_err());
    }
    #[test]
    fn validates_uuid_and_sorts_unknown_arguments() {
        let args = json!({"id":"00000000-0000-4000-8000-000000000000", "z":1, "a":2})
            .as_object()
            .unwrap()
            .clone();
        assert_eq!(
            build_request("page", &args),
            Err(ReadError::InvalidArgument("a".into()))
        );
        let args = json!({"id":"../../secret"}).as_object().unwrap().clone();
        assert!(build_request("page", &args).is_err());
    }
}
