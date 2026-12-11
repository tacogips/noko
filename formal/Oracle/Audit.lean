import Lean

namespace Oracle.Audit
open Lean

def check (selectName : Name → Bool) : MetaM Unit := do
  let env ← getEnv
  let allowed : List Name := [`propext, `Classical.choice, `Quot.sound]
  let mut checked : Nat := 0
  let mut privateChecked : Nat := 0
  let mut bad : Array String := #[]
  for (name, cinfo) in env.constants.map₁.toList ++ env.constants.map₂.toList do
    let user := (privateToUserName? name).getD name
    let isPrivate := (privateToUserName? name).isSome
    if selectName user && !user.isInternal && !user.isInternalDetail && !user.hasMacroScopes then
      let s := user.toString
      let isCtorIdx := s.endsWith ".ctorIdx" || s.endsWith ".ctorIdx._impl"
      if !isCtorIdx then
        checked := checked + 1
        if isPrivate then privateChecked := privateChecked + 1
        let display := s ++ if isPrivate then " (private)" else ""
        if cinfo.isUnsafe then
          bad := bad.push s!"unsafe: {display}"
        if isExtern env name then
          bad := bad.push s!"extern: {display}"
        if let some impl := Compiler.getImplementedBy? env name then
          bad := bad.push s!"implemented_by: {display} -> {impl}"
        match cinfo with
        | .axiomInfo _ =>
          bad := bad.push s!"custom_axiom: {display}"
        | .thmInfo _ =>
          let axs ← collectAxioms name
          for ax in axs do
            if !allowed.contains ax then
              let axUser := (privateToUserName? ax).getD ax
              let axDisplay := axUser.toString ++ if (privateToUserName? ax).isSome then " (private)" else ""
              bad := bad.push s!"disallowed_axiom: {display} uses {axDisplay}"
        | _ => pure ()
  if bad.isEmpty then
    IO.println s!"GATE-0 STRICT PASS: checked {checked} declarations, {privateChecked} private, 0 violations"
  else
    throwError (String.intercalate "\n" bad.toList)

end Oracle.Audit
