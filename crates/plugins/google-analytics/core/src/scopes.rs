//! OAuth scope requirements by operation capability.
const PREFIX: &str = "https://www.googleapis.com/auth/";

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ScopeRequirement {
    AnalyticsReadonly,
    AnalyticsEdit,
    AnalyticsFull,
    AnalyticsManageUsers,
    AnalyticsManageUsersReadonly,
    TagManagerReadonly,
    TagManagerEditContainers,
    TagManagerEditContainerVersions,
    TagManagerPublish,
    TagManagerDeleteContainers,
    TagManagerManageAccounts,
    TagManagerManageUsers,
}

impl ScopeRequirement {
    #[must_use]
    pub const fn accepted_suffixes(self) -> &'static [&'static str] {
        match self {
            Self::AnalyticsReadonly => &["analytics.readonly", "analytics.edit", "analytics"],
            Self::AnalyticsEdit => &["analytics.edit"],
            Self::AnalyticsFull => &["analytics"],
            Self::AnalyticsManageUsers => &["analytics.manage.users"],
            Self::AnalyticsManageUsersReadonly => {
                &["analytics.manage.users.readonly", "analytics.manage.users"]
            }
            Self::TagManagerReadonly => &[
                "tagmanager.readonly",
                "tagmanager.edit.containers",
                "tagmanager.edit.containerversions",
                "tagmanager.manage.accounts",
            ],
            Self::TagManagerEditContainers => &["tagmanager.edit.containers"],
            Self::TagManagerEditContainerVersions => &["tagmanager.edit.containerversions"],
            Self::TagManagerPublish => &["tagmanager.publish"],
            Self::TagManagerDeleteContainers => &["tagmanager.delete.containers"],
            Self::TagManagerManageAccounts => &["tagmanager.manage.accounts"],
            Self::TagManagerManageUsers => &["tagmanager.manage.users"],
        }
    }
    #[must_use]
    pub fn recommended(self) -> String {
        format!("{PREFIX}{}", self.accepted_suffixes()[0])
    }
    /// An empty granted set means the provider did not expose scope metadata.
    #[must_use]
    pub fn is_satisfied(self, granted: &[String]) -> bool {
        granted.is_empty()
            || granted.iter().any(|scope| {
                scope
                    .strip_prefix(PREFIX)
                    .is_some_and(|suffix| self.accepted_suffixes().contains(&suffix))
            })
    }
}
