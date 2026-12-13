use super::CliIo;
use crate::{
    agent::{AgentConfig, V1_META_KEY, V2_META_KEY},
    core::{
        AuthCoordinationPolicy, ChildEnvironment, EnvMap, PermissionMode, RetryPolicy,
        SessionConfig, Vendor,
    },
    driver::proc::{spawn_piped_group, terminate_process_group},
    executor::Executor,
    inproc::{Host, HostOptions},
};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use noko_acp::{
    client::{Client, ClientHandler, V2TurnTracker},
    transport::{StreamTransport, Transport, TransportDecorator, TransportFuture},
    wire::AcpError,
};
use noko_cliargs::{Scanner, Token};
use noko_clock::Clock;
use serde_json::{Value, json};
use std::{sync::Arc, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWrite, AsyncWriteExt},
    sync::Mutex,
};
use tokio_util::sync::CancellationToken;

type Writer = Arc<Mutex<Box<dyn AsyncWrite + Send + Unpin>>>;
struct Echo {
    output: Writer,
    eof: CancellationToken,
}
struct EchoTransport {
    inner: Arc<dyn Transport>,
    output: Writer,
    eof: CancellationToken,
}
impl TransportDecorator for Echo {
    fn wrap_client_transport(&self, transport: Arc<dyn Transport>) -> Arc<dyn Transport> {
        Arc::new(EchoTransport {
            inner: transport,
            output: self.output.clone(),
            eof: self.eof.clone(),
        })
    }
}
impl Transport for EchoTransport {
    fn read_line(&self) -> TransportFuture<'_, Option<Vec<u8>>> {
        Box::pin(async move {
            let result = async {
                let line = self.inner.read_line().await?;
                if let Some(line) = &line {
                    let mut out = self.output.lock().await;
                    out.write_all(line).await?;
                    out.write_all(b"\n").await?;
                    out.flush().await?;
                }
                Ok(line)
            }
            .await;
            if !matches!(&result, Ok(Some(_))) {
                self.eof.cancel();
            }
            result
        })
    }
    fn write_line<'a>(&'a self, line: &'a [u8]) -> TransportFuture<'a, ()> {
        self.inner.write_line(line)
    }
    fn close(&self) -> TransportFuture<'_, ()> {
        self.inner.close()
    }
}
struct Handler {
    permission: String,
}
impl ClientHandler for Handler {
    fn handle_request<'a>(
        &'a self,
        _cancel: CancellationToken,
        method: &'a str,
        params: Value,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<Value, AcpError>> + Send + 'a>>
    {
        Box::pin(async move {
            if method == "session/request_permission" {
                let prefix = match self.permission.as_str() {
                    "allow" => "allow",
                    "reject" => "reject",
                    _ => "",
                };
                if !prefix.is_empty()
                    && let Some(option) = params["options"].as_array().and_then(|opts| {
                        opts.iter()
                            .find(|o| o["kind"].as_str().is_some_and(|s| s.starts_with(prefix)))
                    })
                    && let Some(id) = option["optionId"].as_str()
                {
                    return Ok(json!({"outcome":{"outcome":"selected","optionId":id}}));
                }
                return Ok(json!({"outcome":{"outcome":"cancelled"}}));
            }
            Err(AcpError::new(
                noko_acp::wire::ErrorCode::MethodNotFound,
                "method not found",
            ))
        })
    }
}
#[derive(Default)]
struct Options {
    vendor: Option<String>,
    agent: Option<String>,
    permissions: Option<String>,
    permission: Option<String>,
    prompt: Option<String>,
    blocks: Option<String>,
    images: Vec<String>,
    image_data: Vec<String>,
    session: Option<String>,
    version: Option<String>,
    extra: Vec<String>,
}
fn valid_block(value: &Value) -> bool {
    let Some(kind) = value
        .get("type")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
    else {
        return false;
    };
    match kind {
        "text" => value.get("text").and_then(Value::as_str).is_some(),
        "image" => {
            value
                .get("mimeType")
                .and_then(Value::as_str)
                .is_some_and(|s| s.starts_with("image/") && s.len() > 6)
                && value
                    .get("data")
                    .and_then(Value::as_str)
                    .is_some_and(|s| STANDARD.decode(s).is_ok())
        }
        _ => value.is_object(),
    }
}

fn parse(args: &[String]) -> Result<Options, String> {
    let mut options = Options::default();
    let mut scan = Scanner::new(args);
    while let Some(token) = scan.next_token() {
        if token == Token::Terminator {
            options.extra = scan.rest();
            break;
        }
        let (flag, attached) = match token {
            Token::LongFlag(v) => (v, None),
            Token::AttachedValue { flag, value } => (flag, Some(value)),
            Token::Positional(v) if v == "client" => continue,
            _ => return Err("unexpected argument".into()),
        };
        let value = if let Some(v) = attached {
            if v.is_empty() || (v.starts_with('-') && v != "-") {
                return Err("invalid option value".into());
            }
            v
        } else if matches!(scan.peek(), Some(Token::Positional(ref v)) if v == "-")
            && (flag == "prompt" || flag == "prompt-blocks")
        {
            scan.next_token();
            "-".into()
        } else {
            scan.consume_value(true)
                .map_err(|_| "missing or invalid option value")?
        };
        match flag.as_str() {
            "vendor" => options.vendor = Some(value),
            "agent" => options.agent = Some(value),
            "permissions" => options.permissions = Some(value),
            "permission" => options.permission = Some(value),
            "prompt" => options.prompt = Some(value),
            "prompt-blocks" => options.blocks = Some(value),
            "image" => options.images.push(value),
            "image-data" => options.image_data.push(value),
            "session-id" => options.session = Some(value),
            "acp-version" => options.version = Some(value),
            _ => return Err(format!("unknown option --{flag}")),
        }
    }
    if options.permissions.is_some() && options.agent.is_some() {
        return Err("--permissions cannot be combined with --agent".into());
    }
    if !matches!(options.permissions.as_deref(), None | Some("none" | "ask"))
        || !matches!(
            options.permission.as_deref(),
            None | Some("cancel" | "allow" | "reject")
        )
        || !matches!(options.version.as_deref(), None | Some("1" | "2"))
    {
        return Err("invalid option value".into());
    }
    Ok(options)
}
#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks {
    pub fn parse_client_flags(args: &[String]) -> Result<(), String> {
        super::parse(args).map(|_| ())
    }
}

pub(super) fn config(vendor: Vendor, mut env: EnvMap, permission: PermissionMode) -> AgentConfig {
    let mut extra_env = ChildEnvironment::new();
    if vendor == Vendor::OpenCodeAcp
        && let Some(name) = env.get("NOKO_OPENCODE_ACP_CREDENTIAL_ENV").cloned()
        && let Some(value) = env.remove(&name)
    {
        extra_env.insert("OPENROUTER_API_KEY", value);
    }
    AgentConfig {
        default_vendor: vendor,
        permission_cancel_grace: Duration::from_millis(250),
        allowed_tool_kinds: Default::default(),
        default_config: SessionConfig {
            vendor,
            protocol_version: "1.0".into(),
            model: None,
            system_prompt: None,
            working_dir: None,
            executable: None,
            arguments: vec![],
            env,
            extra_env,
            base_url: None,
            provider_name: None,
            api_key_env: None,
            effort: None,
            web_search: false,
            tool_policy_preset: None,
            permissions: permission,
            mcp_servers: vec![],
            vendor_session_id: None,
            session_reuse: false,
            retry: RetryPolicy {
                max_attempts: 1,
                initial_delay_ms: 0,
                max_delay_ms: 0,
            },
            cursor_api: None,
            codex_auth_coordination: AuthCoordinationPolicy::default(),
        },
    }
}

pub(super) async fn run(
    args: &[String],
    env: EnvMap,
    mut io: CliIo,
    cancel: CancellationToken,
    executor: Arc<dyn Executor>,
    clock: Arc<dyn Clock>,
) -> i32 {
    let options = match parse(args) {
        Ok(v) => v,
        Err(e) => {
            let _ = io
                .stderr
                .write_all(format!("UsageError: {e}\n").as_bytes())
                .await;
            return 2;
        }
    };
    let prompt = if let Some(blocks) = &options.blocks {
        let bytes = if blocks == "-" {
            let mut b = Vec::new();
            if io.stdin.read_to_end(&mut b).await.is_err() {
                return 2;
            }
            b
        } else {
            blocks.as_bytes().to_vec()
        };
        match serde_json::from_slice::<Value>(&bytes) {
            Ok(Value::Array(v)) if !v.is_empty() && v.iter().all(valid_block) => v,
            _ => {
                let _ = io
                    .stderr
                    .write_all(b"UsageError: prompt blocks must be a non-empty array\n")
                    .await;
                return 2;
            }
        }
    } else {
        let Some(value) = &options.prompt else {
            let _ = io
                .stderr
                .write_all(b"UsageError: --prompt is required\n")
                .await;
            return 2;
        };
        let text = if value == "-" {
            let mut b = Vec::new();
            if io.stdin.read_to_end(&mut b).await.is_err() {
                return 2;
            }
            match String::from_utf8(b) {
                Ok(s) => s,
                Err(_) => {
                    let _ = io
                        .stderr
                        .write_all(b"UsageError: prompt is not UTF-8\n")
                        .await;
                    return 2;
                }
            }
        } else {
            value.clone()
        };
        let mut blocks = vec![json!({"type":"text","text":text})];
        for path in &options.images {
            let mime = match std::path::Path::new(path)
                .extension()
                .and_then(|v| v.to_str())
                .map(str::to_ascii_lowercase)
                .as_deref()
            {
                Some("png") => "image/png",
                Some("jpg" | "jpeg") => "image/jpeg",
                Some("gif") => "image/gif",
                Some("webp") => "image/webp",
                _ => {
                    let _ = io
                        .stderr
                        .write_all(b"UsageError: unsupported image type\n")
                        .await;
                    return 2;
                }
            };
            let data = match std::fs::read(path) {
                Ok(bytes) => STANDARD.encode(bytes),
                Err(_) => {
                    let _ = io
                        .stderr
                        .write_all(b"UsageError: cannot read image\n")
                        .await;
                    return 2;
                }
            };
            blocks.push(json!({"type":"image","mimeType":mime,"data":data}));
        }
        for image in &options.image_data {
            let Some((mime, data)) = image.split_once(':') else {
                let _ = io
                    .stderr
                    .write_all(b"UsageError: invalid image data\n")
                    .await;
                return 2;
            };
            if !mime.starts_with("image/") || mime.len() <= 6 || STANDARD.decode(data).is_err() {
                let _ = io
                    .stderr
                    .write_all(b"UsageError: invalid image data\n")
                    .await;
                return 2;
            }
            blocks.push(json!({"type":"image","mimeType":mime,"data":data}));
        }
        blocks
    };
    let vendor = match options
        .vendor
        .as_deref()
        .unwrap_or("claude-code")
        .parse::<Vendor>()
    {
        Ok(v) => v,
        Err(e) => {
            let _ = io
                .stderr
                .write_all(format!("UsageError: {e}\n").as_bytes())
                .await;
            return 2;
        }
    };
    let output: Writer = Arc::new(Mutex::new(io.stdout));
    let stderr: Writer = Arc::new(Mutex::new(io.stderr));
    let handler = Arc::new(Handler {
        permission: options
            .permission
            .clone()
            .unwrap_or_else(|| "cancel".into()),
    });
    let eof = CancellationToken::new();
    let echo = Arc::new(Echo {
        output,
        eof: eof.clone(),
    });
    let mut child = None;
    let mut pgid = None;
    let mut stderr_task = None;
    let mut host = None;
    let external;
    let client = if let Some(exe) = &options.agent {
        let path = if exe.contains('/') {
            exe.clone()
        } else {
            env.get("PATH")
                .map(String::as_str)
                .unwrap_or("/usr/bin:/bin")
                .split(':')
                .map(|p| std::path::Path::new(p).join(exe))
                .find(|p| p.is_file())
                .map_or_else(|| exe.clone(), |p| p.to_string_lossy().into_owned())
        };
        let (mut proc, group) =
            match spawn_piped_group(&path, &options.extra, None, &env, &ChildEnvironment::new()) {
                Ok(v) => v,
                Err(e) => {
                    let _ = stderr
                        .lock()
                        .await
                        .write_all(format!("{e}\n").as_bytes())
                        .await;
                    return 1;
                }
            };
        let (Some(input), Some(output), Some(mut errors)) =
            (proc.stdin.take(), proc.stdout.take(), proc.stderr.take())
        else {
            return 1;
        };
        let err = stderr.clone();
        stderr_task = Some(tokio::spawn(async move {
            let mut buf = [0u8; 8192];
            loop {
                match errors.read(&mut buf).await {
                    Ok(0) | Err(_) => break,
                    Ok(n) => {
                        let _ = err.lock().await.write_all(&buf[..n]).await;
                    }
                }
            }
        }));
        let transport: Arc<dyn Transport> =
            Arc::new(StreamTransport::new(output, input, 64 * 1024 * 1024));
        external = Client::new(echo.wrap_client_transport(transport), handler);
        child = Some(proc);
        pgid = group;
        &external
    } else {
        let permissions = if options.permissions.as_deref() == Some("ask") {
            PermissionMode::Ask
        } else {
            PermissionMode::None
        };
        host = Some(Host::new(
            executor,
            handler,
            HostOptions {
                env: env.clone(),
                agent_config: config(vendor, env.clone(), permissions),
                pipe_capacity: 128,
                clock: clock.clone(),
                decorator: Some(echo),
            },
        ));
        host.as_ref().unwrap().client()
    };
    let version = if options.version.as_deref() == Some("2") {
        2
    } else {
        1
    };
    let operation = async {
        client
            .negotiate(
                &cancel,
                json!({"protocolVersion":version}),
                if version == 2 {
                    Some(json!({"protocolVersion":1}))
                } else {
                    None
                },
            )
            .await?;
        let selected = client.version().unwrap_or(1);
        let cwd_key = if options.agent.is_none() && vendor == Vendor::CursorAcp {
            super::CURSOR_ACP_WORKING_DIR
        } else if options.agent.is_none() && vendor == Vendor::KiroAcp {
            super::KIRO_ACP_WORKING_DIR
        } else if options.agent.is_none() && vendor == Vendor::PiRpc {
            super::PI_RPC_WORKING_DIR
        } else if options.agent.is_none() && vendor == Vendor::MuseAcp {
            super::MUSE_ACP_WORKING_DIR
        } else if options.agent.is_none() && vendor == Vendor::OpenCodeAcp {
            super::OPENCODE_ACP_WORKING_DIR
        } else {
            "PWD"
        };
        let cwd = env
            .get(cwd_key)
            .filter(|v| v.starts_with('/'))
            .map(String::as_str)
            .unwrap_or("/");
        let mut request = json!({"cwd": cwd, "mcpServers": []});
        if options.agent.is_none()
            && let Some(id) = &options.session
        {
            let key = if selected == 2 {
                V2_META_KEY
            } else {
                V1_META_KEY
            };
            request["_meta"] = json!({(key):{"vendorSessionId":id}});
        }
        let session = client
            .connection()
            .call(&cancel, "session/new", request)
            .await?;
        let id = session["sessionId"].as_str().ok_or_else(|| {
            AcpError::new(
                noko_acp::wire::ErrorCode::InternalError,
                "missing session ID",
            )
        })?;
        let mut updates = client.updates().subscribe(id).await;
        let response = client
            .connection()
            .call(
                &cancel,
                "session/prompt",
                json!({"sessionId":id,"prompt":prompt}),
            )
            .await?;
        if selected == 1 {
            return Ok((response["stopReason"].as_str() == Some("end_turn"), None));
        }
        let mut tracker = V2TurnTracker::default();
        tracker.accept();
        loop {
            let frame = tokio::select! {
                biased;
                () = cancel.cancelled() => return Ok((false, None)),
                v = updates.recv() => v,
                () = eof.cancelled() => updates.try_recv().ok(),
            };
            let Some(frame) = frame else {
                return Ok((false, None));
            };
            let update = &frame["update"];
            if update["sessionUpdate"] == "state_update" {
                tracker.observe(update["state"].as_str().unwrap_or(""), update.clone());
            }
            if tracker.is_finished() {
                let state = tracker.final_idle().unwrap();
                let error = state
                    .get("error")
                    .and_then(|v| serde_json::from_value::<AcpError>(v.clone()).ok());
                return Ok((state["stopReason"].as_str() == Some("end_turn"), error));
            }
        }
    };
    let result: Result<(bool, Option<AcpError>), AcpError> = tokio::select! {
        () = cancel.cancelled() => Ok((false, None)),
        value = operation => value,
    };
    // External stderr is owned by the relay until the process exits.
    if options.agent.is_none() {
        if let Some(host) = host.as_ref()
            && let Err(error) = host.close(Duration::from_secs(10)).await
        {
            let _ = stderr
                .lock()
                .await
                .write_all(format!("{error}\n").as_bytes())
                .await;
        }
    } else {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        let graceful = tokio::time::timeout(Duration::from_secs(8), async {
            client.close().await;
            if let Some(process) = child.as_mut() {
                let _ = process.wait().await;
            }
        })
        .await;
        if graceful.is_err() {
            if let Some(id) = pgid {
                terminate_process_group(id, Duration::from_secs(1), clock.as_ref()).await;
            }
            if let Some(process) = child.as_mut() {
                let _ = process.start_kill();
                let _ = tokio::time::timeout_at(deadline, process.wait()).await;
            }
        }
        if let Some(mut task) = stderr_task
            && tokio::time::timeout_at(deadline, &mut task).await.is_err()
        {
            task.abort();
            let _ = task.await;
        }
    }

    match result {
        Ok((true, _)) => 0,
        Ok((false, Some(error))) => {
            let _ = stderr
                .lock()
                .await
                .write_all(format!("agent error {}: {}\n", error.code, error.message).as_bytes())
                .await;
            1
        }
        Ok((false, None)) => 1,
        Err(error) => {
            let _ = stderr
                .lock()
                .await
                .write_all(format!("agent error {}: {}\n", error.code, error.message).as_bytes())
                .await;
            1
        }
    }
}
