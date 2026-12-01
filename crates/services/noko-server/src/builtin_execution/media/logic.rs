//! Pure media planning for the future M4 audio and M5 video routes.
//!
//! Integration: declare this module from `media/mod.rs` when those routes are
//! implemented. M4 supplies bounded parsed silence intervals and consumes
//! `coalesce_silences` and `plan_segments`; M5 supplies 17x16 grayscale samples,
//! consumes `difference_hash`, `kept_frame_indices`, and `frame_timestamp`, and
//! performs its own cancellable media I/O between iterations. M4 must parse
//! bounded ffmpeg silence output, enforce duration and segment caps, and publish
//! segments through the granted staging and custody path. M5 must enforce frame
//! and node-output caps, map kept indices to extraction, handle the last-frame
//! retry and segment carry-forward, and publish through the same custody path.
//! Both routes must use the admitted runner and clean up on cancellation. These
//! functions do not implement routes, execute processes, or acquire media.

/// A finite, nonnegative interval in seconds, with `start <= end`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct Interval {
    pub(crate) start: f64,
    pub(crate) end: f64,
}

/// Invalid values or an explicit resource limit were encountered.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum PlanningError {
    InvalidInput,
    LimitExceeded,
}

fn valid_time(value: f64) -> bool {
    value.is_finite() && value >= 0.0
}

/// Clip, sort, and merge overlapping or touching silences deterministically.
/// Input count is checked before allocation; a zero-length clipped interval is ignored.
pub(crate) fn coalesce_silences(
    duration: f64,
    silences: &[Interval],
    max_silences: usize,
) -> Result<Vec<Interval>, PlanningError> {
    if !valid_time(duration) {
        return Err(PlanningError::InvalidInput);
    }
    if silences.len() > max_silences {
        return Err(PlanningError::LimitExceeded);
    }
    let mut sorted = Vec::with_capacity(silences.len());
    for silence in silences {
        // Negative starts occur in ffmpeg output and are clipped at zero.
        if !silence.start.is_finite() || !silence.end.is_finite() || silence.end < silence.start {
            return Err(PlanningError::InvalidInput);
        }
        let start = silence.start.clamp(0.0, duration);
        let end = silence.end.clamp(0.0, duration);
        if start < end {
            sorted.push(Interval { start, end });
        }
    }
    sorted.sort_by(|a, b| a.start.total_cmp(&b.start).then(a.end.total_cmp(&b.end)));
    let mut merged: Vec<Interval> = Vec::with_capacity(sorted.len());
    for silence in sorted {
        if let Some(last) = merged.last_mut()
            && silence.start <= last.end
        {
            last.end = last.end.max(silence.end);
            continue;
        }
        merged.push(silence);
    }
    Ok(merged)
}

/// Plan batches using Riela's nearest silence midpoint within 20% of target,
/// merging a final remainder shorter than 25% of target. Ties favor input order.
/// Both input and output are bounded and a non-advancing float cursor is rejected.
pub(crate) fn plan_segments(
    duration: f64,
    target: f64,
    silences: &[Interval],
    max_silences: usize,
    max_segments: usize,
) -> Result<Vec<Interval>, PlanningError> {
    if !valid_time(duration) || !target.is_finite() || target <= 0.0 {
        return Err(PlanningError::InvalidInput);
    }
    if silences.len() > max_silences {
        return Err(PlanningError::LimitExceeded);
    }
    if silences
        .iter()
        .any(|s| !valid_time(s.start) || !valid_time(s.end) || s.end < s.start || s.end > duration)
    {
        return Err(PlanningError::InvalidInput);
    }
    if duration == 0.0 {
        return Ok(Vec::new());
    }
    if max_segments == 0 {
        return Err(PlanningError::LimitExceeded);
    }
    let mut result = Vec::new();
    let mut start = 0.0;
    let mut cursor = target;
    while cursor < duration {
        let mut best = None;
        let mut distance = f64::INFINITY;
        for silence in silences {
            let midpoint = silence.start + (silence.end - silence.start) / 2.0;
            let candidate_distance = (midpoint - cursor).abs();
            if midpoint > start
                && candidate_distance <= target * 0.2
                && candidate_distance < distance
            {
                best = Some(midpoint);
                distance = candidate_distance;
            }
        }
        let boundary = best.unwrap_or(cursor).min(duration);
        if boundary <= start {
            break;
        }
        // One more segment is needed after each intermediate boundary. Allow one
        // extra temporarily because Riela merges a short final remainder.
        if result.len() >= max_segments {
            return Err(PlanningError::LimitExceeded);
        }
        result.push(Interval {
            start,
            end: boundary,
        });
        start = boundary;
        let next = cursor + target;
        if next <= cursor {
            return Err(PlanningError::InvalidInput);
        }
        cursor = next;
    }
    if let Some(last) = result.last_mut()
        && duration - start < target * 0.25
    {
        last.end = duration;
        return Ok(result);
    }
    if result.len() >= max_segments {
        return Err(PlanningError::LimitExceeded);
    }
    result.push(Interval {
        start,
        end: duration,
    });
    Ok(result)
}

/// Riela's 256-bit horizontal difference hash, in row-major, low-bit-first order.
pub(crate) fn difference_hash(pixels: &[u8]) -> Result<[u64; 4], PlanningError> {
    if pixels.len() != 17 * 16 {
        return Err(PlanningError::InvalidInput);
    }
    let mut words = [0_u64; 4];
    for y in 0..16 {
        for x in 0..16 {
            if pixels[y * 17 + x] > pixels[y * 17 + x + 1] {
                let bit = y * 16 + x;
                words[bit / 64] |= 1_u64 << (bit % 64);
            }
        }
    }
    Ok(words)
}

/// Keep the first frame and frames whose distance from the last kept frame is
/// strictly greater than the threshold. Input order is preserved.
pub(crate) fn kept_frame_indices(
    hashes: &[[u64; 4]],
    threshold: f64,
    max_frames: usize,
) -> Result<Vec<usize>, PlanningError> {
    if !threshold.is_finite() || !(0.0..=1.0).contains(&threshold) {
        return Err(PlanningError::InvalidInput);
    }
    if hashes.len() > max_frames {
        return Err(PlanningError::LimitExceeded);
    }
    let mut kept = Vec::new();
    let mut previous: Option<&[u64; 4]> = None;
    for (index, hash) in hashes.iter().enumerate() {
        let keep = previous.is_none_or(|prev| {
            let bits: u32 = prev
                .iter()
                .zip(hash)
                .map(|(a, b)| (a ^ b).count_ones())
                .sum();
            f64::from(bits) / 256.0 > threshold
        });
        if keep {
            kept.push(index);
            previous = Some(hash);
        }
    }
    Ok(kept)
}

/// Sample time for the zero-based extracted frame, as in Riela. Reject indices
/// that cannot be represented exactly in f64 or produce a non-finite timestamp.
pub(crate) fn frame_timestamp(index: usize, interval: f64) -> Result<f64, PlanningError> {
    if !interval.is_finite() || interval <= 0.0 || (index as u128) > (1_u128 << 53) {
        return Err(PlanningError::InvalidInput);
    }
    let time = (index as f64) * interval;
    if !time.is_finite() {
        return Err(PlanningError::InvalidInput);
    }
    Ok(time)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn coalesces_clips_and_rejects_bad_input() {
        let intervals = [
            Interval {
                start: 5.0,
                end: 8.0,
            },
            Interval {
                start: -1.0,
                end: 2.0,
            },
            Interval {
                start: 2.0,
                end: 6.0,
            },
            Interval {
                start: 20.0,
                end: 21.0,
            },
        ];
        assert_eq!(
            coalesce_silences(10.0, &intervals, 4),
            Ok(vec![Interval {
                start: 0.0,
                end: 8.0
            }])
        );
        assert_eq!(
            coalesce_silences(10.0, &intervals, 3),
            Err(PlanningError::LimitExceeded)
        );
        assert_eq!(
            coalesce_silences(f64::NAN, &[], 0),
            Err(PlanningError::InvalidInput)
        );
    }

    #[test]
    fn segments_match_riela_and_limits() {
        let silences = [
            Interval {
                start: 29.0,
                end: 31.0,
            },
            Interval {
                start: 59.0,
                end: 61.0,
            },
        ];
        assert_eq!(
            plan_segments(65.0, 30.0, &silences, 2, 2),
            Ok(vec![
                Interval {
                    start: 0.0,
                    end: 30.0
                },
                Interval {
                    start: 30.0,
                    end: 65.0
                }
            ])
        );
        assert_eq!(
            plan_segments(65.0, 30.0, &silences, 2, 1),
            Err(PlanningError::LimitExceeded)
        );
        assert_eq!(
            plan_segments(1.0, 0.0, &[], 0, 1),
            Err(PlanningError::InvalidInput)
        );
        let ties = [
            Interval {
                start: 31.0,
                end: 31.0,
            },
            Interval {
                start: 29.0,
                end: 29.0,
            },
        ];
        assert_eq!(
            plan_segments(60.0, 30.0, &ties, 2, 2).map(|v| v[0].end),
            Ok(31.0)
        );
    }

    #[test]
    fn hash_and_kept_frames_match_riela() {
        let flat = [10_u8; 272];
        let changed: Vec<_> = (0..272).map(|i| if i % 2 == 0 { 10 } else { 20 }).collect();
        let a = difference_hash(&flat).unwrap();
        let b = difference_hash(&changed).unwrap();
        assert_eq!(a, [0; 4]);
        assert_eq!(kept_frame_indices(&[a, a, b], 0.15, 3), Ok(vec![0, 2]));
        assert_eq!(kept_frame_indices(&[a, b], 0.5, 2), Ok(vec![0]));
        assert_eq!(
            difference_hash(&flat[..271]),
            Err(PlanningError::InvalidInput)
        );
        assert_eq!(
            kept_frame_indices(&[a], f64::NAN, 1),
            Err(PlanningError::InvalidInput)
        );
        assert_eq!(
            kept_frame_indices(&[a], 0.0, 0),
            Err(PlanningError::LimitExceeded)
        );
    }

    #[test]
    fn timestamp_checks_float_conversion() {
        assert_eq!(frame_timestamp(3, 0.25), Ok(0.75));
        assert_eq!(
            frame_timestamp(1, f64::INFINITY),
            Err(PlanningError::InvalidInput)
        );
        assert_eq!(
            frame_timestamp(2, f64::MAX),
            Err(PlanningError::InvalidInput)
        );
        if usize::BITS > 53 {
            assert_eq!(
                frame_timestamp(((1_u64 << 53) + 1) as usize, 1.0),
                Err(PlanningError::InvalidInput)
            );
        }
    }
}
