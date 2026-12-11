use noko_plugin_gservice_cli::{Tier, TierHandler, run_with_env};
use noko_tool_kit::EnvMap;
use std::{cell::Cell, future::Future, pin::Pin};

struct Probe(Cell<usize>);
impl TierHandler for Probe {
    fn credentials(&self) -> Vec<&str> {
        vec![]
    }
    fn handle<'a>(
        &'a self,
        _: &'a [String],
        _: &'a EnvMap,
    ) -> Pin<Box<dyn Future<Output = Result<String, String>> + 'a>> {
        Box::pin(async move {
            self.0.set(self.0.get() + 1);
            Ok("handler reached".into())
        })
    }
}

#[tokio::test]
async fn every_command_is_dispatched_only_to_authorized_tiers() {
    let commands: &[(&[&str], &[Tier])] = &[
        (&["auth", "login"], &[Tier::Auth]),
        (&["auth", "status"], &[Tier::Auth]),
        (&["auth", "refresh"], &[Tier::Auth]),
        (&["auth", "logout"], &[Tier::Auth]),
        (&["auth", "revoke"], &[Tier::Auth]),
        (&["oauth", "login"], &[Tier::Auth]),
        (&["oauth", "status"], &[Tier::Auth]),
        (&["oauth", "refresh"], &[Tier::Auth]),
        (&["oauth", "logout"], &[Tier::Auth]),
        (&["oauth", "revoke"], &[Tier::Auth]),
        (&["services", "list"], &[Tier::Reader, Tier::Admin]),
        (&["services", "get"], &[Tier::Reader, Tier::Admin]),
        (&["operations", "get"], &[Tier::Reader, Tier::Admin]),
        (
            &["iam", "permissions", "test"],
            &[Tier::Reader, Tier::Admin],
        ),
        (&["api-keys", "list"], &[Tier::Reader, Tier::Admin]),
        (&["api-keys", "get"], &[Tier::Reader, Tier::Admin]),
        (
            &["billing", "accounts", "list"],
            &[Tier::Reader, Tier::Admin],
        ),
        (
            &["billing", "accounts", "get"],
            &[Tier::Reader, Tier::Admin],
        ),
        (
            &["billing", "projects", "get"],
            &[Tier::Reader, Tier::Admin],
        ),
        (&["quotas", "limits", "list"], &[Tier::Reader, Tier::Admin]),
        (&["quotas", "usage", "list"], &[Tier::Reader, Tier::Admin]),
        (
            &["quotas", "overrides", "list"],
            &[Tier::Reader, Tier::Admin],
        ),
        (&["projects", "create"], &[Tier::Writer]),
        (&["services", "enable"], &[Tier::Writer]),
        (&["services", "disable"], &[Tier::Writer]),
        (&["services", "batch-enable"], &[Tier::Writer]),
        (&["api-keys", "create"], &[Tier::Writer]),
        (&["api-keys", "restrict"], &[Tier::Writer]),
        (&["api-keys", "get-key-string"], &[Tier::Writer]),
        (&["quotas", "overrides", "create"], &[Tier::Writer]),
        (&["quotas", "overrides", "update"], &[Tier::Writer]),
        (&["projects", "delete"], &[Tier::Deleter]),
        (&["projects", "undelete"], &[Tier::Deleter]),
        (&["api-keys", "delete"], &[Tier::Deleter]),
        (&["api-keys", "undelete"], &[Tier::Deleter]),
        (&["quotas", "overrides", "delete"], &[Tier::Deleter]),
        (&["billing", "projects", "link", "plan"], &[Tier::Admin]),
        (&["billing", "projects", "link", "apply"], &[Tier::Admin]),
        (&["billing", "projects", "unlink", "plan"], &[Tier::Admin]),
        (&["billing", "projects", "unlink", "apply"], &[Tier::Admin]),
    ];
    let tiers = [
        Tier::Auth,
        Tier::Reader,
        Tier::Writer,
        Tier::Deleter,
        Tier::Admin,
    ];
    for (words, allowed) in commands {
        for tier in tiers {
            let probe = Probe(Cell::new(0));
            let args: Vec<_> = words.iter().map(|word| (*word).to_owned()).collect();
            let result = run_with_env(&args, &EnvMap::new(), tier, &probe).await;
            if allowed.contains(&tier) {
                assert_eq!(result.exit_code, 0, "{words:?} {tier:?}");
                assert_eq!(probe.0.get(), 1, "{words:?} {tier:?}");
                assert_eq!(result.stdout, b"handler reached\n");
            } else {
                assert_eq!(result.exit_code, 5, "{words:?} {tier:?}");
                assert_eq!(probe.0.get(), 0, "{words:?} {tier:?}");
            }
        }
    }
}
