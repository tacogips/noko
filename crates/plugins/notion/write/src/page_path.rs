//! Page path resolution independently of provider transport.
use serde_json::Value;

/// Invalid path or provider error from path resolution.
#[derive(Debug)]
pub enum PagePathError<E> {
    /// The path must contain one to ten nonempty, bounded titles.
    InvalidPath,
    /// The provider failed during a lookup or create operation.
    Provider(E),
}

/// Resolve or create the path, adding content only when the leaf is new.
/// The lookup callback must itself enforce the bounded child-page scan.
pub fn ensure_page_path<E>(
    parent_id: &str,
    titles: &[String],
    leaf_content: &[Value],
    mut find: impl FnMut(&str, &str) -> Result<Option<String>, E>,
    mut create: impl FnMut(&str, &str, &[Value]) -> Result<String, E>,
) -> Result<String, PagePathError<E>> {
    if parent_id.is_empty()
        || !(1..=10).contains(&titles.len())
        || titles
            .iter()
            .any(|title| title.is_empty() || title.chars().count() > 2_000)
    {
        return Err(PagePathError::InvalidPath);
    }
    let mut parent = parent_id.to_owned();
    for (index, title) in titles.iter().enumerate() {
        parent = match find(&parent, title).map_err(PagePathError::Provider)? {
            Some(id) => id,
            None => {
                let content = if index + 1 == titles.len() {
                    leaf_content
                } else {
                    &[]
                };
                create(&parent, title, content).map_err(PagePathError::Provider)?
            }
        };
    }
    Ok(parent)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::cell::RefCell;
    #[test]
    fn content_only_sent_to_new_leaf() {
        let created = RefCell::new(Vec::new());
        let titles = vec!["first".into(), "leaf".into()];
        let content = vec![json!({"type":"paragraph"})];
        let result = ensure_page_path(
            "root",
            &titles,
            &content,
            |_, _| Ok::<_, ()>(None),
            |_, title, blocks| {
                created.borrow_mut().push((title.to_owned(), blocks.len()));
                Ok::<_, ()>(title.to_owned())
            },
        );
        assert_eq!(result.unwrap(), "leaf");
        assert_eq!(
            *created.borrow(),
            vec![("first".into(), 0), ("leaf".into(), 1)]
        );
    }
    #[test]
    fn invalid_path_is_rejected_before_lookup() {
        let result = ensure_page_path::<()>(
            "root",
            &[],
            &[],
            |_, _| panic!("unexpected lookup"),
            |_, _, _| panic!("unexpected create"),
        );
        assert!(matches!(result, Err(PagePathError::InvalidPath)));
    }
}
