import Oracle.Groups.PluginsMessaging.Resend
import Oracle.Groups.PluginsMessaging.Webhooky
import Oracle.Entry

namespace Oracle.Groups.PluginsMessaging

def entries : List Oracle.OracleEntry := Resend.entries ++ Webhooky.entries

end Oracle.Groups.PluginsMessaging
