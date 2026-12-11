import Oracle.Groups.Runtime.Codecs.DirTxnAtomicity
namespace Oracle.Groups.Runtime.DirTxnAtomicity
open Lean Oracle NokoSpec.Runtime.DirTxnAtomicity
private def obj := Json.mkObj
private def variant (x : String) := obj [("kind", toJson x), ("fields", obj [])]
private def terminalHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  return toJson (TxnPhase.isTerminal (← phaseCodec.decode (← j.getObjVal? "a")))
private def transitionHandler (j : Json) : Except String Json := do
  Codec.object ["a", "a_1"] j
  return toJson (validateTransition (← phaseCodec.decode (← j.getObjVal? "a")) (← phaseCodec.decode (← j.getObjVal? "a_1")))
private def markerHandler (j : Json) : Except String Json := do
  Codec.object ["terminal", "a"] j
  return toJson (markerOK (← j.getObjValAs? Bool "terminal") (← markerCodec.decode (← j.getObjVal? "a")))
private def tailHandler (j : Json) : Except String Json := do
  Codec.object ["a", "a_1"] j
  return toJson (validTail (← generationCodec.decode (← j.getObjVal? "a")) (← Codec.list generationCodec.decode (← j.getObjVal? "a_1")))
private def chainHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  return toJson (validGenerationChain (← Codec.list generationCodec.decode (← j.getObjVal? "a")))
private def firstGen : GenerationRecord := ⟨1, .preparing, none, []⟩
private def nextGen : GenerationRecord := ⟨2, .prepared, some "ok", ["note"]⟩
private def genList (xs : List GenerationRecord) := Codec.encodeList generationCodec.encode xs
private def cleanHandler (j : Json) : Except String Json := do
  Codec.object ["live"] j
  return diskCodec.encode (clean (← contentCodec.decode (← j.getObjVal? "live")))
private def recoveryHandler (j : Json) : Except String Json := do
  Codec.object ["p", "d"] j
  return actionCodec.encode (decideRecovery (← phaseCodec.decode (← j.getObjVal? "p")) (← diskCodec.decode (← j.getObjVal? "d")))
private def applyHandler (j : Json) : Except String Json := do
  Codec.object ["p", "d"] j
  let (p, d) := applyRecovery (← phaseCodec.decode (← j.getObjVal? "p")) (← diskCodec.decode (← j.getObjVal? "d"))
  return .arr #[phaseCodec.encode p, diskCodec.encode d]
private def detachedHandler (j : Json) : Except String Json := do
  Codec.object ["p", "stored", "expected", "actual"] j
  return actionCodec.encode (decideDetachedRecovery (← phaseCodec.decode (← j.getObjVal? "p")) (← Codec.optional fromJson? (← j.getObjVal? "stored")) (← j.getObjValAs? String "expected") (← j.getObjValAs? String "actual"))
private def mutableHandler (j : Json) : Except String Json := do
  Codec.object ["p", "digestMatches", "hadOriginal", "destination", "backup", "replacement"] j
  return registryCodec.encode (decideMutableRecovery (← mutableCodec.decode (← j.getObjVal? "p")) (← j.getObjValAs? Bool "digestMatches") (← j.getObjValAs? Bool "hadOriginal") (← j.getObjValAs? Bool "destination") (← j.getObjValAs? Bool "backup") (← j.getObjValAs? Bool "replacement"))
private def deletionHandler (j : Json) : Except String Json := do
  Codec.object ["p", "digestMatches", "original", "backup", "activationRemoved"] j
  return registryCodec.encode (decideMutableDeletionRecovery (← mutableCodec.decode (← j.getObjVal? "p")) (← j.getObjValAs? Bool "digestMatches") (← j.getObjValAs? Bool "original") (← j.getObjValAs? Bool "backup") (← j.getObjValAs? Bool "activationRemoved"))
private def consolidationHandler (j : Json) : Except String Json := do
  Codec.object ["p", "digestMatches", "replacement", "backups"] j
  return registryCodec.encode (decideConsolidationRecovery (← consolidationCodec.decode (← j.getObjVal? "p")) (← j.getObjValAs? Bool "digestMatches") (← j.getObjValAs? Bool "replacement") (← j.getObjValAs? Bool "backups"))
private def crash : DiskState := ⟨.before, .absent, .after, .complete, .complete⟩
private def blank : DiskState := ⟨.after, .absent, .absent, .absent, .absent⟩
private def pd (p : TxnPhase) (d : DiskState) := obj [("p", phaseCodec.encode p), ("d", diskCodec.encode d)]
private def det (actual : String) := obj [("p", phaseCodec.encode .published), ("stored", toJson "x"), ("expected", toJson "x"), ("actual", toJson actual)]
private def mutArgs (ok : Bool) := obj [("p", mutableCodec.encode .prepared), ("digestMatches", toJson ok), ("hadOriginal", toJson false), ("destination", toJson false), ("backup", toJson false), ("replacement", toJson false)]
private def del (ok : Bool) := obj [("p", mutableCodec.encode .replacementPublished), ("digestMatches", toJson ok), ("original", toJson false), ("backup", toJson true), ("activationRemoved", toJson true)]
private def cons (ok : Bool) := obj [("p", consolidationCodec.encode .prepared), ("digestMatches", toJson ok), ("replacement", toJson false), ("backups", toJson false)]
-- A complete marker is accepted; a record-only marker is ambiguous even at a terminal phase.
-- The phase table marks committed terminal and preparing nonterminal. Only listed edges are legal.
-- Clean clears every slot except live. Preparing with complete markers rolls back;
-- committed clean state is a no-op. Detached published requires equal identifiers.
-- Mutable deletion finishes after activation removal; digest mismatch is always ambiguous.
-- Sequence 1 preparing followed by sequence 2 prepared is valid; an empty chain
-- is invalid, and an absent tail is valid while skipping sequence 2 is invalid.
def entries : List OracleEntry := [
  ⟨"Runtime.DirTxnAtomicity", "validTail", ``NokoSpec.Runtime.DirTxnAtomicity.validTail, tailHandler,
   [(obj [("a", generationCodec.encode firstGen), ("a_1", genList [])], toJson true),
    (obj [("a", generationCodec.encode firstGen), ("a_1", genList [⟨3, .prepared, none, []⟩])], toJson false)]⟩,
  ⟨"Runtime.DirTxnAtomicity", "validGenerationChain", ``NokoSpec.Runtime.DirTxnAtomicity.validGenerationChain, chainHandler,
   [(obj [("a", genList [firstGen, nextGen])], toJson true), (obj [("a", genList [])], toJson false)]⟩,
  ⟨"Runtime.DirTxnAtomicity", "clean", ``NokoSpec.Runtime.DirTxnAtomicity.clean, cleanHandler,
   [(obj [("live", contentCodec.encode .after)], diskCodec.encode blank), (obj [("live", contentCodec.encode .before)], diskCodec.encode ⟨.before, .absent, .absent, .absent, .absent⟩)]⟩,
  ⟨"Runtime.DirTxnAtomicity", "decideRecovery", ``NokoSpec.Runtime.DirTxnAtomicity.decideRecovery, recoveryHandler,
   [(pd .preparing crash, actionCodec.encode .rollbackPreCommit), (pd .committed blank, actionCodec.encode .noOp)]⟩,
  ⟨"Runtime.DirTxnAtomicity", "applyRecovery", ``NokoSpec.Runtime.DirTxnAtomicity.applyRecovery, applyHandler,
   [(pd .preparing crash, .arr #[phaseCodec.encode .recovered, diskCodec.encode ⟨.before, .absent, .absent, .absent, .absent⟩]), (pd .committed blank, .arr #[phaseCodec.encode .committed, diskCodec.encode blank])]⟩,
  ⟨"Runtime.DirTxnAtomicity", "decideDetachedRecovery", ``NokoSpec.Runtime.DirTxnAtomicity.decideDetachedRecovery, detachedHandler,
   [(det "x", actionCodec.encode .rollForward), (det "y", actionCodec.encode .ambiguousNoAction)]⟩,
  ⟨"Runtime.DirTxnAtomicity", "decideMutableRecovery", ``NokoSpec.Runtime.DirTxnAtomicity.decideMutableRecovery, mutableHandler,
   [(mutArgs true, registryCodec.encode .discard), (mutArgs false, registryCodec.encode .ambiguous)]⟩,
  ⟨"Runtime.DirTxnAtomicity", "decideMutableDeletionRecovery", ``NokoSpec.Runtime.DirTxnAtomicity.decideMutableDeletionRecovery, deletionHandler,
   [(del true, registryCodec.encode .finish), (del false, registryCodec.encode .ambiguous)]⟩,
  ⟨"Runtime.DirTxnAtomicity", "decideConsolidationRecovery", ``NokoSpec.Runtime.DirTxnAtomicity.decideConsolidationRecovery, consolidationHandler,
   [(cons true, registryCodec.encode .discard), (cons false, registryCodec.encode .ambiguous)]⟩,
  ⟨"Runtime.DirTxnAtomicity", "markerOK", ``NokoSpec.Runtime.DirTxnAtomicity.markerOK, markerHandler,
    [(obj [("terminal", toJson false), ("a", variant "complete")], toJson true),
     (obj [("terminal", toJson true), ("a", variant "recordOnly")], toJson false)]⟩,
  ⟨"Runtime.DirTxnAtomicity", "TxnPhase.isTerminal", ``NokoSpec.Runtime.DirTxnAtomicity.TxnPhase.isTerminal, terminalHandler,
    [(obj [("a", variant "committed")], toJson true), (obj [("a", variant "preparing")], toJson false)]⟩,
  ⟨"Runtime.DirTxnAtomicity", "validateTransition", ``NokoSpec.Runtime.DirTxnAtomicity.validateTransition, transitionHandler,
    [(obj [("a", variant "preparing"), ("a_1", variant "prepared")], toJson true),
     (obj [("a", variant "committed"), ("a_1", variant "prepared")], toJson false)]⟩]
end Oracle.Groups.Runtime.DirTxnAtomicity
