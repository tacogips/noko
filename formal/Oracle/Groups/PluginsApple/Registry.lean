import Oracle.Groups.PluginsApple.Parsers
import Oracle.Groups.PluginsApple.GqlSchema
import Oracle.Groups.PluginsApple.Services
import Oracle.Groups.PluginsApple.Automation

namespace Oracle.Groups.PluginsApple

def entries : List Oracle.OracleEntry := GqlSchema.entries ++ Parsers.entries ++ Services.entries ++ Automation.entries

end Oracle.Groups.PluginsApple
