import Lean
import Std.Data.TreeMap.Raw.Lemmas

namespace NokoSpec.Plugins.Pdf.ReadCli

/-- Request cap constants from the CLI, in bytes. -/
def requestOverhead : Nat := 1024 * 1024
def maxWorkflowRequestBytes : Nat := 2^30 + requestOverhead
def maxWorkerRequestBytes : Nat := ((128 * 1024 * 1024 + 2) / 3) * 4 * 64 + requestOverhead

/-- Applying the outer cap is equivalent to saturating u64 arithmetic here,
    since each absolute cap is below u64::MAX. -/
def workflowRequestCap (maxInputBytes : Nat) : Nat :=
  min (maxInputBytes + requestOverhead) maxWorkflowRequestBytes

def workerRequestCap (maxInputBytes maxMergeInputs : Nat) : Nat :=
  min (((maxInputBytes + 2) / 3) * 4 * maxMergeInputs + requestOverhead)
    maxWorkerRequestBytes

theorem request_caps_bounded_and_monotone_in_limits
    (input input' merges merges' : Nat) (hi : input ≤ input') (hm : merges ≤ merges') :
    workflowRequestCap input ≤ maxWorkflowRequestBytes ∧
    workerRequestCap input merges ≤ maxWorkerRequestBytes ∧
    workflowRequestCap input ≤ workflowRequestCap input' ∧
    workerRequestCap input merges ≤ workerRequestCap input' merges' := by
  refine ⟨Nat.min_le_right _ _, Nat.min_le_right _ _, ?_, ?_⟩
  · unfold workflowRequestCap
    omega
  · have hd : (input + 2) / 3 ≤ (input' + 2) / 3 :=
      Nat.div_le_div_right (Nat.add_le_add_right hi _)
    have hp := Nat.mul_le_mul (Nat.mul_le_mul_right 4 hd) hm
    unfold workerRequestCap
    omega

/-- The workflow parser checks these spellings exactly; it does not case-fold. -/
def forbiddenOverrideKey (key : String) : Bool :=
  key == "binaryPath" || key == "workerPath" || key == "worker" ||
    key == "NOKO_PLUGIN_ID" || key == "pdfBin"

/-- A relative path is walked component by component beneath the root. The
    symlink list represents names discovered during the filesystem walk. -/
structure OutputPath where
  absolute : Bool
  components : List String
  symlinks : List String
  deriving Repr

def safeComponent (component : String) : Bool :=
  !component.isEmpty && component != "." && component != ".." &&
    !component.toList.contains '\x00' && !component.toList.contains '/'

def rootLeafAccepted (path : OutputPath) : Bool :=
  !path.absolute && !path.components.isEmpty &&
    path.components.all safeComponent &&
    path.components.dropLast.all (fun component => !path.symlinks.contains component)

def outputContained (path : OutputPath) : Prop :=
  path.absolute = false ∧ path.components ≠ [] ∧
    (∀ component ∈ path.components, safeComponent component = true) ∧
    ∀ component ∈ path.components.dropLast, component ∉ path.symlinks

theorem join_dir_contained (path : OutputPath)
    (h : rootLeafAccepted path = true) : outputContained path := by
  unfold rootLeafAccepted at h
  simp only [Bool.and_eq_true, List.all_eq_true] at h
  refine ⟨by simpa using h.1.1.1, ?_, h.1.2, ?_⟩
  · intro empty
    rw [empty] at h
    simp at h
  · intro component member
    simpa using h.2 component member

/-- Recursively inspect object keys and arrays. Fuel is the serialized size,
    which is at least the nesting depth of any JSON value. -/
def forbiddenJson : Nat → Lean.Json → Bool
  | 0, _ => false
  | fuel + 1, .obj fields => fields.toList.any (fun (key, value) =>
      forbiddenOverrideKey key || forbiddenJson fuel value)
  | fuel + 1, .arr values => values.toList.any (forbiddenJson fuel)
  | _, _ => false

def containsForbidden (value : Lean.Json) : Bool :=
  forbiddenJson (value.compress.length + 1) value

/-- Presence flags distinguish missing members from explicit JSON null. -/
structure WorkflowRequest where
  version : Lean.Json
  env : Lean.Json
  versionPresent : Bool
  envPresent : Bool
  config : Lean.Json
  inputs : Lean.Json
  variables : Lean.Json
  topConfig : Lean.Json
  topInputs : Lean.Json
  topVariables : Lean.Json
  role : String

def readerWriteOperation (op : String) : Bool :=
  ["merge", "split", "extract-pages", "delete-pages", "reorder", "rotate",
   "set-metadata", "clear-metadata", "optimize", "encrypt", "decrypt"].contains op

def parseWorkflowRequest (request : WorkflowRequest) : Bool := Id.run do
  let versionOk := !request.versionPresent || request.version == .str "1"
  let envOk := !request.envPresent || match request.env with
    | .obj fields => fields.toList.isEmpty
    | _ => false
  let inPlace := match request.inputs.getObjVal? "inPlace" with
    | .ok (.bool b) => b
    | _ => false
  let operation := match request.inputs.getObjVal? "operation" with
    | .ok (.str op) => op
    | _ => ""
  return versionOk && envOk && !containsForbidden request.config &&
    !containsForbidden request.inputs && !containsForbidden request.variables &&
    !containsForbidden request.topConfig && !containsForbidden request.topInputs &&
    !containsForbidden request.topVariables && !inPlace && !operation.isEmpty &&
    !(request.role == "reader" && readerWriteOperation operation)

theorem forbidden_override_keys_rejected (request : WorkflowRequest)
    (forbidden : containsForbidden request.config = true ∨
      containsForbidden request.inputs = true ∨ containsForbidden request.variables = true ∨
      containsForbidden request.topConfig = true ∨ containsForbidden request.topInputs = true ∨
      containsForbidden request.topVariables = true) :
    parseWorkflowRequest request = false := by
  rcases forbidden with h | h | h | h | h | h <;>
    simp [parseWorkflowRequest, h]

theorem plugin_mode_never_in_place (request : WorkflowRequest)
    (inPlace : request.inputs.getObjVal? "inPlace" = .ok (.bool true)) :
    parseWorkflowRequest request = false := by
  simp [parseWorkflowRequest, inPlace]

/-- Path checks are performed after parsing, during output resolution. -/
theorem plugin_mode_outputs_contained (request : WorkflowRequest) (path : OutputPath)
    (_parsed : parseWorkflowRequest request = true)
    (resolved : rootLeafAccepted path = true) : outputContained path :=
  join_dir_contained path resolved

/-- Password keys are matched after case folding and removing separators. -/
def passwordKey (key : String) : Bool :=
  decide ("password".toList <:+: key.toLower.toList.filter (fun c => c != '_' && c != '-'))

/-- Walk nested objects and arrays, dropping the same keys as the CLI hook.
    Exhausted fuel returns null, so no unvisited subtree can expose a password. -/
private def redactPasswordsFuel : Nat → Lean.Json → Lean.Json
  | 0, _ => .null
  | fuel + 1, .obj fields => Lean.Json.mkObj <|
      (fields.toList.filter (fun field => !passwordKey field.1)).map
        (fun (key, value) => (key, redactPasswordsFuel fuel value))
  | fuel + 1, .arr values => .arr (values.map (redactPasswordsFuel fuel))
  | _, value => value

def redactPasswords (value : Lean.Json) : Lean.Json :=
  redactPasswordsFuel (value.compress.length + 1) value

/-- Object construction cannot introduce a key absent from its input fields. -/
theorem mkObj_key_from_fields (fields : List (String × Lean.Json)) (key : String)
    (value : Lean.Json) (h : (key, value) ∈ (Std.TreeMap.Raw.ofList fields).toList) :
    key ∈ fields.map Prod.fst := by
  have wf : (Std.TreeMap.Raw.ofList fields).WF := Std.TreeMap.Raw.WF.ofList
  have found := (Std.TreeMap.Raw.mem_toList_iff_getElem?_eq_some wf).mp h
  have mem : key ∈ Std.TreeMap.Raw.ofList fields :=
    (Std.TreeMap.Raw.mem_iff_isSome_getElem? wf).mpr (by simp [found])
  have present := (Std.TreeMap.Raw.mem_ofList).mp mem
  simpa using present

/-- Every object-level key retained by the recursive redactor is non-secret. -/
theorem redaction_filter_rejects_password_keys (fields : List (String × Lean.Json))
    (field : String × Lean.Json)
    (h : field ∈ fields.filter (fun pair => !passwordKey pair.1)) :
    passwordKey field.1 = false := by
  simp only [List.mem_filter] at h
  simpa using h.2

/-- The object rebuilt by the redactor contains no forbidden immediate keys. -/
theorem redacted_object_keys_safe (fuel : Nat) (fields : List (String × Lean.Json))
    (key : String) (value : Lean.Json)
    (h : (key, value) ∈ (Std.TreeMap.Raw.ofList
      ((fields.filter (fun field => !passwordKey field.1)).map
        (fun (k, v) => (k, redactPasswordsFuel fuel v)))).toList) :
    passwordKey key = false := by
  have hk := mkObj_key_from_fields _ key value h
  simp only [List.mem_map] at hk
  obtain ⟨⟨k, v⟩, hm, he⟩ := hk
  simp only at he
  subst k
  obtain ⟨⟨k, v⟩, hf, he⟩ := hm
  simp only [Prod.mk.injEq] at he
  rcases he with ⟨rfl, _⟩
  exact redaction_filter_rejects_password_keys fields (k, v) hf

def redactAddonKeys (keys : List String) : List String :=
  keys.filter (fun key => !passwordKey key)

theorem passwords_never_in_envelope (keys : List String) (key : String)
    (h : key ∈ redactAddonKeys keys) : passwordKey key = false := by
  simp [redactAddonKeys] at h
  exact h.2

/-- The report caps inserted findings at 256. A cycle can only be guaranteed
    visible when it is encountered before the report reaches that cap. -/
def capFindings (findings : List String) : List String := findings.take 256

theorem validation_findings_capped (findings : List String) :
    (capFindings findings).length ≤ 256 := by
  simp only [capFindings, List.length_take]
  exact Nat.min_le_left _ _

theorem validation_reports_cycle (before after : List String)
    (h : before.length < 256) :
    "pageTreeCycle" ∈ capFindings (before ++ "pageTreeCycle" :: after) := by
  simp only [capFindings, List.mem_take_iff_getElem]
  refine ⟨before.length, ?_, ?_⟩
  · simp only [List.length_append, List.length_cons]
    omega
  · simp

/-- Projection for a restricted graph fixture family: a chain of Pages nodes,
    repeated references to one Page, or a back edge. The adapter rejects mixed
    families so each branch describes the graph actually built. -/
def validateStructure (depth repeats : Nat) (cycle : Bool) : Nat × Bool × Bool :=
  if depth > 64 then (1, false, true)
  else if cycle then (1, true, false)
  else if repeats > 0 then (min (repeats + 1) 256, true, false)
  else (0, false, false)

theorem validate_structure_findings_capped (depth repeats : Nat) (cycle : Bool) :
    (validateStructure depth repeats cycle).1 ≤ 256 := by
  unfold validateStructure
  split <;> simp_all
  split <;> simp_all
  split <;> simp_all
  exact Nat.min_le_right _ _

set_option maxRecDepth 4096 in
/-- The adapter admits separate hostile depth and repeated-page fixtures. -/
theorem hostile_fixture_limits :
    130 > 64 ∧ (validateStructure 130 0 false).2.2 = true ∧
    301 > 256 ∧ (validateStructure 0 300 false).1 = 256 ∧
    (capFindings (List.replicate 300 "finding")).length = 256 := by
  decide

/-- Abstract publication outcome: if rollback itself fails, the observable
    filesystem may retain a partial publication, as reported by `write_many`. -/
def writeManyOutcome (before published remaining : List String)
    (publicationSucceeded rollbackSucceeded : Bool) : List String :=
  if publicationSucceeded then published
  else if rollbackSucceeded then before else remaining

theorem write_many_all_or_nothing (before published remaining : List String)
    (publicationSucceeded rollbackSucceeded : Bool)
    (h : publicationSucceeded = true ∨ rollbackSucceeded = true) :
    writeManyOutcome before published remaining publicationSucceeded rollbackSucceeded = before ∨
      writeManyOutcome before published remaining publicationSucceeded rollbackSucceeded = published := by
  cases publicationSucceeded <;> cases rollbackSucceeded <;>
    simp_all [writeManyOutcome]

/-- RFC 4648 alphabet used by the worker's padded base64 codec. -/
private def workerAlphabet : List Char :=
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".toList

private def workerDigit (n : Nat) : Char := workerAlphabet[n % 64]?.getD 'A'

private def workerEncodeChars : List Nat → List Char
  | [] => []
  | [a] => [workerDigit (a / 4), workerDigit ((a % 4) * 16), '=', '=']
  | [a, b] => [workerDigit (a / 4), workerDigit ((a % 4) * 16 + b / 16),
      workerDigit ((b % 16) * 4), '=']
  | a :: b :: c :: rest =>
      workerDigit (a / 4) :: workerDigit ((a % 4) * 16 + b / 16) ::
      workerDigit ((b % 16) * 4 + c / 64) :: workerDigit (c % 64) ::
      workerEncodeChars rest

def workerEncode (bytes : List Nat) : String := String.ofList (workerEncodeChars bytes)

private def workerValue (c : Char) : Option Nat :=
  let n := workerAlphabet.idxOf c
  if n < 64 then some n else none

private def workerDecodeChars : List Char → Option (List Nat)
  | [] => some []
  | a :: b :: c :: d :: rest => do
      let x ← workerValue a
      let y ← workerValue b
      if c == '=' then
        if d == '=' && y % 16 == 0 && rest.isEmpty then
          some [x * 4 + y / 16]
        else none
      else do
        let z ← workerValue c
        if d == '=' then
          if z % 4 == 0 && rest.isEmpty then
            some [x * 4 + y / 16, (y % 16) * 16 + z / 4]
          else none
        else do
          let w ← workerValue d
          let tail ← workerDecodeChars rest
          some ((x * 4 + y / 16) :: ((y % 16) * 16 + z / 4) ::
            ((z % 4) * 64 + w) :: tail)
  | _ => none

def workerDecode (encoded : String) : Option (List Nat) :=
  workerDecodeChars encoded.toList

set_option maxRecDepth 10000 in
set_option maxHeartbeats 1000000 in
private theorem value_digit (n : Nat) : workerValue (workerDigit n) = some (n % 64) := by
  have table : ∀ k : Fin 64, workerValue (workerDigit k.val) = some k.val := by decide
  have h := table ⟨n % 64, Nat.mod_lt _ (by decide)⟩
  simpa [workerDigit] using h

/-- Alphabet lookup only returns an index in range, and that index recovers
    the original character. -/
private theorem digit_of_value (c : Char) (n : Nat) (h : workerValue c = some n) :
    n < 64 ∧ workerDigit n = c := by
  simp only [workerValue] at h
  split at h
  next bound =>
    simp only [Option.some.injEq] at h
    subst n
    refine ⟨bound, ?_⟩
    have length : workerAlphabet.length = 64 := by decide
    have index : workerAlphabet.idxOf c < workerAlphabet.length := by omega
    simp [workerDigit, Nat.mod_eq_of_lt bound, List.getElem?_eq_getElem index]
  next => simp at h

/-- Decoding four alphabet indices produces bytes and recovers each index
    when those bytes are encoded again. -/
theorem worker_quad_arithmetic (x y z w : Nat)
    (hx : x < 64) (hy : y < 64) (hz : z < 64) (hw : w < 64) :
    let a := x * 4 + y / 16
    let b := (y % 16) * 16 + z / 4
    let c := (z % 4) * 64 + w
    a < 256 ∧ b < 256 ∧ c < 256 ∧
      a / 4 = x ∧ (a % 4) * 16 + b / 16 = y ∧
      (b % 16) * 4 + c / 64 = z ∧ c % 64 = w := by
  dsimp
  omega

/-- Zero padding bits make the final one- and two-byte chunks canonical. -/
theorem worker_padded_arithmetic (x y z : Nat)
    (hx : x < 64) (hy : y < 64) (hz : z < 64) :
    (y % 16 = 0 →
      let a := x * 4 + y / 16
      a < 256 ∧ a / 4 = x ∧ (a % 4) * 16 = y) ∧
    (z % 4 = 0 →
      let a := x * 4 + y / 16
      let b := (y % 16) * 16 + z / 4
      a < 256 ∧ b < 256 ∧ a / 4 = x ∧
        (a % 4) * 16 + b / 16 = y ∧ (b % 16) * 4 = z) := by
  dsimp
  constructor <;> intro h <;> omega
set_option maxRecDepth 10000 in
set_option maxHeartbeats 1000000 in
private theorem digit_not_pad (n : Nat) : workerDigit n ≠ '=' := by
  have table : ∀ k : Fin 64, workerDigit k.val ≠ '=' := by decide
  have h := table ⟨n % 64, Nat.mod_lt _ (by decide)⟩
  simpa [workerDigit] using h

private theorem chunks_roundtrip (bs : List Nat) (hb : ∀ b ∈ bs, b < 256) :
    workerDecodeChars (workerEncodeChars bs) = some bs := by
  induction bs using workerEncodeChars.induct with
  | case1 => rfl
  | case2 a =>
    have ha : a < 256 := hb a (by simp)
    simp [workerEncodeChars, workerDecodeChars, value_digit]
    omega
  | case3 a b =>
    have ha : a < 256 := hb a (by simp)
    have hb' : b < 256 := hb b (by simp)
    simp [workerEncodeChars, workerDecodeChars, value_digit, digit_not_pad]
    omega
  | case4 a b c rest ih =>
    have ha : a < 256 := hb a (by simp)
    have hb' : b < 256 := hb b (by simp)
    have hc : c < 256 := hb c (by simp)
    have hr : ∀ b ∈ rest, b < 256 := by intro b h; exact hb b (by simp [h])
    simp [workerEncodeChars, workerDecodeChars, value_digit, digit_not_pad, ih hr]
    omega

theorem worker_codec_roundtrip (bytes : List Nat) (hb : ∀ b ∈ bytes, b < 256) :
    workerDecode (workerEncode bytes) = some bytes := by
  simp [workerDecode, workerEncode, chunks_roundtrip bytes hb]

/-- Representative malformed frames reject invalid length, alphabet, and pad bits. -/
theorem worker_rejects_noncanonical_examples :
    workerDecode "T" = none ∧ workerDecode "T?==" = none ∧
      workerDecode "TR==" = none ∧ workerDecode "TWF=" = none := by
  decide

def workerErrorKind (name : String) : Option String :=
  if name ∈ (["usage", "policyDenied", "tierDenied", "outputExists", "pathEscape",
      "invalidPdf", "unsupported", "limitExceeded", "timeout", "passwordRequired",
      "wrongPassword", "io", "libraryPanic", "workerFailed", "internal"] : List String)
  then some name else none

theorem worker_decode_rejects_invalid_leading_character (a b c d : Char) (rest : List Char)
    (invalid : workerValue a = none) :
    workerDecode (String.ofList (a :: b :: c :: d :: rest)) = none := by
  simp [workerDecode, workerDecodeChars, invalid]

/-- The second alphabet position is mandatory even for padded chunks. -/
theorem worker_decode_rejects_invalid_second_character (a b c d : Char) (rest : List Char)
    (invalid : workerValue b = none) :
    workerDecode (String.ofList (a :: b :: c :: d :: rest)) = none := by
  simp [workerDecode, workerDecodeChars, invalid, Option.bind_eq_bind]

/-- A non-padding third character must belong to the worker alphabet. -/
theorem worker_decode_rejects_invalid_third_character (a b c d : Char) (rest : List Char)
    (notpad : c ≠ '=') (invalid : workerValue c = none) :
    workerDecode (String.ofList (a :: b :: c :: d :: rest)) = none := by
  simp [workerDecode, workerDecodeChars, notpad, invalid, Option.bind_eq_bind]

theorem worker_decode_rejects_nonzero_single_byte_pad_bits (a b : Char) (rest : List Char) (x y : Nat)
    (ha : workerValue a = some x) (hb : workerValue b = some y)
    (bad : y % 16 ≠ 0) :
    workerDecode (String.ofList (a :: b :: '=' :: '=' :: rest)) = none := by
  simp [workerDecode, workerDecodeChars, ha, hb, bad]

theorem worker_decode_rejects_nonzero_two_byte_pad_bits (a b c : Char) (rest : List Char) (x y z : Nat)
    (ha : workerValue a = some x) (hb : workerValue b = some y)
    (hc : workerValue c = some z) (notpad : c ≠ '=') (bad : z % 4 ≠ 0) :
    workerDecode (String.ofList (a :: b :: c :: '=' :: rest)) = none := by
  simp [workerDecode, workerDecodeChars, ha, hb, hc, notpad, bad]

end NokoSpec.Plugins.Pdf.ReadCli
