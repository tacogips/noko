use crate::error::{ErrorKind, PdfError};
use std::collections::HashSet;
fn invalid() -> PdfError {
    PdfError::new(ErrorKind::Usage, "invalid page selection")
}
fn parse(spec: &str, page_count: u32, reject_duplicates: bool) -> Result<Vec<u32>, PdfError> {
    let mut seen = HashSet::new();
    let mut pages = Vec::new();
    for item in spec.split(',') {
        let (first, last) = match item.split_once('-') {
            Some((a, b)) => (a, if b.is_empty() { None } else { Some(b) }),
            None => (item, Some(item)),
        };
        let number = |s: &str| -> Result<u32, PdfError> {
            if s.is_empty() || !s.bytes().all(|c| c.is_ascii_digit()) {
                return Err(invalid());
            }
            s.parse().map_err(|_| invalid())
        };
        let start = number(first)?;
        let end = last.map(number).transpose()?.unwrap_or(page_count);
        if start == 0 || end > page_count || start > end {
            return Err(invalid());
        }
        for page in start..=end {
            if seen.insert(page) {
                pages.push(page);
            } else if reject_duplicates {
                return Err(invalid());
            }
        }
    }
    Ok(pages)
}
pub fn parse_page_selection(spec: &str, page_count: u32) -> Result<Vec<u32>, PdfError> {
    parse(spec, page_count, false)
}
pub fn parse_permutation(spec: &str, page_count: u32) -> Result<Vec<u32>, PdfError> {
    let pages = parse(spec, page_count, true)?;
    if pages.len() as u64 != u64::from(page_count) {
        return Err(invalid());
    }
    Ok(pages)
}
