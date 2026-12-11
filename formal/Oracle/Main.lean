import Oracle

namespace Oracle
open Lean

def argKeys (args : Json) : Except String (List String) := do
  return ((← args.getObj?).toList.map Prod.fst).mergeSort (· ≤ ·)

def registryJson : IO Unit := do
  for (group, entries) in groupTable do
    for entry in entries do
      let keys ← match entry.examples with
        | [] => throw (IO.userError s!"missing examples: {entry.module}/{entry.fn}")
        | (args, _) :: _ =>
          match argKeys args with
          | .ok keys => pure keys
          | .error err => throw (IO.userError s!"invalid args: {entry.module}/{entry.fn}: {err}")
      for (args, _) in entry.examples do
        match argKeys args with
        | .ok actual =>
          if actual != keys then
            throw (IO.userError s!"inconsistent args: {entry.module}/{entry.fn}")
        | .error err => throw (IO.userError s!"invalid args: {entry.module}/{entry.fn}: {err}")
      IO.println (Json.mkObj [("group", toJson group), ("module", toJson entry.module),
        ("fn", toJson entry.fn), ("args", toJson keys),
        ("examples", toJson entry.examples.length)]).compress

def examplesJsonl : IO Unit := do
  for entry in table do
    for (args, expected) in entry.examples do
      IO.println (Json.mkObj [("module", toJson entry.module), ("fn", toJson entry.fn),
        ("args", args), ("expected", expected)]).compress

def run : IO Unit := do
  let stdin ← IO.getStdin
  let stdout ← IO.getStdout
  repeat
    let line ← stdin.getLine
    if line.isEmpty then break
    stdout.putStrLn (respond line).compress
    stdout.flush
end Oracle

def main (args : List String) : IO Unit := do
  if args == ["--registry"] then
    for entry in Oracle.table do
      IO.println s!"{entry.module}/{entry.fn}"
  else if args == ["--registry-json"] then Oracle.registryJson
  else if args == ["--examples-jsonl"] then Oracle.examplesJsonl
  else if args == ["--examples"] then
    if Oracle.examplesPass then IO.println "all oracle examples passed"
    else throw (IO.userError "oracle examples failed")
  else if args.isEmpty then Oracle.run
  else throw (IO.userError "unknown arguments")
