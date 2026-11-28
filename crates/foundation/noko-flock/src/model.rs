//! Pure registry state transitions corresponding to the formal lock model.
use crate::{LockKey, LockMode};
use std::collections::HashMap;

/// Result of a model acquisition.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AcquireAction {
    AcquiredOs,
    Reentered,
    JoinedShared,
    Contended,
}
/// Result of a model release.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReleaseAction {
    Missing,
    Decremented,
    ReleasedOs,
}
#[derive(Debug, Clone, PartialEq, Eq)]
struct Entry {
    mode: LockMode,
    holders: HashMap<u64, usize>,
}
/// Pure representation of keys, modes, holders and their recursion depths.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RegistryModel {
    entries: HashMap<LockKey, Entry>,
}
impl RegistryModel {
    /// Apply an acquisition transition for a holder.
    pub fn acquire(&mut self, key: LockKey, holder: u64, mode: LockMode) -> AcquireAction {
        match self.entries.get_mut(&key) {
            None => {
                self.entries.insert(
                    key,
                    Entry {
                        mode,
                        holders: HashMap::from([(holder, 1)]),
                    },
                );
                AcquireAction::AcquiredOs
            }
            Some(entry) if entry.mode != mode => AcquireAction::Contended,
            Some(entry) => match entry.holders.get_mut(&holder) {
                Some(depth) => {
                    *depth += 1;
                    AcquireAction::Reentered
                }
                None if mode == LockMode::Shared => {
                    entry.holders.insert(holder, 1);
                    AcquireAction::JoinedShared
                }
                None => AcquireAction::Contended,
            },
        }
    }
    /// Release one holder depth and report whether the OS lock is released.
    pub fn release(&mut self, key: &LockKey, holder: u64) -> ReleaseAction {
        let Some(entry) = self.entries.get_mut(key) else {
            return ReleaseAction::Missing;
        };
        let Some(depth) = entry.holders.get_mut(&holder) else {
            return ReleaseAction::Missing;
        };
        *depth -= 1;
        if *depth == 0 {
            entry.holders.remove(&holder);
        }
        if entry.holders.is_empty() {
            self.entries.remove(key);
            ReleaseAction::ReleasedOs
        } else {
            ReleaseAction::Decremented
        }
    }
    /// Check the formal model's positive depths and exclusive-holder invariant.
    pub fn is_valid(&self) -> bool {
        self.entries.values().all(|e| {
            !e.holders.is_empty()
                && e.holders.values().all(|depth| *depth > 0)
                && (e.mode != LockMode::Exclusive || e.holders.len() == 1)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;
    proptest! {
        #[test]
        fn transitions_preserve_validity_and_other_keys(ops in prop::collection::vec((any::<bool>(), 0u64..4, any::<bool>()), 1..100)) {
            let mut model = RegistryModel::default();
            let a = LockKey::new("a"); let b = LockKey::new("b");
            prop_assert_eq!(model.acquire(b.clone(), 99, LockMode::Exclusive), AcquireAction::AcquiredOs);
            for (acquire, holder, exclusive) in ops {
                let before = model.entries.get(&b).cloned();
                if acquire { model.acquire(a.clone(), holder, if exclusive { LockMode::Exclusive } else { LockMode::Shared }); }
                else { model.release(&a, holder); }
                prop_assert!(model.is_valid());
                prop_assert_eq!(model.entries.get(&b).cloned(), before);
            }
        }
        #[test]
        fn last_release_only_after_all_depths(order in prop::collection::vec(0usize..1000, 1..50)) {
            let mut model = RegistryModel::default(); let key = LockKey::new("a");
            let mut holders = vec![];
            for i in 0..order.len() { let holder = (i % 4) as u64; model.acquire(key.clone(), holder, LockMode::Shared); holders.push(holder); }
            for (i, n) in order.iter().enumerate() {
                let pos = n % holders.len(); let holder = holders.swap_remove(pos);
                let action = model.release(&key, holder);
                prop_assert_eq!(action == ReleaseAction::ReleasedOs, i + 1 == order.len());
                prop_assert!(model.is_valid());
            }
        }
    }
}
