//! Canonical bounded regular expression matching.
use super::{OutputSchemaError, ValidatorOptions};
use std::collections::HashMap;
use std::time::Instant;

/// Evaluate a pattern under its time and backtracking budgets.
pub fn matches(
    pattern: &str,
    value: &str,
    path: &str,
    options: &ValidatorOptions,
) -> Result<bool, OutputSchemaError> {
    matches_cached(&mut PatternCache::default(), pattern, value, path, options)
}

/// Compiled pattern engine, chosen exactly as an uncached match would choose it.
enum Compiled {
    Fast(regex::Regex),
    Fancy(fancy_regex::Regex),
}

/// Per-validation compile cache keyed by pattern; the options never change within one cache.
#[derive(Default)]
pub(super) struct PatternCache {
    compiled: HashMap<String, Result<Compiled, String>>,
}

impl PatternCache {
    fn get(
        &mut self,
        pattern: &str,
        options: &ValidatorOptions,
    ) -> Result<&Compiled, OutputSchemaError> {
        let entry = self.compiled.entry(pattern.to_owned()).or_insert_with(|| {
            compile(pattern, options).map_err(|error| match error {
                OutputSchemaError::InvalidSchema(message) => message,
                other => other.to_string(),
            })
        });
        match entry {
            Ok(compiled) => Ok(compiled),
            Err(message) => Err(OutputSchemaError::InvalidSchema(message.clone())),
        }
    }
}

fn compile(pattern: &str, options: &ValidatorOptions) -> Result<Compiled, OutputSchemaError> {
    let (normalized, possessive) = normalize_possessive(pattern)?;
    if !possessive && regex_syntax::Parser::new().parse(pattern).is_ok() {
        regex::Regex::new(pattern)
            .map(Compiled::Fast)
            .map_err(|error| OutputSchemaError::InvalidSchema(error.to_string()))
    } else {
        fancy_regex::RegexBuilder::new(&normalized)
            .backtrack_limit(options.backtrack_limit)
            .build()
            .map(Compiled::Fancy)
            .map_err(|error| OutputSchemaError::InvalidSchema(error.to_string()))
    }
}

/// Like [`matches`], reusing compiled patterns from `cache`.
pub(super) fn matches_cached(
    cache: &mut PatternCache,
    pattern: &str,
    value: &str,
    path: &str,
    options: &ValidatorOptions,
) -> Result<bool, OutputSchemaError> {
    let start = Instant::now();
    matches_with_elapsed(cache, pattern, value, path, options, || {
        #[cfg(test)]
        if let Some(elapsed) = TEST_ELAPSED.with(std::cell::Cell::get) {
            return elapsed;
        }
        start.elapsed()
    })
}

#[cfg(test)]
thread_local! {
    static TEST_ELAPSED: std::cell::Cell<Option<std::time::Duration>> = const { std::cell::Cell::new(None) };
}
/// Override elapsed time only on the current test thread, restoring it on unwind.
#[cfg(test)]
pub(crate) fn with_test_elapsed<T>(elapsed: std::time::Duration, run: impl FnOnce() -> T) -> T {
    struct Reset(Option<std::time::Duration>);
    impl Drop for Reset {
        fn drop(&mut self) {
            TEST_ELAPSED.with(|current| current.set(self.0));
        }
    }
    let previous = TEST_ELAPSED.with(|current| current.replace(Some(elapsed)));
    let _reset = Reset(previous);
    run()
}

fn matches_with_elapsed(
    cache: &mut PatternCache,
    pattern: &str,
    value: &str,
    path: &str,
    options: &ValidatorOptions,
    elapsed: impl FnOnce() -> std::time::Duration,
) -> Result<bool, OutputSchemaError> {
    let timeout = || OutputSchemaError::PatternMatchTimeout {
        path: path.to_owned(),
        pattern: pattern.to_owned(),
    };
    let result = match cache.get(pattern, options)? {
        Compiled::Fast(compiled) => compiled.is_match(value),
        Compiled::Fancy(compiled) => match compiled.is_match(value) {
            Ok(result) => result,
            Err(fancy_regex::Error::RuntimeError(
                fancy_regex::RuntimeError::BacktrackLimitExceeded
                | fancy_regex::RuntimeError::StackOverflow,
            )) => return Err(timeout()),
            Err(error) => return Err(OutputSchemaError::InvalidSchema(error.to_string())),
        },
    };
    if elapsed() > options.pattern_match_timeout {
        return Err(timeout());
    }
    Ok(result)
}

/// Check pattern syntax independently of the candidate payload.
pub(super) fn validate_pattern(pattern: &str) -> Result<(), OutputSchemaError> {
    let (normalized, possessive) = normalize_possessive(pattern)?;
    if !possessive && regex_syntax::Parser::new().parse(pattern).is_ok() {
        regex::Regex::new(pattern)
            .map_err(|error| OutputSchemaError::InvalidSchema(error.to_string()))?;
    } else {
        fancy_regex::RegexBuilder::new(&normalized)
            .build()
            .map_err(|error| OutputSchemaError::InvalidSchema(error.to_string()))?;
    }
    Ok(())
}

/// Locate the end of a syntactically valid counted repetition.
fn counted_end(chars: &[char], start: usize) -> Option<usize> {
    if chars.get(start) != Some(&'{') {
        return None;
    }
    let mut i = start + 1;
    let first = i;
    while chars.get(i).is_some_and(char::is_ascii_digit) {
        i += 1;
    }
    if i == first {
        return None;
    }
    if chars.get(i) == Some(&',') {
        i += 1;
        while chars.get(i).is_some_and(char::is_ascii_digit) {
            i += 1;
        }
    }
    (chars.get(i) == Some(&'}')).then_some(i)
}

fn next_significant(chars: &[char], mut index: usize, extended: bool) -> usize {
    if extended {
        while index < chars.len() {
            if chars[index].is_whitespace() {
                index += 1;
            } else if chars[index] == '#' {
                while index < chars.len() && chars[index] != '\n' {
                    index += 1;
                }
            } else {
                break;
            }
        }
    }
    index
}

/// Rewrite possessive repetition around its preceding atom into an atomic group.
fn normalize_possessive(pattern: &str) -> Result<(String, bool), OutputSchemaError> {
    if pattern.len() > 16_384 {
        return Err(OutputSchemaError::InvalidSchema(
            "pattern exceeds size limit".into(),
        ));
    }
    let chars: Vec<char> = pattern.chars().collect();
    let mut output = String::new();
    let mut atom_start = 0usize;
    let mut group_starts = Vec::new();
    let mut extended = false;
    let mut i = 0;
    let mut normalized = false;
    while i < chars.len() {
        let ch = chars[i];
        if extended && ch.is_whitespace() {
            i += 1;
            continue;
        }
        if extended && ch == '#' {
            while i < chars.len() && chars[i] != '\n' {
                i += 1;
            }
            if i < chars.len() {
                i += 1;
            }
            continue;
        }
        match ch {
            '\\' => {
                atom_start = output.len();
                output.push(ch);
                i += 1;
                if i < chars.len() {
                    let escape = chars[i];
                    output.push(escape);
                    if matches!(escape, 'p' | 'P' | 'x' | 'u' | 'U')
                        && chars.get(i + 1) == Some(&'{')
                    {
                        i += 1;
                        output.push('{');
                        while i + 1 < chars.len() {
                            i += 1;
                            output.push(chars[i]);
                            if chars[i] == '}' {
                                break;
                            }
                        }
                    } else {
                        let width = match escape {
                            'p' | 'P' => 1,
                            'x' => 2,
                            'u' => 4,
                            'U' => 8,
                            _ => 0,
                        };
                        for _ in 0..width {
                            if i + 1 >= chars.len() {
                                break;
                            }
                            i += 1;
                            output.push(chars[i]);
                        }
                    }
                }
            }
            '[' => {
                atom_start = output.len();
                output.push(ch);
                i += 1;
                // 0 = empty, 1 = leading negation, 2 = at least one member.
                let mut states = vec![0u8];
                let mut escaped = false;
                while i < chars.len() {
                    let current = chars[i];
                    if !escaped && extended && current.is_whitespace() {
                        i += 1;
                        continue;
                    }
                    if !escaped && extended && current == '#' {
                        while i < chars.len() && chars[i] != '\n' {
                            i += 1;
                        }
                        if i < chars.len() {
                            i += 1;
                        }
                        continue;
                    }
                    output.push(current);
                    if escaped {
                        if let Some(state) = states.last_mut() {
                            *state = 2;
                        }
                        escaped = false;
                        i += 1;
                        continue;
                    }
                    if current == '\\' {
                        escaped = true;
                        i += 1;
                        continue;
                    }
                    if current == '[' {
                        if let Some(state) = states.last_mut() {
                            *state = 2;
                        }
                        states.push(0);
                    } else if current == ']' {
                        if states.last().is_some_and(|state| *state < 2) {
                            if let Some(state) = states.last_mut() {
                                *state = 2;
                            }
                        } else {
                            states.pop();
                            if states.is_empty() {
                                break;
                            }
                        }
                    } else if let Some(state) = states.last_mut() {
                        if current == '^' && *state == 0 {
                            *state = 1;
                        } else {
                            *state = 2;
                        }
                    }
                    i += 1;
                }
            }
            '(' => {
                // Inline flag groups update comment parsing for their scope.
                if chars.get(i + 1) == Some(&'?') {
                    let mut j = i + 2;
                    let mut next_extended = extended;
                    let mut enabling = true;
                    let mut flags = false;
                    while let Some(&flag) = chars.get(j) {
                        if flag == '-' {
                            enabling = false;
                            j += 1;
                            continue;
                        }
                        if matches!(flag, 'i' | 'm' | 's' | 'U' | 'u' | 'x' | 'R') {
                            flags = true;
                            if flag == 'x' {
                                next_extended = enabling;
                            }
                            j += 1;
                        } else {
                            break;
                        }
                    }
                    if flags && matches!(chars.get(j), Some(')' | ':')) {
                        atom_start = output.len();
                        for item in &chars[i..=j] {
                            output.push(*item);
                        }
                        if chars[j] == ':' {
                            group_starts.push((atom_start, extended));
                        }
                        extended = next_extended;
                        i = j + 1;
                        continue;
                    }
                }
                group_starts.push((output.len(), extended));
                atom_start = output.len();
                output.push(ch);
            }
            ')' => {
                output.push(ch);
                if let Some((start, old_extended)) = group_starts.pop() {
                    atom_start = start;
                    extended = old_extended;
                }
            }
            '*' | '+' | '?' | '{' => {
                let quantifier_end = if ch == '{' {
                    counted_end(&chars, i)
                } else {
                    Some(i)
                };
                if let Some(end) = quantifier_end {
                    let quantifier: String = chars[i..=end].iter().collect();
                    // `a+?+` remains a lazy repetition followed by another repetition.
                    let lazy_then_repeat = ch == '?' && output.ends_with(['+', '*', '?', '}']);
                    let possessive = next_significant(&chars, end + 1, extended);
                    if !lazy_then_repeat && chars.get(possessive) == Some(&'+') {
                        let following = next_significant(&chars, possessive + 1, extended);
                        if chars
                            .get(following)
                            .is_some_and(|c| matches!(c, '*' | '+' | '?'))
                            || counted_end(&chars, following).is_some()
                        {
                            return Err(OutputSchemaError::InvalidSchema(
                                "invalid repetition after possessive quantifier".into(),
                            ));
                        }
                        let atom = output.split_off(atom_start);
                        output.push_str("(?>");
                        output.push_str(&atom);
                        output.push_str(&quantifier);
                        output.push(')');
                        i = possessive;
                        normalized = true;
                    } else {
                        output.push_str(&quantifier);
                        i = end;
                    }
                } else {
                    atom_start = output.len();
                    output.push(ch);
                }
            }
            _ => {
                atom_start = output.len();
                output.push(ch);
            }
        }
        i += 1;
    }
    Ok((output, normalized))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;
    #[test]
    fn over_budget_fast_match_is_timeout_without_verdict() {
        let options = ValidatorOptions {
            pattern_match_timeout: Duration::from_millis(1),
            backtrack_limit: 100,
        };
        let result = matches_with_elapsed(
            &mut PatternCache::default(),
            "(a+)+b",
            "aaaaab",
            "$.x",
            &options,
            || Duration::from_millis(2),
        );
        assert!(
            matches!(result, Err(OutputSchemaError::PatternMatchTimeout { path, pattern }) if path == "$.x" && pattern == "(a+)+b")
        );
    }
}
