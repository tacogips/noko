#![forbid(unsafe_code)]

use noko_plugin_gcal_cli::{Command, HELP, access_token, parse};
use noko_plugin_gcal_read::CalendarReader;
use tokio_util::sync::CancellationToken;

#[tokio::main]
async fn main() {
    if let Err(message) = run().await {
        eprintln!("{message}");
        std::process::exit(1);
    }
}

async fn run() -> Result<(), String> {
    let args = std::env::args().skip(1).collect::<Vec<_>>();
    let command = parse(&args, false).map_err(str::to_owned)?;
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
    let token = access_token(&env).map_err(str::to_owned)?;
    let reader = CalendarReader::default();
    let cancel = CancellationToken::new();
    let result = match command {
        Command::Calendars => reader.calendar_list(token, &cancel).await,
        Command::Events(calendar) => reader.events(&calendar, token, &cancel).await,
        Command::Event(calendar, id) => reader.event(&calendar, &id, token, &cancel).await,
        _ => return Err("Invalid command".to_owned()),
    }
    .map_err(|e| e.to_string())?;
    println!("{result}");
    Ok(())
}
