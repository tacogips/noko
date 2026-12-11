//! Ownership trust for Bubblewrap host entries (ruling D-P11-BWRAP-RESOLV).
//!
//! Host entries must be owned by root. The one exception is the fixed
//! systemd-resolved DNS chain, whose files and directory belong to a system
//! account on stock hosts.

use std::sync::OnceLock;

#[cfg(any(target_os = "linux", test))]
use std::path::Path;

/// The shadow-utils default for the first non-system account.
#[cfg(any(target_os = "linux", test))]
const DEFAULT_UID_MIN: u32 = 1000;

static SYSTEM_UID_MIN: OnceLock<u32> = OnceLock::new();

/// Record the host `UID_MIN` captured at the composition boundary.
///
/// Accounts below it are treated as system accounts. The first call wins; when
/// never called the default of 1000 applies.
pub fn set_system_uid_min(uid_min: u32) {
    // A later call cannot widen or narrow an already selected boundary.
    let _ = SYSTEM_UID_MIN.set(uid_min);
}

#[cfg(target_os = "linux")]
pub(crate) fn system_uid_min() -> u32 {
    SYSTEM_UID_MIN.get().copied().unwrap_or(DEFAULT_UID_MIN)
}

/// Parse `UID_MIN` from the contents of a `login.defs` file.
///
/// The last `UID_MIN` line wins. Returns `None` when there is no such line or
/// when the winning line does not carry exactly one unsigned integer.
#[must_use]
pub fn parse_login_defs_uid_min(text: &str) -> Option<u32> {
    text.lines()
        .filter_map(|line| {
            let content = line.split_once('#').map_or(line, |(content, _)| content);
            let mut fields = content.split_whitespace();
            (fields.next()? == "UID_MIN").then(|| {
                let value = fields.next()?;
                if fields.next().is_some() {
                    return None;
                }
                let unquoted = value
                    .strip_prefix('"')
                    .and_then(|inner| inner.strip_suffix('"'))
                    .unwrap_or(value);
                unquoted.parse().ok()
            })
        })
        .next_back()
        .flatten()
}

/// Which owners a host entry and all of its ancestors may have.
#[cfg(any(target_os = "linux", test))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum TrustRule {
    /// Only root may own the chain.
    RootOnly,
    /// Root, or a system account other than the invoking user.
    Resolver { uid_min: u32, euid: u32 },
}

#[cfg(any(target_os = "linux", test))]
impl TrustRule {
    /// Relax the rule only for the fixed systemd-resolved DNS chain.
    pub(crate) fn select(destination: &Path, source: &Path, uid_min: u32, euid: u32) -> Self {
        let resolver_source = [
            "/run/systemd/resolve/resolv.conf",
            "/run/systemd/resolve/stub-resolv.conf",
        ]
        .iter()
        .any(|candidate| source.as_os_str() == *candidate);
        if destination.as_os_str() == "/etc/resolv.conf" && resolver_source {
            Self::Resolver { uid_min, euid }
        } else {
            Self::RootOnly
        }
    }

    fn accepts(self, facts: EntryFacts) -> bool {
        let trusted_owner = facts.uid == 0
            || match self {
                Self::RootOnly => false,
                Self::Resolver { uid_min, euid } => facts.uid < uid_min && facts.uid != euid,
            };
        trusted_owner && facts.mode & 0o022 == 0
    }
}

/// The `lstat` facts the trust decision depends on.
#[cfg(any(target_os = "linux", test))]
#[derive(Debug, Clone, Copy)]
pub(crate) struct EntryFacts {
    pub uid: u32,
    pub mode: u32,
    pub is_dir: bool,
    pub is_symlink: bool,
}

/// Check a path and every ancestor against `rule`.
///
/// `inspect` must not follow a final symlink. The leaf is inspected exactly once
/// and its payload returned, so callers can pin the identity that was checked.
#[cfg(any(target_os = "linux", test))]
pub(crate) fn trusted_chain<T>(
    path: &Path,
    rule: TrustRule,
    inspect: impl Fn(&Path) -> Option<(EntryFacts, T)>,
) -> Option<T> {
    let (leaf, payload) = inspect(path)?;
    if leaf.is_symlink || !rule.accepts(leaf) {
        return None;
    }
    path.ancestors()
        .skip(1)
        .all(|parent| inspect(parent).is_some_and(|(facts, _)| facts.is_dir && rule.accepts(facts)))
        .then_some(payload)
}

#[cfg(test)]
mod tests {
    use super::*;

    const RESOLV: &str = "/etc/resolv.conf";
    const TARGET: &str = "/run/systemd/resolve/stub-resolv.conf";
    const SYSTEM_UID: u32 = 101;
    const USER_UID: u32 = 1000;

    fn resolver_rule() -> TrustRule {
        TrustRule::select(
            Path::new(RESOLV),
            Path::new(TARGET),
            DEFAULT_UID_MIN,
            USER_UID,
        )
    }

    /// Simulate a stock chain: root down to `/run/systemd`, then `owner`.
    fn check(rule: TrustRule, owner: u32, mode: u32) -> bool {
        trusted_chain(Path::new(TARGET), rule, |path| {
            let leaf = path == Path::new(TARGET);
            let owned = path.starts_with("/run/systemd/resolve");
            let facts = EntryFacts {
                uid: if owned { owner } else { 0 },
                mode: if owned { mode } else { 0o755 },
                is_dir: !leaf,
                is_symlink: false,
            };
            Some((facts, ()))
        })
        .is_some()
    }

    #[test]
    fn root_owned_chain_is_accepted_by_both_rules() {
        assert!(check(TrustRule::RootOnly, 0, 0o644));
        assert!(check(resolver_rule(), 0, 0o644));
    }

    #[test]
    fn system_owned_resolver_chain_is_accepted() {
        assert!(check(resolver_rule(), SYSTEM_UID, 0o644));
        assert!(check(resolver_rule(), DEFAULT_UID_MIN - 1, 0o755));
    }

    #[test]
    fn invoking_user_is_rejected_even_below_uid_min() {
        let rule = TrustRule::Resolver {
            uid_min: DEFAULT_UID_MIN,
            euid: SYSTEM_UID,
        };
        assert!(!check(rule, SYSTEM_UID, 0o644));
        assert!(!check(resolver_rule(), USER_UID, 0o644));
    }

    #[test]
    fn group_or_world_writable_entries_are_rejected() {
        for owner in [0, SYSTEM_UID] {
            assert!(!check(resolver_rule(), owner, 0o664));
            assert!(!check(resolver_rule(), owner, 0o646));
        }
    }

    #[test]
    fn uid_min_and_above_are_rejected() {
        let rule = TrustRule::Resolver {
            uid_min: DEFAULT_UID_MIN,
            euid: 2000,
        };
        assert!(!check(rule, DEFAULT_UID_MIN, 0o644));
        assert!(!check(rule, DEFAULT_UID_MIN + 1, 0o644));
        assert!(!check(rule, 65_534, 0o644));
    }

    #[test]
    fn custom_uid_min_is_honoured() {
        let rule = TrustRule::select(Path::new(RESOLV), Path::new(TARGET), 500, 2000);
        assert!(check(rule, 499, 0o644));
        assert!(!check(rule, 500, 0o644));
    }

    #[test]
    fn only_the_systemd_resolver_chain_relaxes_the_rule() {
        let select = |destination: &str, source: &str| {
            TrustRule::select(
                Path::new(destination),
                Path::new(source),
                DEFAULT_UID_MIN,
                USER_UID,
            )
        };
        for source in [TARGET, "/run/systemd/resolve/resolv.conf"] {
            assert_ne!(select(RESOLV, source), TrustRule::RootOnly);
        }
        for (destination, source) in [
            ("/etc/hosts", TARGET),
            (RESOLV, RESOLV),
            (RESOLV, "/run/systemd/resolve/other.conf"),
            ("/usr/bin/bwrap", "/usr/bin/bwrap"),
        ] {
            let rule = select(destination, source);
            assert_eq!(rule, TrustRule::RootOnly);
            assert!(!check(rule, SYSTEM_UID, 0o644));
        }
    }

    #[test]
    fn network_manager_target_stays_root_only() {
        let rule = TrustRule::select(
            Path::new(RESOLV),
            Path::new("/run/NetworkManager/resolv.conf"),
            DEFAULT_UID_MIN,
            USER_UID,
        );
        assert_eq!(rule, TrustRule::RootOnly);
    }

    #[test]
    fn symlink_leaf_and_non_directory_ancestor_are_rejected() {
        let inspect = |symlink_leaf: bool, file_ancestor: bool| {
            trusted_chain(Path::new(TARGET), resolver_rule(), move |path| {
                let leaf = path == Path::new(TARGET);
                let facts = EntryFacts {
                    uid: 0,
                    mode: 0o755,
                    is_dir: !leaf && !(file_ancestor && path == Path::new("/run")),
                    is_symlink: leaf && symlink_leaf,
                };
                Some((facts, ()))
            })
        };
        assert!(inspect(false, false).is_some());
        assert!(inspect(true, false).is_none());
        assert!(inspect(false, true).is_none());
    }

    #[test]
    fn leaf_is_inspected_once_and_its_payload_returned() {
        let reads = std::cell::Cell::new(0_u32);
        let payload = trusted_chain(Path::new(TARGET), TrustRule::RootOnly, |path| {
            let leaf = path == Path::new(TARGET);
            if leaf {
                reads.set(reads.get() + 1);
            }
            let facts = EntryFacts {
                uid: 0,
                mode: 0o755,
                is_dir: !leaf,
                is_symlink: false,
            };
            Some((facts, path.to_path_buf()))
        });
        assert_eq!(payload.as_deref(), Some(Path::new(TARGET)));
        assert_eq!(reads.get(), 1);
    }

    #[test]
    fn login_defs_uid_min_is_parsed() {
        for (text, expected) in [
            ("UID_MIN 1000\n", Some(1000)),
            ("  UID_MIN\t\"500\"  # first user\n", Some(500)),
            ("UID_MIN 500\nUID_MIN 700\n", Some(700)),
            (
                "SYS_UID_MIN 100\nUID_MIN 1000\nSYS_UID_MIN 200\n",
                Some(1000),
            ),
        ] {
            assert_eq!(parse_login_defs_uid_min(text), expected, "{text:?}");
        }
    }

    #[test]
    fn login_defs_without_a_valid_uid_min_is_ignored() {
        for text in [
            "",
            "# UID_MIN 500\n",
            "SYS_UID_MIN 100\n",
            "uid_min 500\n",
            "UID_MIN\n",
            "UID_MIN abc\n",
            "UID_MIN -1\n",
            "UID_MIN \"500\n",
            "UID_MIN 500 600\n",
            "UID_MIN 4294967296\n",
            "UID_MIN 500\nUID_MIN invalid\n",
        ] {
            assert_eq!(parse_login_defs_uid_min(text), None, "{text:?}");
        }
    }
}
