//! Token classification and stateful argument scanning.

use crate::CliArgsError;

/// A single classified argument.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Token {
    /// A long flag without an attached value.
    LongFlag(String),
    /// The entire suffix following a single dash.
    ShortFlag(String),
    /// A long flag and its attached value.
    AttachedValue { flag: String, value: String },
    /// The double-dash terminator.
    Terminator,
    /// A positional argument.
    Positional(String),
}

impl Token {
    /// Whether this token requests help.
    #[must_use]
    pub fn is_help_token(&self) -> bool {
        matches!(self, Self::LongFlag(name) if name == "help")
            || matches!(self, Self::ShortFlag(name) if name == "h")
    }
}

/// Classify one argument without considering a prior terminator.
#[must_use]
pub fn classify_arg(arg: &str) -> Token {
    if arg == "--" {
        Token::Terminator
    } else if let Some(rest) = arg.strip_prefix("--") {
        if let Some((flag, value)) = rest.split_once('=') {
            Token::AttachedValue {
                flag: flag.to_owned(),
                value: value.to_owned(),
            }
        } else {
            Token::LongFlag(rest.to_owned())
        }
    } else if arg == "-" {
        Token::Positional(arg.to_owned())
    } else if let Some(rest) = arg.strip_prefix('-') {
        Token::ShortFlag(rest.to_owned())
    } else {
        Token::Positional(arg.to_owned())
    }
}

/// A cursor over caller-supplied arguments.
#[derive(Debug, Clone)]
pub struct Scanner<'a> {
    args: &'a [String],
    index: usize,
    after_terminator: bool,
}

impl<'a> Scanner<'a> {
    /// Construct a scanner at the beginning of the argument slice.
    #[must_use]
    pub fn new(args: &'a [String]) -> Self {
        Self {
            args,
            index: 0,
            after_terminator: false,
        }
    }

    /// Preview the next token without consuming it.
    #[must_use]
    pub fn peek(&self) -> Option<Token> {
        self.args.get(self.index).map(|arg| {
            if self.after_terminator {
                Token::Positional(arg.clone())
            } else {
                classify_arg(arg)
            }
        })
    }

    /// Consume and classify the next argument.
    pub fn next_token(&mut self) -> Option<Token> {
        let token = self.peek()?;
        self.index += 1;
        if token == Token::Terminator {
            self.after_terminator = true;
        }
        Some(token)
    }

    /// Consume the next raw value, leaving the cursor unchanged on error.
    pub fn consume_value(&mut self, reject_leading_dash: bool) -> Result<String, CliArgsError> {
        let arg = self
            .args
            .get(self.index)
            .ok_or(CliArgsError::MissingValue)?;
        if reject_leading_dash && arg.starts_with('-') {
            return Err(CliArgsError::LeadingDashValue(arg.clone()));
        }
        self.index += 1;
        Ok(arg.clone())
    }

    /// Consume all remaining raw arguments.
    pub fn rest(&mut self) -> Vec<String> {
        let rest = self.args[self.index..].to_vec();
        self.index = self.args.len();
        rest
    }
}

/// Classify every argument, preserving exactly one token per argument.
#[must_use]
pub fn scan_all(args: &[String]) -> Vec<Token> {
    let mut scanner = Scanner::new(args);
    let mut tokens = Vec::with_capacity(args.len());
    while let Some(token) = scanner.next_token() {
        tokens.push(token);
    }
    tokens
}
