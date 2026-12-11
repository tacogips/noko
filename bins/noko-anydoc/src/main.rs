#![forbid(unsafe_code)]

use noko_plugin_anydoc_cli::{Context, run};
use std::io::Read;

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let input = if args.len() == 1 && args.first().is_some_and(|arg| arg == "workflow-convert") {
        match read_workflow_input(std::io::stdin()) {
            Ok(input) => input,
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
    } else {
        String::new()
    };
    let context = Context {
        working_directory: std::env::current_dir().unwrap_or_default(),
        temporary_directory: std::env::temp_dir(),
        operator_bin: std::env::var("NOKO_ANYDOC_BIN").ok(),
        plugin_mode: std::env::var_os("NOKO_PLUGIN_ID").is_some(),
        input,
    };
    let outcome = run(&args, &context).await;
    if outcome.code == 0 {
        println!("{}", outcome.output);
    } else {
        eprintln!("{}", outcome.output);
    }
    std::process::exit(outcome.code);
}

const MAX_WORKFLOW_INPUT: usize = 8_000_000;

fn read_workflow_input(reader: impl Read) -> std::io::Result<String> {
    let mut bytes = Vec::new();
    reader
        .take(MAX_WORKFLOW_INPUT as u64 + 1)
        .read_to_end(&mut bytes)?;
    if bytes.len() > MAX_WORKFLOW_INPUT {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "workflow input too large",
        ));
    }
    String::from_utf8(bytes)
        .map_err(|error| std::io::Error::new(std::io::ErrorKind::InvalidData, error))
}

#[cfg(test)]
mod tests {
    #[test]
    fn rejects_oversized_workflow_stdin() {
        use std::io::Read;
        let input = std::io::repeat(b'x').take(super::MAX_WORKFLOW_INPUT as u64 + 100);
        assert!(super::read_workflow_input(input).is_err());
    }
}
