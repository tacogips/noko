//! Validated list mutation request construction and result projection.

use crate::mutations::MutationRequest;
use noko_plugin_x_core::error::XErrorCode;
use serde_json::{Map, Value, json};
use std::collections::BTreeMap;
use std::time::Duration;

/// A list mutation validated before any provider request.
#[derive(Debug)]
pub struct ListOperation {
    field: String,
    list_id: Option<String>,
    user_id: Option<String>,
    body: Option<Value>,
}

/// Whether the field is supported by this list mutation implementation.
#[must_use]
pub fn supports(field: &str) -> bool {
    matches!(
        field,
        "createList"
            | "updateList"
            | "deleteList"
            | "addListMember"
            | "removeListMember"
            | "followList"
            | "unfollowList"
            | "pinList"
            | "unpinList"
    )
}

/// Check a requested scalar against the operation's result type.
#[must_use]
pub fn selection_allowed(field: &str, selection: &str) -> bool {
    match field {
        "createList" => matches!(selection, "id" | "name" | "description" | "private"),
        "updateList" => matches!(selection, "id" | "updated"),
        "deleteList" => matches!(selection, "id" | "deleted"),
        "addListMember" | "removeListMember" => matches!(selection, "id" | "isMember"),
        "followList" | "unfollowList" => matches!(selection, "id" | "following"),
        "pinList" | "unpinList" => matches!(selection, "id" | "pinned"),
        _ => false,
    }
}

fn take_string(
    args: &mut BTreeMap<String, Value>,
    key: &str,
    required: bool,
) -> Result<Option<String>, XErrorCode> {
    match args.remove(key) {
        Some(Value::String(value)) if !value.trim().is_empty() => Ok(Some(value)),
        None if !required => Ok(None),
        _ => Err(XErrorCode::ValidationError),
    }
}

fn take_id(args: &mut BTreeMap<String, Value>, key: &str) -> Result<String, XErrorCode> {
    let value = take_string(args, key, true)?.ok_or(XErrorCode::ValidationError)?;
    if matches!(value.as_str(), "." | "..") {
        return Err(XErrorCode::ValidationError);
    }
    Ok(value)
}

fn path_component(value: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut encoded = String::new();
    for byte in value.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~') {
            encoded.push(char::from(byte));
        } else {
            encoded.push('%');
            encoded.push(char::from(HEX[usize::from(byte >> 4)]));
            encoded.push(char::from(HEX[usize::from(byte & 15)]));
        }
    }
    encoded
}

impl ListOperation {
    /// Relationship actions require the authenticated account ID.
    #[must_use]
    pub fn is_relationship(&self) -> bool {
        matches!(
            self.field.as_str(),
            "followList" | "unfollowList" | "pinList" | "unpinList"
        )
    }

    /// Validate arguments and construct the exact provider body before I/O.
    pub fn new(field: &str, mut args: BTreeMap<String, Value>) -> Result<Self, XErrorCode> {
        if !supports(field) {
            return Err(XErrorCode::ValidationError);
        }
        let list_id = if field == "createList" {
            None
        } else {
            Some(take_id(&mut args, "listId")?)
        };
        let user_id = if matches!(field, "addListMember" | "removeListMember") {
            Some(take_id(&mut args, "userId")?)
        } else {
            None
        };
        let body = if matches!(field, "createList" | "updateList") {
            let mut body = Map::new();
            if let Some(name) = take_string(&mut args, "name", field == "createList")? {
                body.insert("name".into(), Value::String(name));
            }
            if let Some(description) = take_string(&mut args, "description", false)? {
                body.insert("description".into(), Value::String(description));
            }
            match args.remove("private") {
                Some(Value::Bool(value)) => {
                    body.insert("private".into(), Value::Bool(value));
                }
                None if field == "createList" => {
                    body.insert("private".into(), Value::Bool(false));
                }
                None => {}
                _ => return Err(XErrorCode::ValidationError),
            }
            if field == "updateList" && body.is_empty() {
                return Err(XErrorCode::ValidationError);
            }
            Some(Value::Object(body))
        } else if field == "addListMember" {
            Some(json!({"user_id": user_id.as_deref().ok_or(XErrorCode::ValidationError)?}))
        } else {
            None
        };
        if !args.is_empty() {
            return Err(XErrorCode::ValidationError);
        }
        Ok(Self {
            field: field.to_owned(),
            list_id,
            user_id,
            body,
        })
    }

    /// Construct the single provider request for this operation.
    pub fn request(&self) -> Result<MutationRequest, XErrorCode> {
        let id = path_component(self.list_id.as_deref().unwrap_or_default());
        let (method, path) = match self.field.as_str() {
            "createList" => ("POST", "/2/lists".into()),
            "updateList" => ("PUT", format!("/2/lists/{id}")),
            "deleteList" => ("DELETE", format!("/2/lists/{id}")),
            "addListMember" => ("POST", format!("/2/lists/{id}/members")),
            "removeListMember" => (
                "DELETE",
                format!(
                    "/2/lists/{id}/members/{}",
                    path_component(self.user_id.as_deref().ok_or(XErrorCode::InternalError)?)
                ),
            ),
            _ => return Err(XErrorCode::InternalError),
        };
        Ok(MutationRequest {
            method,
            path,
            body: self.body.clone(),
        })
    }

    fn relationship_request(&self, user_id: &str) -> Result<MutationRequest, XErrorCode> {
        if user_id.is_empty() || !user_id.bytes().all(|b| b.is_ascii_digit()) {
            return Err(XErrorCode::ValidationError);
        }
        let id = self.list_id.as_deref().ok_or(XErrorCode::InternalError)?;
        let (suffix, adding) = match self.field.as_str() {
            "followList" => ("followed_lists", true),
            "unfollowList" => ("followed_lists", false),
            "pinList" => ("pinned_lists", true),
            "unpinList" => ("pinned_lists", false),
            _ => return Err(XErrorCode::InternalError),
        };
        let path = format!("/2/users/{user_id}/{suffix}");
        Ok(if adding {
            MutationRequest {
                method: "POST",
                path,
                body: Some(json!({"list_id": id})),
            }
        } else {
            MutationRequest {
                method: "DELETE",
                path: format!("{path}/{}", path_component(id)),
                body: None,
            }
        })
    }

    /// Resolve the acting user and issue exactly one relationship write.
    pub async fn execute_relationship(
        &self,
        base_url: &str,
        token: &str,
        timeout: Duration,
    ) -> Result<Value, XErrorCode> {
        if !self.is_relationship() || timeout.is_zero() || token.is_empty() {
            return Err(XErrorCode::ValidationError);
        }
        let operation = async {
            let user_id = crate::social::resolve_user(base_url, token, timeout).await?;
            let response = crate::runtime::execute_request(
                self.relationship_request(&user_id)?,
                base_url,
                token,
                timeout,
            )
            .await?;
            self.project(&response)
        };
        tokio::time::timeout(timeout, operation)
            .await
            .map_err(|_| XErrorCode::NetworkFailure)?
    }

    /// Project a successful provider response into the gateway result shape.
    pub fn project(&self, response: &Value) -> Result<Value, XErrorCode> {
        let empty = Map::new();
        let data = response
            .get("data")
            .and_then(Value::as_object)
            .or_else(|| self.is_relationship().then_some(&empty))
            .ok_or(XErrorCode::UpstreamFailure)?;
        if self.field == "createList" {
            let id = data
                .get("id")
                .and_then(Value::as_str)
                .ok_or(XErrorCode::UpstreamFailure)?;
            let name = data
                .get("name")
                .and_then(Value::as_str)
                .ok_or(XErrorCode::UpstreamFailure)?;
            let mut result = Map::new();
            result.insert("id".into(), json!(id));
            result.insert("name".into(), json!(name));
            for (key, valid) in [
                (
                    "description",
                    data.get("description")
                        .is_none_or(|v| v.is_string() || v.is_null()),
                ),
                (
                    "private",
                    data.get("private")
                        .is_none_or(|v| v.is_boolean() || v.is_null()),
                ),
            ] {
                if !valid {
                    return Err(XErrorCode::UpstreamFailure);
                }
                result.insert(key.into(), data.get(key).cloned().unwrap_or(Value::Null));
            }
            return Ok(Value::Object(result));
        }
        let (output_key, provider_key, id) = match self.field.as_str() {
            "updateList" => ("updated", "updated", self.list_id.as_deref()),
            "deleteList" => ("deleted", "deleted", self.list_id.as_deref()),
            "addListMember" | "removeListMember" => {
                ("isMember", "is_member", self.user_id.as_deref())
            }
            "followList" | "unfollowList" => ("following", "following", self.list_id.as_deref()),
            "pinList" | "unpinList" => ("pinned", "pinned", self.list_id.as_deref()),
            _ => return Err(XErrorCode::InternalError),
        };
        let result = match data.get(provider_key) {
            Some(value) => value.as_bool().ok_or(XErrorCode::UpstreamFailure)?,
            None if self.is_relationship() => {
                matches!(self.field.as_str(), "followList" | "pinList")
            }
            None => return Err(XErrorCode::UpstreamFailure),
        };
        let id = if self.is_relationship() {
            match data.get("id") {
                Some(value) => value.as_str().ok_or(XErrorCode::UpstreamFailure)?,
                None => id.ok_or(XErrorCode::InternalError)?,
            }
        } else {
            id.ok_or(XErrorCode::InternalError)?
        };
        Ok(json!({"id": id, (output_key): result}))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn list_relationship_requests_and_projection() {
        for (field, method, path, flag, default) in [
            (
                "followList",
                "POST",
                "/2/users/9/followed_lists",
                "following",
                true,
            ),
            (
                "unfollowList",
                "DELETE",
                "/2/users/9/followed_lists/42",
                "following",
                false,
            ),
            ("pinList", "POST", "/2/users/9/pinned_lists", "pinned", true),
            (
                "unpinList",
                "DELETE",
                "/2/users/9/pinned_lists/42",
                "pinned",
                false,
            ),
        ] {
            let op = ListOperation::new(field, BTreeMap::from([("listId".into(), json!("42"))]))
                .unwrap();
            assert!(op.is_relationship());
            let req = op.relationship_request("9").unwrap();
            assert_eq!((req.method, req.path.as_str()), (method, path));
            assert_eq!(
                req.body,
                if method == "POST" {
                    Some(json!({"list_id":"42"}))
                } else {
                    None
                }
            );
            assert_eq!(
                op.project(&json!({"data":{}})).unwrap(),
                json!({"id":"42", (flag):default})
            );
            assert_eq!(
                op.project(&json!({})).unwrap(),
                json!({"id":"42", (flag):default})
            );
            assert_eq!(
                op.project(&json!({"data":{"id":"88"}})).unwrap()["id"],
                "88"
            );
            assert_eq!(
                op.project(&json!({"data":{(flag):!default}})).unwrap()[flag],
                !default
            );
            assert!(op.project(&json!({"data":{(flag):"invalid"}})).is_err());
            assert!(op.relationship_request("../9").is_err());
        }
    }

    #[test]
    fn builds_and_projects_list_requests() {
        let args = BTreeMap::from([
            ("name".into(), json!("news")),
            ("private".into(), json!(true)),
        ]);
        let op = ListOperation::new("createList", args).unwrap();
        let req = op.request().unwrap();
        assert_eq!(req.method, "POST");
        assert_eq!(req.path, "/2/lists");
        assert_eq!(req.body.unwrap(), json!({"name":"news", "private":true}));
        assert_eq!(
            op.project(&json!({"data":{"id":"1", "name":"news"}}))
                .unwrap()["description"],
            Value::Null
        );
        let args = BTreeMap::from([
            ("listId".into(), json!("42")),
            ("userId".into(), json!("9")),
        ]);
        let op = ListOperation::new("removeListMember", args).unwrap();
        assert_eq!(op.request().unwrap().path, "/2/lists/42/members/9");
        assert_eq!(
            op.project(&json!({"data":{"is_member":false}})).unwrap(),
            json!({"id":"9", "isMember":false})
        );
    }

    #[test]
    fn rejects_invalid_arguments_before_request() {
        assert!(
            ListOperation::new(
                "deleteList",
                BTreeMap::from([("listId".into(), json!(".."))])
            )
            .is_err()
        );
        assert!(
            ListOperation::new(
                "createList",
                BTreeMap::from([
                    ("name".into(), json!("n")),
                    ("private".into(), json!("true"))
                ])
            )
            .is_err()
        );
        assert!(
            ListOperation::new(
                "updateList",
                BTreeMap::from([("listId".into(), json!("1"))])
            )
            .is_err()
        );
    }

    #[test]
    fn encodes_list_and_member_ids_only_in_paths() {
        let args = BTreeMap::from([
            ("listId".into(), json!("../a?b")),
            ("userId".into(), json!("u/1")),
        ]);
        let remove = ListOperation::new("removeListMember", args.clone()).unwrap();
        assert_eq!(
            remove.request().unwrap().path,
            "/2/lists/..%2Fa%3Fb/members/u%2F1"
        );
        let add = ListOperation::new("addListMember", args).unwrap();
        assert_eq!(add.request().unwrap().body, Some(json!({"user_id":"u/1"})));
        let unfollow = ListOperation::new(
            "unfollowList",
            BTreeMap::from([("listId".into(), json!("a/b"))]),
        )
        .unwrap();
        assert_eq!(
            unfollow.relationship_request("9").unwrap().path,
            "/2/users/9/followed_lists/a%2Fb"
        );
        let follow = ListOperation::new(
            "followList",
            BTreeMap::from([("listId".into(), json!("a/b"))]),
        )
        .unwrap();
        assert_eq!(
            follow.relationship_request("9").unwrap().body,
            Some(json!({"list_id":"a/b"}))
        );
    }
}
