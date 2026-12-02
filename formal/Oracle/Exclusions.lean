import Lean

namespace Oracle.Coverage
/-- A deliberate coverage exception must name its target and explain its policy basis. -/
structure Exclusion where
  target : Lean.Name
  isModule : Bool
  category : String
  reason : String

def exclusions : List Exclusion := [
  ⟨`NokoSpec.Runtime.RetentionPolicy.DescendantTree.brecOn.go, false, "compilerGenerated", "plan O1: Lean-generated recursion implementation detail without a standalone oracle contract"⟩,
  ⟨`NokoSpec.Runtime.RetentionPolicy.DescendantTree.brecOn_1.go, false, "compilerGenerated", "plan O1: Lean-generated recursion implementation detail without a standalone oracle contract"⟩,
  -- Lean-generated well-founded recursion internals, not callable model functions.
  ⟨`NokoSpec.Protocol.AcpWire.JsonValue.brecOn.go, false, "compilerGenerated", "plan O1: Lean generated recursion implementation detail without a standalone oracle contract"⟩,
  ⟨`NokoSpec.Protocol.AcpWire.JsonValue.brecOn_1.go, false, "compilerGenerated", "plan O1: Lean generated recursion implementation detail without a standalone oracle contract"⟩,
  ⟨`NokoSpec.Protocol.AcpWire.JsonValue.brecOn_2.go, false, "compilerGenerated", "plan O1: Lean generated recursion implementation detail without a standalone oracle contract"⟩,
  ⟨`NokoSpec.Protocol.AcpWire.JsonValue.brecOn_3.go, false, "compilerGenerated", "plan O1: Lean generated recursion implementation detail without a standalone oracle contract"⟩,
  ⟨`NokoSpec.Protocol.GatewayKitGqlBudget.GqlValue.brecOn.go, false, "compilerGenerated", "plan O1: Lean generated recursion implementation detail without a standalone oracle contract"⟩,
  ⟨`NokoSpec.Protocol.GatewayKitGqlBudget.GqlValue.brecOn_1.go, false, "compilerGenerated", "plan O1: Lean generated recursion implementation detail without a standalone oracle contract"⟩,
  ⟨`NokoSpec.Protocol.GatewayKitGqlBudget.GqlValue.brecOn_2.go, false, "compilerGenerated", "plan O1: Lean generated recursion implementation detail without a standalone oracle contract"⟩,
  ⟨`NokoSpec.Protocol.GatewayKitGqlBudget.GqlValue.brecOn_3.go, false, "compilerGenerated", "plan O1: Lean generated recursion implementation detail without a standalone oracle contract"⟩,
  ⟨`NokoSpec.Protocol.GatewayKitGqlBudget.JsonVal.brecOn.go, false, "compilerGenerated", "plan O1: Lean generated recursion implementation detail without a standalone oracle contract"⟩,
  ⟨`NokoSpec.Protocol.GatewayKitGqlBudget.JsonVal.brecOn_1.go, false, "compilerGenerated", "plan O1: Lean generated recursion implementation detail without a standalone oracle contract"⟩,
  ⟨`NokoSpec.Protocol.GatewayKitGqlBudget.JsonVal.brecOn_2.go, false, "compilerGenerated", "plan O1: Lean generated recursion implementation detail without a standalone oracle contract"⟩,
  ⟨`NokoSpec.Protocol.GatewayKitGqlBudget.JsonVal.brecOn_3.go, false, "compilerGenerated", "plan O1: Lean generated recursion implementation detail without a standalone oracle contract"⟩,

  ⟨`NokoSpec.Plugins.Google.GoogleOAuthScope.profilesUnique, false, "higherOrder", "plan O1: accepts an arbitrary string normalization function without a fixed wire representation"⟩,
  ⟨`NokoSpec.Core.CacheBoundIO.logicalDelete, false, "higherOrder", "plan O1: takes and returns an arbitrary identity-to-bytes function, which has no finite wire representation"⟩,
  -- Plan O1: desktop has no shipped Rust oracle surface.
  ⟨`NokoSpec.Desktop.GpuiStateMachine, true, "desktop", "plan O1 desktop boundary"⟩,
  -- D25 removes pairing/forwarding and flat bot CRUD.
  ⟨`NokoSpec.Services.BotPairingAuth, true, "pairingForwarding", "D25 superseded surface"⟩,
  -- D21: the traceability audit models documentation, not shipped behavior.
  ⟨`NokoSpec.Audit.TraceabilityCompleteness, true, "nonShippedAuditModel", "D21 audit boundary"⟩,
  -- Plan O1: polymorphic proof infrastructure has no fixed wire contract.
  ⟨`NokoSpec.Common.AssocMap.lookup, false, "genericProofHelper", "plan O1 polymorphic proof helper without a standalone shipped wire contract"⟩,
  ⟨`NokoSpec.Common.AssocMap.erase, false, "genericProofHelper", "plan O1 polymorphic proof helper without a standalone shipped wire contract"⟩,
  ⟨`NokoSpec.Common.AssocMap.insert, false, "genericProofHelper", "plan O1 polymorphic proof helper without a standalone shipped wire contract"⟩,
  ⟨`NokoSpec.Common.Rel.Table.lookup, false, "genericProofHelper", "plan O1 polymorphic proof helper without a standalone shipped wire contract"⟩,
  ⟨`NokoSpec.Common.Rel.Table.upsert, false, "genericProofHelper", "plan O1 polymorphic proof helper without a standalone shipped wire contract"⟩,
  ⟨`NokoSpec.Common.Rel.Table.erase, false, "genericProofHelper", "plan O1 polymorphic proof helper without a standalone shipped wire contract"⟩,
  ⟨`NokoSpec.Common.Rel.Txn.bind, false, "genericProofHelper", "plan O1 polymorphic proof helper without a standalone shipped wire contract"⟩,
  ⟨`NokoSpec.Common.Rel.run, false, "genericProofHelper", "plan O1 polymorphic proof helper without a standalone shipped wire contract"⟩,
  ⟨`NokoSpec.Runtime.WorkRuntime.uniqueKeys, false, "genericProofHelper", "plan O1 polymorphic proof helper without a standalone shipped wire contract"⟩,
  ⟨`NokoSpec.Runtime.WorkRuntime.isError, false, "genericProofHelper", "plan O1 polymorphic proof helper without a standalone shipped wire contract"⟩,
  -- Plan O1: proof support rather than a shipped oracle surface.
  ⟨`NokoSpec.Common.ListLemmas, true, "internalHelper", "plan O1 proof support"⟩]

end Oracle.Coverage
