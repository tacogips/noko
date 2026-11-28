use std::collections::BTreeMap;

/// Map a validated location to its Document AI HTTPS host.
pub fn host_for_location(location: &str) -> Result<String, &'static str> {
    if location.is_empty()
        || location.starts_with('-')
        || location.ends_with('-')
        || !location
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    {
        return Err("invalid location");
    }
    Ok(if location == "global" {
        "documentai.googleapis.com".to_owned()
    } else {
        format!("{location}-documentai.googleapis.com")
    })
}

fn encode(value: &str, reserved: bool) -> Result<String, &'static str> {
    if value.is_empty() || value.split('/').any(|part| part == "." || part == "..") {
        return Err("invalid path parameter");
    }
    let mut out = String::new();
    for b in value.bytes() {
        if b.is_ascii_alphanumeric()
            || matches!(b, b'-' | b'_' | b'.' | b'~')
            || (reserved && b == b'/')
        {
            out.push(char::from(b));
        } else {
            use std::fmt::Write;
            write!(out, "%{b:02X}").map_err(|_| "invalid path parameter")?;
        }
    }
    Ok(out)
}

/// Expand discovery path variables, rejecting conflicting location segments.
pub fn expand_path(
    template: &str,
    params: &BTreeMap<String, String>,
    location: &str,
) -> Result<String, &'static str> {
    host_for_location(location)?;
    let mut output = String::new();
    let mut rest = template;
    while let Some(start) = rest.find('{') {
        output.push_str(&rest[..start]);
        let tail = &rest[start + 1..];
        let end = tail.find('}').ok_or("invalid path template")?;
        let variable = &tail[..end];
        let (reserved, key) = variable
            .strip_prefix('+')
            .map_or((false, variable), |v| (true, v));
        let value = params.get(key).ok_or("missing path parameter")?;
        let parts: Vec<_> = value.split('/').collect();
        for pair in parts.windows(2) {
            if pair[0] == "locations" && pair[1] != location {
                return Err("resource location does not match location");
            }
        }
        output.push_str(&encode(value, reserved)?);
        rest = &tail[end + 1..];
    }
    if rest.contains('}') {
        return Err("invalid path template");
    }
    output.push_str(rest);
    let parts: Vec<_> = output.split('/').collect();
    for pair in parts.windows(2) {
        if pair[0] == "locations" && pair[1].split(':').next() != Some(location) {
            return Err("resource location does not match location");
        }
    }
    Ok(output)
}

/// A single-attempt HTTP client that refuses redirects.
pub struct OcrTransport(noko_httpx::HttpxClient);

impl Default for OcrTransport {
    fn default() -> Self {
        Self(noko_httpx::HttpxClient::new(noko_httpx::ClientOptions {
            redirect: noko_httpx::RedirectPolicy::RefuseRedirects,
            ..Default::default()
        }))
    }
}

impl OcrTransport {
    /// Send one request to a Document AI HTTPS endpoint without exposing credentials in errors.
    pub async fn send(
        &self,
        method: &str,
        url: &str,
        bearer: &str,
        body: &[u8],
        cancel: &tokio_util::sync::CancellationToken,
    ) -> Result<(u16, Vec<u8>), &'static str> {
        let parsed = url::Url::parse(url).map_err(|_| "invalid Document AI URL")?;
        let host = parsed.host_str().ok_or("invalid Document AI URL")?;
        let location = if host == "documentai.googleapis.com" {
            "global"
        } else {
            host.strip_suffix("-documentai.googleapis.com")
                .ok_or("invalid Document AI host")?
        };
        if parsed.scheme() != "https"
            || !parsed.username().is_empty()
            || parsed.password().is_some()
            || parsed.port().is_some()
            || parsed.fragment().is_some()
            || host_for_location(location).is_err()
        {
            return Err("invalid Document AI URL");
        }
        let request = http::Request::builder()
            .method(method)
            .uri(url)
            .header(http::header::AUTHORIZATION, format!("Bearer {bearer}"))
            .header(http::header::CONTENT_TYPE, "application/json")
            .body(bytes::Bytes::copy_from_slice(body))
            .map_err(|_| "invalid Document AI request")?;
        let (status, response) = self
            .execute(request, cancel)
            .await
            .map_err(|_| "Document AI transport failure")?;
        Ok((status.as_u16(), response))
    }

    /// Send a request once and bound the received body.
    pub async fn execute(
        &self,
        request: http::Request<bytes::Bytes>,
        cancel: &tokio_util::sync::CancellationToken,
    ) -> Result<(http::StatusCode, Vec<u8>), noko_httpx::HttpxError> {
        use noko_httpx::HttpDoer;
        let response = self.0.execute(request, cancel).await?;
        let status = response.status();
        let body = noko_httpx::read_body(response, 64 * 1024 * 1024).await?;
        Ok((status, body))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn location_and_expansion_are_checked() {
        assert_eq!(
            host_for_location("global"),
            Ok("documentai.googleapis.com".into())
        );
        assert_eq!(
            host_for_location("us"),
            Ok("us-documentai.googleapis.com".into())
        );
        assert!(host_for_location("us.example").is_err());
        let params =
            BTreeMap::from([("name".into(), "projects/p/locations/us/processors/x".into())]);
        assert_eq!(
            expand_path("v1/{+name}:process", &params, "us"),
            Ok("v1/projects/p/locations/us/processors/x:process".into())
        );
        assert!(expand_path("v1/{+name}", &params, "eu").is_err());
        assert!(expand_path("v1/{+missing}", &params, "us").is_err());
        let other = BTreeMap::from([("location".into(), "eu".into())]);
        assert!(expand_path("v1/locations/{location}", &other, "us").is_err());
    }
}
