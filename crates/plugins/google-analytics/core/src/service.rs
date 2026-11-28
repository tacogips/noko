//! Fixed API endpoints and redirect guard.
use url::Url;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ApiService {
    AnalyticsAdminV1Beta,
    AnalyticsAdminV1Alpha,
    AnalyticsDataV1Beta,
    AnalyticsDataV1Alpha,
    TagManagerV2,
}

impl ApiService {
    #[must_use]
    pub const fn host(self) -> &'static str {
        match self {
            Self::AnalyticsAdminV1Beta | Self::AnalyticsAdminV1Alpha => {
                "analyticsadmin.googleapis.com"
            }
            Self::AnalyticsDataV1Beta | Self::AnalyticsDataV1Alpha => {
                "analyticsdata.googleapis.com"
            }
            Self::TagManagerV2 => "tagmanager.googleapis.com",
        }
    }
    #[must_use]
    pub const fn path_prefix(self) -> &'static str {
        match self {
            Self::AnalyticsAdminV1Beta | Self::AnalyticsDataV1Beta => "/v1beta",
            Self::AnalyticsAdminV1Alpha | Self::AnalyticsDataV1Alpha => "/v1alpha",
            Self::TagManagerV2 => "/tagmanager/v2",
        }
    }
    #[must_use]
    pub fn permits_url(self, target: &Url) -> bool {
        target.scheme() == "https"
            && target.host_str() == Some(self.host())
            && target.port_or_known_default() == Some(443)
            && target.username().is_empty()
            && target.password().is_none()
    }
    #[must_use]
    pub fn permits_redirect(self, is_get: bool, from: &Url, target: &Url) -> bool {
        is_get && self.permits_url(from) && self.permits_url(target)
    }
}
