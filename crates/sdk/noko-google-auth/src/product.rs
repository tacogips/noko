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
///
/// Every valid pair is listed. A pair that is not listed gets no scopes, so a new product
/// or role stays unusable until it is added here.
pub fn scopes_for(
    product: GoogleProduct,
    role: GoogleRole,
    sub_product: Option<MarketingSubProduct>,
) -> Option<Vec<String>> {
    use GoogleProduct as P;
    use GoogleRole as R;
    use MarketingSubProduct as M;
    let suffixes: &[&str] = match (product, role, sub_product) {
        (P::Marketing, R::Reader | R::Writer | R::Deleter | R::Admin, Some(M::GoogleAds)) => {
            &["adwords"]
        }
        (P::Marketing, R::Reader, Some(M::AdSense)) => &["adsense.readonly"],
        (P::Marketing, R::Reader, Some(M::AdMob)) => &["admob.readonly", "admob.report"],
        (P::Marketing, R::Writer, Some(M::AdMob)) => &["admob.monetization"],
        (P::Marketing, R::Reader, Some(M::AnalyticsData)) => &["analytics.readonly"],
        (P::Marketing, R::Reader, Some(M::SearchConsole)) => &["webmasters.readonly"],
        (P::Calendar, R::Reader, None) => &[
            "calendar.events.readonly",
            "calendar.calendarlist.readonly",
            "calendar.freebusy",
        ],
        (P::Calendar, R::Writer, None) => &[
            "calendar.events",
            "calendar.calendarlist.readonly",
            "calendar.freebusy",
        ],
        (P::Gmail, R::Reader, None) => &["gmail.readonly"],
        (P::Gmail, R::Draft, None) => &["gmail.readonly", "gmail.compose"],
        (P::Gmail, R::Sender, None) => &["gmail.readonly", "gmail.compose", "gmail.send"],
        (P::Gmail, R::Threads, None) => &["gmail.readonly", "gmail.modify", "gmail.insert"],
        (P::Gmail, R::MessageBox, None) => {
            return Some(vec!["https://mail.google.com/".to_owned()]);
        }
        (P::Docs, R::Reader, None) => &["documents.readonly"],
        (P::Docs, R::Writer, None) => &["documents"],
        (P::Sheets, R::Reader, None) => &["spreadsheets.readonly"],
        (P::Sheets, R::Writer, None) => &["spreadsheets"],
        (P::Drive, R::Reader, None) => &["drive.readonly"],
        (P::Drive, R::Writer, None) => &["drive.file"],
        (P::Analytics, R::Reader, None) => &["analytics.readonly", "tagmanager.readonly"],
        (P::Analytics, R::Writer, None) => &[
            "analytics",
            "analytics.edit",
            "tagmanager.edit.containers",
            "tagmanager.edit.containerversions",
            "tagmanager.publish",
        ],
        (P::Analytics, R::Admin, None) => &[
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
        (P::Ocr, R::Reader | R::Writer | R::Deleter, None) => &["cloud-platform"],
        (P::Service, R::Reader | R::Writer | R::Deleter | R::Admin | R::Auth, None) => {
            &["cloud-platform"]
        }
        (P::Youtube, R::Reader, None) => &["youtube.readonly"],
        (P::Youtube, R::Writer, None) => &["youtube.force-ssl"],
        _ => return None,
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
