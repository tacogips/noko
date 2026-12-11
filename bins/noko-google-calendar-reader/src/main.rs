#![forbid(unsafe_code)]

use noko_plugin_gcal_cli::{Command, HELP, auth, parse};
use noko_plugin_gcal_read::CalendarReader;
use tokio_util::sync::CancellationToken;

#[tokio::main]
async fn main() {
    let args = std::env::args().skip(1).collect::<Vec<_>>();
    let command = parse(&args, false).unwrap_or_else(|message| {
        eprintln!("{message}");
        std::process::exit(2);
    });
    if let Err(message) = run(command).await {
        eprintln!("{message}");
        let code = if message == "response could not be safely redacted" {
            2
        } else {
            1
        };
        std::process::exit(code);
    }
}

async fn run(command: Command) -> Result<(), String> {
    match command {
        Command::Help => {
            print!("{HELP}");
            return Ok(());
        }
        Command::Version => {
            println!("noko-google-calendar-reader {}", env!("CARGO_PKG_VERSION"));
            return Ok(());
        }
        _ => {}
    }
    let env = std::env::vars().collect();
    if let Command::Auth(action) = &command {
        auth::run_platform(action, &env, false)
            .await
            .map_err(|e| e.to_string())?;
        println!("{{\"status\":\"ok\"}}");
        return Ok(());
    }
    let credential = auth::access_token(&env, false)
        .await
        .map_err(|e| e.to_string())?;
    let token = credential.expose_secret();
    let base = std::env::var("NOKO_GOOGLE_CALENDAR_API_BASE_URL").ok();
    let reader = match base.as_deref() {
        Some(base) => CalendarReader::with_base_url(base)
            .or_else(|_| CalendarReader::with_loopback_base_url(base))
            .map_err(|_| "VALIDATION_ERROR: invalid Calendar API base URL".to_owned())?,
        None => CalendarReader::default(),
    };
    let cancel = CancellationToken::new();
    let result = match command {
        Command::FreeBusy(query) => reader.free_busy(&query, token, &cancel).await,
        Command::RawApi(method, path, access, body) => {
            reader
                .raw_api(&method, &path, &access, body.as_ref(), token, &cancel)
                .await
        }
        Command::Graphql(query, args) => reader.graphql(&query, &args, token, &cancel).await,
        Command::Calendars => reader.calendar_list(token, &cancel).await,
        Command::Events(calendar) => reader.events(&calendar, token, &cancel).await,
        Command::Event(calendar, id) => reader.event(&calendar, &id, token, &cancel).await,
        _ => return Err("Invalid command".to_owned()),
    }
    .map_err(|e| e.to_string())?;
    let mut result = result;
    result.sort_all_objects();
    println!("{result}");
    Ok(())
}
