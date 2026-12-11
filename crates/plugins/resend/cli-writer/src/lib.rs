#![forbid(unsafe_code)]

use noko_plugin_resend_core::transport::Network;

/// Execute commands permitted by this tier.
pub async fn run(
    args: &[String],
    env: &std::collections::BTreeMap<String, String>,
) -> noko_plugin_resend_cli::Output {
    run_on(Network::Public, args, env).await
}

async fn run_on(
    network: Network,
    args: &[String],
    env: &std::collections::BTreeMap<String, String>,
) -> noko_plugin_resend_cli::Output {
    let operations = noko_plugin_resend_read::operations()
        .into_iter()
        .chain(noko_plugin_resend_write::operations())
        .map(|op| noko_plugin_resend_cli::Operation {
            name: op.name,
            method: op.method,
            path: op.path,
        })
        .collect::<Vec<_>>();
    let mut args = args.to_vec();
    let mut upload = None;
    if args.starts_with(&["contacts".into(), "imports".into(), "create".into()]) {
        if let Some(index) = args.iter().position(|arg| arg == "--csv") {
            if index + 1 >= args.len() {
                return error("Missing CSV path");
            }
            let path = args.remove(index + 1);
            args.remove(index);
            let Ok(csv) = read_csv(&path) else {
                return error("Unable to read CSV file");
            };
            let mut fields = Vec::new();
            for (flag, field) in [
                ("--column-map", "column_map"),
                ("--on-conflict", "on_conflict"),
                ("--segments", "segments"),
                ("--topics", "topics"),
            ] {
                if let Some(index) = args.iter().position(|arg| arg == flag) {
                    if index + 1 >= args.len() {
                        return error("Missing import field value");
                    }
                    fields.push((field, args.remove(index + 1)));
                    args.remove(index);
                }
            }
            let refs: Vec<_> = fields
                .iter()
                .map(|(name, value)| (*name, value.as_str()))
                .collect();
            let boundary = format!("noko-{}", uuid::Uuid::new_v4());
            let Ok(bytes) = noko_plugin_resend_write::multipart_csv_with_fields(
                "contacts.csv",
                &csv,
                &boundary,
                &refs,
            ) else {
                return error("Invalid CSV import");
            };
            upload = Some((bytes, format!("multipart/form-data; boundary={boundary}")));
        } else {
            return error("CSV path is required");
        }
    }
    let operation = match (
        args.first().map(String::as_str),
        args.get(1).map(String::as_str),
    ) {
        (Some("emails"), Some("send")) => Some("emails send"),
        (Some("emails"), Some("batch")) => Some("emails batch"),
        (Some("broadcasts"), Some("create")) => Some("broadcasts create"),
        (Some("broadcasts"), Some("update")) => Some("broadcasts update"),
        (Some("broadcasts"), Some("send")) => Some("broadcasts send"),
        (Some("contacts"), Some("create")) => Some("contacts create"),
        (Some("contacts"), Some("update")) => Some("contacts update"),
        (Some("contact-properties"), Some("create")) => Some("contact-properties create"),
        (Some("contact-properties"), Some("update")) => Some("contact-properties update"),
        (Some("automations"), Some("create")) => Some("automations create"),
        (Some("automations"), Some("update")) => Some("automations update"),
        _ => None,
    };
    if let Some(operation) = operation {
        let input = match args.iter().rposition(|arg| arg == "--json") {
            Some(index) => match args.get(index + 1) {
                Some(input) => input.as_str(),
                None => return error("JSON input is required"),
            },
            None if operation.starts_with("emails ") => return error("JSON input is required"),
            None => "{}",
        };
        if noko_plugin_resend_write::validate_payload(operation, input).is_err() {
            return error(if operation.starts_with("emails ") {
                "Invalid email input"
            } else {
                "Invalid input"
            });
        }
    }
    noko_plugin_resend_cli::run_on(network, &args, env, &operations, upload).await
}

const MAX_CSV_BYTES: usize = 16 * 1024 * 1024;

fn read_csv(path: &str) -> std::io::Result<Vec<u8>> {
    use std::io::Read;
    let mut bytes = Vec::new();
    std::fs::File::open(path)?
        .take(MAX_CSV_BYTES as u64 + 1)
        .read_to_end(&mut bytes)?;
    if bytes.len() > MAX_CSV_BYTES {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "CSV too large",
        ));
    }
    Ok(bytes)
}

fn error(message: &str) -> noko_plugin_resend_cli::Output {
    noko_plugin_resend_cli::Output {
        stdout: String::new(),
        stderr: format!("{message}\n"),
        code: 2,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn oversized_csv_is_rejected_before_upload() {
        let file = tempfile::NamedTempFile::new().unwrap();
        file.as_file().set_len(MAX_CSV_BYTES as u64 + 1).unwrap();
        assert!(read_csv(file.path().to_str().unwrap()).is_err());
    }

    #[tokio::test]
    async fn commands_list_tier_and_doctor_is_secret_free() {
        let env = std::collections::BTreeMap::from([(
            "RESEND_API_KEY".to_owned(),
            "re_offline_fixture_writer_key".to_owned(),
        )]);
        let result = run(&["commands".into()], &env).await;
        assert_eq!(result.code, 0);
        assert_eq!(result.stdout.lines().count(), 98);
        let result = run(&["doctor".into()], &env).await;
        assert_eq!(result.code, 0);
        assert!(!result.stdout.contains("re_offline_fixture_writer_key"));
        assert!(!result.stderr.contains("re_offline_fixture_writer_key"));
    }

    #[tokio::test]
    async fn local_validation_never_requires_credentials() {
        let env = std::collections::BTreeMap::new();
        let result = run(
            &["emails".into(), "send".into(), "--json".into(), "{}".into()],
            &env,
        )
        .await;
        assert_ne!(result.code, 0);
        assert!(result.stderr.contains("Invalid email input"));
    }

    #[tokio::test]
    async fn email_payload_is_forwarded_verbatim_and_missing_subject_never_dispatches() {
        use wiremock::{
            Mock, MockServer, ResponseTemplate,
            matchers::{body_string, method, path},
        };
        let server = MockServer::start().await;
        let body = r#"{ "from":"sender@example.invalid", "to":["recipient@example.invalid"], "subject":"Hello", "text":"Hi", "headers":{"X-Mixed-Key":"v", "x-Other":"w"}, "variables":{"CustomerID":"A"}, "unknownProviderField":{"KeepCase":1} }"#;
        let response = r#"  { "id": "example", "UnknownField": {"MixedKey": 1} }  "#;
        Mock::given(method("POST"))
            .and(path("/emails"))
            .and(body_string(body))
            .respond_with(ResponseTemplate::new(200).set_body_raw(response, "application/json"))
            .expect(1)
            .mount(&server)
            .await;
        let env = std::collections::BTreeMap::from([
            ("RESEND_BASE_URL".into(), server.uri()),
            ("RESEND_API_KEY".into(), "re_offline_fixture_input".into()),
        ]);
        let out = run(
            &["emails".into(), "send".into(), "--json".into(), body.into()],
            &env,
        )
        .await;
        assert_eq!(out.code, 0, "{}", out.stderr);
        assert_eq!(out.stdout, format!("{response}\n"));

        let missing =
            r#"{"from":"sender@example.invalid","to":["recipient@example.invalid"],"text":"Hi"}"#;
        let out = run(
            &[
                "emails".into(),
                "send".into(),
                "--json".into(),
                missing.into(),
            ],
            &env,
        )
        .await;
        assert_eq!(out.code, 2);
        assert!(out.stderr.contains("Invalid email input"));
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
        // The validator and the runner must agree on which --json is sent:
        // a flag consumed as another option's value is refused, never sent.
        for smuggled in [
            vec!["--json", missing, "--idempotency-key", "--json", body],
            vec!["--json", body, "--json", body],
        ] {
            let mut argv: Vec<String> = vec!["emails".into(), "send".into()];
            argv.extend(smuggled.iter().map(|s| (*s).to_owned()));
            let out = run(&argv, &env).await;
            assert_eq!(out.code, 2, "{smuggled:?}");
        }
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
        let no_credentials = run(
            &[
                "emails".into(),
                "send".into(),
                "--json".into(),
                missing.into(),
            ],
            &std::collections::BTreeMap::new(),
        )
        .await;
        assert_eq!(no_credentials.code, 2);
        assert!(no_credentials.stderr.contains("Invalid email input"));
    }

    #[tokio::test]
    async fn issued_secrets_are_only_emitted_on_success_when_allowed() {
        use wiremock::{
            Mock, MockServer, ResponseTemplate,
            matchers::{method, path},
        };
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/api-keys"))
            .respond_with(ResponseTemplate::new(200).set_body_raw(
                r#"{ "token":"re_offline_fixture_issued_token", "echo":"re_offline_fixture_input" }"#,
                "application/json",
            ))
            .mount(&server)
            .await;
        Mock::given(method("POST"))
            .and(path("/webhooks"))
            .respond_with(ResponseTemplate::new(200).set_body_raw(
                r#"{ "signing_secret":"whsec_offline_fixture_issued_key", "echo":"re_offline_fixture_input" }"#,
                "application/json",
            ))
            .mount(&server)
            .await;
        let env = std::collections::BTreeMap::from([
            ("RESEND_BASE_URL".into(), server.uri()),
            ("RESEND_API_KEY".into(), "re_offline_fixture_input".into()),
        ]);
        for (resource, issued) in [
            ("api-keys", "re_offline_fixture_issued_token"),
            ("webhooks", "whsec_offline_fixture_issued_key"),
        ] {
            let out = run_on(
                Network::LoopbackFixture,
                &[resource.into(), "create".into()],
                &env,
            )
            .await;
            assert_eq!(out.code, 0);
            assert!(out.stdout.contains(issued));
            assert!(!out.stdout.contains("re_offline_fixture_input"));
            assert!(!out.stderr.contains(issued));
            let out = run_on(
                Network::LoopbackFixture,
                &[resource.into(), "create".into(), "--redact-issued".into()],
                &env,
            )
            .await;
            assert_eq!(out.code, 0);
            assert!(!out.stdout.contains(issued));
            assert!(!out.stdout.contains("re_offline_fixture_input"));
        }
    }

    #[tokio::test]
    async fn import_includes_optional_form_fields() {
        use wiremock::{
            Mock, MockServer, ResponseTemplate,
            matchers::{body_string_contains, method, path},
        };
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/contacts/imports"))
            .and(body_string_contains("name=\"column_map\""))
            .and(body_string_contains("name=\"on_conflict\""))
            .and(body_string_contains("name=\"segments\""))
            .and(body_string_contains("name=\"topics\""))
            .respond_with(ResponseTemplate::new(200).set_body_raw("{}", "application/json"))
            .expect(1)
            .mount(&server)
            .await;
        let file = tempfile::NamedTempFile::new().unwrap();
        std::fs::write(
            file.path(),
            b"email\noffline-import@resend-fixture.invalid\n",
        )
        .unwrap();
        let env = std::collections::BTreeMap::from([
            ("RESEND_BASE_URL".into(), server.uri()),
            ("RESEND_API_KEY".into(), "re_offline_fixture_input".into()),
        ]);
        let args = [
            "contacts",
            "imports",
            "create",
            "--csv",
            file.path().to_str().unwrap(),
            "--column-map",
            "{}",
            "--on-conflict",
            "skip",
            "--segments",
            "[]",
            "--topics",
            "[]",
        ]
        .map(str::to_owned);
        let out = run_on(Network::LoopbackFixture, &args, &env).await;
        assert_eq!(out.code, 0);
    }
}
