import Oracle.Groups.ServicesAdmission.ServerAuthSandbox
import Oracle.Groups.ServicesAdmission.ExecutionAdmission
import Oracle.Groups.ServicesAdmission.ServingAdmission
import Oracle.Groups.ServicesAdmission.HttpAdmission
import Oracle.Groups.ServicesAdmission.ApiKeyAdmission
import Oracle.Groups.ServicesAdmission.RetainedScopePolicy

namespace Oracle.Groups.ServicesAdmission

/-- Registrations are added as the group is implemented. -/
def entries : List Oracle.OracleEntry := ServerAuthSandbox.entries ++ ExecutionAdmission.entries ++ ServingAdmission.entries ++ HttpAdmission.entries ++ ApiKeyAdmission.entries ++ RetainedScopePolicy.entries

end Oracle.Groups.ServicesAdmission
