import Oracle.Audit

namespace NokoSpec.AuditFixture
def implementation : Nat := 1
@[implemented_by implementation] def model : Nat := 0
theorem model_zero : model = 0 := rfl
end NokoSpec.AuditFixture

open Lean in
#eval show MetaM Unit from do
  let env ← getEnv
  let axs ← collectAxioms `NokoSpec.AuditFixture.model_zero
  IO.println s!"Check A axioms on model_zero: {axs.toList}"
  Oracle.Audit.check (fun name => name.getRoot == `NokoSpec)
