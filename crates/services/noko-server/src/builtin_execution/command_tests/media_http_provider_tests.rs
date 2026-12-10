use super::*;
use noko_ai_agents::utilities::synthesis::Provider;
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use noko_runner::runner::execution::StepExecutionDriver;
use noko_session::{ExecutionId, SessionId, SessionSnapshot, SessionStatus};
use noko_workflow::validate::{DefaultValidator, ValidationContext};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Case {
    Success,
    Isolation,
    Expired,
    Oversize,
    Redirect,
    ClientError,
    ServerError,
    Invalid,
    Cancel,
    Credential,
    QueryError,
    QueryRedirect,
    QueryNonObject,
}

fn serve(
    listener: Arc<tokio::net::TcpListener>,
    is_voicevox: bool,
    case: Case,
    text: &'static str,
) -> (
    tokio::task::JoinHandle<()>,
    tokio::sync::oneshot::Receiver<()>,
) {
    let address = listener.local_addr().unwrap();
    let (seen_tx, seen_rx) = tokio::sync::oneshot::channel();
    let server = tokio::spawn(async move {
        let count = if is_voicevox { 2 } else { 1 };
        let mut seen_tx = Some(seen_tx);
        for index in 0..count {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut data = Vec::new();
            let mut buf = [0; 4096];
            let (end, len) = loop {
                let n = stream.read(&mut buf).await.unwrap();
                assert!(n > 0);
                data.extend_from_slice(&buf[..n]);
                if let Some(end) = data.windows(4).position(|w| w == b"\r\n\r\n") {
                    let headers = String::from_utf8_lossy(&data[..end]);
                    let len = headers
                        .lines()
                        .find_map(|line| {
                            line.to_ascii_lowercase()
                                .strip_prefix("content-length:")
                                .and_then(|v| v.trim().parse::<usize>().ok())
                        })
                        .unwrap_or(0);
                    if data.len() >= end + 4 + len {
                        break (end, len);
                    }
                }
            };
            let headers = String::from_utf8_lossy(&data[..end]);
            let request = headers.lines().next().unwrap();
            let values = |name: &str| {
                headers
                    .lines()
                    .filter_map(move |line| {
                        line.split_once(':')
                            .filter(|(key, _)| key.eq_ignore_ascii_case(name))
                            .map(|(_, value)| value.trim())
                    })
                    .collect::<Vec<_>>()
            };
            if case == Case::Isolation {
                assert!(!headers.contains("unrelated-provider-secret"));
            }
            let body = &data[end + 4..end + 4 + len];
            if case == Case::Isolation {
                for secret in ["unrelated-provider-secret", "speech-secret"] {
                    assert!(!headers.contains(secret));
                    assert!(
                        !body
                            .windows(secret.len())
                            .any(|window| window == secret.as_bytes())
                    );
                }
            }
            if is_voicevox && index == 0 {
                assert_eq!(
                    request,
                    format!(
                        "POST /audio_query?text={}&speaker=1 HTTP/1.1",
                        text.replace(' ', "+")
                    )
                );
                assert!(values("authorization").is_empty());
                assert!(body.is_empty());
                if matches!(
                    case,
                    Case::QueryError | Case::QueryRedirect | Case::QueryNonObject
                ) {
                    seen_tx.take().unwrap().send(()).unwrap();
                    let (status, body) = match case {
                        Case::QueryError => ("500 Internal Server Error", "failure"),
                        Case::QueryRedirect => ("307 Temporary Redirect", ""),
                        Case::QueryNonObject => ("200 OK", "[]"),
                        _ => unreachable!(),
                    };
                    let response = format!(
                        "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nLocation: http://{address}/forbidden\r\nConnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    stream.write_all(response.as_bytes()).await.unwrap();
                    assert!(
                        tokio::time::timeout(Duration::from_millis(250), listener.accept())
                            .await
                            .is_err(),
                        "unexpected request after failed audio_query"
                    );
                    return;
                }
                stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 13\r\nConnection: close\r\n\r\n{\"fixture\":1}").await.unwrap();
                continue;
            }
            if is_voicevox {
                assert_eq!(request, "POST /synthesis?speaker=1 HTTP/1.1");
                assert!(values("authorization").is_empty());
                assert_eq!(
                    serde_json::from_slice::<Value>(body).unwrap(),
                    json!({"fixture":1})
                );
            } else {
                assert_eq!(
                    request,
                    "POST /v1/text-to-speech/voice1?output_format=mp3_44100_128 HTTP/1.1"
                );
                assert_eq!(values("xi-api-key"), vec!["invented-secret"]);
                assert!(values("authorization").is_empty());
                assert_eq!(
                    serde_json::from_slice::<Value>(body).unwrap(),
                    json!({"text":text,"model_id":"eleven_multilingual_v2"})
                );
            }
            seen_tx.take().unwrap().send(()).unwrap();
            if case == Case::Cancel {
                let _ = stream.read(&mut buf).await;
                return;
            }
            let (status, mime, response) = match case {
                Case::Success | Case::Isolation => (
                    "200 OK",
                    if is_voicevox {
                        "audio/wav"
                    } else {
                        "audio/mpeg"
                    },
                    if is_voicevox {
                        b"RIFF....WAVEfixture".to_vec()
                    } else {
                        b"ID3fixture".to_vec()
                    },
                ),
                Case::Oversize => (
                    "200 OK",
                    if is_voicevox {
                        "audio/wav"
                    } else {
                        "audio/mpeg"
                    },
                    vec![0; 25_000_001],
                ),
                Case::Redirect => ("307 Temporary Redirect", "text/plain", Vec::new()),
                Case::ClientError => (
                    "401 Unauthorized",
                    "text/plain",
                    b"invented-secret".to_vec(),
                ),
                Case::ServerError => (
                    "500 Internal Server Error",
                    "text/plain",
                    b"invented-secret".to_vec(),
                ),
                Case::Invalid => (
                    "200 OK",
                    if is_voicevox {
                        "audio/wav"
                    } else {
                        "audio/mpeg"
                    },
                    b"invalid audio".to_vec(),
                ),
                Case::Cancel
                | Case::Expired
                | Case::Credential
                | Case::QueryError
                | Case::QueryRedirect
                | Case::QueryNonObject => unreachable!(),
            };
            let length = if case == Case::Oversize {
                String::new()
            } else {
                format!("Content-Length: {}\r\n", response.len())
            };
            let header = format!(
                "HTTP/1.1 {status}\r\nContent-Type: {mime}\r\n{length}Location: http://{address}/forbidden\r\nConnection: close\r\n\r\n"
            );
            let _ = stream.write_all(header.as_bytes()).await;
            let _ = stream.write_all(&response).await;
        }
        if case == Case::Redirect {
            assert!(
                tokio::time::timeout(Duration::from_millis(250), listener.accept())
                    .await
                    .is_err()
            );
        }
    });
    (server, seen_rx)
}

async fn exercise(provider: &str, case: Case) {
    let provider_kind = if provider == "elevenlabs" {
        Provider::ElevenLabs
    } else {
        Provider::Voicevox
    };
    let (temp, mut host, _, _) = fixture();
    host.ports.sdk_allow_loopback_http = true;
    let root = temp.path().canonicalize().unwrap();
    let workflow_dir = root.join("workflows/flow");
    std::fs::create_dir_all(&workflow_dir).unwrap();
    let mut config = if provider == "elevenlabs" {
        json!({"provider":provider,"text":"synthetic text","voice":"voice1","maxAttempts":1})
    } else {
        json!({"provider":provider,"text":"synthetic text","speaker":1,"maxAttempts":1})
    };
    if case == Case::Expired {
        config["notAfter"] = json!("2000-01-01T00:00:00Z");
    }
    let mut different = config.clone();
    different["text"] = json!("different text");
    let other = if provider == "elevenlabs" {
        json!({"provider":"voicevox","text":"synthetic text","speaker":1,"maxAttempts":1})
    } else {
        json!({"provider":"elevenlabs","text":"synthetic text","voice":"voice1","maxAttempts":1})
    };
    std::fs::write(workflow_dir.join("workflow.json"), serde_json::to_vec(&json!({"id":"flow","nodes":[{"id":"tts","kind":"plugin","pluginId":"noko/text-to-speech","version":"1","config":config},{"id":"other-node","kind":"plugin","pluginId":"noko/text-to-speech","version":"1","config":config},{"id":"different-node","kind":"plugin","pluginId":"noko/text-to-speech","version":"1","config":different},{"id":"other-provider","kind":"plugin","pluginId":"noko/text-to-speech","version":"1","config":other},{"id":"speech-owner","kind":"plugin","pluginId":"noko/speech-to-text","version":"1","config":{}},{"id":"speech-other","kind":"plugin","pluginId":"noko/speech-to-text","version":"1","config":{"attachmentIndex":0}}],"steps":[{"id":"s","nodeId":"tts"},{"id":"other-step","nodeId":"other-node"},{"id":"different-step","nodeId":"different-node"},{"id":"denied-step","nodeId":"other-provider"},{"id":"speech-owner-step","nodeId":"speech-owner"},{"id":"speech-other-step","nodeId":"speech-other"}]})).unwrap()).unwrap();
    let catalog = Arc::new(Catalog::new(
        root.join("project"),
        root.clone(),
        MutableRegistry::new(root.join("temporary-workflows"), root.clone()),
    ));
    let origin = catalog
        .resolve(&WorkflowQuery {
            scope: WorkflowScope::Auto,
            name: "flow".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap()
        .candidate
        .origin_id;
    let old_grant = host
        .ports
        .grants
        .remove(&("origin".into(), WorkflowId::new("flow").unwrap()))
        .unwrap();
    host.ports.grants.insert(
        (origin.clone(), WorkflowId::new("flow").unwrap()),
        old_grant,
    );
    let listener = Arc::new(tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap());
    let address = listener.local_addr().unwrap();
    let is_voicevox = provider == "voicevox";
    let (server, seen_rx) = serve(listener.clone(), is_voicevox, case, "synthetic text");
    let output_root = root.join("media-output");
    std::fs::create_dir(&output_root).unwrap();
    host.ports.grants.values_mut().next().unwrap().speech = Some(SpeechGrant {
        vendor: noko_ai_agents::core::Vendor::OpenAi,
        model: None,
        base_url: None,
        credential: "speech-secret".into(),
        timeout: Duration::from_secs(2),
        artifact_roots: vec![root.clone()],
        artifacts: Default::default(),
    });
    let owned_bytes = b"ID3fixture";
    if matches!(case, Case::Success | Case::Isolation) {
        std::fs::write(output_root.join("owned.mp3"), owned_bytes).unwrap();
    }
    let reference = media::MediaArtifactReference {
        file_path: output_root.join("owned.mp3"),
        mime_type: "audio/mpeg".into(),
        byte_length: owned_bytes.len() as u64,
        sha256: ring::digest::digest(&ring::digest::SHA256, owned_bytes)
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect(),
        format: "mp3".into(),
        role: "input".into(),
        fingerprint: "b".repeat(64),
    };
    host.ports.grants.values_mut().next().unwrap().media = Some(MediaGrant {
        max_input_bytes: 25_000_000,
        apple: None,
        command: None,
        tools: None,
        artifacts: [(
            noko_workflow::model::NodeId::new("speech-owner").unwrap(),
            vec![reference.clone()],
        )]
        .into(),
        output_root: output_root.clone(),
        providers: [(
            provider_kind,
            MediaProviderGrant {
                base_url: format!("http://{address}"),
                credential: (!is_voicevox || case == Case::Credential)
                    .then(|| "invented-secret".into()),
                default_model: None,
                models: Default::default(),
            },
        )]
        .into(),
        default_provider: None,
        timeout: Duration::from_secs(2),
    });
    if case == Case::Isolation {
        host.ports
            .grants
            .values_mut()
            .next()
            .unwrap()
            .media
            .as_mut()
            .unwrap()
            .providers
            .insert(
                Provider::ElevenLabs,
                MediaProviderGrant {
                    base_url: format!("http://{address}"),
                    credential: Some("unrelated-provider-secret".into()),
                    default_model: None,
                    models: Default::default(),
                },
            );
    }
    let factory = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [("flow".into(), (origin, WorkflowId::new("flow").unwrap()))].into(),
        plugins: noko_workflow::validate::PluginCatalog {
            allowed: [
                PluginId::new("noko/text-to-speech").unwrap(),
                PluginId::new("noko/speech-to-text").unwrap(),
            ]
            .into(),
        },
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: host.ports.clock.clone(),
            monitored: Arc::new(media_dispatch_tests::Ports),
            monitored_factory: None,
            output: Arc::new(media_dispatch_tests::Ports),
            projector: Arc::new(media_dispatch_tests::Ports),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: None,
            inputs: Default::default(),
        },
    });
    let composed =
        catalog_execution_factory(factory, Arc::new(media_dispatch_tests::Ports), host.ports)
            .unwrap();
    let trusted = composed.resolve("flow", None).unwrap();
    let workflow = DefaultValidator
        .validate(
            trusted.definition,
            &ValidationContext {
                catalog: &trusted.catalog,
                actions: &trusted.actions,
            },
        )
        .unwrap();
    let driver = match composed.driver(&workflow, &trusted.payloads) {
        Ok(driver) if case != Case::Credential => driver,
        Err(error) if case == Case::Credential => {
            assert_eq!(error.code, "MEDIA_CREDENTIAL_INVALID");
            assert!(!format!("{error:?}").contains("invented-secret"));
            server.abort();
            let _ = server.await;
            return;
        }
        _ => panic!("unexpected grant validation result"),
    };
    for (node, count) in [("speech-owner", 1), ("speech-other", 0)] {
        let node = driver
            .nodes
            .get(&noko_workflow::model::NodeId::new(node).unwrap())
            .unwrap();
        match node {
            noko_runner::dispatch::driver::DispatchNode::Plugin { attachments, .. } => {
                assert_eq!(attachments.len(), count);
                if count == 1 {
                    assert_eq!(
                        attachments[0].value,
                        serde_json::to_value(&reference).unwrap()
                    );
                }
            }
            _ => panic!("expected speech plugin"),
        }
    }
    let now = chrono::Utc::now();
    let sid = SessionId::new("session").unwrap();
    let snapshot = SessionSnapshot {
        session_id: sid.clone(),
        root_session_id: sid,
        parent_session_id: None,
        workflow_id: WorkflowId::new("flow").unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    if case == Case::Expired {
        server.abort();
        let _ = server.await;
        let outcome = driver
            .execute_and_validate(
                &workflow.steps[0],
                &snapshot,
                &ExecutionId::new("expired").unwrap(),
                CancellationToken::new(),
            )
            .await
            .unwrap();
        assert_eq!(outcome.accepted_output["textToSpeech"]["status"], "expired");
        assert!(outcome.accepted_output["textToSpeech"]["artifact"].is_null());
        assert!(std::fs::read_dir(&output_root).unwrap().next().is_none());
        assert!(
            tokio::time::timeout(Duration::from_millis(250), listener.accept())
                .await
                .is_err()
        );
        return;
    }
    if matches!(case, Case::Success | Case::Isolation) {
        let owner_attachment = match driver
            .nodes
            .get(&noko_workflow::model::NodeId::new("speech-owner").unwrap())
            .unwrap()
        {
            noko_runner::dispatch::driver::DispatchNode::Plugin { attachments, .. } => {
                &attachments[0]
            }
            _ => unreachable!(),
        };
        let target = noko_workflow::plugin::AuthorizedPluginTarget::BuiltIn {
            canonical_id: PluginId::new("noko/speech-to-text").unwrap(),
        };
        assert!(
            driver
                .projector
                .project_for_target(&target, owner_attachment)
                .is_ok()
        );
        // The other node actively selects attachment zero, but its host grant has no attachment.
        assert!(
            driver
                .execute_and_validate(
                    &workflow.steps[5],
                    &snapshot,
                    &ExecutionId::new("claim").unwrap(),
                    CancellationToken::new()
                )
                .await
                .is_err()
        );
        assert!(
            tokio::time::timeout(Duration::from_millis(250), listener.accept())
                .await
                .is_err()
        );
    }
    let token = CancellationToken::new();
    let cancel = token.clone();
    let execution = ExecutionId::new("attempt").unwrap();
    let (result, ()) = tokio::join!(
        driver.execute_and_validate(&workflow.steps[0], &snapshot, &execution, token),
        async move {
            seen_rx.await.unwrap();
            if case == Case::Cancel {
                cancel.cancel();
            }
        }
    );
    server.await.unwrap();
    if matches!(case, Case::Success | Case::Isolation) {
        let output = result.unwrap().accepted_output;
        assert!(!output.to_string().contains("invented-secret"));
        assert_eq!(output["textToSpeech"]["status"], "completed");
        let path = output["textToSpeech"]["artifact"]["filePath"]
            .as_str()
            .unwrap();
        let bytes = std::fs::read(path).unwrap();
        assert_eq!(
            bytes,
            if is_voicevox {
                b"RIFF....WAVEfixture".as_slice()
            } else {
                b"ID3fixture".as_slice()
            }
        );
        drop(driver);
        let driver = composed.driver(&workflow, &trusted.payloads).unwrap();
        let reused = driver
            .execute_and_validate(
                &workflow.steps[0],
                &snapshot,
                &ExecutionId::new("retry").unwrap(),
                CancellationToken::new(),
            )
            .await
            .unwrap();
        assert_eq!(reused.accepted_output["textToSpeech"]["cached"], true);
        assert_eq!(
            reused.accepted_output["textToSpeech"]["artifact"]["filePath"],
            path
        );
        let identical = driver
            .execute_and_validate(
                &workflow.steps[1],
                &snapshot,
                &ExecutionId::new("identical").unwrap(),
                CancellationToken::new(),
            )
            .await
            .unwrap();
        assert_eq!(identical.accepted_output["textToSpeech"]["cached"], true);
        assert_eq!(
            identical.accepted_output["textToSpeech"]["artifact"]["filePath"],
            path
        );
        let (server, seen) = serve(
            listener.clone(),
            is_voicevox,
            Case::Success,
            "different text",
        );
        let different = driver
            .execute_and_validate(
                &workflow.steps[2],
                &snapshot,
                &ExecutionId::new("different").unwrap(),
                CancellationToken::new(),
            )
            .await
            .unwrap();
        seen.await.unwrap();
        server.await.unwrap();
        assert_eq!(different.accepted_output["textToSpeech"]["cached"], false);
        assert_ne!(
            different.accepted_output["textToSpeech"]["artifact"]["filePath"],
            path
        );
        if case == Case::Isolation {
            for secret in ["unrelated-provider-secret", "speech-secret"] {
                assert!(!output.to_string().contains(secret));
            }
            for entry in std::fs::read_dir(&output_root).unwrap() {
                let entry = entry.unwrap();
                if entry.file_type().unwrap().is_file() {
                    let bytes = std::fs::read(entry.path()).unwrap();
                    assert!(
                        !bytes
                            .windows(b"unrelated-provider-secret".len())
                            .any(|w| w == b"unrelated-provider-secret")
                    );
                }
            }
            return;
        }
        let entries = std::fs::read_dir(&output_root).unwrap().count();
        let error = driver
            .execute_and_validate(
                &workflow.steps[3],
                &snapshot,
                &ExecutionId::new("denied").unwrap(),
                CancellationToken::new(),
            )
            .await
            .err()
            .unwrap();
        let detail = format!("{error:?}");
        assert!(
            detail.contains("invalid or unauthorized text-to-speech request"),
            "{detail}"
        );
        assert!(!detail.contains("invented-secret"));
        assert_eq!(std::fs::read_dir(&output_root).unwrap().count(), entries);
        assert!(
            tokio::time::timeout(Duration::from_millis(250), listener.accept())
                .await
                .is_err()
        );
    } else {
        let error = result.err().expect("request must fail");
        assert!(!format!("{error:?}").contains("invented-secret"));
        assert!(std::fs::read_dir(&output_root).unwrap().next().is_none());
        drop(driver);
        let (server, seen) = serve(
            listener.clone(),
            is_voicevox,
            Case::Success,
            "synthetic text",
        );
        let driver = composed.driver(&workflow, &trusted.payloads).unwrap();
        let retry = driver
            .execute_and_validate(
                &workflow.steps[0],
                &snapshot,
                &ExecutionId::new("fresh-retry").unwrap(),
                CancellationToken::new(),
            )
            .await
            .unwrap();
        seen.await.unwrap();
        server.await.unwrap();
        assert_eq!(retry.accepted_output["textToSpeech"]["cached"], false);
        assert!(
            !retry
                .accepted_output
                .to_string()
                .contains("invented-secret")
        );
    }
}

#[tokio::test]
async fn catalog_dispatch_elevenlabs_media_http() {
    for case in [
        Case::Oversize,
        Case::Redirect,
        Case::ClientError,
        Case::ServerError,
        Case::Invalid,
        Case::Cancel,
        Case::Success,
    ] {
        exercise("elevenlabs", case).await;
    }
}

#[tokio::test]
async fn catalog_dispatch_voicevox_media_http() {
    for case in [
        Case::QueryError,
        Case::QueryRedirect,
        Case::QueryNonObject,
        Case::Oversize,
        Case::Redirect,
        Case::ClientError,
        Case::ServerError,
        Case::Invalid,
        Case::Cancel,
        Case::Success,
    ] {
        exercise("voicevox", case).await;
    }
}

#[tokio::test]
async fn media_voicevox_credential_is_rejected() {
    exercise("voicevox", Case::Credential).await;
}

#[tokio::test]
async fn media_voicevox_does_not_disclose_unrelated_provider_credential() {
    exercise("voicevox", Case::Isolation).await;
}

#[tokio::test]
async fn expired_media_request_never_dispatches_to_provider() {
    exercise("voicevox", Case::Expired).await;
}
