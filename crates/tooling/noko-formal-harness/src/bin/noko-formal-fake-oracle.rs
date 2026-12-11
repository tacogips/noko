//! Deterministic process fixture for worker lifecycle tests.
use std::io::{self, BufRead, Write};
use std::time::Duration;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = std::env::args().skip(1);
    let mode = args.next().unwrap_or_else(|| "echo".to_owned());
    let parameter = args
        .next()
        .and_then(|arg| arg.parse::<u64>().ok())
        .unwrap_or(1);
    let stdin = io::stdin();
    let mut stdout = io::stdout().lock();
    for (index, line) in stdin.lock().lines().enumerate() {
        let line = line?;
        if mode == "crash-after-n" && index as u64 >= parameter {
            std::process::exit(1);
        }
        let request: serde_json::Value = serde_json::from_str(&line)?;
        let id = request["id"].as_u64().ok_or("missing id")?;
        if mode == "hang" && id == parameter {
            std::thread::sleep(Duration::from_secs(3600));
        }
        if mode == "malformed" && id == parameter {
            writeln!(stdout, "{{invalid")?;
        } else {
            if mode == "echo" && parameter > 1 {
                std::thread::sleep(Duration::from_millis(parameter));
            }
            let reply = serde_json::json!({"id": if mode == "wrong-id" && id == parameter { id.wrapping_add(1) } else { id }, "ok": true, "result": request["args"]});
            writeln!(stdout, "{reply}")?;
        }
        stdout.flush()?;
    }
    Ok(())
}
