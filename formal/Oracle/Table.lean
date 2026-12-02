import Oracle.Groups.Foundation.Registry
import Oracle.Groups.Core.Registry
import Oracle.Groups.Common.Registry
import Oracle.Groups.Runtime.Registry
import Oracle.Groups.AgentsProtocol.Registry
import Oracle.Groups.ServicesAdmission.Registry
import Oracle.Groups.ServicesPlatform.Registry
import Oracle.Groups.PluginsGP.Registry
import Oracle.Groups.PluginsSWA.Registry

namespace Oracle
open Lean

def table : List OracleEntry := Groups.Foundation.entries ++ Groups.Core.entries ++
  Groups.Common.entries ++
  Groups.Runtime.entries ++
  Groups.AgentsProtocol.entries ++
  Groups.ServicesAdmission.entries ++
  Groups.ServicesPlatform.entries ++
  Groups.PluginsGP.entries ++
  Groups.PluginsSWA.entries

def registry : List (String × String) := table.map fun e => (e.module, e.fn)

def dispatch (moduleName functionName : String) (args : Json) : Except String Json := do
  match table.find? (fun e => e.module == moduleName && e.fn == functionName) with
  | some entry => entry.handler args
  | none => if registry.any (fun e => e.1 == moduleName) then throw "unknown function"
            else throw "unknown module"

def examplesPass : Bool := table.all fun e =>
  !e.examples.isEmpty && e.examples.all fun (input, expected) =>
    match dispatch e.module e.fn input with
    | .ok actual => actual == expected
    | .error _ => false

#eval (do
  if registry.eraseDups.length != registry.length then
    throw (IO.userError "duplicate oracle registration") : IO Unit)
#eval (do
  for e in table do
    for (input, expected) in e.examples do
      match dispatch e.module e.fn input with
      | .ok actual => if actual != expected then
          throw (IO.userError s!"example failed: {e.module}/{e.fn}: {actual.compress}")
      | .error err => throw (IO.userError s!"example failed: {e.module}/{e.fn}: {err}")
  if !examplesPass then throw (IO.userError "oracle examples missing") : IO Unit)
end Oracle
