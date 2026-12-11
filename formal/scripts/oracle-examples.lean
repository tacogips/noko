import Oracle
open Lean
#eval (do
  for entry in Oracle.table do
    for (args, expected) in entry.examples do
      IO.println (Json.mkObj [("module", toJson entry.module), ("fn", toJson entry.fn),
        ("args", args), ("expected", expected)]).compress
  : IO Unit)
