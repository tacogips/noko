//! Bounded interactive line exchange with a child process.
use crate::driver::proc::{
    BoundedLineFramer, ExitOutcome, ProcessError, ProcessGroupGuard, ProcessRequest,
    READ_CHUNK_BYTES, StderrTail, StreamName, exit_code, spawn_piped_group,
    terminate_process_group,
};
use noko_clock::Clock;
use noko_redact::Redactor;
use std::{collections::VecDeque, sync::Arc, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    process::{ChildStdin, ChildStdout},
    sync::mpsc,
    task::JoinHandle,
};
use tokio_util::sync::CancellationToken;

pub struct LineExchange {
    child: ProcessGroupGuard,
    stdin: Option<ChildStdin>,
    stdout: ChildStdout,
    frame: BoundedLineFramer,
    lines: VecDeque<Vec<u8>>,
    eof: bool,
    read_buf: Vec<u8>,
    errors: mpsc::UnboundedReceiver<ProcessError>,
    stderr: JoinHandle<Result<String, ProcessError>>,
    clock: Arc<dyn Clock>,
    grace: Duration,
}
impl LineExchange {
    pub async fn spawn(
        req: ProcessRequest,
        clock: Arc<dyn Clock>,
        redactor: Redactor,
    ) -> Result<Self, ProcessError> {
        let (child, pgid) = spawn_piped_group(
            &req.executable,
            &req.args,
            req.cwd.as_deref(),
            &req.env,
            &req.extra_env,
        )?;
        let mut child = ProcessGroupGuard::new(child, pgid);
        let stdin = child.child_mut().stdin.take();
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| ProcessError::Io("missing stdout".into()))?;
        let mut stderr = child
            .stderr
            .take()
            .ok_or_else(|| ProcessError::Io("missing stderr".into()))?;
        let (tx, errors) = mpsc::unbounded_channel();
        let drain_clock = Arc::clone(&clock);
        let drain_grace = req.kill_grace;
        let stderr = tokio::spawn(async move {
            let mut buf = vec![0; READ_CHUNK_BYTES];
            let mut frame = BoundedLineFramer::new(req.max_stderr_line_bytes);
            let mut tail = StderrTail::new();
            loop {
                let n = stderr
                    .read(&mut buf)
                    .await
                    .map_err(|e| ProcessError::Io(e.to_string()))?;
                if n == 0 {
                    if let Some(line) =
                        frame
                            .finish()
                            .map_err(|limit| ProcessError::OutputLimitExceeded {
                                stream: StreamName::Stderr,
                                limit,
                            })?
                    {
                        tail.push(&line, &redactor);
                    }
                    break;
                }
                let lines = match frame.push_chunk(&buf[..n]) {
                    Ok(lines) => lines,
                    Err(limit) => {
                        let _ = tx.send(ProcessError::OutputLimitExceeded {
                            stream: StreamName::Stderr,
                            limit,
                        });
                        if let Some(pgid) = pgid {
                            terminate_process_group(pgid, drain_grace, drain_clock.as_ref()).await;
                        }
                        return Err(ProcessError::OutputLimitExceeded {
                            stream: StreamName::Stderr,
                            limit,
                        });
                    }
                };
                for mut line in lines {
                    line.push(b'\n');
                    tail.push(&line, &redactor);
                }
            }
            Ok(tail.as_string())
        });
        Ok(Self {
            child,
            stdin,
            stdout,
            frame: BoundedLineFramer::new(req.max_stdout_line_bytes),
            lines: VecDeque::new(),
            eof: false,
            read_buf: vec![0; READ_CHUNK_BYTES],
            errors,
            stderr,
            clock,
            grace: req.kill_grace,
        })
    }
    async fn stop(&mut self) {
        self.stdin.take();
        if let Some(pgid) = self.child.pgid() {
            terminate_process_group(pgid, self.grace, self.clock.as_ref()).await;
        }
        let _ = self.child.kill().await;
        if self.child.wait().await.is_ok() {
            self.child.disarm();
        }
    }
    pub async fn write_line(
        &mut self,
        line: &[u8],
        cancel: &CancellationToken,
    ) -> Result<(), ProcessError> {
        if cancel.is_cancelled() {
            self.stop().await;
            return Err(ProcessError::Cancelled);
        }
        if let Ok(err) = self.errors.try_recv() {
            self.stop().await;
            return Err(err);
        }
        let Some(stdin) = self.stdin.as_mut() else {
            return Err(ProcessError::Io("stdin closed".into()));
        };
        let result = tokio::select! { biased; _ = cancel.cancelled() => Err(ProcessError::Cancelled), Some(err) = self.errors.recv() => Err(err), result = async { stdin.write_all(line).await?; stdin.write_all(b"\n").await } => result.map_err(|e| ProcessError::Io(e.to_string())) };
        if result.is_err() {
            self.stop().await;
        }
        result
    }
    pub async fn read_line(
        &mut self,
        cancel: &CancellationToken,
    ) -> Result<Option<Vec<u8>>, ProcessError> {
        loop {
            if cancel.is_cancelled() {
                self.stop().await;
                return Err(ProcessError::Cancelled);
            }
            if let Ok(err) = self.errors.try_recv() {
                self.stop().await;
                return Err(err);
            }
            if let Some(line) = self.lines.pop_front() {
                return Ok(Some(line));
            }
            if self.eof {
                return Ok(None);
            }
            let result = tokio::select! { biased; _ = cancel.cancelled() => Err(ProcessError::Cancelled), Some(err) = self.errors.recv() => Err(err), result = self.stdout.read(&mut self.read_buf) => result.map_err(|e| ProcessError::Io(e.to_string())) };
            let n = match result {
                Ok(n) => n,
                Err(err) => {
                    self.stop().await;
                    return Err(err);
                }
            };
            if n == 0 {
                self.eof = true;
                if let Some(line) =
                    self.frame
                        .finish()
                        .map_err(|limit| ProcessError::OutputLimitExceeded {
                            stream: StreamName::Stdout,
                            limit,
                        })?
                {
                    self.lines.push_back(line);
                }
            } else {
                match self.frame.push_chunk(&self.read_buf[..n]) {
                    Ok(lines) => self.lines.extend(lines),
                    Err(limit) => {
                        self.stop().await;
                        return Err(ProcessError::OutputLimitExceeded {
                            stream: StreamName::Stdout,
                            limit,
                        });
                    }
                }
            }
        }
    }
    pub async fn close(mut self) -> Result<ExitOutcome, ProcessError> {
        self.stdin.take();
        let status = tokio::select! { result = self.child.wait() => result.map_err(|e| ProcessError::Io(e.to_string()))?, _ = self.clock.sleep(self.grace) => { if let Some(pgid) = self.child.pgid() { terminate_process_group(pgid, self.grace, self.clock.as_ref()).await; } self.child.wait().await.map_err(|e| ProcessError::Io(e.to_string()))? } };
        if let Some(pgid) = self.child.pgid() {
            terminate_process_group(pgid, self.grace, self.clock.as_ref()).await;
        }
        self.child.disarm();
        let tail = self
            .stderr
            .await
            .map_err(|e| ProcessError::Io(e.to_string()))??;
        let code = exit_code(status);
        if code != 0 {
            return Err(ProcessError::NonZeroExit {
                code,
                stderr_tail: tail,
            });
        }
        Ok(ExitOutcome {
            exit_code: code,
            stderr_tail: tail,
        })
    }
}
