//! Bounded synchronous worker pool.
use crate::{
    protocol::{OracleError, OracleReply, OracleRequest},
    worker::OracleWorker,
};
use std::{
    path::PathBuf,
    sync::{Condvar, Mutex},
    time::Duration,
};

pub struct OraclePool {
    path: PathBuf,
    args: Vec<String>,
    timeout: Duration,
    capacity: usize,
    state: Mutex<State>,
    available: Condvar,
}
struct State {
    idle: Vec<OracleWorker>,
    count: usize,
}
impl OraclePool {
    pub fn new(
        path: PathBuf,
        args: Vec<String>,
        workers: usize,
        timeout: Duration,
    ) -> Result<Self, OracleError> {
        if workers == 0 {
            return Err(OracleError::Protocol(
                "pool requires at least one worker".into(),
            ));
        }
        Ok(Self {
            path,
            args,
            timeout,
            capacity: workers,
            state: Mutex::new(State {
                idle: Vec::new(),
                count: 0,
            }),
            available: Condvar::new(),
        })
    }
    pub fn request(&self, request: &OracleRequest) -> Result<OracleReply, OracleError> {
        let existing = {
            let mut state = self.state.lock().map_err(|_| OracleError::PoolPoisoned)?;
            loop {
                if let Some(worker) = state.idle.pop() {
                    break Some(worker);
                }
                if state.count < self.capacity {
                    state.count += 1;
                    break None;
                }
                state = self
                    .available
                    .wait(state)
                    .map_err(|_| OracleError::PoolPoisoned)?;
            }
        };
        let mut worker = match existing {
            Some(worker) => worker,
            None => match OracleWorker::spawn(&self.path, &self.args, self.timeout) {
                Ok(worker) => worker,
                Err(error) => {
                    let mut state = self.state.lock().map_err(|_| OracleError::PoolPoisoned)?;
                    state.count -= 1;
                    self.available.notify_one();
                    return Err(error);
                }
            },
        };
        let result = worker.request(request);
        let mut state = self.state.lock().map_err(|_| OracleError::PoolPoisoned)?;
        if worker.is_poisoned() {
            state.count -= 1;
        } else {
            state.idle.push(worker);
        }
        self.available.notify_one();
        result
    }
}
