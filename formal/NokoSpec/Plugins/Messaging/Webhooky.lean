import NokoSpec.Plugins.SocialWebApple.WebhookySecurity

namespace NokoSpec.Plugins.Messaging.Webhooky

/-- SHA-256 is abstract here. The concrete implementation hashes the decimal
    timestamp, a period, and the canonical JSON bytes, then prefixes the source. -/
def dedupePreimage (timestamp : Int) (canonicalPayload : String) : String :=
  toString timestamp ++ "." ++ canonicalPayload

/-- A delimiter-separated pair is unambiguous when neither first component
    contains the delimiter. The second component may contain it arbitrarily. -/
theorem separated_injective (separator : Char) (a b x y : String)
    (ha : separator ∉ a.toList) (hb : separator ∉ b.toList)
    (h : a ++ String.singleton separator ++ x = b ++ String.singleton separator ++ y) : a = b ∧ x = y := by
  have hc := congrArg String.toList h
  simp only [String.toList_append] at hc
  have hf := congrArg (List.takeWhile (fun c : Char => c != separator)) hc
  have ha' : ∀ c ∈ a.toList, (c != separator) = true := by
    intro c hc
    simp only [bne_iff_ne, ne_eq]
    intro e
    subst c
    exact ha hc
  have hb' : ∀ c ∈ b.toList, (c != separator) = true := by
    intro c hc
    simp only [bne_iff_ne, ne_eq]
    intro e
    subst c
    exact hb hc
  have hab : a.toList = b.toList := by
    simpa [List.takeWhile_append_of_pos ha', List.takeWhile_append_of_pos hb'] using hf
  have hab' : a = b := String.toList_injective hab
  subst b
  have he : x = y := by simpa using h
  exact ⟨rfl, he⟩

theorem period_separated_injective (a b x y : String)
    (ha : '.' ∉ a.toList) (hb : '.' ∉ b.toList)
    (h : a ++ "." ++ x = b ++ "." ++ y) : a = b ∧ x = y := by
  exact separated_injective '.' a b x y ha hb h

/-- Across timestamps, equal preimages have equal timestamp representations
    and payloads when their decimal representations contain no period. -/
theorem dedupe_preimage_components (t₁ t₂ : Int) (x y : String)
    (h₁ : '.' ∉ (toString t₁).toList) (h₂ : '.' ∉ (toString t₂).toList)
    (h : dedupePreimage t₁ x = dedupePreimage t₂ y) :
    toString t₁ = toString t₂ ∧ x = y :=
  period_separated_injective _ _ _ _ h₁ h₂ h

def dedupeKey (hash : String → String) (source : String) (timestamp : Int)
    (canonicalPayload : String) : String :=
  source ++ ":" ++ hash (dedupePreimage timestamp canonicalPayload)

/-- This models the successful CLI path; JSON parsing and canonicalization are
    supplied independently and must be connected to the Rust adapter. -/
def cliDedupeKey (canonicalize hash : String → String) (source : String)
    (timestamp : Int) (payload : String) : String :=
  dedupeKey hash source timestamp (canonicalize payload)

theorem cli_dedupe_matches_core (canonicalize hash : String → String)
    (source : String) (timestamp : Int) (payload : String) :
    cliDedupeKey canonicalize hash source timestamp payload =
      dedupeKey hash source timestamp (canonicalize payload) := rfl

theorem dedupe_hash_injective_on_preimages (hash : String → String)
    (h : Function.Injective hash) (left right : String)
    (equal : hash left = hash right) : left = right := h equal

/-- For a fixed source and timestamp, equality of hashes implies equal
    canonical payloads if the hash is injective on these inputs. This is an
    explicit collision-freedom assumption, not a property proved of SHA-256. -/
theorem dedupe_key_deterministic_and_injective_on_canonical_payloads
    (hash : String → String) (h : Function.Injective hash) (timestamp : Int)
    (left right : String)
    (equal : hash (dedupePreimage timestamp left) = hash (dedupePreimage timestamp right)) :
    left = right := by
  have e := h equal
  simpa only [dedupePreimage, String.append_assoc, String.append_right_inj] using e

/-- The source delimiter is unambiguous only for sources without a colon.
    SHA-256 collision freedom remains an explicit hypothesis; timestamps are
    compared through their decimal representation. -/
theorem dedupe_key_components (hash : String → String) (hhash : Function.Injective hash)
    (s₁ s₂ : String) (t₁ t₂ : Int) (x y : String)
    (hs₁ : ':' ∉ s₁.toList) (hs₂ : ':' ∉ s₂.toList)
    (ht₁ : '.' ∉ (toString t₁).toList) (ht₂ : '.' ∉ (toString t₂).toList)
    (heq : dedupeKey hash s₁ t₁ x = dedupeKey hash s₂ t₂ y) :
    s₁ = s₂ ∧ toString t₁ = toString t₂ ∧ x = y := by
  have hp := separated_injective ':' s₁ s₂ _ _ hs₁ hs₂ heq
  exact ⟨hp.1, dedupe_preimage_components t₁ t₂ x y ht₁ ht₂ (hhash hp.2)⟩

/-- A JSON syntax tree retaining duplicate object keys and raw primitive
    spellings. Strings and object keys are decoded; raw number spellings are
    retained so `-0.0` and `0` remain different. Parsing is outside this model. -/
inductive CanonicalJsonTree where
  | literal (raw : String)
  | string (value : String)
  | array (values : List CanonicalJsonTree)
  | object (fields : List (String × CanonicalJsonTree))
  deriving Repr

/-- Rust sorts object members by decoded key, then by the canonical bytes of
    the value. In particular, duplicate members are retained. -/
def canonicalPairLE (a b : String × String) : Bool :=
  a.1 < b.1 || (a.1 == b.1 && a.2 ≤ b.2)

theorem canonicalPairLE_trans (a b c : String × String)
    (h : canonicalPairLE a b) (h' : canonicalPairLE b c) : canonicalPairLE a c := by
  simp only [canonicalPairLE, Bool.or_eq_true, Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq] at *
  rcases h with h | ⟨h, h2⟩ <;> rcases h' with h' | ⟨h', h2'⟩
  · left; exact Std.lt_trans h h'
  · left; simpa [h'] using h
  · left; simpa [h] using h'
  · right; exact ⟨h.trans h', Std.le_trans h2 h2'⟩

theorem canonicalPairLE_total (a b : String × String) : canonicalPairLE a b || canonicalPairLE b a := by
  simp only [canonicalPairLE, Bool.or_eq_true, Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq]
  rcases Std.lt_trichotomy a.1 b.1 with h | h | h
  · exact Or.inl (Or.inl h)
  · rcases (Std.le_total : a.2 ≤ b.2 ∨ b.2 ≤ a.2) with h' | h'
    · exact Or.inl (Or.inr ⟨h, h'⟩)
    · exact Or.inr (Or.inr ⟨h.symm, h'⟩)
  · exact Or.inr (Or.inl h)

def canonicalFields (fields : List (String × String)) : List (String × String) :=
  fields.mergeSort canonicalPairLE

/-- Sorting canonicalized members is idempotent and preserves every duplicate. -/
theorem canonical_fields_sorted_and_idempotent (fields : List (String × String)) :
    (canonicalFields fields).Pairwise (fun a b => canonicalPairLE a b = true) ∧
    canonicalFields (canonicalFields fields) = canonicalFields fields ∧
    (canonicalFields fields).Perm fields := by
  have sorted := List.pairwise_mergeSort canonicalPairLE_trans canonicalPairLE_total fields
  refine ⟨sorted, ?_, List.mergeSort_perm fields canonicalPairLE⟩
  exact List.mergeSort_of_pairwise sorted

/-- Recursive structural canonicalization. `quote` represents JSON string
    serialization; callers must supply the Rust-compatible encoder. -/
def canonicalJsonTree (quote : String → String) : CanonicalJsonTree → String
  | .literal raw => raw
  | .string value => quote value
  | .array values => "[" ++ String.intercalate "," (values.map (canonicalJsonTree quote)) ++ "]"
  | .object fields =>
      let encoded := fields.map (fun p => (p.1, canonicalJsonTree quote p.2))
      let sorted := canonicalFields encoded
      "{" ++ String.intercalate "," (sorted.map (fun p => quote p.1 ++ ":" ++ p.2)) ++ "}"
termination_by value => sizeOf value
decreasing_by
  all_goals simp_wf
  all_goals have h := List.sizeOf_lt_of_mem ‹_ ∈ _›
  all_goals first | omega | (cases p <;> simp_all <;> omega)

/-- `WebhookyError::is_terminal` classifies only the server policy close as terminal.
    `kind` names a public error variant; payload strings do not affect the result. -/
def isTerminal (kind : String) : Bool := kind == "streamClosedByServer"

theorem policy_close_is_terminal : isTerminal "streamClosedByServer" = true := by decide

/-- The frame length and control-frame checks in Webhooky's reader. Header
    validity and complete input are checked independently before returning data. -/
def readFrameAllowed (length : Nat) (fin : Bool) (opcode : Nat) : Bool :=
  decide (length ≤ 8388608) && (decide (opcode < 8) || (fin && decide (length ≤ 125)))

/-- The writer is used for control frames and rejects payloads above 125 bytes. -/
def writeFrameAllowed (length : Nat) : Bool := decide (length ≤ 125)

theorem frame_size_bounded (length : Nat) (fin : Bool) (opcode : Nat)
    (h : readFrameAllowed length fin opcode = true) : length ≤ 8388608 := by
  simp [readFrameAllowed] at h
  exact h.1

theorem stream_terminal_close_never_reconnects :
    NokoSpec.Plugins.SocialWebApple.WebhookySecurity.streamNextAction
      .policyRevoked1008 true = .stopTerminal :=
  NokoSpec.Plugins.SocialWebApple.WebhookySecurity.close_1008_always_terminal.2

/-- The established replay-store result also applies to the messaging slice. -/
theorem replay_within_window_rejected
    (macFn : String → String → String) (bodyHash : String → String)
    (retentionSecs : Int)
    (inp inp' : NokoSpec.Plugins.SocialWebApple.WebhookySecurity.HmacVerificationInput)
    (store store' : NokoSpec.Plugins.SocialWebApple.WebhookySecurity.ReplayStore)
    (sourceId : String)
    (hs : NokoSpec.Plugins.SocialWebApple.WebhookySecurity.verifyAndRecordWorkflow macFn bodyHash retentionSecs inp store sourceId = .ok store')
    (hp : inp'.profile = inp.profile) (hm : inp'.msg = inp.msg)
    (ht : inp'.now ≤ inp.now + retentionSecs)
    (hv : NokoSpec.Plugins.SocialWebApple.WebhookySecurity.verifyHmacRequest macFn inp' = .ok ())
    (hr : retentionSecs ≥ 2 * inp'.maxSkew) :
    NokoSpec.Plugins.SocialWebApple.WebhookySecurity.verifyAndRecordWorkflow macFn bodyHash retentionSecs inp' store' sourceId = .error .replayDetected :=
  (NokoSpec.Plugins.SocialWebApple.WebhookySecurity.workflow_verify_rejects_repeat_within_window
    macFn bodyHash retentionSecs inp inp' store store' sourceId hs hp hm ht hv hr).1

end NokoSpec.Plugins.Messaging.Webhooky
