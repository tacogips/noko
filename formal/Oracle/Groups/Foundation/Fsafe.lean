import Oracle.Groups.Foundation.Codecs.Fsafe
namespace Oracle.Groups.Foundation.Fsafe
open Lean Oracle NokoSpec.Foundation.Fsafe
private def obj := Json.mkObj
private def s := Json.str
private def checkHandler (j : Json) : Except String Json := do
  Codec.object ["info", "check", "euid"] j
  let info ← decodeMeta (← j.getObjVal? "info")
  let check ← decodeCheck (← j.getObjVal? "check")
  let uid ← Codec.u64 (← j.getObjVal? "euid")
  return match checkOwnerPolicy info check uid with
    | .ok () => obj [("ok", .null)]
    | .error e => obj [("error", s (match e with
      | .symlink => "symlink" | .wrongKind => "wrongKind" | .notOwner => "notOwner"
      | .permissiveMode => "permissiveMode" | .hardLinked => "hardLinked"))]
private def fileMeta (kind : String) : Json := obj [("kind", s kind), ("uid", s "1"), ("mode", s "384"), ("nlink", s "1")]
private def check : Json := obj [("wantDir", toJson false), ("requireSingleLink", toJson true), ("allowedPerm", .null)]
-- Symlinks fail the first check; the regular file has the requested owner,
-- no group/other permission bits (384 mod 64 = 0), and one link.
def entries : List OracleEntry := [
  ⟨"Foundation.Fsafe", "checkOwnerPolicy", ``NokoSpec.Foundation.Fsafe.checkOwnerPolicy, checkHandler,
    [(obj [("info", fileMeta "symlink"), ("check", check), ("euid", s "1")], obj [("error", s "symlink")]),
     (obj [("info", fileMeta "regular"), ("check", check), ("euid", s "1")], obj [("ok", .null)])]⟩]
end Oracle.Groups.Foundation.Fsafe
