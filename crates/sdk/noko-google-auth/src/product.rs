//! Google product scope selection.

/// Supported Google products.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum GoogleProduct {
    Calendar,
    Gmail,
    Docs,
    Sheets,
    Drive,
    Analytics,
    Marketing,
    Ocr,
    Service,
    Youtube,
}

/// Requested capability level.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum GoogleRole {
    Reader,
    Draft,
    Sender,
    Threads,
    MessageBox,
    Writer,
    Deleter,
    Admin,
    Auth,
}

/// Marketing API selection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum MarketingSubProduct {
    GoogleAds,
    AdSense,
    AdMob,
    AnalyticsData,
    SearchConsole,
}

const PREFIX: &str = "https://www.googleapis.com/auth/";

/// Return the exact scope matrix, or `None` for an invalid combination.
pub fn scopes_for(
    product: GoogleProduct,
    role: GoogleRole,
    sub_product: Option<MarketingSubProduct>,
) -> Option<Vec<String>> {
    use GoogleProduct as P;
    use GoogleRole as R;
    use MarketingSubProduct as M;
    let reader = role == R::Reader;
    let suffixes: &[&str] = match (product, sub_product) {
        (P::Marketing, None) => return None,
        (P::Marketing, Some(M::GoogleAds)) => &["adwords"],
        (P::Marketing, Some(M::AdSense)) if reader => &["adsense.readonly"],
        (P::Marketing, Some(M::AdMob)) if reader => &["admob.readonly", "admob.report"],
        (P::Marketing, Some(M::AdMob)) if role == R::Writer => &["admob.monetization"],
        (P::Marketing, Some(M::AnalyticsData)) if reader => &["analytics.readonly"],
        (P::Marketing, Some(M::SearchConsole)) if reader => &["webmasters.readonly"],
        (P::Marketing, Some(_)) | (_, Some(_)) => return None,
        (P::Calendar, None) if reader => &[
            "calendar.events.readonly",
            "calendar.calendarlist.readonly",
            "calendar.freebusy",
        ],
        (P::Calendar, None) => &[
            "calendar.events",
            "calendar.calendarlist.readonly",
            "calendar.freebusy",
        ],
        (P::Gmail, None) if reader => &["gmail.readonly"],
        (P::Gmail, None) if role == R::Draft => &["gmail.readonly", "gmail.compose"],
        (P::Gmail, None) if role == R::Threads => {
            &["gmail.readonly", "gmail.modify", "gmail.insert"]
        }
        (P::Gmail, None) if role == R::MessageBox => {
            return Some(vec!["https://mail.google.com/".to_owned()]);
        }
        (P::Gmail, None) => &["gmail.readonly", "gmail.compose", "gmail.send"],
        (P::Docs, None) if reader => &["documents.readonly"],
        (P::Docs, None) => &["documents"],
        (P::Sheets, None) if reader => &["spreadsheets.readonly"],
        (P::Sheets, None) => &["spreadsheets"],
        (P::Drive, None) if reader => &["drive.readonly"],
        (P::Drive, None) => &["drive.file"],
        (P::Analytics, None) if reader => &["analytics.readonly", "tagmanager.readonly"],
        (P::Analytics, None) if role == R::Admin => &[
            "analytics",
            "analytics.edit",
            "analytics.readonly",
            "analytics.manage.users",
            "analytics.manage.users.readonly",
            "tagmanager.readonly",
            "tagmanager.edit.containers",
            "tagmanager.edit.containerversions",
            "tagmanager.publish",
            "tagmanager.delete.containers",
            "tagmanager.manage.accounts",
            "tagmanager.manage.users",
        ],
        (P::Analytics, None) => &[
            "analytics",
            "analytics.edit",
            "tagmanager.edit.containers",
            "tagmanager.edit.containerversions",
            "tagmanager.publish",
        ],
        (P::Ocr | P::Service, None) => &["cloud-platform"],
        (P::Youtube, None) if reader => &["youtube.readonly"],
        (P::Youtube, None) => &["youtube.force-ssl"],
    };
    Some(
        suffixes
            .iter()
            .map(|scope| format!("{PREFIX}{scope}"))
            .collect(),
    )
}

/// Whether gcloud requires a product-specific OAuth client.
pub fn requires_custom_gcloud_client(product: GoogleProduct) -> bool {
    !matches!(product, GoogleProduct::Service | GoogleProduct::Ocr)
}

/// Whether revocation requires explicit profile confirmation.
pub fn is_guarded_revoke_product(product: GoogleProduct) -> bool {
    matches!(
        product,
        GoogleProduct::Gmail
            | GoogleProduct::Docs
            | GoogleProduct::Sheets
            | GoogleProduct::Drive
            | GoogleProduct::Ocr
    )
}

/// Identify the non-retryable reauthentication case.
pub fn is_invalid_rapt(oauth_error: &str, oauth_error_subtype: &str) -> bool {
    oauth_error == "invalid_grant" && oauth_error_subtype == "invalid_rapt"
}

/// Add the scope needed by gcloud if it is not already present.
pub fn add_cloud_platform_scope(scopes: &mut Vec<String>) {
    let scope = "https://www.googleapis.com/auth/cloud-platform";
    if !scopes.iter().any(|value| value == scope) {
        scopes.push(scope.to_owned());
    }
}
