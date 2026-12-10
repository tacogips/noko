import Oracle.Groups.PluginsSWA.PdfPolicy
import Oracle.Groups.PluginsSWA.S3AnydocPolicy
import Oracle.Groups.PluginsSWA.ApplePlatformGate
import Oracle.Groups.PluginsSWA.WebPublicIpGuard
import Oracle.Groups.PluginsSWA.WebhookySecurity
import Oracle.Groups.PluginsSWA.XAuthorCollection
import Oracle.Groups.PluginsSWA.XLookupCollection
import Oracle.Groups.PluginsSWA.XFollowingTimeline
import Oracle.Groups.PluginsSWA.XDigest
import Oracle.Entry
import Oracle.Groups.PluginsSWA.SocialTierPolicy

namespace Oracle.Groups.PluginsSWA

/-- Registrations are added as the group is implemented. -/
def entries : List Oracle.OracleEntry := PdfPolicy.entries ++ S3AnydocPolicy.entries ++ ApplePlatformGate.entries ++ SocialTierPolicy.entries ++ WebPublicIpGuard.entries ++ WebhookySecurity.entries ++ XDigest.entries ++ XAuthorCollection.entries ++ XLookupCollection.entries ++ XFollowingTimeline.entries

end Oracle.Groups.PluginsSWA
