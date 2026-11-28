#![forbid(unsafe_code)]

/// A recognized YouTube CLI command and its access tier.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Command {
    Read,
    Collect,
    Write,
    Auth,
    Help,
    Version,
}

/// Parse a command before loading credentials or dispatching any request.
pub fn parse_command(args: &[String]) -> Result<Command, &'static str> {
    match args.first().map(String::as_str) {
        Some("--help" | "-h") | None => Ok(Command::Help),
        Some("--version" | "-V") => Ok(Command::Version),
        Some("list" | "videos" | "channels" | "playlist-items" | "captions") => Ok(Command::Read),
        Some("collect") => Ok(Command::Collect),
        Some("video-upload" | "video-privacy" | "caption-upload" | "insert" | "delete") => {
            Ok(Command::Write)
        }
        Some("auth")
            if matches!(
                args.get(1).map(String::as_str),
                Some("login" | "status" | "refresh" | "logout")
            ) =>
        {
            Ok(Command::Auth)
        }
        _ => Err("unknown or incomplete command"),
    }
}

/// Reject writes before credentials are resolved for a reader executable.
pub fn enforce_reader(command: Command) -> Result<(), &'static str> {
    if command == Command::Write {
        Err("write commands are unavailable in the reader")
    } else {
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reader_rejects_all_write_commands() {
        for name in [
            "video-upload",
            "video-privacy",
            "caption-upload",
            "insert",
            "delete",
        ] {
            let command = parse_command(&[name.into()]).unwrap();
            assert!(enforce_reader(command).is_err());
        }
        assert!(enforce_reader(parse_command(&["collect".into()]).unwrap()).is_ok());
    }
}
