//! Poll Service Usage mutations without following provider-supplied URLs.
use std::{future::Future, time::Duration};

use noko_clock::Clock;
#[cfg(any(test, feature = "formal-hooks"))]
use noko_plugin_gservice_core::poll::PollError;
use noko_plugin_gservice_core::poll::poll_operation;
use serde_json::Value;

pub(super) fn is_service_mutation(request: &http::Request<bytes::Bytes>) -> bool {
    let uri = request.uri();
    request.method() == http::Method::POST
        && uri.scheme_str() == Some("https")
        && uri
            .authority()
            .is_some_and(|a| a.as_str() == "serviceusage.googleapis.com")
        && uri.path().starts_with("/v1/projects/")
        && [":enable", ":disable", ":batchEnable"]
            .iter()
            .any(|suffix| uri.path().ends_with(suffix))
}

fn operation(value: &Value) -> Result<Option<String>, &'static str> {
    if value.get("done").and_then(Value::as_bool) == Some(true) {
        if value.get("error").is_some_and(|v| !v.is_null()) {
            return Err("Service operation failed");
        }
        return Ok(None);
    }
    let name = value
        .get("name")
        .and_then(Value::as_str)
        .ok_or("Invalid service operation")?;
    if name.is_empty()
        || !name.split('/').any(|part| part == "operations")
        || name.split('/').any(|part| {
            part.is_empty()
                || part == "."
                || part == ".."
                || !part
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"-_.~".contains(&b))
        })
    {
        return Err("Invalid service operation");
    }
    Ok(Some(name.to_owned()))
}

#[cfg(any(test, feature = "formal-hooks"))]
pub(super) async fn finish_with<F, Fut>(
    initial: &str,
    token: &str,
    clock: &dyn Clock,
    mut send: F,
) -> Result<String, &'static str>
where
    F: FnMut(http::Request<bytes::Bytes>) -> Fut,
    Fut: Future<Output = Result<String, &'static str>>,
{
    let value: Value = serde_json::from_str(initial).map_err(|_| "Invalid provider response")?;
    let Some(name) = operation(&value)? else {
        return Ok(initial.to_owned());
    };
    let url = format!("https://serviceusage.googleapis.com/v1/{name}");
    let deadline = clock.now() + chrono::TimeDelta::minutes(5);
    poll_operation(clock, deadline, Duration::from_secs(2), || {
        let url = &url;
        let name = &name;
        let request = http::Request::get(url)
            .header(http::header::AUTHORIZATION, format!("Bearer {token}"))
            .body(bytes::Bytes::new())
            .map_err(|_| "Invalid service operation")
            .map(&mut send);
        async move {
            let response = request?.await?;
            let value: Value =
                serde_json::from_str(&response).map_err(|_| "Invalid provider response")?;
            match operation(&value)? {
                None => Ok(Some(response)),
                Some(next) if next == *name => Ok(None),
                Some(_) => Err("Invalid service operation"),
            }
        }
    })
    .await
    .map_err(|error| match error {
        PollError::Get(error) => error,
        PollError::DeadlineExceeded => "Service operation timed out",
        PollError::InvalidInterval => "Invalid service operation",
    })
}

/// Poll an accepted mutation while fencing operation names to its project.
pub(super) async fn finish_for_project<F, Fut>(
    initial: &str,
    token: &str,
    project: &str,
    clock: &dyn Clock,
    mut send: F,
) -> Result<String, String>
where
    F: FnMut(http::Request<bytes::Bytes>) -> Fut,
    Fut: Future<Output = Result<String, &'static str>>,
{
    let unknown = |name: Option<&str>| {
        let mut result = serde_json::json!({"error_class": "outcome_unknown"});
        if let Some(name) = name {
            result["operation_name"] = name.into();
        }
        result.to_string()
    };
    let value: Value = serde_json::from_str(initial).map_err(|_| unknown(None))?;
    let supplied_name = value.get("name").and_then(Value::as_str);
    let Some(name) = operation(&value).map_err(|_| unknown(supplied_name))? else {
        return Ok(initial.to_owned());
    };
    let mut segments = name.split('/');
    if project.is_empty()
        || project.contains('/')
        || segments.next() != Some("projects")
        || segments.next() != Some(project)
        || segments.next().is_none()
    {
        return Err(unknown(Some(&name)));
    }
    let url = format!("https://serviceusage.googleapis.com/v1/{name}");
    let deadline = clock.now() + chrono::TimeDelta::minutes(5);
    let result = poll_operation(clock, deadline, Duration::from_secs(2), || {
        let request = http::Request::get(&url)
            .header(http::header::AUTHORIZATION, format!("Bearer {token}"))
            .body(bytes::Bytes::new())
            .map_err(|_| "Invalid service operation")
            .map(&mut send);
        let name = &name;
        async move {
            let response = request?.await?;
            let value: Value =
                serde_json::from_str(&response).map_err(|_| "Invalid provider response")?;
            match operation(&value)? {
                None => Ok(Some(response)),
                Some(next) if next == *name => Ok(None),
                Some(_) => Err("Invalid service operation"),
            }
        }
    })
    .await;
    result.map_err(|_| {
        serde_json::json!({"error_class":"outcome_unknown", "operation_name": name}).to_string()
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[tokio::test]
    async fn polls_with_get_using_injected_transport() {
        use std::sync::{Arc, Mutex};
        let requests = Arc::new(Mutex::new(Vec::new()));
        let seen = Arc::clone(&requests);
        let clock = noko_clock::FakeClock::new(chrono::Utc::now());
        let response = finish_with(
            r#"{"name":"operations/synthetic"}"#,
            "synthetic-token",
            &clock,
            move |request| {
                seen.lock()
                    .unwrap()
                    .push((request.method().clone(), request.uri().to_string()));
                async { Ok(r#"{"done":true,"response":{}}"#.to_owned()) }
            },
        )
        .await
        .unwrap();
        assert!(response.contains(r#""done":true"#));
        assert_eq!(
            *requests.lock().unwrap(),
            vec![(
                http::Method::GET,
                "https://serviceusage.googleapis.com/v1/operations/synthetic".to_owned()
            )]
        );
        assert!(!response.contains("synthetic-token"));
    }

    #[tokio::test]
    async fn fences_cross_project_and_preserves_failed_poll_operation() {
        let clock = noko_clock::FakeClock::new(chrono::Utc::now());
        let invalid = finish_for_project(
            r#"{"name":"projects/other/operations/op"}"#,
            "token",
            "mine",
            &clock,
            |_| async { panic!("must not dispatch") },
        )
        .await;
        let invalid: Value = serde_json::from_str(&invalid.unwrap_err()).unwrap();
        assert_eq!(invalid["error_class"], "outcome_unknown");
        assert_eq!(invalid["operation_name"], "projects/other/operations/op");
        for initial in ["not json", r#"{"name":"bad"}"#] {
            let error = finish_for_project(initial, "token", "mine", &clock, |_| async {
                panic!("must not dispatch")
            })
            .await
            .unwrap_err();
            let value: Value = serde_json::from_str(&error).unwrap();
            assert_eq!(value["error_class"], "outcome_unknown");
            if initial.contains("name") {
                assert_eq!(value["operation_name"], "bad");
            } else {
                assert!(value.get("operation_name").is_none());
            }
        }
        let failed = finish_for_project(
            r#"{"name":"projects/mine/operations/op"}"#,
            "token",
            "mine",
            &clock,
            |_| async { Err("poll failed") },
        )
        .await
        .unwrap_err();
        let value: Value = serde_json::from_str(&failed).unwrap();
        assert_eq!(value["error_class"], "outcome_unknown");
        assert_eq!(value["operation_name"], "projects/mine/operations/op");
    }

    #[tokio::test]
    async fn operation_project_fence_rejects_invalid_names_before_dispatch() {
        let clock = noko_clock::FakeClock::new(chrono::Utc::now());
        for (project, name) in [
            ("mine", "projects/other/operations/op"),
            ("mine", "projects/mine-extra/operations/op"),
            ("mine", "projects/mine/../other/operations/op"),
            ("mine", "projects/mine/%2e%2e/operations/op"),
            ("mine/other", "projects/mine/other/operations/op"),
            ("", "projects//operations/op"),
            ("mine", "operations/op"),
        ] {
            let initial = json!({"name": name}).to_string();
            let error = finish_for_project(&initial, "token", project, &clock, |_| async {
                panic!("invalid operation must not dispatch")
            })
            .await
            .unwrap_err();
            let error: Value = serde_json::from_str(&error).unwrap();
            assert_eq!(error["error_class"], "outcome_unknown", "{name}");
        }
    }

    #[test]
    fn validates_operation_names_and_completion() {
        assert_eq!(
            operation(&json!({"name":"operations/test-123"})),
            Ok(Some("operations/test-123".into()))
        );
        assert_eq!(operation(&json!({"done":true})), Ok(None));
        assert!(operation(&json!({"done":true,"error":{"message":"secret"}})).is_err());
        assert!(operation(&json!({"name":"operations/../evil"})).is_err());
        assert!(operation(&json!({"name":"https://evil/operations/x"})).is_err());
    }
}
