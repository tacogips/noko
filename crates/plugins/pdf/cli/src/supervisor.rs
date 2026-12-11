//! Bounded in-process execution and child-process containment.
use std::{
    io::{Read, Write},
    process::{Command, Stdio},
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};

use noko_plugin_pdf_core::{ErrorKind, Limits, PdfError, guard::run_guarded};
use serde_json::Value;

use crate::{
    Context, SupervisorMode, WriteOps, WriteOutcome,
    worker::{self, WorkerRequest, WorkerResponse},
};

#[allow(clippy::too_many_arguments)]
pub(crate) fn execute(
    operation: &str,
    bytes: Vec<Vec<u8>>,
    password: Option<&str>,
    repair: bool,
    params: &Value,
    limits: &Limits,
    ops: Option<&dyn WriteOps>,
    context: &Context,
) -> Result<WriteOutcome, PdfError> {
    match context.supervisor {
        SupervisorMode::InProcess => {
            let operation = operation.to_owned();
            let password = password.map(str::to_owned);
            let params = params.clone();
            let limits = *limits;
            let owned_ops = ops.map(WriteOps::owned);
            run_guarded(&limits, move || {
                worker::execute(
                    &operation,
                    bytes,
                    password.as_deref(),
                    repair,
                    &params,
                    &limits,
                    owned_ops.as_deref(),
                )
            })
        }
        SupervisorMode::ChildProcess => {
            let request = WorkerRequest {
                operation: operation.to_owned(),
                limits: *limits,
                inputs: bytes.iter().map(|input| worker::encode(input)).collect(),
                password: password.map(str::to_owned),
                repair,
                params: params.clone(),
            };
            child(context, request, limits)
        }
    }
}

fn failed(message: &'static str) -> PdfError {
    PdfError::new(ErrorKind::WorkerFailed, message)
}

fn child(
    context: &Context,
    request: WorkerRequest,
    limits: &Limits,
) -> Result<WriteOutcome, PdfError> {
    let executable = context
        .worker_executable
        .as_ref()
        .ok_or_else(|| failed("worker executable is missing"))?;
    let input = serde_json::to_vec(&request).map_err(|_| failed("invalid worker request"))?;
    let cap = limits
        .max_output_bytes
        .div_ceil(3)
        .saturating_mul(4)
        .saturating_add(1024 * 1024);
    let input_cap = crate::worker_request_cap(limits);
    crate::check_worker_request_size(input.len() as u64, limits)?;
    let mut process = Command::new(executable)
        .arg("__pdf-worker")
        .arg(input_cap.to_string())
        .env_clear()
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| failed("failed to start worker"))?;
    let Some(mut stdin) = process.stdin.take() else {
        let _ = process.kill();
        let _ = process.wait();
        return Err(failed("worker input unavailable"));
    };
    let Some(stdout) = process.stdout.take() else {
        let _ = process.kill();
        let _ = process.wait();
        return Err(failed("worker output unavailable"));
    };
    let (write_tx, write_rx) = mpsc::sync_channel(1);
    let (read_tx, read_rx) = mpsc::sync_channel(1);
    thread::spawn(move || {
        let _ = write_tx.send(stdin.write_all(&input));
    });
    thread::spawn(move || {
        let mut output = Vec::new();
        let result = stdout
            .take(cap.saturating_add(1))
            .read_to_end(&mut output)
            .map(|_| output);
        let _ = read_tx.send(result);
    });
    let started = Instant::now();
    let mut early_output = None;
    let status = loop {
        if let Ok(result) = read_rx.try_recv() {
            match result {
                Ok(output) if output.len() as u64 > cap => {
                    let _ = process.kill();
                    let _ = process.wait();
                    return Err(failed("outputTooLarge"));
                }
                result => early_output = Some(result),
            }
        }
        match process.try_wait() {
            Ok(Some(status)) => break Ok(status),
            Ok(None) if started.elapsed() >= Duration::from_millis(limits.timeout_ms) => {
                let _ = process.kill();
                let _ = process.wait();
                break Err(PdfError::new(ErrorKind::Timeout, "PDF worker timed out"));
            }
            Ok(None) => thread::sleep(Duration::from_millis(5)),
            Err(_) => {
                let _ = process.kill();
                let _ = process.wait();
                break Err(failed("failed to wait for worker"));
            }
        }
    };
    let status = status?;
    if status.code().is_none() {
        return Err(PdfError::new(
            ErrorKind::LibraryPanic,
            "PDF worker terminated by signal",
        ));
    }
    let remaining = || Duration::from_millis(limits.timeout_ms).saturating_sub(started.elapsed());
    let timeout = || PdfError::new(ErrorKind::Timeout, "PDF worker timed out");
    let written = write_rx.recv_timeout(remaining()).map_err(|_| timeout())?;
    let output = match early_output {
        Some(result) => result,
        None => read_rx.recv_timeout(remaining()).map_err(|_| timeout())?,
    }
    .map_err(|_| failed("worker output failed"))?;
    if output.len() as u64 > cap {
        return Err(failed("outputTooLarge"));
    }
    let response: WorkerResponse =
        serde_json::from_slice(&output).map_err(|_| failed("malformed worker output"))?;
    if response.ok {
        if !status.success() || response.error.is_some() || !matches!(written, Ok(())) {
            return Err(failed("worker returned inconsistent output"));
        }
        let mut total = 0_u64;
        let mut files = Vec::new();
        for file in response.files {
            let data = worker::decode(&file.base64)?;
            total = total.saturating_add(data.len() as u64);
            if total > limits.max_output_bytes {
                return Err(PdfError::new(
                    ErrorKind::LimitExceeded,
                    "worker files exceed output limit",
                ));
            }
            files.push((file.name, data));
        }
        Ok(WriteOutcome {
            report: response.result,
            files,
        })
    } else {
        let error = response
            .error
            .ok_or_else(|| failed("malformed worker error"))?;
        let kind = worker::error_kind(&error.kind).ok_or_else(|| failed("unknown worker error"))?;
        if status.success()
            || status.code() != Some(i32::from(noko_plugin_pdf_core::exit_code(kind)))
            || !response.files.is_empty()
        {
            return Err(failed("worker returned inconsistent error"));
        }
        // Do not trust the child to exclude passwords from its error text.
        Err(PdfError::new(kind, noko_plugin_pdf_core::kind_name(kind)))
    }
}
