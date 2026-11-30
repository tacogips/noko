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

/// Compilation limits for one expression with optional backtracking.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RegexProgramLimits {
    /// Maximum number of instructions in the backtracking program.
    pub vm_instructions: usize,
    /// Maximum expanded expression weight after charging finite repetitions.
    pub repetition_work: usize,
    /// Approximate compiled size in bytes of each delegated regular expression.
    pub delegate_bytes: usize,
    /// Lazy DFA cache capacity in bytes for each delegated regular expression.
    pub delegate_dfa_bytes: usize,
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
        Self::compile_with_limits(pattern, opts, None)
    }

    /// Compile with explicit VM, repetition and delegate limits.
    /// Bounded patterns cannot use subroutines or nest unbounded quantifiers.
    pub fn compile_bounded(
        pattern: &str,
        opts: RegexOptions,
        limits: RegexProgramLimits,
    ) -> Result<Self, RegexError> {
        Self::compile_with_limits(pattern, opts, Some(limits))
    }

    fn compile_with_limits(
        pattern: &str,
        opts: RegexOptions,
        limits: Option<RegexProgramLimits>,
    ) -> Result<Self, RegexError> {
        let translated = scan::validate_supported_dialect(pattern)?;
        let mut builder = fancy_regex::RegexBuilder::new(&translated);
        builder
            .case_insensitive(opts.case_insensitive)
            .multi_line(opts.multiline)
            .dot_matches_new_line(opts.dot_all)
            .backtrack_limit(opts.backtrack_limit);
        if let Some(limits) = limits {
            let tree =
                fancy_regex::Expr::parse_tree(&translated).map_err(|err| RegexError::Syntax {
                    pattern: pattern.to_owned(),
                    message: err.to_string(),
                })?;
            let mut remaining = limits.repetition_work;
            if tree.contains_subroutines
                || charge_repetition_work(&tree.expr, 1, false, &mut remaining).is_none()
            {
                return Err(RegexError::Syntax {
                    pattern: pattern.to_owned(),
                    message: "advanced regex repetition budget exceeded".into(),
                });
            }
            builder
                .optimize(false)
                .max_prog_size(limits.vm_instructions)
                .delegate_size_limit(limits.delegate_bytes)
                .delegate_dfa_size_limit(limits.delegate_dfa_bytes)
                .delegate_dfa_skip_cache_capacity_check(false);
        }
        let inner = builder.build().map_err(|err| RegexError::Syntax {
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

fn charge_repetition_work(
    expr: &fancy_regex::Expr,
    copies: usize,
    inside_unbounded: bool,
    remaining: &mut usize,
) -> Option<()> {
    *remaining = remaining.checked_sub(copies)?;
    if let fancy_regex::Expr::Repeat { child, lo, hi, .. } = expr {
        let unbounded = *hi == usize::MAX;
        // The upper bound charges optional finite iterations as well. For an open
        // interval, charge its minimum and one further attempt even for empty matches.
        let iterations = if unbounded {
            if inside_unbounded {
                return None;
            }
            lo.checked_add(1)?
        } else {
            *hi
        };
        if iterations == 0 {
            return Some(());
        }
        return charge_repetition_work(
            child,
            copies.checked_mul(iterations)?,
            inside_unbounded || unbounded,
            remaining,
        );
    }
    for child in expr.children_iter() {
        charge_repetition_work(child, copies, inside_unbounded, remaining)?;
    }
    Some(())
}

/// Escape a literal for use as a regular expression.
pub fn quote_meta(literal: &str) -> String {
    regex::escape(literal)
}
