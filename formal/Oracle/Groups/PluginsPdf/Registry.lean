import Oracle.Entry
import Oracle.Groups.PluginsPdf.PageOps
import Oracle.Groups.PluginsPdf.ReadCli
import Oracle.Groups.PluginsPdf.WritePrune
import Oracle.Groups.PluginsPdf.WriteTrees

namespace Oracle.Groups.PluginsPdf

def entries : List Oracle.OracleEntry := ReadCli.entries ++ PageOps.entries ++ WritePrune.entries ++ WriteTrees.entries

end Oracle.Groups.PluginsPdf
