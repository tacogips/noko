//! Strict, bounded parsing of ffmpeg's silencedetect diagnostics.
use super::logic::{Interval, PlanningError, coalesce_silences};

/// Parse `silence_start`/`silence_end` pairs and close a trailing silence at EOF.
/// The caller must reject a truncated process report before calling this function.
pub(super) fn parse_silences(
    stderr: &[u8],
    duration: f64,
    max_bytes: usize,
    max_silences: usize,
) -> Result<Vec<Interval>, PlanningError> {
    if stderr.len() > max_bytes {
        return Err(PlanningError::LimitExceeded);
    }
    if !duration.is_finite() || duration < 0.0 {
        return Err(PlanningError::InvalidInput);
    }
    let text = std::str::from_utf8(stderr).map_err(|_| PlanningError::InvalidInput)?;
    let mut start = None;
    let mut intervals = Vec::new();
    for line in text.lines() {
        let begin = line.find("silence_start:");
        let end = line.find("silence_end:");
        if begin.is_some() && end.is_some() {
            return Err(PlanningError::InvalidInput);
        }
        if let Some(index) = begin {
            if start.is_some() {
                return Err(PlanningError::InvalidInput);
            }
            start = Some(parse_number(&line[index + "silence_start:".len()..])?);
        }
        if let Some(index) = end {
            let stop = parse_number(&line[index + "silence_end:".len()..])?;
            let begin = start.take().ok_or(PlanningError::InvalidInput)?;
            if intervals.len() >= max_silences {
                return Err(PlanningError::LimitExceeded);
            }
            intervals.push(Interval {
                start: begin,
                end: stop,
            });
        }
    }
    if let Some(begin) = start {
        if intervals.len() >= max_silences {
            return Err(PlanningError::LimitExceeded);
        }
        intervals.push(Interval {
            start: begin,
            end: duration,
        });
    }
    coalesce_silences(duration, &intervals, max_silences)
}

fn parse_number(s: &str) -> Result<f64, PlanningError> {
    let value: f64 = s
        .split_ascii_whitespace()
        .next()
        .ok_or(PlanningError::InvalidInput)?
        .parse()
        .map_err(|_| PlanningError::InvalidInput)?;
    if value.is_finite() {
        Ok(value)
    } else {
        Err(PlanningError::InvalidInput)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_pairs_and_closes_final_silence() {
        let log = b"[filter] silence_start: -0.1\n[filter] silence_end: 2 | silence_duration: 2.1\n[filter] silence_start: 9\n";
        assert_eq!(
            parse_silences(log, 10.0, 1024, 2),
            Ok(vec![
                Interval {
                    start: 0.0,
                    end: 2.0
                },
                Interval {
                    start: 9.0,
                    end: 10.0
                },
            ])
        );
    }

    #[test]
    fn rejects_unpaired_malformed_nonfinite_and_excess_output() {
        for log in [
            &b"silence_end: 2"[..],
            &b"silence_start: 1\nsilence_start: 2"[..],
            &b"silence_start: NaN"[..],
            &b"silence_start: 4\nsilence_end: 3"[..],
            &b"silence_start: \xff"[..],
        ] {
            assert_eq!(
                parse_silences(log, 10.0, 1024, 2),
                Err(PlanningError::InvalidInput)
            );
        }
        assert_eq!(
            parse_silences(b"extra", 10.0, 4, 2),
            Err(PlanningError::LimitExceeded)
        );
        assert_eq!(
            parse_silences(b"silence_start: 1", 10.0, 100, 0),
            Err(PlanningError::LimitExceeded)
        );
    }
}
