import Oracle.Groups.Foundation.Codecs.Flock
namespace Oracle.Groups.Foundation.Flock
open Lean Oracle NokoSpec.Foundation.Flock
private def obj := Json.mkObj
private def s := Json.str
private def holder (id depth : String) : Json := obj [("holder", s id), ("depth", s depth)]
private def holders (xs : List Json) : Json := toJson xs
private def tokensHandler (j : Json) : Except String Json := do
  Codec.object ["hs"] j
  let hs ← decodeHolders (← j.getObjVal? "hs")
  return Codec.encodeList Codec.encodeU64 (tokens hs)
private def findHandler (j : Json) : Except String Json := do
  Codec.object ["holder", "holders"] j
  let id ← Codec.u64 (← j.getObjVal? "holder")
  let hs ← decodeHolders (← j.getObjVal? "holders")
  return Codec.encodeOptional encodeHolder (findHolder id hs)
private def bumpHandler (j : Json) : Except String Json := do
  Codec.object ["holder", "holders"] j
  let id ← Codec.u64 (← j.getObjVal? "holder")
  let hs ← decodeHolders (← j.getObjVal? "holders")
  return encodeHolders (bumpHolder id hs)
private def dropHandler (j : Json) : Except String Json := do
  Codec.object ["holder", "holders"] j
  let id ← Codec.u64 (← j.getObjVal? "holder")
  let hs ← decodeHolders (← j.getObjVal? "holders")
  return encodeHolders (dropHolder id hs)
private def tokenActionsHandler (j : Json) : Except String Json := do
  Codec.object ["held", "order"] j
  let held ← decodeIds (← j.getObjVal? "held")
  let order ← decodeIds (← j.getObjVal? "order")
  return toJson (tokenReleaseActions held order)
private def holderActionsHandler (j : Json) : Except String Json := do
  Codec.object ["hs", "order"] j
  let hs ← decodeHolders (← j.getObjVal? "hs")
  let order ← decodeIds (← j.getObjVal? "order")
  return toJson (holderReleaseActions hs order)
private def depthHandler (j : Json) : Except String Json := do
  Codec.object ["e"] j
  let e ← decodeEntry (← j.getObjVal? "e")
  return Codec.encodeU64 (totalDepth e)
private def acquireHandler (j : Json) : Except String Json := do
  Codec.object ["reg", "key", "holder", "mode"] j
  let reg ← decodeRegistry (← j.getObjVal? "reg")
  let key ← j.getObjValAs? String "key"
  let id ← Codec.u64 (← j.getObjVal? "holder")
  let mode ← decodeMode (← j.getObjVal? "mode")
  let (result, action) := acquire reg key id mode
  let label := match action with
    | .acquiredOs => "acquiredOs" | .reentered => "reentered"
    | .joinedShared => "joinedShared" | .contended => "contended"
  return toJson [encodeRegistry result, s label]
private def releaseHandler (j : Json) : Except String Json := do
  Codec.object ["reg", "key", "holder"] j
  let reg ← decodeRegistry (← j.getObjVal? "reg")
  let key ← j.getObjValAs? String "key"
  let id ← Codec.u64 (← j.getObjVal? "holder")
  let (result, action) := release reg key id
  let label := match action with
    | .releasedOs => "releasedOs" | .decremented => "decremented" | .notHeld => "notHeld"
  return toJson [encodeRegistry result, s label]
private def registryActionsHandler (j : Json) : Except String Json := do
  Codec.object ["reg", "key", "order"] j
  let reg ← decodeRegistry (← j.getObjVal? "reg")
  let key ← j.getObjValAs? String "key"
  let order ← decodeIds (← j.getObjVal? "order")
  return toJson (registryReleaseActions reg key order)
private def entry (hs : List Json) : Json := obj [("mode", s "exclusive"), ("osLocked", toJson true), ("holders", holders hs)]
private def registry (hs : List Json) : Json := toJson [toJson [s "k", entry hs]]
-- Empty lists stay empty. A depth of two represents two tokens; decrementing
-- retains one holder and the second release empties it.
def entries : List OracleEntry := [
  -- Summing no depths is zero; depths two and one sum to three.
  ⟨"Foundation.Flock", "totalDepth", ``NokoSpec.Foundation.Flock.totalDepth, depthHandler,
    [(obj [("e", entry [])], s "0"), (obj [("e", entry [holder "1" "2", holder "2" "1"])], s "3")]⟩,
  -- A missing key acquires the OS lock; the same holder reenters and increments depth.
  ⟨"Foundation.Flock", "acquire", ``NokoSpec.Foundation.Flock.acquire, acquireHandler,
    [(obj [("reg", holders []), ("key", s "k"), ("holder", s "1"), ("mode", s "exclusive")], toJson [registry [holder "1" "1"], s "acquiredOs"]),
     (obj [("reg", registry [holder "1" "1"]), ("key", s "k"), ("holder", s "1"), ("mode", s "exclusive")], toJson [registry [holder "1" "2"], s "reentered"])]⟩,
  -- Releasing a missing key does nothing; the last holder releases the OS lock.
  ⟨"Foundation.Flock", "release", ``NokoSpec.Foundation.Flock.release, releaseHandler,
    [(obj [("reg", holders []), ("key", s "k"), ("holder", s "1")], toJson [holders [], s "notHeld"]),
     (obj [("reg", registry [holder "1" "1"]), ("key", s "k"), ("holder", s "1")], toJson [holders [], s "releasedOs"])]⟩,
  -- No releases produce no actions; the only holder's release empties the registry.
  ⟨"Foundation.Flock", "registryReleaseActions", ``NokoSpec.Foundation.Flock.registryReleaseActions, registryActionsHandler,
    [(obj [("reg", holders []), ("key", s "k"), ("order", holders [])], holders []),
     (obj [("reg", registry [holder "1" "1"]), ("key", s "k"), ("order", toJson [s "1"])], toJson [true])]⟩,
  ⟨"Foundation.Flock", "tokens", ``NokoSpec.Foundation.Flock.tokens, tokensHandler,
    [(obj [("hs", holders [])], holders []), (obj [("hs", holders [holder "1" "2"])], toJson [s "1", s "1"])]⟩,
  ⟨"Foundation.Flock", "findHolder", ``NokoSpec.Foundation.Flock.findHolder, findHandler,
    [(obj [("holder", s "1"), ("holders", holders [])], .null),
     (obj [("holder", s "1"), ("holders", holders [holder "1" "2"])], holder "1" "2")]⟩,
  ⟨"Foundation.Flock", "bumpHolder", ``NokoSpec.Foundation.Flock.bumpHolder, bumpHandler,
    [(obj [("holder", s "1"), ("holders", holders [])], holders []),
     (obj [("holder", s "1"), ("holders", holders [holder "1" "2"])], holders [holder "1" "3"])]⟩,
  ⟨"Foundation.Flock", "dropHolder", ``NokoSpec.Foundation.Flock.dropHolder, dropHandler,
    [(obj [("holder", s "1"), ("holders", holders [])], holders []),
     (obj [("holder", s "1"), ("holders", holders [holder "1" "2"])], holders [holder "1" "1"])]⟩,
  ⟨"Foundation.Flock", "tokenReleaseActions", ``NokoSpec.Foundation.Flock.tokenReleaseActions, tokenActionsHandler,
    [(obj [("held", holders []), ("order", holders [])], holders []),
     (obj [("held", toJson [s "1", s "1"]), ("order", toJson [s "1", s "1"])], toJson [false, true])]⟩,
  ⟨"Foundation.Flock", "holderReleaseActions", ``NokoSpec.Foundation.Flock.holderReleaseActions, holderActionsHandler,
    [(obj [("hs", holders []), ("order", holders [])], holders []),
     (obj [("hs", holders [holder "1" "2"]), ("order", toJson [s "1", s "1"])], toJson [false, true])]⟩]
end Oracle.Groups.Foundation.Flock
