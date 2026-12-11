/// Rules for confirming a successful deletion response.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum DeletionConfirmation {
    ResponseIdentifier,
    ValidatedRequestIdentifierOnEmptyData,
}

/// Returns a confirmed identifier only when a response or a permitted empty
/// response supplies sufficient evidence. The request identifier must already
/// have been validated before making the request.
pub fn confirmed_identifier<'a>(
    policy: DeletionConfirmation,
    data: &'a [serde_json::Value],
    validated_request_id: &'a str,
) -> Option<&'a str> {
    let response_id = data.iter().find_map(|value| {
        value
            .as_str()
            .or_else(|| value.get("id").and_then(serde_json::Value::as_str))
            .filter(|id| !id.is_empty() && *id == validated_request_id)
    });
    response_id.or_else(|| {
        (data.is_empty()
            && policy == DeletionConfirmation::ValidatedRequestIdentifierOnEmptyData
            && !validated_request_id.is_empty())
        .then_some(validated_request_id)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn response_identifier_must_match_the_request() {
        let response = [serde_json::json!({"id": "other"})];
        assert_eq!(
            confirmed_identifier(
                DeletionConfirmation::ResponseIdentifier,
                &response,
                "requested"
            ),
            None
        );
        let response = [serde_json::json!({"id": "requested"})];
        assert_eq!(
            confirmed_identifier(
                DeletionConfirmation::ResponseIdentifier,
                &response,
                "requested"
            ),
            Some("requested")
        );
    }
    #[test]
    fn only_reviewed_empty_responses_confirm() {
        assert_eq!(
            confirmed_identifier(DeletionConfirmation::ResponseIdentifier, &[], "abc"),
            None
        );
        assert_eq!(
            confirmed_identifier(
                DeletionConfirmation::ValidatedRequestIdentifierOnEmptyData,
                &[],
                "abc"
            ),
            Some("abc")
        );
        assert_eq!(
            confirmed_identifier(
                DeletionConfirmation::ValidatedRequestIdentifierOnEmptyData,
                &[serde_json::json!({})],
                "abc"
            ),
            None
        );
    }
}
