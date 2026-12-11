//! Thin access to production decoding for the formal harness.

use crate::ReadError;

pub fn decode_property(input: &str) -> Result<String, ReadError> {
    crate::decode_property(input)
}
