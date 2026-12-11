import Oracle.Groups.Foundation.Codecs
namespace Oracle.Groups.Foundation.Fsafe
open Lean Oracle NokoSpec.Foundation.Fsafe
def decodeKind (j : Json) : Except String FileKind := do
  let k : String ← fromJson? j
  match k with
  | "regular" => pure .regular | "directory" => pure .directory
  | "symlink" => pure .symlink | "special" => pure .special
  | _ => throw "unknown file kind"
def decodeMeta (j : Json) : Except String FileMeta := do
  Codec.object ["kind", "uid", "mode", "nlink"] j
  return ⟨← decodeKind (← j.getObjVal? "kind"), ← Codec.u64 (← j.getObjVal? "uid"),
    ← Codec.u64 (← j.getObjVal? "mode"), ← Codec.u64 (← j.getObjVal? "nlink")⟩
def decodeCheck (j : Json) : Except String OwnerCheck := do
  Codec.object ["wantDir", "requireSingleLink", "allowedPerm"] j
  return ⟨← j.getObjValAs? Bool "wantDir", ← j.getObjValAs? Bool "requireSingleLink",
    ← Codec.optional Codec.u64 (← j.getObjVal? "allowedPerm")⟩
end Oracle.Groups.Foundation.Fsafe
