use crate::{Context, SupervisorMode};
use std::io::{Read, Write};

fn io_failure() -> std::process::ExitCode {
    eprintln!(r#"{{"status":"error","error":{{"kind":"io","message":"I/O error","exitCode":7}}}}"#);
    std::process::ExitCode::from(7)
}

fn read_stdin(cap: u64) -> std::io::Result<Vec<u8>> {
    let mut data = Vec::new();
    std::io::stdin()
        .lock()
        .take(cap.saturating_add(1))
        .read_to_end(&mut data)?;
    if data.len() as u64 > cap {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "input exceeds limit",
        ));
    }
    Ok(data)
}

/// Run the shared process entry point with the selected tier's operations.
#[doc(hidden)]
pub fn run_process(
    dispatch: fn(&[String], &Context) -> crate::Response,
    worker: fn(&[u8]) -> (Vec<u8>, u8),
    plugin_mode: fn() -> bool,
) -> std::process::ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().is_some_and(|arg| arg == "__pdf-worker") {
        let cap = match args.get(1).and_then(|arg| arg.parse::<u64>().ok()) {
            Some(cap) if args.len() == 2 && cap <= crate::MAX_REQUEST_BYTES => cap,
            _ => return io_failure(),
        };
        let data = match read_stdin(cap) {
            Ok(data) => data,
            Err(_) => return io_failure(),
        };
        let (output, code) = worker(&data);
        if std::io::stdout().lock().write_all(&output).is_err() {
            return io_failure();
        }
        return std::process::ExitCode::from(code);
    }
    let working_directory = match std::env::current_dir() {
        Ok(path) => path,
        Err(_) => return io_failure(),
    };
    let workflow = args == ["workflow-read"] || args == ["workflow-write"];
    let needs_stdin = workflow || args.iter().any(|arg| arg == "--password-stdin");
    let stdin = if needs_stdin {
        let cap = if workflow {
            crate::MAX_WORKFLOW_REQUEST_BYTES
        } else {
            4096
        };
        match read_stdin(cap) {
            Ok(data) => data,
            Err(_) => return io_failure(),
        }
    } else {
        Vec::new()
    };
    let worker_executable = std::env::current_exe().ok();
    let supervisor = if worker_executable.is_some() {
        SupervisorMode::ChildProcess
    } else {
        SupervisorMode::InProcess
    };
    let context = Context {
        working_directory,
        plugin_mode: plugin_mode(),
        stdin,
        worker_executable,
        supervisor,
    };
    let response = dispatch(&args, &context);
    if response.suppressed {
        return std::process::ExitCode::from(response.exit_code);
    }
    if response.exit_code == 0 {
        println!("{}", response.output);
    } else {
        eprintln!("{}", response.output);
    }
    std::process::ExitCode::from(response.exit_code)
}
