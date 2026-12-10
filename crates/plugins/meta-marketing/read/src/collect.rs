//! Bounded Graph pagination.
use crate::{CollectionBudget, cursor_from_next, transport};
use noko_plugin_meta_core::{ApiVersion, GraphPath, GraphQuery, validate_json};
use tokio_util::sync::CancellationToken;

/// Items accumulated from bounded, validated Graph responses.
#[derive(Debug)]
pub struct Collected {
    pub items: Vec<serde_json::Value>,
    pub pages: usize,
    pub bytes: usize,
}

/// Collect pages while respecting item, page, and byte limits.
pub async fn collect(
    version: &ApiVersion,
    path: &GraphPath,
    query: &GraphQuery,
    token: &str,
    cancel: &CancellationToken,
    mut budget: CollectionBudget,
) -> Result<Collected, &'static str> {
    let mut result = Collected {
        items: Vec::new(),
        pages: 0,
        bytes: 0,
    };
    let mut next: Option<String> = None;
    loop {
        let (status, body) = if let Some(url) = &next {
            transport::get_next(url, version, token, cancel).await?
        } else {
            transport::get_with_query(version, path, query, token, cancel).await?
        };
        if !status.is_success() {
            return Err("provider failure");
        }
        let (items, cursor) = consume_page(&body, version.as_str(), &mut budget)?;
        result.pages += 1;
        result.bytes += body.len();
        result.items.extend(items);
        match cursor {
            Some(url) => next = Some(url),
            None => return Ok(result),
        }
    }
}

pub(crate) fn consume_page(
    body: &[u8],
    version: &str,
    budget: &mut CollectionBudget,
) -> Result<(Vec<serde_json::Value>, Option<String>), &'static str> {
    validate_json(body).map_err(|_| "invalid response")?;
    let page: serde_json::Value = serde_json::from_slice(body).map_err(|_| "invalid response")?;
    let data = page
        .get("data")
        .and_then(serde_json::Value::as_array)
        .ok_or("invalid page")?;
    let next = match page.pointer("/paging/next") {
        None | Some(serde_json::Value::Null) => None,
        Some(value) => {
            let next = value.as_str().ok_or("invalid cursor")?;
            let url = cursor_from_next(next, "graph.facebook.com", version)?;
            GraphQuery::parse(url.query().unwrap_or(""))?;
            Some(url.to_owned().into())
        }
    };
    budget.consume(data.len(), body.len())?;
    Ok((data.clone(), next))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rejects_untrusted_cursor_and_enforces_all_collection_caps() {
        let mut budget = CollectionBudget::new(1, 1, 1024);
        let bad = br#"{"data":[1],"paging":{"next":"https://evil.example/v21.0/2"}}"#;
        assert!(consume_page(bad, "v21.0", &mut budget).is_err());
        assert!(consume_page(br#"{"data":[1,2]}"#, "v21.0", &mut budget).is_err());
        assert!(consume_page(br#"{"data":[1]}"#, "v21.0", &mut budget).is_ok());
        assert!(consume_page(br#"{"data":[]}"#, "v21.0", &mut budget).is_err());
        let mut bytes = CollectionBudget::new(2, 2, 2);
        assert!(consume_page(br#"{"data":[]}"#, "v21.0", &mut bytes).is_err());
    }
    #[test]
    fn rejects_embedded_credential_in_cursor() {
        let mut budget = CollectionBudget::new(1, 2, 1024);
        let data = br#"{"data":[],"paging":{"next":"https://graph.facebook.com/v21.0/2?access_token=secret"}}"#;
        assert!(consume_page(data, "v21.0", &mut budget).is_err());
    }
}
