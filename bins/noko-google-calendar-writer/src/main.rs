#![forbid(unsafe_code)]

use noko_plugin_gcal_cli::{Command, HELP, auth, parse};
use noko_plugin_gcal_read::CalendarReader;
use noko_plugin_gcal_write::CalendarWriter;
use tokio_util::sync::CancellationToken;

#[tokio::main]
async fn main() {
    let args = std::env::args().skip(1).collect::<Vec<_>>();
    let command = parse(&args, true).unwrap_or_else(|message| {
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
            println!("noko-google-calendar-writer {}", env!("CARGO_PKG_VERSION"));
            return Ok(());
        }
        _ => {}
    }
    let env = std::env::vars().collect();
    if let Command::Auth(action) = &command {
        auth::run_platform(action, &env, true)
            .await
            .map_err(|e| e.to_string())?;
        println!("{{\"status\":\"ok\"}}");
        return Ok(());
    }
    let credential = auth::access_token(&env, true)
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
    let writer = match base.as_deref() {
        Some(base) => CalendarWriter::with_base_url(3, base)
            .or_else(|_| CalendarWriter::with_loopback_base_url(3, base)),
        None => CalendarWriter::new(3),
    }
    .map_err(|e| e.to_string())?;
    let cancel = CancellationToken::new();
    let result = match command {
        Command::FreeBusy(query) => reader
            .free_busy(&query, token, &cancel)
            .await
            .map_err(|e| e.to_string()),
        Command::RawApi(method, path, access, body) => writer
            .raw_api(&method, &path, &access, body.as_ref(), token, &cancel)
            .await
            .map_err(|e| e.to_string()),
        Command::Graphql(query, args) => reader
            .graphql(&query, &args, token, &cancel)
            .await
            .map_err(|e| e.to_string()),
        Command::Calendars => reader
            .calendar_list(token, &cancel)
            .await
            .map_err(|e| e.to_string()),
        Command::Events(calendar) => reader
            .events(&calendar, token, &cancel)
            .await
            .map_err(|e| e.to_string()),
        Command::Event(calendar, id) => reader
            .event(&calendar, &id, token, &cancel)
            .await
            .map_err(|e| e.to_string()),
        Command::Create(calendar, event) => writer
            .create(&calendar, &event, token, &cancel)
            .await
            .map_err(|e| e.to_string()),
        Command::Update(calendar, id, event) => writer
            .update(&calendar, &id, &event, token, &cancel)
            .await
            .map_err(|e| e.to_string()),
        Command::Delete(calendar, id) => writer
            .delete(&calendar, &id, token, &cancel)
            .await
            .map_err(|e| e.to_string()),
        _ => return Err("Invalid command".to_owned()),
    }?;
    let mut result = result;
    result.sort_all_objects();
    println!("{result}");
    Ok(())
}
