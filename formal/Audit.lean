import NokoSpec
import Oracle.Main
import Oracle.Audit

open Lean in
#eval Oracle.Audit.check (fun name => name.getRoot == `NokoSpec || name.getRoot == `Oracle || name == `main)
