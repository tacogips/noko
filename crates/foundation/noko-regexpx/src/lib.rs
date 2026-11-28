//! Bounded regular expressions with lookaround and backreferences.

mod error;
mod scan;

pub use error::RegexError;

/// Matching flags and maximum backtracking steps.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RegexOptions {
    pub case_insensitive: bool,
    pub multiline: bool,
    pub dot_all: bool,
    pub backtrack_limit: usize,
}

impl Default for RegexOptions {
    fn default() -> Self {
        Self {
            case_insensitive: false,
            multiline: false,
            dot_all: false,
            backtrack_limit: 1_000_000,
        }
    }
}

/// UTF-8 byte offsets into the searched string.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MatchRange {
    pub start: usize,
    pub end: usize,
}

/// Captured group byte ranges, including group zero.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Captures {
    groups: Vec<Option<MatchRange>>,
}

impl Captures {
    /// Number of capture slots, including unmatched groups.
    pub fn len(&self) -> usize {
        self.groups.len()
    }
    /// Whether there are no capture slots.
    pub fn is_empty(&self) -> bool {
        self.groups.is_empty()
    }
    /// Return a capture's byte range when it matched.
    pub fn get(&self, index: usize) -> Option<MatchRange> {
        self.groups.get(index).copied().flatten()
    }
    /// Return a capture from the supplied haystack when its offsets are valid.
    pub fn as_str<'a>(&self, index: usize, haystack: &'a str) -> Option<&'a str> {
        let range = self.get(index)?;
        haystack.get(range.start..range.end)
    }
}

/// Compiled bounded regular expression.
#[derive(Debug, Clone)]
pub struct Regexpx {
    inner: fancy_regex::Regex,
    pattern: String,
}

impl Regexpx {
    /// Compile a pattern with the requested options.
    pub fn compile(pattern: &str, opts: RegexOptions) -> Result<Self, RegexError> {
        let translated = scan::validate_supported_dialect(pattern)?;
        let inner = fancy_regex::RegexBuilder::new(&translated)
            .case_insensitive(opts.case_insensitive)
            .multi_line(opts.multiline)
            .dot_matches_new_line(opts.dot_all)
            .backtrack_limit(opts.backtrack_limit)
            .build()
            .map_err(|err| RegexError::Syntax {
                pattern: pattern.to_owned(),
                message: err.to_string(),
            })?;
        Ok(Self {
            inner,
            pattern: pattern.to_owned(),
        })
    }
    /// Return the original pattern.
    pub fn as_str(&self) -> &str {
        &self.pattern
    }
    /// Test whether the haystack matches.
    pub fn is_match(&self, haystack: &str) -> Result<bool, RegexError> {
        self.inner
            .is_match(haystack)
            .map_err(|err| self.map_error(err))
    }
    /// Find the first match as a byte range.
    pub fn find_byte_range(&self, haystack: &str) -> Result<Option<MatchRange>, RegexError> {
        self.inner
            .find(haystack)
            .map(|m| {
                m.map(|m| MatchRange {
                    start: m.start(),
                    end: m.end(),
                })
            })
            .map_err(|err| self.map_error(err))
    }
    /// Find the first match and its capture groups.
    pub fn captures(&self, haystack: &str) -> Result<Option<Captures>, RegexError> {
        self.inner
            .captures(haystack)
            .map(|captures| {
                captures.map(|captures| Captures {
                    groups: (0..captures.len())
                        .map(|i| {
                            captures.get(i).map(|m| MatchRange {
                                start: m.start(),
                                end: m.end(),
                            })
                        })
                        .collect(),
                })
            })
            .map_err(|err| self.map_error(err))
    }
    fn map_error(&self, err: fancy_regex::Error) -> RegexError {
        match err {
            fancy_regex::Error::RuntimeError(
                fancy_regex::RuntimeError::BacktrackLimitExceeded
                | fancy_regex::RuntimeError::StackOverflow,
            ) => RegexError::BacktrackLimitExceeded,
            other => RegexError::Syntax {
                pattern: self.pattern.clone(),
                message: other.to_string(),
            },
        }
    }
}

/// Escape a literal for use as a regular expression.
pub fn quote_meta(literal: &str) -> String {
    regex::escape(literal)
}
