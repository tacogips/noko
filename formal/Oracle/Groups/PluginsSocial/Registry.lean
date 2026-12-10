import Oracle.Groups.PluginsSocial.MetaPolicy
import Oracle.Groups.PluginsSocial.MetaJournal
import Oracle.Groups.PluginsSocial.Instagram
import Oracle.Groups.PluginsSocial.Threads
import Oracle.Groups.PluginsSocial.TikTok
import Oracle.Groups.PluginsSocial.XCore
import Oracle.Groups.PluginsSocial.XWrite
import Oracle.Groups.PluginsSocial.XReadGuards
import Oracle.Entry

namespace Oracle.Groups.PluginsSocial

def entries : List Oracle.OracleEntry := MetaPolicy.entries ++ MetaJournal.entries ++ Instagram.entries ++ Threads.entries ++ TikTok.entries ++ XCore.entries ++ XWrite.entries ++ XReadGuards.entries

end Oracle.Groups.PluginsSocial
