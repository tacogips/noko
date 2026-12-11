import Oracle.Groups.PluginsWeb.Collect
import Oracle.Groups.PluginsWeb.Strategy

namespace Oracle.Groups.PluginsWeb

def entries : List Oracle.OracleEntry := Collect.entries ++ Strategy.entries

end Oracle.Groups.PluginsWeb
