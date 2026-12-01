//! Host-provisioned persona ownership. This is replaced by the Phase 7 bot provider.
use std::collections::BTreeSet;

use noko_adapter::workflow_plugin::persona_memory::PersonaMemoryGrant;
use noko_graphql::execution::ExecutionRejection;

use super::invalid;

/// Host-owned binding; none of these fields come from a workflow invocation.
#[derive(Clone, Debug)]
pub struct PersonaMemoryAuthority {
    pub owner: String,
    pub bot_id: String,
    pub memory_id: String,
    pub scope: String,
}

pub(super) fn authorize(
    authority: Option<&PersonaMemoryAuthority>,
    owner: Option<&str>,
    origin: &str,
    selected_origin: Option<&String>,
    memories: &BTreeSet<String>,
) -> Result<Option<PersonaMemoryGrant>, ExecutionRejection> {
    let Some(authority) = authority else {
        return Ok(None);
    };
    let valid = |s: &str| {
        !s.is_empty()
            && s.len() <= 128
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
    };
    if owner != Some(authority.owner.as_str())
        || authority.owner.is_empty()
        || selected_origin.map(String::as_str) != Some(origin)
        || !valid(&authority.bot_id)
        || !valid(&authority.scope)
        || !memories.contains(&authority.memory_id)
    {
        return Err(invalid());
    }
    Ok(Some(PersonaMemoryGrant {
        memory_id: authority.memory_id.clone(),
        bot_id: authority.bot_id.clone(),
        scope: authority.scope.clone(),
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn authority_requires_exact_authenticated_owner_origin_and_memory() {
        let mut authority = PersonaMemoryAuthority {
            owner: "owner-a".into(),
            bot_id: "bot-a".into(),
            memory_id: "memory-a".into(),
            scope: "room-a".into(),
        };
        let memories = BTreeSet::from(["memory-a".into()]);
        let origin = "origin-a".to_owned();
        let grant = authorize(
            Some(&authority),
            Some("owner-a"),
            &origin,
            Some(&origin),
            &memories,
        )
        .unwrap()
        .unwrap();
        assert_eq!(
            (&grant.bot_id, &grant.scope),
            (&authority.bot_id, &authority.scope)
        );
        assert!(authorize(Some(&authority), None, &origin, Some(&origin), &memories).is_err());
        assert!(
            authorize(
                Some(&authority),
                Some("owner-b"),
                &origin,
                Some(&origin),
                &memories
            )
            .is_err()
        );
        assert!(
            authorize(
                Some(&authority),
                Some("owner-a"),
                &origin,
                Some(&"origin-b".into()),
                &memories
            )
            .is_err()
        );
        assert!(
            authorize(
                Some(&authority),
                Some("owner-a"),
                &origin,
                Some(&origin),
                &BTreeSet::new()
            )
            .is_err()
        );
        authority.bot_id = "bad/bot".into();
        assert!(
            authorize(
                Some(&authority),
                Some("owner-a"),
                &origin,
                Some(&origin),
                &memories
            )
            .is_err()
        );
        authority.bot_id = "bot-a".into();
        authority.scope = "bad/scope".into();
        assert!(
            authorize(
                Some(&authority),
                Some("owner-a"),
                &origin,
                Some(&origin),
                &memories
            )
            .is_err()
        );
    }
}
