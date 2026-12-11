import Oracle.Groups.PluginsGP.ServiceOps
import Oracle.Groups.PluginsGP.MarketingOps
import Oracle.Groups.PluginsGP.AnalyticsApis
import Oracle.Groups.PluginsGP.CalendarDocsApis
import Oracle.Groups.PluginsGP.GmailMailbox
import Oracle.Groups.PluginsGP.GmailMessages
import Oracle.Groups.PluginsGP.WrikeOps
import Oracle.Groups.PluginsGP.WrikeTier
import Oracle.Groups.PluginsGP.OcrYoutubePolicy
import Oracle.Groups.PluginsGP.OcrOps
import Oracle.Groups.PluginsGP.YoutubeOps
import Oracle.Groups.PluginsGP.MarketingServicePolicy
import Oracle.Groups.PluginsGP.GoogleOAuthScope
import Oracle.Groups.PluginsGP.DocsCalendarMutate
import Oracle.Groups.PluginsGP.GmailTier
import Oracle.Groups.PluginsGP.NotionOps
import Oracle.Groups.PluginsGP.NotionTier
import Oracle.Entry

namespace Oracle.Groups.PluginsGP

/-- Registrations are added as the group is implemented. -/
def entries : List Oracle.OracleEntry := ServiceOps.entries ++ MarketingOps.entries ++ AnalyticsApis.entries ++ CalendarDocsApis.entries ++ GmailMailbox.entries ++ GmailMessages.entries ++ WrikeOps.entries ++ WrikeTier.entries ++ OcrYoutubePolicy.entries ++ OcrOps.entries ++ YoutubeOps.entries ++ NotionOps.entries ++ NotionTier.entries ++ GmailTier.entries ++ DocsCalendarMutate.entries ++ GoogleOAuthScope.entries ++ MarketingServicePolicy.entries

end Oracle.Groups.PluginsGP
