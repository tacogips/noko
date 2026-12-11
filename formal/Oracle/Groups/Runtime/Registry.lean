import Oracle.Groups.Runtime.PkgRegistryResolve
import Oracle.Groups.Runtime.DirTxnAtomicity
import Oracle.Groups.Runtime.RemoteReport
import Oracle.Groups.Runtime.RerunReview
import Oracle.Entry
import Oracle.Groups.Runtime.RetentionPolicy
import Oracle.Groups.Runtime.WorkRuntime

namespace Oracle.Groups.Runtime

/-- Registrations are added as the group is implemented. -/
def entries : List Oracle.OracleEntry := RetentionPolicy.entries ++ WorkRuntime.entries ++ PkgRegistryResolve.entries ++ DirTxnAtomicity.entries ++ RemoteReport.entries ++ RerunReview.entries ++ []

end Oracle.Groups.Runtime
