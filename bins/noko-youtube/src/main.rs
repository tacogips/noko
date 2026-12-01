#![forbid(unsafe_code)]

mod write;

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match noko_plugin_youtube_cli::parse_command(&args) {
        Ok(noko_plugin_youtube_cli::Command::Help) => println!(
            "Usage: noko-youtube <list|videos|channels|playlist-items|captions|collect|video-upload|video-privacy|caption-upload|insert|delete|auth>\n\nWrite commands require a direct access token and an explicit --scope force-ssl declaration:\n  insert --scope force-ssl --expected-channel ID --channel-id ID\n  delete --scope force-ssl --expected-channel ID --subscription-id ID\n  video-privacy --scope force-ssl --expected-channel ID --video-id ID --privacy private|public|unlisted\n  caption-upload --scope force-ssl --expected-channel ID --video-id ID --name NAME --language CODE --media-type TYPE --file PATH\n  video-upload is not implemented."
        ),
        Ok(noko_plugin_youtube_cli::Command::Version) => {
            println!("noko-youtube {}", env!("CARGO_PKG_VERSION"))
        }
        Ok(noko_plugin_youtube_cli::Command::Read) => read(&args).await,
        Ok(noko_plugin_youtube_cli::Command::Write) => {
            let token = std::env::var("YOUTUBE_GATEWAY_ACCESS_TOKEN").unwrap_or_default();
            let result = write::dispatch(
                &args,
                &token,
                &noko_plugin_youtube_core::YouTubeTransport::default(),
                &tokio_util::sync::CancellationToken::new(),
            )
            .await;
            match result {
                Ok(body) if body.is_empty() => {}
                Ok(body) => println!("{body}"),
                Err(message) => fail(message),
            }
        }
        Ok(_) => fail("command is not implemented yet"),
        Err(message) => fail(message),
    }
}

async fn read(args: &[String]) {
    let (resource, query) = noko_plugin_youtube_read::parse_read_args(args)
        .unwrap_or_else(|_| fail("invalid read options"));
    let env: std::collections::BTreeMap<String, String> = std::env::vars().collect();
    let token = env
        .get("YOUTUBE_GATEWAY_ACCESS_TOKEN")
        .filter(|token| !token.is_empty())
        .unwrap_or_else(|| fail("access token is required"));
    let pairs: Vec<(&str, &str)> = query
        .iter()
        .map(|(k, v)| (k.as_str(), v.as_str()))
        .collect();
    let (status, body) = noko_plugin_youtube_read::get_resource(
        &noko_plugin_youtube_core::YouTubeTransport::default(),
        resource,
        token,
        &pairs,
        &tokio_util::sync::CancellationToken::new(),
    )
    .await
    .unwrap_or_else(|_| fail("read request failed"));
    if !status.is_success() {
        fail("provider rejected read request");
    }
    let text = String::from_utf8(body).unwrap_or_else(|_| fail("provider returned invalid UTF-8"));
    println!("{text}");
}

fn fail(message: &str) -> ! {
    let line = noko_plugin_youtube_core::models::error_line(
        noko_plugin_youtube_core::models::ErrorKind::Provider,
        message,
    )
    .unwrap_or_else(|_| "{\"kind\":\"provider\",\"message\":\"error\"}".to_owned());
    eprintln!("{line}");
    std::process::exit(1)
}
