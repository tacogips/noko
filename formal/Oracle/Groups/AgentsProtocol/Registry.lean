import Oracle.Groups.AgentsProtocol.AcpStateMachine
import Oracle.Groups.AgentsProtocol.GatewayKitGqlBudget
import Oracle.Groups.AgentsProtocol.CodexIsolatedResume
import Oracle.Groups.AgentsProtocol.TailcatBotMesh
import Oracle.Groups.AgentsProtocol.AcpWire
import Oracle.Groups.AgentsProtocol.GatewayKitTier
import Oracle.Groups.AgentsProtocol.MeshDelegation
import Oracle.Entry
import Oracle.Groups.AgentsProtocol.TypeSafeDecision
import Oracle.Groups.AgentsProtocol.AgentDriverPolicy

namespace Oracle.Groups.AgentsProtocol

/-- Registrations are added as the group is implemented. -/
def entries : List Oracle.OracleEntry := GatewayKitTier.entries ++ MeshDelegation.entries ++ AcpStateMachine.entries ++ AcpWire.entries ++ TailcatBotMesh.entries ++ GatewayKitGqlBudget.entries ++ AgentDriverPolicy.entries ++ TypeSafeDecision.entries ++ CodexIsolatedResume.entries

end Oracle.Groups.AgentsProtocol
