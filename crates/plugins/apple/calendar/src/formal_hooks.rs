//! Narrow access to calendar pagination internals for differential verification.
use crate::{Page, PageResult};
use noko_plugin_apple_core::AppleError;
use noko_plugin_apple_native::CalendarFilter;

/// Construct the actual scoped calendar cursor.
pub fn cursor_value(window: usize, offset: usize, filter: &CalendarFilter, limit: usize) -> String {
    crate::cursor_value(window, offset, filter, limit)
}
/// Split a calendar query into its actual search windows.
pub fn query_windows(filter: &CalendarFilter) -> Result<Vec<CalendarFilter>, AppleError> {
    crate::query_windows(filter)
}
/// Exercise calendar pagination with an injected query.
pub fn paginate<T>(
    filter: &CalendarFilter,
    page: &Page,
    query: impl FnMut(&CalendarFilter) -> Result<Vec<T>, AppleError>,
) -> Result<PageResult<T>, AppleError> {
    crate::paginate(filter, page, query)
}
