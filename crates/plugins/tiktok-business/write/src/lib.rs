#![forbid(unsafe_code)]

use noko_plugin_tiktok_core::error::TikTokError;
use serde_json::{Value, json};

/// Authorization configuration for a write invocation.
pub struct WritePolicy<'a> {
    pub capability: bool,
    pub operations: &'a [String],
    pub advertisers: &'a [String],
}
pub struct StatusUpdate<'a> {
    pub operation: &'a str,
    pub advertiser: &'a str,
    pub resource_id: &'a str,
    pub resource_family: &'a str,
    pub status: &'a str,
    pub confirm_status: Option<&'a str>,
}
/// Apply all authorization checks before credential resolution or dispatch.
pub fn prepare_update(
    policy: &WritePolicy<'_>,
    request: &StatusUpdate<'_>,
) -> Result<(&'static str, Value), TikTokError> {
    let denied = || TikTokError::UnauthorizedOperation("write not authorized".into());
    if !policy.capability {
        return Err(denied());
    }
    if !matches!(
        request.operation,
        "campaigns.status.update" | "adgroups.status.update" | "ads.status.update"
    ) || !policy.operations.iter().any(|op| op == request.operation)
    {
        return Err(denied());
    }
    if !policy.advertisers.iter().any(|id| id == request.advertiser) {
        return Err(denied());
    }
    if request.resource_family != "MANUAL" {
        return Err(denied());
    }
    if !matches!(request.status, "ENABLE" | "DISABLE")
        || request.resource_id.len() > 64
        || !request
            .resource_id
            .bytes()
            .next()
            .is_some_and(|b| (b'1'..=b'9').contains(&b))
        || !request.resource_id.bytes().all(|b| b.is_ascii_digit())
        || request.confirm_status != Some(request.status)
        || request.resource_id.is_empty()
        || request.advertiser.is_empty()
    {
        return Err(TikTokError::InvalidArgument(
            "status confirmation and one resource are required".into(),
        ));
    }
    let (path, id_key) = match request.operation {
        "campaigns.status.update" => ("campaign/status/update/", "campaign_ids"),
        "adgroups.status.update" => ("adgroup/status/update/", "adgroup_ids"),
        "ads.status.update" => ("ad/status/update/", "ad_ids"),
        _ => return Err(denied()),
    };
    let mut payload =
        json!({"advertiser_id": request.advertiser, "operation_status": request.status});
    payload[id_key] = json!([request.resource_id]);
    if request.operation == "adgroups.status.update" {
        payload["allow_partial_success"] = json!(false);
    }
    Ok((path, payload))
}
#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    proptest! {
        #[test]
        fn confirm_and_family_gates_fail_closed(status in ".{0,32}", confirmation in proptest::option::of(".{0,32}"), family in ".{0,32}") {
            let operations = vec!["ads.status.update".to_string()];
            let advertisers = vec!["123".to_string()];
            let policy = WritePolicy { capability: true, operations: &operations, advertisers: &advertisers };
            let request = StatusUpdate { operation: "ads.status.update", advertiser: "123", resource_id: "456", resource_family: "MANUAL", status: &status, confirm_status: confirmation.as_deref() };
            if confirmation.as_deref() != Some(status.as_str()) {
                prop_assert!(prepare_update(&policy, &request).is_err());
            }
            let family_request = StatusUpdate { resource_family: &family, status: "ENABLE", confirm_status: Some("ENABLE"), ..request };
            if family != "MANUAL" {
                prop_assert!(prepare_update(&policy, &family_request).is_err());
            }
        }
    }

    #[test]
    fn authorization_and_resource_payloads() {
        let operations = vec![
            "campaigns.status.update".to_owned(),
            "ads.status.update".to_owned(),
        ];
        let advertisers = vec!["123".to_owned()];
        let mut policy = WritePolicy {
            capability: true,
            operations: &operations,
            advertisers: &advertisers,
        };
        let mut request = StatusUpdate {
            operation: "campaigns.status.update",
            advertiser: "123",
            resource_id: "456",
            resource_family: "MANUAL",
            status: "ENABLE",
            confirm_status: Some("ENABLE"),
        };
        let (path, payload) = prepare_update(&policy, &request).unwrap();
        assert_eq!(path, "campaign/status/update/");
        assert_eq!(payload["campaign_ids"], json!(["456"]));
        request.operation = "ads.status.update";
        let (path, payload) = prepare_update(&policy, &request).unwrap();
        assert_eq!(path, "ad/status/update/");
        assert_eq!(payload["ad_ids"], json!(["456"]));
        policy.capability = false;
        assert!(matches!(
            prepare_update(&policy, &request),
            Err(TikTokError::UnauthorizedOperation(_))
        ));
        policy.capability = true;
        request.operation = "adgroups.status.update";
        assert!(matches!(
            prepare_update(&policy, &request),
            Err(TikTokError::UnauthorizedOperation(_))
        ));
        request.operation = "ads.status.update";
        request.advertiser = "999";
        assert!(matches!(
            prepare_update(&policy, &request),
            Err(TikTokError::UnauthorizedOperation(_))
        ));
    }
    #[test]
    fn confirms_status_and_disallows_partial_success() {
        let operations = vec!["adgroups.status.update".to_string()];
        let advertisers = vec!["advertiser".to_string()];
        let policy = WritePolicy {
            capability: true,
            operations: &operations,
            advertisers: &advertisers,
        };
        let mut request = StatusUpdate {
            operation: &operations[0],
            advertiser: &advertisers[0],
            resource_id: "123",
            resource_family: "MANUAL",
            status: "ENABLE",
            confirm_status: None,
        };
        assert!(prepare_update(&policy, &request).is_err());
        request.confirm_status = Some("DISABLE");
        assert!(prepare_update(&policy, &request).is_err());
        request.confirm_status = Some("ENABLE");
        assert_eq!(
            prepare_update(&policy, &request).unwrap().1["allow_partial_success"],
            false
        );
        request.resource_family = "AUTOMATIC";
        assert!(prepare_update(&policy, &request).is_err());
    }
}
