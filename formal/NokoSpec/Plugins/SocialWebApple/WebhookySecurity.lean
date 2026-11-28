import NokoSpec.Common.AssocMap
import Std.Data.String.ToNat

namespace NokoSpec.Plugins.SocialWebApple.WebhookySecurity

inductive SignatureProfile | svixV1 | timestampBodyV1 deriving DecidableEq, Repr
structure SignedMessage where
  deliveryId : Option String
  timestamp : Nat
  body : String
  deriving DecidableEq, Repr

def validDeliveryId (id : String) : Bool := !id.isEmpty && !id.toList.contains '.'
def validFraming : SignatureProfile → SignedMessage → Bool
  | .svixV1, m => m.deliveryId.any validDeliveryId
  | .timestampBodyV1, m => m.deliveryId.isNone

def encodeSignedMessage (profile : SignatureProfile) (msg : SignedMessage) : String :=
  match profile with
  | .svixV1 => msg.deliveryId.getD "" ++ "." ++ toString msg.timestamp ++ "." ++ msg.body
  | .timestampBodyV1 => toString msg.timestamp ++ "." ++ msg.body

def deriveReplayId (bodyHash : String → String) (profile : SignatureProfile)
    (msg : SignedMessage) : String :=
  match profile with
  | .svixV1 => "id:" ++ msg.deliveryId.getD ""
  | .timestampBodyV1 => "hash:" ++ bodyHash (encodeSignedMessage profile msg)

inductive VerifyError
  | invalidMessageFraming | timestampOutOfSkew | invalidSignature
  | invalidRetention | replayDetected | replayCacheSaturated
  deriving DecidableEq, Repr
structure HmacVerificationInput where
  profile : SignatureProfile
  secret : String
  msg : SignedMessage
  candidateSigs : List (String × String)
  now : Int
  maxSkew : Int

def withinSkew (now : Int) (ts : Nat) (maxSkew : Int) : Bool :=
  decide (now - Int.ofNat ts ≤ maxSkew ∧ Int.ofNat ts - now ≤ maxSkew)

def verifyHmacRequest (macFn : String → String → String)
    (inp : HmacVerificationInput) : Except VerifyError Unit :=
  if !validFraming inp.profile inp.msg then .error .invalidMessageFraming
  else if !withinSkew inp.now inp.msg.timestamp inp.maxSkew then .error .timestampOutOfSkew
  else if ("v1", macFn inp.secret (encodeSignedMessage inp.profile inp.msg)) ∈ inp.candidateSigs then .ok ()
  else .error .invalidSignature

structure ReplayEntry where
  sourceId : String
  replayId : String
  expiresAt : Int
  deriving DecidableEq, Repr
structure ReplayStore where
  maxCapacity : Nat
  entries : List ReplayEntry
  deriving DecidableEq, Repr

def pruneExpired (now : Int) (store : ReplayStore) : ReplayStore :=
  { store with entries := store.entries.filter (fun e => decide (e.expiresAt ≥ now)) }

def verifyAndRecordWorkflow (macFn : String → String → String) (bodyHash : String → String)
    (retentionSecs : Int) (inp : HmacVerificationInput) (store : ReplayStore)
    (sourceId : String) : Except VerifyError ReplayStore := do
  verifyHmacRequest macFn inp
  if retentionSecs < 2 * inp.maxSkew then throw .invalidRetention
  let rid := deriveReplayId bodyHash inp.profile inp.msg
  let live := pruneExpired inp.now store
  if live.entries.any (fun e => e.sourceId == sourceId && e.replayId == rid) then
    throw .replayDetected
  if live.entries.length ≥ live.maxCapacity then throw .replayCacheSaturated
  return { live with entries := ⟨sourceId, rid, inp.now + retentionSecs⟩ :: live.entries }

def stepVerifyAndRecord (macFn : String → String → String) (bodyHash : String → String)
    (retentionSecs : Int) (inp : HmacVerificationInput) (store : ReplayStore)
    (sourceId : String) : Except VerifyError Unit × ReplayStore :=
  match verifyAndRecordWorkflow macFn bodyHash retentionSecs inp store sourceId with
  | .ok updated => (.ok (), updated)
  | .error e => (.error e, store)

structure RelayRecord where
  t : Int
  fetched : Bool
  payloadHash : String
structure SourceConfig where
  sourceId : String
  includeFetched : Bool
inductive RelayIngestResult | accepted (dedupeKey : String) | droppedFetched
  deriving DecidableEq, Repr
def ingestRelayRecord (cfg : SourceConfig) (record : RelayRecord) : RelayIngestResult :=
  if record.fetched && !cfg.includeFetched then .droppedFetched
  else .accepted (cfg.sourceId ++ ":" ++ toString record.t ++ ":" ++ record.payloadHash)

inductive CloseOutcome | policyRevoked1008 | normalClose1000 | goingAway1001
  | transportError | malformedFrame | canceled deriving DecidableEq, Repr
inductive StreamAction | stopTerminal | stopClean | reconnect deriving DecidableEq, Repr
def isTerminal : CloseOutcome → Bool
  | .policyRevoked1008 => true
  | _ => false
def streamNextAction (outcome : CloseOutcome) (reconnectEnabled : Bool) : StreamAction :=
  if isTerminal outcome then .stopTerminal
  else if outcome == .canceled then .stopClean
  else if reconnectEnabled then .reconnect else .stopClean
def reconnectBackoff (attempt initialMs maxMs : Nat) : Nat :=
  min (initialMs * 2 ^ min (attempt - 1) 20) maxMs

theorem dot_free (n : Nat) : '.' ∉ (toString n).toList := by
  intro h
  have hd := Nat.isDigit_of_mem_toDigits (b := 10) (by decide) (by decide) (by simpa [Nat.toString_eq_repr, Nat.toList_repr] using h)
  simp at hd

theorem split_dot {a b c d : List Char} (ha : '.' ∉ a) (hc : '.' ∉ c)
    (h : a ++ '.' :: b = c ++ '.' :: d) : a = c ∧ b = d := by
  have hp : ∀ x ∈ a, (x != '.') = true := by intro x hx; simp only [bne_iff_ne, ne_eq]; intro e; subst x; exact ha hx
  have hq : ∀ x ∈ c, (x != '.') = true := by intro x hx; simp only [bne_iff_ne, ne_eq]; intro e; subst x; exact hc hx
  have ht := congrArg (List.takeWhile (fun x : Char => x != '.')) h
  have hd := congrArg (List.dropWhile (fun x : Char => x != '.')) h
  simp [List.takeWhile_append_of_pos hp, List.takeWhile_append_of_pos hq] at ht
  simp [List.dropWhile_append_of_pos hp, List.dropWhile_append_of_pos hq] at hd
  exact ⟨ht, hd⟩

theorem ts_split {n m : Nat} {a b : String} (h : toString n ++ "." ++ a = toString m ++ "." ++ b) : n = m ∧ a = b := by
  have h' := congrArg String.toList h
  simp only [String.toList_append, String.reduceToList, List.append_assoc, List.singleton_append] at h'
  obtain ⟨hn, hb⟩ := split_dot (dot_free n) (dot_free m) h'
  have hn' : toString n = toString m := String.toList_injective hn
  have : n = m := Nat.repr_injective (by simpa [Nat.toString_eq_repr] using hn')
  exact ⟨this, String.toList_injective hb⟩

theorem encode_signed_message_injective (p : SignatureProfile) (a b : SignedMessage) (ha : validFraming p a = true) (hb : validFraming p b = true) (h : encodeSignedMessage p a = encodeSignedMessage p b) : a = b := by
  cases p with
  | timestampBodyV1 =>
    cases a with | mk ai ats ab =>
    cases b with | mk bi bt bb =>
    simp [validFraming] at ha hb
    subst ai; subst bi
    simp only [encodeSignedMessage] at h
    obtain ⟨ht, hx⟩ := ts_split h
    subst bt; subst bb; rfl
  | svixV1 =>
    cases a with | mk ai ats ab =>
    cases b with | mk bi bt bb =>
    cases ai with
    | none => simp [validFraming] at ha
    | some aid =>
      cases bi with
      | none => simp [validFraming] at hb
      | some bid =>
        simp [validFraming, validDeliveryId] at ha hb
        simp only [encodeSignedMessage, Option.getD_some] at h
        have h' := congrArg String.toList h
        simp only [String.toList_append, String.reduceToList, List.append_assoc, List.singleton_append] at h'
        obtain ⟨hi, hs⟩ := split_dot ha.2 hb.2 h'
        have hi' : aid = bid := String.toList_injective hi
        have hs' : toString ats ++ "." ++ ab = toString bt ++ "." ++ bb := by apply String.toList_injective; simpa [String.toList_append] using hs
        obtain ⟨ht, hx⟩ := ts_split hs'
        subst bid; subst bt; subst bb; rfl

theorem verify_check_order_and_mac_binding (macFn : String → String → String)
    (inp : HmacVerificationInput) :
    (verifyHmacRequest macFn inp = .ok () ↔
      validFraming inp.profile inp.msg = true ∧
      withinSkew inp.now inp.msg.timestamp inp.maxSkew = true ∧
      ("v1", macFn inp.secret (encodeSignedMessage inp.profile inp.msg)) ∈ inp.candidateSigs) ∧
    (validFraming inp.profile inp.msg = false →
      verifyHmacRequest macFn inp = .error .invalidMessageFraming) ∧
    (validFraming inp.profile inp.msg = true →
      withinSkew inp.now inp.msg.timestamp inp.maxSkew = false →
      verifyHmacRequest macFn inp = .error .timestampOutOfSkew) ∧
    (validFraming inp.profile inp.msg = true →
      withinSkew inp.now inp.msg.timestamp inp.maxSkew = true →
      ("v1", macFn inp.secret (encodeSignedMessage inp.profile inp.msg)) ∉ inp.candidateSigs →
      verifyHmacRequest macFn inp = .error .invalidSignature) := by
  simp only [verifyHmacRequest]
  split <;> simp_all <;> split <;> simp_all <;> split <;> simp_all

theorem verify_failure_preserves_replay_store (macFn : String → String → String)
    (bodyHash : String → String) (retentionSecs : Int) (inp : HmacVerificationInput)
    (store : ReplayStore) (sourceId : String) (e : VerifyError)
    (h : verifyHmacRequest macFn inp = .error e) :
    verifyAndRecordWorkflow macFn bodyHash retentionSecs inp store sourceId = .error e ∧
    stepVerifyAndRecord macFn bodyHash retentionSecs inp store sourceId = (.error e, store) := by
  simp [verifyAndRecordWorkflow, stepVerifyAndRecord, h, bind, Except.bind]

theorem prune_never_drops_unexpired (now : Int) (store : ReplayStore) (e : ReplayEntry)
    (hm : e ∈ store.entries) (hl : e.expiresAt ≥ now) : e ∈ (pruneExpired now store).entries := by
  simp [pruneExpired, hm, hl]

theorem workflow_verify_rejects_repeat_within_window
    (macFn : String → String → String) (bodyHash : String → String)
    (retentionSecs : Int) (inp inp' : HmacVerificationInput) (store store' : ReplayStore)
    (sourceId : String)
    (hs : verifyAndRecordWorkflow macFn bodyHash retentionSecs inp store sourceId = .ok store')
    (hp : inp'.profile = inp.profile) (hm : inp'.msg = inp.msg)
    (ht : inp'.now ≤ inp.now + retentionSecs)
    (hv : verifyHmacRequest macFn inp' = .ok ())
    (hr : retentionSecs ≥ 2 * inp'.maxSkew) :
    verifyAndRecordWorkflow macFn bodyHash retentionSecs inp' store' sourceId = .error .replayDetected ∧
    deriveReplayId bodyHash inp'.profile inp'.msg = deriveReplayId bodyHash inp.profile inp.msg := by
  have heq : deriveReplayId bodyHash inp'.profile inp'.msg = deriveReplayId bodyHash inp.profile inp.msg := by rw [hp, hm]
  unfold verifyAndRecordWorkflow at hs
  cases hv0 : verifyHmacRequest macFn inp with
  | error e => simp [hv0, bind, Except.bind] at hs
  | ok u =>
    simp only [hv0, bind, Except.bind] at hs
    split at hs <;> simp_all
    split at hs <;> simp_all
    split at hs <;> simp_all
    change Except.ok _ = Except.ok store' at hs
    cases hs
    have hnot : ¬ retentionSecs < 2 * inp'.maxSkew := by omega
    simp [verifyAndRecordWorkflow, hv, hnot, pruneExpired, ht, hp, hm, bind, Except.bind, throw, throwThe, MonadExceptOf.throw]
theorem workflow_verify_fails_closed_when_saturated
    (macFn : String → String → String) (bodyHash : String → String)
    (retentionSecs : Int) (inp : HmacVerificationInput) (store : ReplayStore)
    (sourceId : String) (hv : verifyHmacRequest macFn inp = .ok ())
    (hr : retentionSecs ≥ 2 * inp.maxSkew)
    (hl : ∀ e ∈ store.entries, e.expiresAt ≥ inp.now)
    (hc : store.entries.length ≥ store.maxCapacity)
    (ha : ∀ e ∈ store.entries, e.sourceId = sourceId →
       e.replayId ≠ deriveReplayId bodyHash inp.profile inp.msg) :
    verifyAndRecordWorkflow macFn bodyHash retentionSecs inp store sourceId = .error .replayCacheSaturated ∧
    stepVerifyAndRecord macFn bodyHash retentionSecs inp store sourceId = (.error .replayCacheSaturated, store) := by
  have hp : pruneExpired inp.now store = store := by
    cases store with
    | mk cap entries =>
      simp only [pruneExpired]
      congr 1
      apply List.filter_eq_self.mpr
      intro e he
      exact decide_eq_true (hl e he)
  have hnot : ¬ retentionSecs < 2 * inp.maxSkew := by omega
  have he : verifyAndRecordWorkflow macFn bodyHash retentionSecs inp store sourceId = .error .replayCacheSaturated := by
    simp [verifyAndRecordWorkflow, hv, hnot, hp, hc, bind, Except.bind, throw, throwThe, MonadExceptOf.throw]
    exact ha
  exact ⟨he, by simp [stepVerifyAndRecord, he]⟩

theorem fetched_record_dropped_unless_included (cfg : SourceConfig) (record : RelayRecord)
    (hf : record.fetched = true) (hi : cfg.includeFetched = false) :
    ingestRelayRecord cfg record = .droppedFetched := by simp [ingestRelayRecord, hf, hi]

theorem close_1008_always_terminal : isTerminal .policyRevoked1008 = true ∧
    streamNextAction .policyRevoked1008 true = .stopTerminal := by decide

theorem normal_close_no_reconnect_stops_cleanly :
    streamNextAction .normalClose1000 false = .stopClean ∧
    streamNextAction .goingAway1001 false = .stopClean := by decide

theorem backoff_bounded_and_monotone (a1 a2 initialMs maxMs : Nat) (h : a1 ≤ a2) :
    reconnectBackoff a1 initialMs maxMs ≤ maxMs ∧
    reconnectBackoff a1 initialMs maxMs ≤ reconnectBackoff a2 initialMs maxMs := by
  constructor
  · exact Nat.min_le_right _ _
  · have hexp : min (a1 - 1) 20 ≤ min (a2 - 1) 20 := by omega
    have hpow : 2 ^ min (a1 - 1) 20 ≤ 2 ^ min (a2 - 1) 20 := Nat.pow_le_pow_right (by decide) hexp
    exact Nat.le_min.mpr ⟨Nat.le_trans (Nat.min_le_left _ _) (Nat.mul_le_mul_left _ hpow), Nat.min_le_right _ _⟩

def hasError {α : Type} (result : Except VerifyError α) (expected : VerifyError) : Bool :=
  match result with
  | .error e => decide (e = expected)
  | .ok _ => false

def testMac (_ : String) (message : String) : String := message

def testInput : HmacVerificationInput :=
  ⟨.svixV1, "secret", ⟨some "delivery", 10, "body"⟩,
    [("v1", "delivery.10.body")], 10, 5⟩

#guard validFraming .svixV1 ⟨none, 10, "body"⟩ == false
#guard validFraming .timestampBodyV1 ⟨some "delivery", 10, "body"⟩ == false
#guard hasError (verifyHmacRequest testMac { testInput with msg := ⟨none, 0, ""⟩, now := 100 }) .invalidMessageFraming
#guard hasError (verifyHmacRequest testMac { testInput with now := 100, candidateSigs := [] }) .timestampOutOfSkew
#guard hasError (verifyAndRecordWorkflow testMac id 10 testInput ⟨0, []⟩ "source") .replayCacheSaturated
#guard (match verifyAndRecordWorkflow testMac id 10 testInput ⟨1, []⟩ "source" with
  | .ok store => hasError (verifyAndRecordWorkflow testMac id 10 testInput store "source") .replayDetected
  | .error _ => false)
#guard streamNextAction .policyRevoked1008 true == .stopTerminal
#guard reconnectBackoff 30 500 30000 == 30000

end NokoSpec.Plugins.SocialWebApple.WebhookySecurity
