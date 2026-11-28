import NokoSpec.Common.AssocMap
import NokoSpec.Common.ListLemmas

namespace NokoSpec.Protocol.AcpWire

open NokoSpec.Common.AssocMap

inductive Dialect where | acp | codexAppServer deriving DecidableEq, Repr
inductive RequestId where | int (n : Int) | str (s : String) deriving DecidableEq, Repr
inductive ErrorCode where
  | parseError | invalidRequest | methodNotFound | invalidParams | internalError
  | authRequired | resourceNotFound | unsupportedVersion | requestCancelled
  deriving DecidableEq, Repr

def ErrorCode.value : ErrorCode → Int
  | .parseError => -32700 | .invalidRequest => -32600 | .methodNotFound => -32601
  | .invalidParams => -32602 | .internalError => -32603 | .authRequired => -32000
  | .resourceNotFound => -32002 | .unsupportedVersion => -32022 | .requestCancelled => -32800

inductive Patch (α : Type) where | unchanged | clear | set (value : α) deriving Repr

def applyPatch (old : Option α) : Patch α → Option α
  | .unchanged => old | .clear => none | .set v => some v

def applyMetadata (old : Map String α) : Patch (Map String (Option α)) → Map String α
  | .unchanged => old
  | .clear => []
  | .set changes => changes.foldl (fun m (k, v) => match v with
      | none => erase k m
      | some x => insert k x m) old

inductive JsonValue where
  | null | boolean (value : Bool) | number (representation : String) | string (value : String)
  | array (values : List JsonValue) | object (fields : List (String × JsonValue))
  deriving Repr

inductive Params where
  | object (fields : List (String × JsonValue)) | array (values : List JsonValue)
  deriving Repr
inductive Field (α : Type) where
  | absent | null | invalid | valid (value : α)
  deriving Repr
structure ErrorObject where
  code : Int
  message : String
  data : Option JsonValue := none
  deriving Repr

structure ObjectFields where
  jsonrpc : Option String := none
  method : Field String := .absent
  params : Field Params := .absent
  id : Field RequestId := .absent
  error : Field ErrorObject := .absent
  result : Option JsonValue := none
  deriving Repr
inductive RawJson where
  | syntaxError | array | scalar | object (fields : ObjectFields)
  deriving Repr
inductive ResponseOutcome where
  | result (value : Option JsonValue) | error (value : ErrorObject) | malformedError
  deriving Repr
def ResponseOutcome.errorCode : ResponseOutcome → Option Int
  | .malformedError => some (-32603)
  | _ => none

inductive WireMessage where
  | request (id : RequestId) (method : String) (params : Params)
  | notification (method : String) (params : Params)
  | response (id : RequestId) (outcome : ResponseOutcome)
  deriving Repr
inductive ParseOutcome where
  | ok (message : WireMessage) | dropUnaddressedError | replyError (id : Option RequestId) (code : Int)
  deriving Repr

def validId : Field RequestId → Option RequestId
  | .valid id => some id | _ => none

def responseOutcome (o : ObjectFields) : ResponseOutcome :=
  match o.error with
  | .valid error => .error error
  | .invalid => .malformedError
  | _ => .result o.result

def hasError : Field ErrorObject → Bool
  | .valid _ | .invalid => true
  | _ => false

def parseObject (o : ObjectFields) : ParseOutcome :=
  match o.method with
  | .absent =>
    match o.id with
    | .valid id => .ok (.response id (responseOutcome o))
    | _ => if hasError o.error then .dropUnaddressedError else .replyError none (-32600)
  | .valid method =>
    match o.params with
    | .invalid => .replyError (validId o.id) (-32600)
    | params =>
      let normalized := match params with
        | .valid p => p
        | _ => Params.object []
      match o.id with
      | .absent => .ok (.notification method normalized)
      | .valid id => .ok (.request id method normalized)
      | _ => .replyError none (-32600)
  | _ => .replyError none (-32600)

def parseMessage (d : Dialect) : RawJson → ParseOutcome
  | .syntaxError => .replyError none (-32700)
  | .array | .scalar => .replyError none (-32600)
  | .object o => if d = .acp ∧ o.jsonrpc ≠ some "2.0" then .replyError none (-32600)
      else parseObject o

def encodeMessage (d : Dialect) (msg : WireMessage) : RawJson :=
  let version := if d = .acp then some "2.0" else none
  .object (match msg with
    | .request id method params => { jsonrpc := version, method := .valid method, params := .valid params, id := .valid id }
    | .notification method params => { jsonrpc := version, method := .valid method, params := .valid params }
    | .response id outcome => match outcome with
      | .result value => { jsonrpc := version, id := .valid id, result := value }
      | .error value => { jsonrpc := version, id := .valid id, error := .valid value }
      | .malformedError => { jsonrpc := version, id := .valid id, error := .invalid })

theorem id_namespace_disjoint (n : Int) (s : String) : RequestId.int n ≠ RequestId.str s := by intro h; cases h
theorem batch_rejected (d : Dialect) : parseMessage d .array = .replyError none (-32600) := rfl
theorem strict_version_required (o : ObjectFields) (h : o.jsonrpc ≠ some "2.0") :
    parseMessage .acp (.object o) = .replyError none (-32600) := by simp [parseMessage, h]
theorem null_id_request_not_notification (d : Dialect) (o : ObjectFields)
    (hm : o.method = .valid method) (hi : o.id = .null) :
    parseMessage d (.object o) = .replyError none (-32600) := by
  cases d <;> cases hp : o.params <;> simp [parseMessage, parseObject, hm, hi, hp, validId] <;>
    split <;> simp_all [parseObject, validId]
theorem unaddressed_error_dropped (d : Dialect) (o : ObjectFields)
    (hv : d = .acp → o.jsonrpc = some "2.0") (hm : o.method = .absent)
    (hi : o.id = .absent ∨ o.id = .null) (he : hasError o.error = true) :
    parseMessage d (.object o) = .dropUnaddressedError := by
  rcases hi with hi | hi <;> cases d <;> simp_all [parseMessage, parseObject]
theorem params_error_preserves_valid_id (d : Dialect) (o : ObjectFields) (id : RequestId)
    (hv : d = .acp → o.jsonrpc = some "2.0") (hm : o.method = .valid method)
    (hi : o.id = .valid id) (hp : o.params = .invalid) :
    parseMessage d (.object o) = .replyError (some id) (-32600) := by
  cases d <;> simp_all [parseMessage, parseObject, validId]
theorem encode_parse_roundtrip (d : Dialect) (msg : WireMessage) :
    parseMessage d (encodeMessage d msg) = .ok msg := by
  cases d <;> cases msg <;> simp [encodeMessage, parseMessage, parseObject, responseOutcome]
  all_goals rename_i outcome
  all_goals cases outcome <;> rfl
theorem patch_apply_laws (old : Option α) (v : α) :
    applyPatch old .unchanged = old ∧ applyPatch old .clear = none ∧ applyPatch old (.set v) = some v := by simp [applyPatch]
theorem metadata_patch_delete_frame (m : Map String α) (key other : String) (h : other ≠ key) :
    lookup key (applyMetadata m (.set [(key, none)])) = none ∧
    lookup other (applyMetadata m (.set [(key, none)])) = lookup other m := by
  simp [applyMetadata, lookup_erase_same, lookup_erase_other key other m h]

structure LineFrameState where
  maxFrameBytes : Nat
  buf : List UInt8
  deriving Repr

def frameValid (limit : Nat) (frame : List UInt8) : Bool :=
  !frame.isEmpty && frame.all (· != 10) && (frame.length ≤ limit)

def splitLines (limit : Nat) : List UInt8 → List UInt8 → List (List UInt8) → Except Unit (List (List UInt8) × List UInt8)
  | [], buf, frames => .ok (frames.reverse, buf.reverse)
  | b :: bs, buf, frames =>
    if b == 10 then splitLines limit bs [] (if buf.isEmpty then frames else buf.reverse :: frames)
    else if buf.length < limit then splitLines limit bs (b :: buf) frames
    else .error ()

def feed (st : LineFrameState) (bytes : List UInt8) : Except Unit (List (List UInt8) × LineFrameState) :=
  if st.buf.length > st.maxFrameBytes then .error () else
  match splitLines st.maxFrameBytes bytes st.buf.reverse [] with
  | .error e => .error e
  | .ok (frames, buf) =>
    if frames.all (frameValid st.maxFrameBytes) && (buf.isEmpty || frameValid st.maxFrameBytes buf) then
      .ok (frames, { st with buf := buf })
    else .error ()

def flush (st : LineFrameState) : Except Unit (List (List UInt8)) :=
  if st.buf.isEmpty then .ok []
  else if frameValid st.maxFrameBytes st.buf then .ok [st.buf] else .error ()

theorem feed_frame_valid (st : LineFrameState) (bytes : List UInt8)
    (frames : List (List UInt8)) (next : LineFrameState)
    (h : feed st bytes = .ok (frames, next)) (frame : List UInt8) (mem : frame ∈ frames) :
    frameValid st.maxFrameBytes frame = true := by
  simp only [feed] at h
  split at h
  next => contradiction
  next =>
    split at h
    next => contradiction
    next fs buf heq =>
      split at h
      next valid =>
        cases h
        simp only [Bool.and_eq_true] at valid
        exact (List.all_eq_true.mp valid.1) frame mem
      next => contradiction

theorem line_frame_no_empty_no_lf (st : LineFrameState) (bytes : List UInt8)
    (frames : List (List UInt8)) (next : LineFrameState)
    (h : feed st bytes = .ok (frames, next)) (frame : List UInt8) (mem : frame ∈ frames) :
    frame.isEmpty = false ∧ frame.all (· != 10) = true := by
  have hf := feed_frame_valid st bytes frames next h frame mem
  simp only [frameValid, Bool.and_eq_true] at hf
  constructor
  · cases he : frame.isEmpty <;> simp_all
  · exact hf.1.2

theorem line_frame_bound (st : LineFrameState) (bytes : List UInt8)
    (frames : List (List UInt8)) (next : LineFrameState)
    (h : feed st bytes = .ok (frames, next)) (frame : List UInt8) (mem : frame ∈ frames) :
    frame.length ≤ st.maxFrameBytes := by
  have hf := feed_frame_valid st bytes frames next h frame mem
  simp only [frameValid, Bool.and_eq_true, decide_eq_true_eq] at hf
  exact hf.2

theorem flush_frame_valid (st : LineFrameState) (frames : List (List UInt8))
    (h : flush st = .ok frames) (frame : List UInt8) (mem : frame ∈ frames) :
    frameValid st.maxFrameBytes frame = true := by
  simp only [flush] at h
  split at h
  next => cases h; simp at mem
  next =>
    split at h
    next hv => cases h; simp only [List.mem_singleton] at mem; subst frame; exact hv
    next => contradiction

theorem flush_frame_no_empty_no_lf_and_bound (st : LineFrameState) (frames : List (List UInt8))
    (h : flush st = .ok frames) (frame : List UInt8) (mem : frame ∈ frames) :
    frame.isEmpty = false ∧ frame.all (· != 10) = true ∧ frame.length ≤ st.maxFrameBytes := by
  have hf := flush_frame_valid st frames h frame mem
  simp only [frameValid, Bool.and_eq_true, decide_eq_true_eq] at hf
  constructor
  · cases he : frame.isEmpty <;> simp_all
  · exact ⟨hf.1.2, hf.2⟩

end NokoSpec.Protocol.AcpWire
