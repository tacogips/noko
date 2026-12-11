import Oracle.Groups.Core.Codecs.CacheBoundIO
namespace Oracle.Groups.Core.CacheBoundIO
open Lean Oracle NokoSpec.Core.CacheBoundIO
private def releaseHandler (j : Json) : Except String Json := do
  Codec.object ["lease"] j
  let lease ← Codecs.lease.decode (← j.getObjVal? "lease")
  return Codec.encodeOptional Codecs.lease.encode (release lease)
private def openHandler (j : Json) : Except String Json := do
  Codec.object ["lease", "admitted", "entry"] j
  let lease ← Codecs.lease.decode (← j.getObjVal? "lease")
  let admitted ← Codecs.identity.decode (← j.getObjVal? "admitted")
  let entry ← Codec.optional Codecs.identity.decode (← j.getObjVal? "entry")
  return Codec.encodeOptional Codecs.identity.encode (openRole lease admitted entry)
private def publishHandler (j : Json) : Except String Json := do
  Codec.object ["state"] j
  return Codecs.publication.encode (publishSeed (← Codecs.publication.decode (← j.getObjVal? "state")))
private def rollbackHandler (j : Json) : Except String Json := do
  Codec.object ["state"] j
  return Codecs.publication.encode (rollbackSeed (← Codecs.publication.decode (← j.getObjVal? "state")))
private def variant (s : String) : Json := Json.mkObj [("kind", toJson s), ("fields", Json.mkObj [])]
private def ident (d i : String) : Json := Json.mkObj [("device", toJson d), ("inode", toJson i)]
private def pub (s d : String) : Json := Json.mkObj [("stage", variant s), ("destination", variant d)]
private def arg (name : String) (value : Json) : Json := Json.mkObj [(name, value)]
private def openArgs (lease : String) (entry : Json) : Json := Json.mkObj [("lease", variant lease), ("admitted", ident "1" "2"), ("entry", entry)]
def entries : List OracleEntry := [
  -- A reservation releases; a live connection cannot release.
  ⟨"Core.CacheBoundIO", "release", ``NokoSpec.Core.CacheBoundIO.release, releaseHandler,
   [(arg "lease" (variant "reserved"), variant "released"), (arg "lease" (variant "connected"), .null)]⟩,
  -- A matching reserved descriptor opens; a replacement inode does not.
  ⟨"Core.CacheBoundIO", "openRole", ``NokoSpec.Core.CacheBoundIO.openRole, openHandler,
   [(openArgs "reserved" (ident "1" "2"), ident "1" "2"), (openArgs "connected" (ident "1" "3"), .null)]⟩,
  -- Committed seed publishes into an empty destination; a foreign destination is preserved.
  ⟨"Core.CacheBoundIO", "publishSeed", ``NokoSpec.Core.CacheBoundIO.publishSeed, publishHandler,
   [(arg "state" (pub "committed" "absent"), pub "absent" "published"), (arg "state" (pub "committed" "foreign"), pub "committed" "foreign")]⟩,
  -- Rollback clears the seed stage while preserving the destination.
  ⟨"Core.CacheBoundIO", "rollbackSeed", ``NokoSpec.Core.CacheBoundIO.rollbackSeed, rollbackHandler,
   [(arg "state" (pub "committed" "published"), pub "absent" "published"), (arg "state" (pub "absent" "foreign"), pub "absent" "foreign")]⟩]
end Oracle.Groups.Core.CacheBoundIO
