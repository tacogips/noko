import Oracle.Codec.Combinators
import Oracle.Codec.Instances
import NokoSpec.Plugins.SocialWebApple.XAuthorCollection
namespace Oracle.Groups.PluginsSWA.XAuthorCollection
open Lean Oracle Oracle.Codec NokoSpec.Plugins.SocialWebApple.XAuthorCollection
def gateCodec : ObjectCodec SearchGate := struct
  [⟨"ownerVerified", fun x => toJson x.ownerVerified⟩, ⟨"cursorPreflight", fun x => toJson x.cursorPreflight⟩, ⟨"budgetAvailable", fun x => toJson x.budgetAvailable⟩, ⟨"deadlineAvailable", fun x => toJson x.deadlineAvailable⟩]
  (fun j => do return ⟨← j.getObjValAs? Bool "ownerVerified", ← j.getObjValAs? Bool "cursorPreflight", ← j.getObjValAs? Bool "budgetAvailable", ← j.getObjValAs? Bool "deadlineAvailable"⟩)
def windowCodec : ObjectCodec Window := struct
  [⟨"start", fun x => Codec.encodeU64 x.start⟩, ⟨"stop", fun x => Codec.encodeU64 x.stop⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "start"), ← Codec.u64 (← j.getObjVal? "stop")⟩)
end Oracle.Groups.PluginsSWA.XAuthorCollection
