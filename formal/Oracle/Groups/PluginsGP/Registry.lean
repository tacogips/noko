import Oracle.Groups.PluginsGP.WrikeTier
import Oracle.Groups.PluginsGP.OcrYoutubePolicy
import Oracle.Groups.PluginsGP.MarketingServicePolicy
import Oracle.Groups.PluginsGP.GoogleOAuthScope
import Oracle.Groups.PluginsGP.DocsCalendarMutate
import Oracle.Groups.PluginsGP.GmailTier
import Oracle.Groups.PluginsGP.NotionTier
import Oracle.Entry

namespace Oracle.Groups.PluginsGP

/-- Registrations are added as the group is implemented. -/
def entries : List Oracle.OracleEntry := WrikeTier.entries ++ OcrYoutubePolicy.entries ++ NotionTier.entries ++ GmailTier.entries ++ DocsCalendarMutate.entries ++ GoogleOAuthScope.entries ++ MarketingServicePolicy.entries

end Oracle.Groups.PluginsGP
