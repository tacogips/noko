import Oracle.Groups.ServicesPlatform.AutonomousTaskPool
import Oracle.Groups.ServicesPlatform.TuiBotOrchestrator
import Oracle.Groups.ServicesPlatform.MediaToolContainer
import Oracle.Groups.ServicesPlatform.PluginGraphqlAdmission
import Oracle.Groups.ServicesPlatform.PluginSystem
import Oracle.Groups.ServicesPlatform.ContainerSelection
import Oracle.Groups.ServicesPlatform.PublicWebPolicy
import Oracle.Groups.ServicesPlatform.TaskKnowledgeModel

import Oracle.Groups.ServicesPlatform.BotDroneLifecycle

namespace Oracle.Groups.ServicesPlatform

/-- Registrations are added as the group is implemented. -/
def entries : List Oracle.OracleEntry := [] ++ AutonomousTaskPool.entries ++ TuiBotOrchestrator.entries ++ MediaToolContainer.entries ++ PluginGraphqlAdmission.entries ++ PluginSystem.entries ++ ContainerSelection.entries ++ PublicWebPolicy.entries ++ TaskKnowledgeModel.entries ++ BotDroneLifecycle.entries

end Oracle.Groups.ServicesPlatform
