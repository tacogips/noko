use crate::{CronError, Schedule};

fn number(s: &str) -> Result<u32, CronError> {
    if s.is_empty() || !s.bytes().all(|b| b.is_ascii_digit()) {
        return Err(CronError::InvalidFieldValue);
    }
    s.parse().map_err(|_| CronError::InvalidFieldValue)
}

fn field(raw: &str, min: u32, max: u32, dow: bool) -> Result<u64, CronError> {
    let mut bits = 0;
    for item in raw.split(',') {
        let mut parts = item.split('/');
        let base = parts.next().ok_or(CronError::InvalidFieldValue)?;
        let step = match parts.next() {
            Some(s) => {
                let n = number(s).map_err(|_| CronError::InvalidStep)?;
                if n == 0 {
                    return Err(CronError::InvalidStep);
                }
                n
            }
            None => 1,
        };
        if parts.next().is_some() {
            return Err(CronError::InvalidStep);
        }
        let (start, end) = if base == "*" {
            (min, max)
        } else if let Some((a, b)) = base.split_once('-') {
            (number(a)?, number(b)?)
        } else {
            let n = number(base)?;
            (n, if item.contains('/') { max } else { n })
        };
        if start < min || end > max || start > max || end < min {
            return Err(CronError::InvalidFieldValue);
        }
        if start > end {
            return Err(CronError::InvalidRange);
        }
        for n in (start..=end).step_by(step as usize) {
            bits |= 1u64 << if dow { n % 7 } else { n };
        }
    }
    Ok(bits)
}

impl Schedule {
    /// Parse a six-field expression: second, minute, hour, day, month, weekday.
    pub fn parse(expr: &str) -> Result<Self, CronError> {
        let fields: Vec<_> = expr.split_whitespace().collect();
        if fields.len() != 6 {
            return Err(CronError::InvalidFieldCount);
        }
        Ok(Self {
            seconds: field(fields[0], 0, 59, false)?,
            minutes: field(fields[1], 0, 59, false)?,
            hours: field(fields[2], 0, 23, false)? as u32,
            days_of_month: field(fields[3], 1, 31, false)? as u32,
            months: field(fields[4], 1, 12, false)? as u16,
            days_of_week: field(fields[5], 0, 7, true)? as u8,
            dom_restricted: fields[3] != "*",
            dow_restricted: fields[5] != "*",
        })
    }
}

/// Convert a divisor-based seconds, minutes, or hours shorthand to a cron expression.
pub fn expression_every(shorthand: &str) -> Result<String, CronError> {
    let s = shorthand.trim();
    let (digits, unit) = match s.as_bytes().last() {
        Some(b's' | b'm' | b'h') => (&s[..s.len() - 1], s.as_bytes()[s.len() - 1]),
        _ => (s, b'm'),
    };
    let n = number(digits).map_err(|_| CronError::InvalidEveryShorthand)?;
    let modulus = if unit == b'h' { 24 } else { 60 };
    if n == 0 || modulus % n != 0 {
        return Err(CronError::InvalidEveryShorthand);
    }
    let pattern = if n == 1 {
        "*".to_owned()
    } else {
        format!("*/{n}")
    };
    Ok(match unit {
        b's' => format!("{pattern} * * * * *"),
        b'h' => format!("0 0 {pattern} * * *"),
        _ => format!("0 {pattern} * * * *"),
    })
}
