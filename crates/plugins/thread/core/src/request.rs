//! Construction of requests pinned to the Threads API origin.
use crate::{InvalidInput, PageQuery};
use bytes::Bytes;
use http::{Method, Request};

/// Build an authenticated API request, validating the path and page before dispatch.
pub fn authenticated(
    method: Method,
    path: &str,
    query: &[(&str, &str)],
    form: &[(&str, &str)],
    access_token: &str,
    page: &PageQuery,
) -> Result<Request<Bytes>, InvalidInput> {
    page.validate()?;
    if access_token.is_empty()
        || path.is_empty()
        || path.starts_with('/')
        || path.contains(['?', '#', '\\'])
        || path
            .split('/')
            .any(|s| s.is_empty() || s == "." || s == "..")
    {
        return Err(InvalidInput);
    }
    let mut url = url::Url::parse("https://graph.threads.com/v1.0/")
        .map_err(|_| InvalidInput)?
        .join(path)
        .map_err(|_| InvalidInput)?;
    if url.scheme() != "https"
        || url.host_str() != Some("graph.threads.com")
        || !url.path().starts_with("/v1.0/")
    {
        return Err(InvalidInput);
    }
    {
        let mut pairs = url.query_pairs_mut();
        for (key, value) in query {
            pairs.append_pair(key, value);
        }
        if let Some(before) = &page.before {
            pairs.append_pair("before", before);
        }
        if let Some(after) = &page.after {
            pairs.append_pair("after", after);
        }
        if let Some(limit) = page.limit {
            pairs.append_pair("limit", &limit.to_string());
        }
        pairs.append_pair("access_token", access_token);
    }
    let body = form_urlencoded::Serializer::new(String::new())
        .extend_pairs(form.iter().copied())
        .finish();
    Request::builder()
        .method(method)
        .uri(url.as_str())
        .header(
            http::header::CONTENT_TYPE,
            "application/x-www-form-urlencoded",
        )
        .body(Bytes::from(body))
        .map_err(|_| InvalidInput)
}

/// Build a request for a token exchange or another unauthenticated API endpoint.
pub fn unauthenticated(
    method: Method,
    path: &str,
    versioned: bool,
    query: &[(&str, &str)],
    form: &[(&str, &str)],
) -> Result<Request<Bytes>, InvalidInput> {
    if path.is_empty()
        || path.starts_with('/')
        || path.contains(['?', '#', '\\'])
        || path
            .split('/')
            .any(|s| s.is_empty() || s == "." || s == "..")
    {
        return Err(InvalidInput);
    }
    let base = if versioned {
        "https://graph.threads.com/v1.0/"
    } else {
        "https://graph.threads.com/"
    };
    let mut url = url::Url::parse(base)
        .map_err(|_| InvalidInput)?
        .join(path)
        .map_err(|_| InvalidInput)?;
    if url.scheme() != "https"
        || url.host_str() != Some("graph.threads.com")
        || (versioned && !url.path().starts_with("/v1.0/"))
    {
        return Err(InvalidInput);
    }
    url.query_pairs_mut().extend_pairs(query.iter().copied());
    let body = form_urlencoded::Serializer::new(String::new())
        .extend_pairs(form.iter().copied())
        .finish();
    Request::builder()
        .method(method)
        .uri(url.as_str())
        .header(
            http::header::CONTENT_TYPE,
            "application/x-www-form-urlencoded",
        )
        .body(Bytes::from(body))
        .map_err(|_| InvalidInput)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rejects_escape_and_invalid_pagination_before_dispatch() {
        for path in [
            "../debug",
            "https://example.test/x",
            "/me",
            "a/../b",
            "me?x=y",
        ] {
            assert!(
                authenticated(Method::GET, path, &[], &[], "secret", &PageQuery::default())
                    .is_err()
            );
        }
        assert!(
            authenticated(
                Method::GET,
                "me",
                &[],
                &[],
                "secret",
                &PageQuery {
                    limit: Some(101),
                    ..Default::default()
                }
            )
            .is_err()
        );
        let request = authenticated(
            Method::POST,
            "me/threads",
            &[],
            &[("text", "a & b")],
            "secret",
            &PageQuery::default(),
        )
        .unwrap();
        assert_eq!(request.body().as_ref(), b"text=a+%26+b");
        assert!(request.uri().to_string().contains("access_token=secret"));
    }
}
