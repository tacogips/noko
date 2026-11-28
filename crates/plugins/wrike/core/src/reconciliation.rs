//! Bounded, read-only correlation lookup for uncertain writes.
use crate::ReconcileOutcome;
use std::collections::HashSet;

/// One page returned by a correlation lookup.
pub struct Page {
    pub matches: usize,
    pub next_cursor: Option<String>,
}

/// Traverse at most ten pages. Any fetch failure is returned to the caller, never
/// interpreted as proof that an uncertain write was delivered.
pub fn traverse<E>(
    mut fetch: impl FnMut(Option<&str>) -> Result<Page, E>,
) -> Result<ReconcileOutcome, E> {
    let mut cursor: Option<String> = None;
    let mut seen = HashSet::new();
    let mut matches = 0usize;
    for _ in 0..10 {
        let page = fetch(cursor.as_deref())?;
        matches = matches.saturating_add(page.matches);
        match page.next_cursor {
            None => return Ok(super::reconcile_outbox(1, false, false, matches)),
            Some(next) => {
                if !seen.insert(next.clone()) {
                    return Ok(ReconcileOutcome::RemainUncertain);
                }
                cursor = Some(next);
            }
        }
    }
    Ok(ReconcileOutcome::RemainUncertain)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn complete_unique_and_incomplete_scans() {
        let unique = traverse::<()>(|_| {
            Ok(Page {
                matches: 1,
                next_cursor: None,
            })
        });
        assert_eq!(unique, Ok(ReconcileOutcome::Delivered));
        let repeated = traverse::<()>(|_| {
            Ok(Page {
                matches: 1,
                next_cursor: Some("same".into()),
            })
        });
        assert_eq!(repeated, Ok(ReconcileOutcome::RemainUncertain));
        let mut n = 0;
        let truncated = traverse::<()>(|_| {
            n += 1;
            Ok(Page {
                matches: usize::from(n == 1),
                next_cursor: Some(n.to_string()),
            })
        });
        assert_eq!(n, 10);
        assert_eq!(truncated, Ok(ReconcileOutcome::RemainUncertain));
    }
}
