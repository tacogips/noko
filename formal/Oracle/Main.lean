import Oracle

namespace Oracle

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
  else if args == ["--examples"] then
    if Oracle.examplesPass then IO.println "all oracle examples passed"
    else throw (IO.userError "oracle examples failed")
  else if args.isEmpty then Oracle.run
  else throw (IO.userError "unknown arguments")
