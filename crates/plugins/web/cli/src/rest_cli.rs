//! REST request handling and credential-safe output.

/// A REST request failed or its response could not be safely redacted.
#[derive(Debug, thiserror::Error)]
pub enum RestError {
    #[error("{0}")]
    Input(String),
    #[error(transparent)]
    Redaction(#[from] noko_redact::RedactionFailure),
}
impl From<String> for RestError {
    fn from(error: String) -> Self {
        Self::Input(error)
    }
}
impl From<&str> for RestError {
    fn from(error: &str) -> Self {
        Self::Input(error.to_owned())
    }
}

/// Dispatch one REST request using explicit command arguments.
pub async fn rest(args: &[String]) -> Result<(serde_json::Value, i32), RestError> {
    rest_with_context(
        args,
        noko_plugin_web_core::ssrf::ExecContext::WorkflowPlugin,
    )
    .await
}

/// Dispatch a REST request with an explicitly supplied execution context.
pub async fn rest_with_context(
    args: &[String],
    context: noko_plugin_web_core::ssrf::ExecContext,
) -> Result<(serde_json::Value, i32), RestError> {
    use http::{HeaderMap, HeaderName, HeaderValue, Method};
    use noko_plugin_web_rest::{Auth, apply_auth, dispatch_with_context, exit_code};
    let input = args
        .first()
        .ok_or_else(|| "rest requires a URL".to_owned())?;
    let mut url = url::Url::parse(input).map_err(|_| "invalid URL".to_owned())?;
    let mut method = Method::GET;
    let mut headers = HeaderMap::new();
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    for (_, value) in url.query_pairs() {
        redactor.register_exact_secret(value.as_ref());
    }
    let mut body = Vec::new();
    let mut auth: Option<(String, String)> = None;
    let mut fail = false;
    let mut allow_private = false;
    let mut index = 1;
    while index < args.len() {
        let key = args[index].as_str();
        if key == "--fail-on-http-error" {
            fail = true;
            index += 1;
            continue;
        }
        if key == "--allow-private-network" {
            allow_private = true;
            index += 1;
            continue;
        }
        let value = args
            .get(index + 1)
            .filter(|v| !v.starts_with("--"))
            .ok_or_else(|| "missing option value".to_owned())?;
        match key {
            "--method" => {
                method =
                    Method::from_bytes(value.as_bytes()).map_err(|_| "invalid method".to_owned())?
            }
            "--header" => {
                let (name, value) = value
                    .split_once(':')
                    .ok_or_else(|| "invalid header".to_owned())?;
                let name = HeaderName::from_bytes(name.trim().as_bytes())
                    .map_err(|_| "invalid header".to_owned())?;
                let raw = value.trim();
                redactor.register_exact_secret(raw);
                if let Some((scheme, credential)) = raw.split_once(' ') {
                    let credential = credential.trim();
                    redactor.register_exact_secret(credential);
                    if scheme.eq_ignore_ascii_case("basic") {
                        use base64::Engine as _;
                        if let Ok(decoded) =
                            base64::engine::general_purpose::STANDARD.decode(credential)
                            && let Ok(decoded) = String::from_utf8(decoded)
                        {
                            redactor.register_exact_secret(&decoded);
                            if let Some((user, password)) = decoded.split_once(':') {
                                redactor.register_exact_secret(user);
                                redactor.register_exact_secret(password);
                            }
                        }
                    }
                }
                let value = HeaderValue::from_str(raw).map_err(|_| "invalid header".to_owned())?;
                headers.append(name, value);
            }
            "--query" => {
                let (name, value) = value
                    .split_once('=')
                    .ok_or_else(|| "invalid query".to_owned())?;
                redactor.register_exact_secret(value);
                url.query_pairs_mut().append_pair(name, value);
            }
            "--body" => body = value.as_bytes().to_vec(),
            "--body-file" => {
                body = crate::bounded_io::read_file(value, 16 * 1024 * 1024)
                    .map_err(|_| "cannot read body file".to_owned())?
            }
            "--bearer" | "--basic" | "--api-key" => auth = Some((key.to_owned(), value.clone())),
            _ => return Err("unknown REST option".into()),
        }
        index += 2;
    }
    if let Some((kind, value)) = auth.as_ref() {
        match kind.as_str() {
            "--bearer" => {
                redactor.register_exact_secret(value);
                apply_auth(&mut headers, Auth::Bearer(value))
            }
            "--basic" => {
                let (user, password) = value
                    .split_once(':')
                    .ok_or_else(|| "invalid basic authentication".to_owned())?;
                redactor.register_exact_secret(value);
                redactor.register_exact_secret(user);
                redactor.register_exact_secret(password);
                use base64::Engine as _;
                redactor
                    .register_exact_secret(base64::engine::general_purpose::STANDARD.encode(value));
                apply_auth(&mut headers, Auth::Basic(user, password))
            }
            "--api-key" => {
                let (name, secret) = value
                    .split_once(':')
                    .ok_or_else(|| "invalid API key".to_owned())?;
                let name = HeaderName::from_bytes(name.as_bytes())
                    .map_err(|_| "invalid API key header".to_owned())?;
                redactor.register_exact_secret(secret);
                apply_auth(&mut headers, Auth::ApiKey(&name, secret))
            }
            _ => unreachable!(),
        }
        .map_err(|_| "invalid authentication".to_owned())?;
    }
    let response =
        dispatch_with_context(&url, method, headers, body.into(), context, allow_private)
            .await
            .map_err(|_| "REST request failed".to_owned())?;
    let code = exit_code(response.status(), fail);
    let headers: Vec<_> = response
        .headers()
        .iter()
        .map(|(k, v)| (k.as_str(), v.to_str().unwrap_or("")))
        .collect();
    let body = String::from_utf8_lossy(response.body());
    let body = if serde_json::from_str::<serde_json::Value>(&body).is_ok() {
        redactor.scrub_json_response(&body)?
    } else {
        redactor.scrub_response(&body)?
    };
    let mut output = serde_json::json!({"status": response.status().as_u16(), "headers": headers,
        "body": body});
    output.sort_all_objects();
    let json = serde_json::to_string(&output)
        .map_err(|_| RestError::Input("REST response failed".into()))?;
    let clean = redactor.scrub_json_response(&json)?;
    let output = serde_json::from_str(&clean)
        .map_err(|_| RestError::Input("REST response failed".into()))?;
    Ok((output, code))
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[tokio::test]
    async fn rejects_flag_shaped_option_values_before_dispatch() {
        for option in ["--bearer", "--method", "--header", "--query"] {
            let args = ["https://example.test", option, "--other"].map(str::to_owned);
            assert!(
                matches!(rest(&args).await, Err(RestError::Input(message)) if message == "missing option value")
            );
        }
    }

    async fn request_with_mock(
        options: &[&str],
        body: &str,
        header: &str,
    ) -> Result<(serde_json::Value, i32), RestError> {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let response = format!(
            "HTTP/1.1 200 OK\r\nX-Echo: {header}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        let task = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut request = [0; 4096];
            assert!(stream.read(&mut request).await.unwrap() > 0);
            stream.write_all(response.as_bytes()).await.unwrap();
        });
        let mut args = vec![
            format!("http://{addr}/"),
            "--allow-private-network".to_owned(),
        ];
        args.extend(options.iter().map(|s| (*s).to_owned()));
        let result = rest_with_context(
            &args,
            crate::ExecutionContext::StandaloneCli {
                allow_private: true,
            },
        )
        .await;
        task.await.unwrap();
        result
    }

    #[tokio::test]
    async fn credentials_are_scrubbed_from_response_headers_and_body() {
        for options in [
            vec!["--bearer", "synthetic-secret"],
            vec!["--api-key", "X-Key:synthetic-secret"],
            vec!["--basic", "synthetic-user:synthetic-secret"],
            vec!["--header", "X-Private: synthetic-secret"],
            vec!["--header", "Authorization: Bearer synthetic-secret"],
            vec![
                "--header",
                "Authorization: Basic c3ludGhldGljLXVzZXI6c3ludGhldGljLXNlY3JldA==",
            ],
            vec!["--query", "access_token=synthetic-secret"],
        ] {
            let output = request_with_mock(
                &options,
                "prefix synthetic-secretsynthetic-secret suffix",
                "synthetic-secret",
            )
            .await
            .unwrap()
            .0
            .to_string();
            assert!(!output.contains("synthetic-secret"));
            assert!(output.contains("[REDACTED]"));
        }
    }

    #[tokio::test]
    async fn json_escape_and_unpreservable_scalar_fail_closed() {
        let output = request_with_mock(&["--bearer", "a/b"], r#"{"v":"a\/b"}"#, "safe")
            .await
            .unwrap()
            .0
            .to_string();
        assert!(!output.contains("a/b"));
        assert!(output.contains("[REDACTED]"));
        for secret in ["null", "0", "1"] {
            let result = request_with_mock(&["--bearer", secret], secret, "safe").await;
            assert!(matches!(result, Err(RestError::Redaction(_))), "{secret}");
        }
    }
}
