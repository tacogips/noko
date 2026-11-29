use crate::core::RetryPolicy;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DispatchStage {
    BeforeSend,
    Sending,
    Response,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RetryDecision {
    Retry,
    Stop,
    Unknown,
}
pub fn decide(stage: DispatchStage, bytes_written: bool, safe_method: bool) -> RetryDecision {
    if bytes_written {
        RetryDecision::Unknown
    } else if stage == DispatchStage::Response || !safe_method {
        RetryDecision::Stop
    } else {
        RetryDecision::Retry
    }
}
pub fn map_httpx_stage(stage: noko_httpx::Stage) -> DispatchStage {
    match stage {
        noko_httpx::Stage::None
        | noko_httpx::Stage::Dns
        | noko_httpx::Stage::Connect
        | noko_httpx::Stage::Tls => DispatchStage::BeforeSend,
        noko_httpx::Stage::RequestWriting | noko_httpx::Stage::RequestWritten => {
            DispatchStage::Sending
        }
        noko_httpx::Stage::Response => DispatchStage::Response,
    }
}
pub fn backoff_delay_ms(policy: &RetryPolicy, attempt_index: u32) -> u64 {
    let policy = policy.clamped();
    noko_retry::cap_delay_ms(
        Some(policy.max_delay_ms),
        noko_retry::sat_mul_pow2_ms(policy.initial_delay_ms, attempt_index.saturating_sub(1)),
    )
}
