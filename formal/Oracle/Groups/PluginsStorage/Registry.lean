import Oracle.Groups.PluginsStorage.S3Gateway
import Oracle.Groups.PluginsStorage.S3Protocol
import Oracle.Groups.PluginsStorage.S3Backend
import Oracle.Groups.PluginsStorage.Anydoc
import Oracle.Groups.PluginsStorage.AnydocParsers

namespace Oracle.Groups.PluginsStorage

def entries : List Oracle.OracleEntry := S3Gateway.entries ++ S3Protocol.entries ++ S3Backend.entries ++ Anydoc.entries ++ AnydocParsers.entries

end Oracle.Groups.PluginsStorage
