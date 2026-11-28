use std::{fmt, sync::Arc};

use crate::MAX_DURATION_MS;

/// Jitter applied to a capped exponential delay.
#[derive(Clone)]
pub enum Jitter {
    None,
    Deterministic {
        fraction_bps: u32,
    },
    Uniform {
        lo_bps: u32,
        hi_bps: u32,
        sample: Arc<dyn Fn() -> f64 + Send + Sync>,
    },
}

impl fmt::Debug for Jitter {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::None => f.write_str("None"),
            Self::Deterministic { fraction_bps } => f
                .debug_struct("Deterministic")
                .field("fraction_bps", fraction_bps)
                .finish(),
            Self::Uniform { lo_bps, hi_bps, .. } => f
                .debug_struct("Uniform")
                .field("lo_bps", lo_bps)
                .field("hi_bps", hi_bps)
                .finish_non_exhaustive(),
        }
    }
}

/// Add millisecond values, saturating at the formal limit.
pub fn sat_add_ms(a: u64, b: u64) -> u64 {
    (u128::from(a) + u128::from(b)).min(u128::from(MAX_DURATION_MS)) as u64
}

/// Multiply a millisecond value by a power of two, saturating at the formal limit.
pub fn sat_mul_pow2_ms(base: u64, exponent: u32) -> u64 {
    if base == 0 {
        return 0;
    }
    if exponent >= 63 {
        return MAX_DURATION_MS;
    }
    (u128::from(base) << exponent).min(u128::from(MAX_DURATION_MS)) as u64
}

/// Cap a delay at the configured and formal limits.
pub fn cap_delay_ms(max_delay: Option<u64>, delay: u64) -> u64 {
    delay
        .min(max_delay.unwrap_or(MAX_DURATION_MS))
        .min(MAX_DURATION_MS)
}

/// Apply jitter in integer milliseconds, before the policy cap.
pub fn apply_jitter_ms(delay: u64, attempt: u32, jitter: &Jitter) -> u64 {
    let d = u128::from(delay);
    let result = match jitter {
        Jitter::None => d,
        Jitter::Deterministic { fraction_bps } => {
            d + d * u128::from(*fraction_bps) * ((u128::from(attempt) + 1) % 3) / 20_000
        }
        Jitter::Uniform {
            lo_bps,
            hi_bps,
            sample,
        } => {
            let value = sample();
            let value = if value.is_nan() {
                0.0
            } else {
                value.clamp(0.0, 1.0)
            };
            let factor = f64::from(*lo_bps) + f64::from(hi_bps.saturating_sub(*lo_bps)) * value;
            d * u128::from(factor as u32) / 10_000
        }
    };
    result.min(u128::from(MAX_DURATION_MS)) as u64
}
