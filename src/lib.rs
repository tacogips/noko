//! noko - A Rust project
//!
//! This crate provides the core functionality for the noko project.

/// A placeholder function that returns a greeting message.
///
/// # Examples
///
/// ```
/// use noko::hello;
/// assert_eq!(hello(), "Hello from noko!");
/// ```
pub fn hello() -> &'static str {
    "Hello from noko!"
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_hello() {
        assert_eq!(hello(), "Hello from noko!");
    }
}
