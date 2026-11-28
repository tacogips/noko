use crate::{Clock, InstantUtc};
use std::{future::Future, pin::Pin, time::Duration};

/// The real UTC wall clock.
#[derive(Debug, Default, Clone, Copy)]
pub struct SystemClock;

impl Clock for SystemClock {
    fn now(&self) -> InstantUtc {
        chrono::Utc::now()
    }
    fn sleep(&self, duration: Duration) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        Box::pin(tokio::time::sleep(duration))
    }
    fn sleep_until(&self, deadline: InstantUtc) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        let duration = (deadline - self.now()).to_std().unwrap_or(Duration::ZERO);
        self.sleep(duration)
    }
}
