import NokoSpec
import Oracle.Table
import Oracle.Exclusions
import Lean

namespace Oracle.Coverage
open Lean Meta

def generatedPrefix (env : Environment) : Name → Bool
  | .anonymous => false
  | .str p s => isInstanceCore env (.str p s) ||
      (s == "ofNat" && (env.find? (.str p "ofNat_ctorIdx")).isSome) || s == "ctorIdx" || s == "toCtorIdx" ||
      s.startsWith "match_" || s.startsWith "proof_" || generatedPrefix env p
  | .num p _ => generatedPrefix env p

/-- Only executable public definition declarations are candidates. -/
def eligible (name : Name) (info : ConstantInfo) : MetaM Bool := do
  let env ← getEnv
  if name.isInternal || name.isInternalDetail || name.hasMacroScopes ||
      (privateToUserName? name).isSome || env.isProjectionFn name ||
      generatedPrefix env name || isMatcherCore env name || isAuxRecursor env name ||
      isNoConfusion env name || Lean.isReservedName env name ||
      isNoncomputable env name || info.isUnsafe then return false
  match info with
  | .defnInfo d =>
    if d.safety != .safe then return false
    forallTelescopeReducing d.type fun _ result => do
      if ← isProp result then return false
      return !(← whnf result).isSort
  | _ => return false

def inModuleTree (moduleName root : String) : Bool :=
  moduleName == root || moduleName.startsWith (root ++ ".")

/-- Model modules are assigned by their defining module, not declaration namespace. -/
def groupOf (moduleName : String) : Option String :=
  if moduleName.startsWith "NokoSpec.Common." then some "Common"
  else if inModuleTree moduleName "NokoSpec.Foundation" then some "Foundation"
  else if inModuleTree moduleName "NokoSpec.Core" then some "Core"
  else if inModuleTree moduleName "NokoSpec.Runtime" then some "Runtime"
  else if inModuleTree moduleName "NokoSpec.Agents" || inModuleTree moduleName "NokoSpec.Protocol" then some "AgentsProtocol"
  else if ["ServerAuthSandbox", "ApiKeyAdmission", "RetainedScopePolicy", "ExecutionAdmission", "HttpAdmission", "ServingAdmission"].any (fun n => moduleName == "NokoSpec.Services." ++ n) then some "ServicesAdmission"
  else if ["PluginSystem", "PluginGraphqlAdmission", "ContainerSelection", "MediaToolContainer", "PublicWebPolicy", "TaskKnowledgeModel", "BotDroneLifecycle", "AutonomousTaskPool", "TuiBotOrchestrator"].any (fun n => moduleName == "NokoSpec.Services." ++ n) then some "ServicesPlatform"
  else if inModuleTree moduleName "NokoSpec.Plugins.SocialWebApple" then some "PluginsSWA"
  else if inModuleTree moduleName "NokoSpec.Plugins.Pdf" then some "PluginsPdf"
  else if inModuleTree moduleName "NokoSpec.Plugins.Apple" then some "PluginsApple"
  else if inModuleTree moduleName "NokoSpec.Plugins.Storage" then some "PluginsStorage"
  else if inModuleTree moduleName "NokoSpec.Plugins.Social" then some "PluginsSocial"
  else if inModuleTree moduleName "NokoSpec.Plugins.Messaging" then some "PluginsMessaging"
  else if inModuleTree moduleName "NokoSpec.Plugins.Web" then some "PluginsWeb"
  else if moduleName.startsWith "NokoSpec.Plugins.Google." || moduleName.startsWith "NokoSpec.Plugins.Productivity." then some "PluginsGP"
  else none

def validateExclusions (entries : List Exclusion) : MetaM Unit := do
  let env ← getEnv
  for e in entries do
    if e.category.trimAscii.toString.isEmpty ||
        !(e.reason.splitOn "D25").length > 1 && !(e.reason.splitOn "D21").length > 1 &&
        !(e.reason.splitOn "plan O1").length > 1 &&
        !(e.reason.splitOn "D-P7-BD9-DEFER").length > 1 then
      throwError "invalid exclusion {e.target}"
    if e.isModule then
      unless env.header.moduleNames.contains e.target do
        throwError "stale module exclusion {e.target}"
    else
      let some info := env.find? e.target | throwError "stale definition exclusion {e.target}"
      unless (← eligible e.target info) do
        throwError "ineligible definition exclusion {e.target}"

/-- Enumerate candidates and fail closed when coverage or assignment is incomplete. -/
def check (group : String) : MetaM Unit := do
  let env ← getEnv
  validateExclusions exclusions
  let mut count := 0
  let mut missing := 0
  let mut unassigned : List String := []
  for (name, info) in env.constants.map₁.toList ++ env.constants.map₂.toList do
    if let some idx := env.getModuleIdxFor? name then
      let moduleName := env.header.moduleNames[idx]!.toString
      if moduleName.startsWith "NokoSpec." && (← eligible name info) then
        match groupOf moduleName with
        | none =>
          if exclusions.any fun e => e.isModule && e.target.toString == moduleName then
            if group == "all" then IO.println s!"INVENTORY\tExcluded\t{moduleName}\t{name}\texcluded"
          else if !unassigned.contains moduleName then
            unassigned := moduleName :: unassigned
        | some g =>
          if group == "all" || group == g then
            count := count + 1
            let excluded := exclusions.any fun e =>
              (if e.isModule then e.target.toString == moduleName else e.target == name)
            let covered := Oracle.table.any fun e => e.constName == name
            let status := if excluded then "excluded" else if covered then "covered" else "missing"
            IO.println s!"INVENTORY\t{g}\t{moduleName}\t{name}\t{status}"
            if !excluded && !covered then
              missing := missing + 1
              IO.println s!"MISSING {moduleName} {name}"
  for m in unassigned do IO.println s!"UNASSIGNED {m}"
  IO.println s!"COVERAGE {group} eligible={count} missing={missing} unassigned={unassigned.length}"
  if missing > 0 || !unassigned.isEmpty then throwError "oracle coverage incomplete"
end Oracle.Coverage
