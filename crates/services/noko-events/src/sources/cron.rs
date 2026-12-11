//! Cron overlap admission.
use crate::OverlapPolicy;
#[derive(Debug, Default)]
pub struct CronOverlap {
    running: usize,
}
impl CronOverlap {
    pub fn admit(&mut self, policy: OverlapPolicy) -> bool {
        if self.running > 0 && policy == OverlapPolicy::Skip {
            false
        } else {
            self.running += 1;
            true
        }
    }
    pub fn settle(&mut self) {
        self.running = self.running.saturating_sub(1);
    }
}
