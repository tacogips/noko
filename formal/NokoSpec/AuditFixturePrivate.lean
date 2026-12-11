import Oracle.Audit

namespace NokoSpec.AuditFixturePrivate
private axiom hiddenAxiom : False
private theorem hiddenTheorem : False := hiddenAxiom

open Lean in
#eval Oracle.Audit.check (fun name => name.getRoot == `NokoSpec)
end NokoSpec.AuditFixturePrivate
