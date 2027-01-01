import WrikeDocument

/-!
For the concrete saved-read upstream U, every D U v s r and scalar codec e
satisfy the following at the return from reader.direct, with successful
document concatenation and storage:

* AtomsOK e r gives bytes b with buildVars U e r = some b and
  varImage e r = some b, and 0 < b.length ≤ 65536. The document witness
  from generatedDocumentImage uses the same request and s.fields.
* CallsFail e r gives buildVars U e r = none and varImage e r = none.
* An invalid direct guard gives buildVars U e r = none even outside D.

The scalar codec records whole results of individual marshal calls. The
theorems concern framing, not the spelling or success of core json.marshal.
-/

namespace WrikeVariables

open WrikeDocument

inductive Kind where
  | invalid | account | folder | project | space | task | attachment | group
  deriving DecidableEq, BEq

inductive Operand where
  | tenant | folder | project | space | task | id | pageSize | cursor | destination | sinkGrant
  deriving DecidableEq

structure Options where
  seen : Operand → Bool
  value : Operand → Bytes

-- This is the zero-filter request projection. Public req.valid has additional
-- checks for nonzero filters, which are outside the saved-read constructor.
structure R where
  kind : Kind
  id : Bytes
  size : Int
  cursor : Bytes
  destination : Bytes

structure Inputs (V : Type) where
  -- Version/account, containment scan, remaining CLI parsing and options.
  selectRest : View V → Option (Parsed Options)
  parseUInt10 : Bytes → Option UInt64
  utf8Valid : Bytes → Bool

private def listing : ReadOp → Bool
  | .tasksList | .foldersList | .attachmentsList => true
  | _ => false

private def validTarget : ReadOp → Kind → Bool
  | .tasksList, .folder => true
  | .tasksList, .project => true
  | .tasksList, .space => true
  | .tasksList, .account => true
  | .foldersList, .folder => true
  | .foldersList, .space => true
  | .foldersList, .account => true
  | .attachmentsList, .folder => true
  | .attachmentsList, .project => true
  | .attachmentsList, .task => true
  | .attachmentsList, .account => true
  | .tasksGet, .task => true
  | .foldersGet, .folder => true
  | .attachmentsGet, .attachment => true
  | .attachmentsDownload, .attachment => true
  | _, _ => false

private def scopeOptions : List (Operand × Kind) :=
  [(.tenant, .account), (.folder, .folder), (.project, .project), (.space, .space), (.task, .task)]

private def scopeLoop (o : Options) :
    List (Operand × Kind) → Kind × Bytes → Option (Kind × Bytes)
  | [], target => some target
  | (option, kind) :: rest, target =>
    if o.seen option then
      if target.1 == .invalid then scopeLoop o rest (kind, o.value option) else none
    else scopeLoop o rest target

private def singletonKind : Option ReadOp → Kind
  | some .tasksGet => .task
  | some .foldersGet => .folder
  | some .attachmentsGet | some .attachmentsDownload => .attachment
  | _ => .invalid

private def requestRest (parseUInt10 : Bytes → Option UInt64) (s : Selection Options) :
    Option R := do
  let o := s.parsed.tail
  let target ←
    if (s.parsed.readerOp.map listing).getD false then do
      let target ← scopeLoop o scopeOptions (.invalid, [])
      if o.seen .id then none else some target
    else if scopeOptions.any (fun p => o.seen p.1) then none
    else some (singletonKind s.parsed.readerOp, o.value .id)
  let size ← if o.seen .pageSize then do
    let n ← parseUInt10 (o.value .pageSize)
    if 1 ≤ n.toNat ∧ n.toNat ≤ 1000 then some (Int.ofNat n.toNat) else none
  else some (0 : Int)
  some ⟨target.1, target.2, size, o.value .cursor, o.value .destination⟩

private def idByte (c : UInt8) : Bool :=
  decide ((97 ≤ c.toNat ∧ c.toNat ≤ 122) ∨
    (65 ≤ c.toNat ∧ c.toNat ≤ 90) ∨ (48 ≤ c.toNat ∧ c.toNat ≤ 57) ∨
    c.toNat = 45 ∨ c.toNat = 95)

private def identifier (b : Bytes) : Bool :=
  decide (b ≠ [] ∧ b.length ≤ 512) && b.all idByte

private def text (utf8Valid : Bytes → Bool) (limit : Nat) (b : Bytes) : Bool :=
  decide (b.length ≤ limit) && ((b.isEmpty || utf8Valid b) &&
    b.all (fun c => decide (32 ≤ c.toNat ∧ c.toNat ≠ 127)))

private def component (b : Bytes) : Bool :=
  decide (b ≠ [] ∧ b.length ≤ 255 ∧ b ≠ [46] ∧ b ≠ [46, 46])

-- Each component is accumulated in reverse. Only length and the two
-- sequences consisting of dots are tested, so this preserves the check.
private def components : Bytes → Bytes → Bool
  | [], part => component part
  | c :: rest, part =>
    if c == 47 then component part && components rest []
    else components rest (c :: part)

private def safePath (utf8Valid : Bytes → Bool) (b : Bytes) : Bool :=
  decide (2 ≤ b.length) && (text utf8Valid 1000 b &&
    match b with
    | [] => false
    | c :: rest => (c == 47) && components rest [])

private def paging (op : ReadOp) (t : R) : Prop :=
  if op = .tasksList then 0 ≤ t.size ∧ t.size ≤ 1000
  else t.size = 0 ∧ t.cursor = []

private instance (op : ReadOp) (t : R) : Decidable (paging op t) := by
  unfold paging
  split <;> infer_instance

private def requestValidRest (utf8Valid : Bytes → Bool) (r : Request R) : Bool :=
  match r.readerOp with
  | none => false
  | some op =>
    decide (validTarget op r.tail.kind = true ∧ identifier r.tail.id = true ∧
      (r.tail.destination ≠ [] ↔ op = .attachmentsDownload) ∧
      text utf8Valid 4096 r.tail.cursor = true ∧ paging op r.tail)

private def sinkValid (utf8Valid : Bytes → Bool) (s : Selection Options) (r : Request R) : Bool :=
  let destination := r.tail.destination
  let o := s.parsed.tail
  decide (destination ≠ [] ↔ o.seen .sinkGrant = true) &&
    (destination.isEmpty || (decide (destination = o.value .sinkGrant) && safePath utf8Valid destination))

private def allowedOperand (o : Options) (key : Operand) : Bool :=
  let b := o.value key
  if o.seen key then decide (b ≠ [] ∧ b.length ≤ 4096) else b.isEmpty

private def readOptions (op : ReadOp) (o : Options) : Bool :=
  let scopes := scopeOptions.filter (fun p => o.seen p.1)
  let keys := scopeOptions.map Prod.fst ++ [.id, .pageSize, .cursor, .destination, .sinkGrant]
  keys.all (allowedOperand o) &&
    (if listing op then
      decide (scopes.length = 1) && !o.seen .id && scopes.all (fun p => validTarget op p.2)
    else o.seen .id && scopes.isEmpty) &&
    (decide (op = .attachmentsDownload) == o.seen .destination) &&
    (o.seen .destination == o.seen .sinkGrant) &&
    (decide (op = .tasksList) || (!o.seen .pageSize && !o.seen .cursor))

def upstream (u : Inputs V) : Upstream V Options R where
  selectRest := fun v => do
    let parsed ← u.selectRest v
    if parsed.isRead then do
      let op ← parsed.readerOp
      if readOptions op parsed.tail then some parsed else none
    else some parsed
  requestRest := requestRest u.parseUInt10
  requestValidRest := requestValidRest u.utf8Valid
  sinkValid := sinkValid u.utf8Valid

structure Codec where
  str : Bytes → Option Bytes
  num : Int → Option Bytes

private def StringOK (e : Codec) (x : Bytes) : Prop :=
  ∃ b, e.str x = some b ∧ b.length ≤ 2 + 6 * x.length

private def NumberOK (e : Codec) (n : Int) : Prop :=
  ∃ b, e.num n = some b ∧ 1 ≤ b.length ∧ b.length ≤ 4

def AtomsOK (e : Codec) (r : Request R) : Prop :=
  StringOK e r.tail.id ∧
  (0 < r.tail.size → NumberOK e r.tail.size) ∧
  (r.tail.cursor ≠ [] → StringOK e r.tail.cursor) ∧
  (r.tail.destination ≠ [] → StringOK e r.tail.destination)

def CallsFail (e : Codec) (r : Request R) : Prop :=
  e.str r.tail.id = none ∨
  (0 < r.tail.size ∧ e.num r.tail.size = none) ∨
  (r.tail.cursor ≠ [] ∧ e.str r.tail.cursor = none) ∨
  (r.tail.destination ≠ [] ∧ e.str r.tail.destination = none)

-- Only fixed ASCII literals use this checked conversion. Input is already bytes.
private def literal (s : String) : Bytes :=
  s.toList.map (fun c => if c.toNat < 128 then UInt8.ofNat c.toNat else 0)

/-! Ordered reference continuation. Each instruction is one source write,
one marshal followed by its writes, or the early unknown-target return. -/

inductive Write where
  | raw (bytes : Bytes)
  | str (name : String) (value : Bytes) (comma : Bool)
  | size (value : Int)
  | abort

private def scopeKey : Kind → Option String
  | .account => some "accountId"
  | .folder => some "folderId"
  | .project => some "projectId"
  | .space => some "spaceId"
  | .task => some "taskId"
  | _ => none

private def pageWrites (t : R) : List Write :=
  if 0 < t.size ∨ t.cursor ≠ [] then
    [.raw (literal ",\"page\":{")] ++
    (if 0 < t.size then [.size t.size] else []) ++
    (if t.cursor ≠ [] then [.str "nextPageToken" t.cursor (decide (0 < t.size))] else []) ++
    [.raw (literal "}")]
  else []

private def program (op : ReadOp) (t : R) : List Write :=
  [.raw (literal "{")] ++
  (if listing op then
    match scopeKey t.kind with
    | none => [.abort]
    | some key => [.raw (literal "\"scope\":{"), .str key t.id false, .raw (literal "}")] ++
        pageWrites t
  else [.str "id" t.id false] ++
    (if t.destination ≠ [] then [.str "destination" t.destination true] else [])) ++
  [.raw (literal "}")]

private def parts (e : Codec) : Write → Option (List Bytes)
  | .raw b => some [b]
  | .str key x comma => do
    let b ← e.str x
    some ((if comma then [literal ","] else []) ++
      [literal "\"", literal key, literal "\":", b])
  | .size n => do
    let b ← e.num n
    some [literal "\"pageSize\":", b]
  | .abort => none

structure Buffer where
  data : Bytes
  failed : Bool

-- The predicate models append success after the capacity check, using the
-- contents before the individual append and its requested part.
abbrev Append := Bytes → Bytes → Bool

private def cap : Nat := 16777216

private def putPart (appendOK : Append) (b : Buffer) (p : Bytes) : Buffer :=
  if b.failed then b
  else if cap - b.data.length < p.length then {b with failed := true}
  else if appendOK b.data p then ⟨b.data ++ p, false⟩
  else {b with failed := true}

private def putParts (appendOK : Append) (b : Buffer) : List Bytes → Buffer
  | [] => b
  | p :: ps => putParts appendOK (putPart appendOK b p) ps

private def run (e : Codec) (appendOK : Append) (b : Buffer) : List Write → Option Buffer
  | [] => some b
  | w :: ws =>
    match parts e w with
    | some ps => run e appendOK (putParts appendOK b ps) ws
    | none =>
      match w with
      | .str _ _ _ => run e appendOK {b with failed := true} ws
      | _ => none

private theorem runParts (e : Codec) (appendOK : Append) (b : Buffer)
    (w : Write) (ws : List Write) (ps : List Bytes) (encoded : parts e w = some ps) :
    run e appendOK b (w :: ws) = run e appendOK (putParts appendOK b ps) ws := by
  cases w <;> simp only [run, encoded] <;> rfl

-- None encodes the early empty pair and false. Some preserves the actual
-- document and available buffer view even if the final success bit is false.
def directRun (u : Inputs V) (e : Codec) (appendOK : Append) (r : Request R)
    (document : Option Bytes) : Option (Bytes × Buffer) := do
  let op ← validRead (upstream u) r
  let doc ← document
  let b ← run e appendOK ⟨[], false⟩ (program op r.tail)
  some (doc, b)

private def bufferResult : Option Buffer → Option Bytes
  | none => none
  | some b => if b.failed then none else some b.data

private def storageOK : Append := fun _ _ => true

def buildVars (u : Inputs V) (e : Codec) (r : Request R) : Option Bytes :=
  bufferResult ((directRun u e storageOK r (some [])).map Prod.snd)

/-! Independent image. The scope prefixes are complete literals. The four
page layouts and the destination layout concatenate whole scalar results. -/

private def pageImage (e : Codec) (t : R) : Option Bytes :=
  if 0 < t.size then
    if t.cursor = [] then do
      let n ← e.num t.size
      some (literal ",\"page\":{\"pageSize\":" ++ n ++ literal "}")
    else do
      let n ← e.num t.size
      let c ← e.str t.cursor
      some (literal ",\"page\":{\"pageSize\":" ++ n ++ literal ",\"nextPageToken\":" ++ c ++ literal "}")
  else if t.cursor = [] then some []
  else do
    let c ← e.str t.cursor
    some (literal ",\"page\":{\"nextPageToken\":" ++ c ++ literal "}")

private def listImage (e : Codec) (t : R) (opening : Bytes) (page : Option Bytes) : Option Bytes := do
  let i ← e.str t.id
  let p ← page
  some (opening ++ i ++ literal "}" ++ p ++ literal "}")

private def getImage (e : Codec) (t : R) : Option Bytes := do
  let i ← e.str t.id
  some (literal "{\"id\":" ++ i ++ literal "}")

private def downloadImage (e : Codec) (t : R) : Option Bytes := do
  let i ← e.str t.id
  let d ← e.str t.destination
  some (literal "{\"id\":" ++ i ++ literal ",\"destination\":" ++ d ++ literal "}")

def varImage (e : Codec) (r : Request R) : Option Bytes :=
  let t := r.tail
  match r.readerOp with
  | some .tasksList =>
    match t.kind with
    | .account => listImage e t (literal "{\"scope\":{\"accountId\":") (pageImage e t)
    | .folder => listImage e t (literal "{\"scope\":{\"folderId\":") (pageImage e t)
    | .project => listImage e t (literal "{\"scope\":{\"projectId\":") (pageImage e t)
    | .space => listImage e t (literal "{\"scope\":{\"spaceId\":") (pageImage e t)
    | _ => none
  | some .foldersList =>
    match t.kind with
    | .account => listImage e t (literal "{\"scope\":{\"accountId\":") (some [])
    | .folder => listImage e t (literal "{\"scope\":{\"folderId\":") (some [])
    | .space => listImage e t (literal "{\"scope\":{\"spaceId\":") (some [])
    | _ => none
  | some .attachmentsList =>
    match t.kind with
    | .account => listImage e t (literal "{\"scope\":{\"accountId\":") (some [])
    | .folder => listImage e t (literal "{\"scope\":{\"folderId\":") (some [])
    | .project => listImage e t (literal "{\"scope\":{\"projectId\":") (some [])
    | .task => listImage e t (literal "{\"scope\":{\"taskId\":") (some [])
    | _ => none
  | some .tasksGet => getImage e t
  | some .foldersGet => getImage e t
  | some .attachmentsGet => getImage e t
  | some .attachmentsDownload => downloadImage e t
  | none => none

private def concatParts : List Bytes → Bytes
  | [] => []
  | p :: ps => p ++ concatParts ps

-- Summarize only the ordered writer's marshal results. This intermediate
-- calculation has no knowledge of operations or any image literals.
private def materialize (e : Codec) : List Write → Option Bytes
  | [] => some []
  | w :: ws => do
    let ps ← parts e w
    let rest ← materialize e ws
    some (concatParts ps ++ rest)

private theorem materializeAppend (e : Codec) (xs ys : List Write) :
    materialize e (xs ++ ys) =
      (do
        let x ← materialize e xs
        let y ← materialize e ys
        some (x ++ y)) := by
  induction xs with
  | nil => cases h : materialize e ys <;> simp [materialize, h]
  | cons w ws ih =>
    cases p : parts e w <;> cases x : materialize e ws <;> cases y : materialize e ys <;>
      simp [materialize, p, x, y, ih, List.append_assoc]

private theorem cleanParts (start : Bytes) (ps : List Bytes)
    (bound : start.length + (concatParts ps).length ≤ cap) :
    putParts storageOK ⟨start, false⟩ ps = ⟨start ++ concatParts ps, false⟩ := by
  induction ps generalizing start with
  | nil => simp [putParts, concatParts]
  | cons p ps ih =>
    have sum : start.length + (p.length + (concatParts ps).length) ≤ cap := by
      simpa only [concatParts, List.length_append] using bound
    have beforeSubtract : start.length ≤ cap := by omega
    have fits : ¬ cap - start.length < p.length := by omega
    have beforeAppend : (start ++ p).length + (concatParts ps).length ≤ cap := by
      simp only [List.length_append]
      omega
    have step : putPart storageOK ⟨start, false⟩ p = ⟨start ++ p, false⟩ := by
      simp [putPart, fits, storageOK]
    rw [putParts, step, ih (start ++ p) beforeAppend] <;>
      simp only [concatParts, List.append_assoc]

private theorem cleanRun (e : Codec) (ws : List Write) (start out : Bytes)
    (encoded : materialize e ws = some out) (bound : start.length + out.length ≤ cap) :
    run e storageOK ⟨start, false⟩ ws = some ⟨start ++ out, false⟩ := by
  induction ws generalizing start out with
  | nil =>
    have h : ([] : Bytes) = out := by simpa [materialize] using encoded
    subst out
    simp [run]
  | cons w ws ih =>
    cases hp : parts e w with
    | none => simp [materialize, hp] at encoded
    | some ps =>
      cases ht : materialize e ws with
      | none => simp [materialize, hp, ht] at encoded
      | some tail =>
        have h : concatParts ps ++ tail = out := by
          simpa [materialize, hp, ht] using encoded
        subst out
        have sum : start.length + ((concatParts ps).length + tail.length) ≤ cap := by
          simpa only [List.length_append] using bound
        have front : start.length + (concatParts ps).length ≤ cap := by omega
        have rest : (start ++ concatParts ps).length + tail.length ≤ cap := by
          simp only [List.length_append]
          omega
        rw [runParts e storageOK _ w ws ps hp, cleanParts start ps front,
          ih (start ++ concatParts ps) tail ht rest] <;> simp only [List.append_assoc]

private theorem failedParts (appendOK : Append) (b : Buffer) (ps : List Bytes)
    (failed : b.failed = true) : putParts appendOK b ps = b := by
  induction ps with
  | nil => rfl
  | cons p ps ih => simpa [putParts, putPart, failed] using ih

private theorem failedRun (e : Codec) (appendOK : Append) (ws : List Write) (b : Buffer)
    (failed : b.failed = true) : bufferResult (run e appendOK b ws) = none := by
  induction ws generalizing b with
  | nil => simp [run, bufferResult, failed]
  | cons w ws ih =>
    cases hp : parts e w with
    | some ps =>
      rw [runParts e appendOK b w ws ps hp, failedParts appendOK b ps failed]
      exact ih b failed
    | none =>
      cases w <;> simp only [run, hp, bufferResult]
      exact ih {b with failed := true} rfl

private theorem missingRun (e : Codec) (appendOK : Append) (ws : List Write) (b : Buffer)
    (missing : materialize e ws = none) :
    bufferResult (run e appendOK b ws) = none := by
  induction ws generalizing b with
  | nil => simp [materialize] at missing
  | cons w ws ih =>
    cases hp : parts e w with
    | none =>
      cases w <;> simp only [run, hp, bufferResult]
      exact failedRun e appendOK ws {b with failed := true} rfl
    | some ps =>
      have tail : materialize e ws = none := by
        cases ht : materialize e ws with
        | none => rfl
        | some tail => simp [materialize, hp, ht] at missing
      rw [runParts e appendOK b w ws ps hp]
      exact ih (putParts appendOK b ps) tail

-- A successful upstream gives the real guard and sink check on the very
-- request returned by operands.direct_request.
private theorem savedGuard {u : Inputs V} {v : View V} {s : Selection Options} {r : Request R}
    (saved : D (upstream u) v s r) :
    ∃ op, validRead (upstream u) r = some op ∧ r.readerOp = some op ∧
      requestValidRest u.utf8Valid r = true ∧ sinkValid u.utf8Valid s r = true := by
  obtain ⟨_, read, built⟩ := saved
  cases tail : (upstream u).requestRest s with
  | none => simp [directRequest, read, tail] at built
  | some t =>
    let candidate : Request R := ⟨s.parsed.readerOp, t⟩
    have result : (validRead (upstream u) candidate >>= fun _ =>
        if (upstream u).sinkValid s candidate then some candidate else none) = some r := by
      simpa [directRequest, read, tail, candidate] using built
    cases guard : validRead (upstream u) candidate with
    | none => simp [guard] at result
    | some op =>
      cases sink : (upstream u).sinkValid s candidate with
      | false => simp [guard, sink] at result
      | true =>
        have eq : candidate = r := by simpa [guard, sink] using result
        subst r
        change sinkValid u.utf8Valid s candidate = true at sink
        cases valid : requestValidRest u.utf8Valid candidate with
        | false =>
          change (if requestValidRest u.utf8Valid candidate then candidate.readerOp else none) =
            some op at guard
          simp [valid] at guard
        | true =>
          have opEq : candidate.readerOp = some op := by
            change (if requestValidRest u.utf8Valid candidate then candidate.readerOp else none) =
              some op at guard
            simpa [valid] using guard
          exact ⟨op, guard, opEq, rfl, sink⟩

private structure Facts (op : ReadOp) (t : R) : Prop where
  target : validTarget op t.kind = true
  idPresent : t.id ≠ []
  idBound : t.id.length ≤ 512
  cursorBound : t.cursor.length ≤ 4096
  destinationBound : t.destination.length ≤ 1000
  destinationPresent : t.destination ≠ [] ↔ op = .attachmentsDownload
  page : paging op t

private theorem savedFacts {u : Inputs V} {s : Selection Options} {r : Request R} {op : ReadOp}
    (operation : r.readerOp = some op) (valid : requestValidRest u.utf8Valid r = true)
    (sink : sinkValid u.utf8Valid s r = true) : Facts op r.tail := by
  have checked : validTarget op r.tail.kind = true ∧ identifier r.tail.id = true ∧
      (r.tail.destination ≠ [] ↔ op = .attachmentsDownload) ∧
      text u.utf8Valid 4096 r.tail.cursor = true ∧ paging op r.tail := by
    simpa only [requestValidRest, operation, decide_eq_true_eq] using valid
  obtain ⟨target, id, destination, cursor, page⟩ := checked
  have idFacts : r.tail.id ≠ [] ∧ r.tail.id.length ≤ 512 := by
    simp only [identifier, Bool.and_eq_true, decide_eq_true_eq] at id
    exact id.1
  have cursorBound : r.tail.cursor.length ≤ 4096 := by
    simp only [text, Bool.and_eq_true, decide_eq_true_eq] at cursor
    exact cursor.1
  have destBound : r.tail.destination.length ≤ 1000 := by
    cases bytes : r.tail.destination with
    | nil => simp
    | cons c rest =>
      have matchesPath : (decide ((c :: rest) = s.parsed.tail.value .sinkGrant) &&
          safePath u.utf8Valid (c :: rest)) = true := by
        simp only [sinkValid, Bool.and_eq_true] at sink
        simpa [bytes] using sink.2
      have path : safePath u.utf8Valid (c :: rest) = true := by
        simp only [Bool.and_eq_true] at matchesPath
        exact matchesPath.2
      simp only [safePath, text, Bool.and_eq_true, decide_eq_true_eq] at path
      exact path.2.1.1
  exact ⟨target, idFacts.1, idFacts.2, cursorBound, destBound, destination, page⟩

private theorem noPage {op : ReadOp} {t : R} (h : Facts op t) (other : op ≠ .tasksList) :
    t.size = 0 ∧ t.cursor = [] := by
  simpa [paging, other] using h.page

private theorem noDestination {op : ReadOp} {t : R} (h : Facts op t)
    (other : op ≠ .attachmentsDownload) : t.destination = [] := by
  cases eq : t.destination with
  | nil => rfl
  | cons c cs => exact False.elim (other (h.destinationPresent.mp (by simp [eq])))

private theorem pageAgrees (e : Codec) (t : R) :
    materialize e (pageWrites t) = pageImage e t := by
  by_cases size : 0 < t.size <;> by_cases cursor : t.cursor = [] <;>
    cases n : e.num t.size <;> cases c : e.str t.cursor <;>
    simp [pageWrites, pageImage, size, cursor, materialize, parts,
      concatParts, n, c, List.append_assoc] <;> rfl

private theorem listingAgrees (e : Codec) (op : ReadOp) (t : R) (key : String)
    (opening : Bytes) (page : Option Bytes)
    (listed : listing op = true) (kind : scopeKey t.kind = some key)
    (layout : literal "{" ++ literal "\"scope\":{" ++ literal "\"" ++ literal key ++
      literal "\":" = opening)
    (pageBytes : materialize e (pageWrites t) = page) :
    materialize e (program op t) = listImage e t opening page := by
  subst opening
  cases id : e.str t.id <;> cases page <;>
    simp [program, listed, kind, materializeAppend, materialize, parts, concatParts, id,
      pageBytes, listImage, List.append_assoc] <;> rfl

private theorem getAgrees (e : Codec) (op : ReadOp) (t : R)
    (listed : listing op = false) (destination : t.destination = []) :
    materialize e (program op t) = getImage e t := by
  cases id : e.str t.id <;>
    simp [program, listed, destination, materialize, parts,
      concatParts, id, getImage, List.append_assoc] <;> rfl

private theorem downloadAgrees (e : Codec) (t : R) (destination : t.destination ≠ []) :
    materialize e (program .attachmentsDownload t) = downloadImage e t := by
  cases id : e.str t.id <;> cases d : e.str t.destination <;>
    simp [program, listing, destination, materialize, parts,
      concatParts, id, d, downloadImage, List.append_assoc] <;> rfl

private theorem programAgrees (e : Codec) (r : Request R) (op : ReadOp)
    (operation : r.readerOp = some op) (facts : Facts op r.tail) :
    materialize e (program op r.tail) = varImage e r := by
  have target := facts.target
  cases op
  case tasksGet =>
    simpa [varImage, operation] using getAgrees e .tasksGet r.tail rfl (noDestination facts (by decide))
  case foldersGet =>
    simpa [varImage, operation] using getAgrees e .foldersGet r.tail rfl (noDestination facts (by decide))
  case attachmentsGet =>
    simpa [varImage, operation] using getAgrees e .attachmentsGet r.tail rfl (noDestination facts (by decide))
  case attachmentsDownload =>
    simpa [varImage, operation] using downloadAgrees e r.tail (facts.destinationPresent.mpr rfl)
  case tasksList =>
    cases hk : r.tail.kind <;> simp [validTarget, hk] at target
    all_goals
      simp only [varImage, operation, hk]
      apply listingAgrees
      · rfl
      · rw [hk] <;> rfl
      · rfl
      · exact pageAgrees e r.tail
  case foldersList =>
    obtain ⟨size, cursor⟩ := noPage facts (by decide)
    cases hk : r.tail.kind <;> simp [validTarget, hk] at target
    all_goals
      simp only [varImage, operation, hk]
      apply listingAgrees
      · rfl
      · rw [hk] <;> rfl
      · rfl
      · simp [pageWrites, size, cursor, materialize]
  case attachmentsList =>
    obtain ⟨size, cursor⟩ := noPage facts (by decide)
    cases hk : r.tail.kind <;> simp [validTarget, hk] at target
    all_goals
      simp only [varImage, operation, hk]
      apply listingAgrees
      · rfl
      · rw [hk] <;> rfl
      · rfl
      · simp [pageWrites, size, cursor, materialize]

private def outputBound : Nat := 128 + 4 + 6 + 6 * (512 + 4096 + 1000)

private def BoundedImage (image : Option Bytes) : Prop :=
  ∃ b, image = some b ∧ 0 < b.length ∧ b.length ≤ outputBound

private theorem boundedPage (e : Codec) (t : R)
    (number : 0 < t.size → NumberOK e t.size)
    (cursor : t.cursor ≠ [] → StringOK e t.cursor) :
    ∃ p, pageImage e t = some p ∧ p.length ≤ 64 + 4 + (2 + 6 * t.cursor.length) := by
  by_cases size : 0 < t.size
  · obtain ⟨n, hn, _, nb⟩ := number size
    by_cases empty : t.cursor = []
    · have frame : (literal ",\"page\":{\"pageSize\":").length + (literal "}").length ≤ 64 :=
        by decide
      refine ⟨literal ",\"page\":{\"pageSize\":" ++ n ++ literal "}",
        by simp [pageImage, size, empty, hn], ?_⟩
      simp only [List.length_append]
      omega
    · obtain ⟨c, hc, cb⟩ := cursor empty
      have frame : (literal ",\"page\":{\"pageSize\":").length +
          (literal ",\"nextPageToken\":").length + (literal "}").length ≤ 64 := by decide
      refine ⟨literal ",\"page\":{\"pageSize\":" ++ n ++ literal ",\"nextPageToken\":" ++ c ++ literal "}",
        by simp [pageImage, size, empty, hn, hc], ?_⟩
      simp only [List.length_append]
      omega
  · by_cases empty : t.cursor = []
    · exact ⟨[], by simp [pageImage, size, empty], by simp⟩
    · obtain ⟨c, hc, cb⟩ := cursor empty
      have frame : (literal ",\"page\":{\"nextPageToken\":").length + (literal "}").length ≤ 64 :=
        by decide
      refine ⟨literal ",\"page\":{\"nextPageToken\":" ++ c ++ literal "}",
        by simp [pageImage, size, empty, hc], ?_⟩
      simp only [List.length_append]
      omega

private theorem boundedList (e : Codec) (t : R) (opening : Bytes) (page : Option Bytes)
    (positive : 0 < opening.length) (frame : opening.length + 2 ≤ 64)
    (id : StringOK e t.id) (idBound : t.id.length ≤ 512) (cursorBound : t.cursor.length ≤ 4096)
    (pageBound : ∃ p, page = some p ∧ p.length ≤ 64 + 4 + (2 + 6 * t.cursor.length)) :
    BoundedImage (listImage e t opening page) := by
  obtain ⟨i, hi, ib⟩ := id
  obtain ⟨p, hp, pb⟩ := pageBound
  have close : (literal "}").length = 1 := rfl
  refine ⟨opening ++ i ++ literal "}" ++ p ++ literal "}", by simp [listImage, hi, hp], ?_, ?_⟩
  · simp only [List.length_append, close]
    omega
  · simp only [List.length_append, close, outputBound]
    omega

private theorem boundedGet (e : Codec) (t : R) (id : StringOK e t.id)
    (idBound : t.id.length ≤ 512) : BoundedImage (getImage e t) := by
  obtain ⟨i, hi, ib⟩ := id
  have positive : 0 < (literal "{\"id\":").length := by decide
  have frame : (literal "{\"id\":").length + (literal "}").length ≤ 128 := by decide
  refine ⟨literal "{\"id\":" ++ i ++ literal "}", by simp [getImage, hi], ?_, ?_⟩
  · simp only [List.length_append]
    omega
  · simp only [List.length_append, outputBound]
    omega

private theorem boundedDownload (e : Codec) (t : R) (id : StringOK e t.id)
    (idBound : t.id.length ≤ 512) (destination : StringOK e t.destination)
    (destinationBound : t.destination.length ≤ 1000) : BoundedImage (downloadImage e t) := by
  obtain ⟨i, hi, ib⟩ := id
  obtain ⟨d, hd, db⟩ := destination
  have positive : 0 < (literal "{\"id\":").length := by decide
  have frame : (literal "{\"id\":").length + (literal ",\"destination\":").length +
      (literal "}").length ≤ 128 := by decide
  refine ⟨literal "{\"id\":" ++ i ++ literal ",\"destination\":" ++ d ++ literal "}",
    by simp [downloadImage, hi, hd], ?_, ?_⟩
  · simp only [List.length_append]
    omega
  · simp only [List.length_append, outputBound]
    omega

private theorem boundedImage (e : Codec) (r : Request R) (op : ReadOp)
    (operation : r.readerOp = some op) (facts : Facts op r.tail) (atoms : AtomsOK e r) :
    BoundedImage (varImage e r) := by
  obtain ⟨id, size, cursor, destination⟩ := atoms
  have target := facts.target
  have idBound := facts.idBound
  have cursorBound := facts.cursorBound
  have paged := boundedPage e r.tail size cursor
  have unpaged : ∃ p : Bytes, some [] = some p ∧ p.length ≤
      64 + 4 + (2 + 6 * r.tail.cursor.length) := ⟨[], rfl, by simp⟩
  cases op
  case tasksGet =>
    simpa [varImage, operation] using boundedGet e r.tail id idBound
  case foldersGet =>
    simpa [varImage, operation] using boundedGet e r.tail id idBound
  case attachmentsGet =>
    simpa [varImage, operation] using boundedGet e r.tail id idBound
  case attachmentsDownload =>
    have present := facts.destinationPresent.mpr rfl
    simpa [varImage, operation] using
      boundedDownload e r.tail id idBound (destination present) facts.destinationBound
  case tasksList =>
    cases hk : r.tail.kind <;> simp [validTarget, hk] at target
    all_goals
      simp only [varImage, operation, hk]
      exact boundedList e r.tail _ _ (by decide) (by decide) id idBound cursorBound paged
  case foldersList =>
    cases hk : r.tail.kind <;> simp [validTarget, hk] at target
    all_goals
      simp only [varImage, operation, hk]
      exact boundedList e r.tail _ _ (by decide) (by decide) id idBound cursorBound unpaged
  case attachmentsList =>
    cases hk : r.tail.kind <;> simp [validTarget, hk] at target
    all_goals
      simp only [varImage, operation, hk]
      exact boundedList e r.tail _ _ (by decide) (by decide) id idBound cursorBound unpaged

private theorem failedPage (e : Codec) (t : R)
    (fail : (0 < t.size ∧ e.num t.size = none) ∨
      (t.cursor ≠ [] ∧ e.str t.cursor = none)) :
    pageImage e t = none := by
  rcases fail with ⟨size, hn⟩ | ⟨cursor, hc⟩
  · by_cases empty : t.cursor = [] <;> simp [pageImage, size, empty, hn]
  · by_cases size : 0 < t.size <;> cases n : e.num t.size <;>
      simp [pageImage, size, cursor, hc, n]

private theorem failedImage (e : Codec) (r : Request R) (op : ReadOp)
    (operation : r.readerOp = some op) (facts : Facts op r.tail) (fail : CallsFail e r) :
    varImage e r = none := by
  have pageFailure :
      ((0 < r.tail.size ∧ e.num r.tail.size = none) ∨
        (r.tail.cursor ≠ [] ∧ e.str r.tail.cursor = none)) → varImage e r = none := by
    intro failure
    by_cases tasks : op = .tasksList
    · subst op
      have missing := failedPage e r.tail failure
      cases hk : r.tail.kind <;> cases id : e.str r.tail.id <;>
        simp [varImage, operation, hk, listImage, id, missing]
    · obtain ⟨zero, empty⟩ := noPage facts tasks
      rcases failure with ⟨positive, _⟩ | ⟨present, _⟩
      · omega
      · exact False.elim (present empty)
  rcases fail with hi | hn | hc | ⟨present, hd⟩
  · cases op <;> cases hk : r.tail.kind <;>
      simp [varImage, operation, hk, listImage, getImage, downloadImage, hi]
  · exact pageFailure (Or.inl hn)
  · exact pageFailure (Or.inr hc)
  · have download := facts.destinationPresent.mp present
    subst op
    cases id : e.str r.tail.id <;> simp [varImage, operation, downloadImage, id, hd]

private theorem buildContinuation (u : Inputs V) (e : Codec) (r : Request R) (op : ReadOp)
    (guard : validRead (upstream u) r = some op) :
    buildVars u e r = bufferResult (run e storageOK ⟨[], false⟩ (program op r.tail)) := by
  cases result : run e storageOK ⟨[], false⟩ (program op r.tail) <;>
    simp [buildVars, directRun, guard, result]

theorem invalidDirectGuard (u : Inputs V) (e : Codec) (r : Request R)
    (guard : validRead (upstream u) r = none) : buildVars u e r = none := by
  simp [buildVars, directRun, guard, bufferResult]

theorem rejectedDocument (u : Inputs V) (e : Codec) (appendOK : Append) (r : Request R) :
    directRun u e appendOK r none = none := by
  cases guard : validRead (upstream u) r <;> simp [directRun, guard]

-- In the actual call the document is the allocation returned by concatenate.
-- Its bytes do not affect the successful-storage variables projection.
theorem documentIndependent (u : Inputs V) (e : Codec) (r : Request R) (doc : Bytes) :
    bufferResult ((directRun u e storageOK r (some doc)).map Prod.snd) = buildVars u e r := by
  cases guard : validRead (upstream u) r with
  | none => simp [buildVars, directRun, guard]
  | some op =>
    cases result : run e storageOK ⟨[], false⟩ (program op r.tail) <;>
      simp [buildVars, directRun, guard, result]

theorem generatedVariableImage {u : Inputs V} {v : View V} {s : Selection Options}
    {r : Request R} {e : Codec} (saved : D (upstream u) v s r) (atoms : AtomsOK e r) :
    ∃ b, buildVars u e r = some b ∧ varImage e r = some b ∧
      0 < b.length ∧ b.length ≤ 65536 := by
  obtain ⟨op, guard, operation, valid, sink⟩ := savedGuard saved
  have facts := savedFacts operation valid sink
  obtain ⟨b, image, positive, bounded⟩ := boundedImage e r op operation facts atoms
  have encoded : materialize e (program op r.tail) = some b :=
    (programAgrees e r op operation facts).trans image
  have executeBound : outputBound ≤ 65536 := by decide
  have storageBound : 65536 ≤ cap := by decide
  have fits : ([] : Bytes).length + b.length ≤ cap := by
    simpa using Nat.le_trans bounded (Nat.le_trans executeBound storageBound)
  refine ⟨b, ?_, image, positive, Nat.le_trans bounded executeBound⟩
  rw [buildContinuation u e r op guard, cleanRun e _ [] b encoded fits] <;> simp [bufferResult]

theorem generatedVariableFailure {u : Inputs V} {v : View V} {s : Selection Options}
    {r : Request R} {e : Codec} (saved : D (upstream u) v s r) (fail : CallsFail e r) :
    buildVars u e r = none ∧ varImage e r = none := by
  obtain ⟨op, guard, operation, valid, sink⟩ := savedGuard saved
  have facts := savedFacts operation valid sink
  have image := failedImage e r op operation facts fail
  have missing : materialize e (program op r.tail) = none :=
    (programAgrees e r op operation facts).trans image
  exact ⟨(buildContinuation u e r op guard).trans
    (missingRun e storageOK _ ⟨[], false⟩ missing), image⟩

theorem generatedDocumentAndVariables {u : Inputs V} {v : View V} {s : Selection Options}
    {r : Request R} {e : Codec} (saved : D (upstream u) v s r) (atoms : AtomsOK e r) :
    ∃ op i b, r.readerOp = some op ∧ ByteWitness (upstream u) r s.fields op i ∧
      buildVars u e r = some b ∧ varImage e r = some b ∧
      0 < b.length ∧ b.length ≤ 65536 := by
  obtain ⟨op, i, operation, doc⟩ := generatedDocumentImage saved
  obtain ⟨b, built, image, positive, bounded⟩ := generatedVariableImage saved atoms
  exact ⟨op, i, b, operation, doc, built, image, positive, bounded⟩

-- These branch assertions use the reference continuation directly so a
-- faulty success projection cannot mask a change in the retained buffer.

theorem unknownScopeReturnsEarly (e : Codec) (appendOK : Append) (op : ReadOp) (t : R)
    (listed : listing op = true) (unknown : scopeKey t.kind = none) :
    run e appendOK ⟨[], false⟩ (program op t) = none := by
  simp [program, listed, unknown, run, parts]

theorem numberFailureReturnsEarly (e : Codec) (appendOK : Append) (b : Buffer)
    (n : Int) (rest : List Write) (missing : e.num n = none) :
    run e appendOK b (.size n :: rest) = none := by
  simp [run, parts, missing]

theorem stringFailurePreservesPrefix (e : Codec) (appendOK : Append) (before x after : Bytes)
    (missing : e.str x = none) :
    run e appendOK ⟨before, false⟩ [.str "id" x false, .raw after] = some ⟨before, true⟩ := by
  simp [run, parts, missing, putParts, putPart]

theorem numberFailureAfterStringFailure (e : Codec) (appendOK : Append) (b : Buffer)
    (x : Bytes) (n : Int) (missingString : e.str x = none) (missingNumber : e.num n = none) :
    run e appendOK b [.str "id" x false, .size n] = none := by
  simp [run, parts, missingString, missingNumber]

theorem appendFailureSticks (e : Codec) (appendOK : Append) (before p after : Bytes)
    (fits : p.length ≤ 16777216 - before.length) (failure : appendOK before p = false) :
    run e appendOK ⟨before, false⟩ [.raw p, .raw after] = some ⟨before, true⟩ := by
  have allowed : ¬ cap - before.length < p.length := Nat.not_lt.mpr fits
  simp [run, parts, putParts, putPart, allowed, failure]

theorem capFailureSticks (e : Codec) (before p after : Bytes)
    (over : 16777216 - before.length < p.length) :
    run e storageOK ⟨before, false⟩ [.raw p, .raw after] = some ⟨before, true⟩ := by
  have denied : cap - before.length < p.length := over
  simp [run, parts, putParts, putPart, denied]

theorem exactCapAllowed (e : Codec) (before p : Bytes)
    (start : before.length ≤ 16777216) (atCap : before.length + p.length = 16777216) :
    run e storageOK ⟨before, false⟩ [.raw p] = some ⟨before ++ p, false⟩ := by
  have allowed : ¬ cap - before.length < p.length := by
    unfold cap
    omega
  simp [run, parts, putParts, putPart, allowed, storageOK]

inductive Fixture where
  | tasksAccount | tasksSize | tasksCursor | tasksBoth | tasksGet
  | foldersSpace | foldersGet | attachmentsTask | attachmentsGet | download

private def fixtureOp : Fixture → ReadOp
  | .tasksAccount | .tasksSize | .tasksCursor | .tasksBoth => .tasksList
  | .tasksGet => .tasksGet
  | .foldersSpace => .foldersList
  | .foldersGet => .foldersGet
  | .attachmentsTask => .attachmentsList
  | .attachmentsGet => .attachmentsGet
  | .download => .attachmentsDownload

private def fixtureOperands : Fixture → List (Operand × Bytes)
  | .tasksAccount => [(.tenant, literal "X")]
  | .tasksSize => [(.folder, literal "F"), (.pageSize, literal "1")]
  | .tasksCursor => [(.space, literal "S"), (.cursor, literal "a\"b\\c")]
  | .tasksBoth => [(.project, literal "P"), (.pageSize, literal "1000"), (.cursor, literal "next+? x")]
  | .tasksGet => [(.id, literal "T")]
  | .foldersSpace => [(.space, literal "S")]
  | .foldersGet => [(.id, literal "F")]
  | .attachmentsTask => [(.task, literal "T")]
  | .attachmentsGet => [(.id, literal "A")]
  | .download => [(.id, literal "A"), (.destination, literal "/tmp/a\"b\\c"),
      (.sinkGrant, literal "/tmp/a\"b\\c")]

private def fixtureOptions (f : Fixture) : Options :=
  let lookup := fun k => (fixtureOperands f).find? (fun p => decide (p.1 = k))
  ⟨fun k => (lookup k).isSome, fun k => ((lookup k).map Prod.snd).getD []⟩

private def fixtureParsed (f : Fixture) : Parsed Options :=
  ⟨true, some (fixtureOp f), fixtureOptions f⟩

private def fixtureInputs : Inputs Fixture where
  selectRest := fun v => some (fixtureParsed v.tail)
  parseUInt10 := fun b =>
    if b = literal "1" then some 1 else if b = literal "1000" then some 1000 else none
  utf8Valid := fun b => b.all (fun c => decide (c.toNat < 128))

-- Fixed residual Select bytes admitted as an unclosed field argument by the
-- containment scan. They do not appear in a variables instruction.
private def fixtureView (f : Fixture) : View Fixture := ⟨true, literal "id(arg:", f⟩

private def fixtureSelection (f : Fixture) : Selection Options :=
  ⟨fixtureParsed f, literal "id(arg:"⟩

-- Written independently of requestRest and selection.
private def fixtureTail : Fixture → R
  | .tasksAccount => ⟨.account, literal "X", 0, [], []⟩
  | .tasksSize => ⟨.folder, literal "F", 1, [], []⟩
  | .tasksCursor => ⟨.space, literal "S", 0, literal "a\"b\\c", []⟩
  | .tasksBoth => ⟨.project, literal "P", 1000, literal "next+? x", []⟩
  | .tasksGet => ⟨.task, literal "T", 0, [], []⟩
  | .foldersSpace => ⟨.space, literal "S", 0, [], []⟩
  | .foldersGet => ⟨.folder, literal "F", 0, [], []⟩
  | .attachmentsTask => ⟨.task, literal "T", 0, [], []⟩
  | .attachmentsGet => ⟨.attachment, literal "A", 0, [], []⟩
  | .download => ⟨.attachment, literal "A", 0, [], literal "/tmp/a\"b\\c"⟩

private def fixtureRequest (f : Fixture) : Request R := ⟨some (fixtureOp f), fixtureTail f⟩

theorem concreteSaved (f : Fixture) :
    D (upstream fixtureInputs) (fixtureView f) (fixtureSelection f) (fixtureRequest f) := by
  cases f <;> exact ⟨rfl, rfl, rfl⟩

-- These are fixture observations only, with no claim about a core encoder.
private def fixtureQuote (x : Bytes) : Bytes :=
  if x = literal "a\"b\\c" then literal "\"a\\\"b\\\\c\""
  else if x = literal "/tmp/a\"b\\c" then literal "\"/tmp/a\\\"b\\\\c\""
  else literal "\"" ++ x ++ literal "\""

private def fixtureNumber (n : Int) : Bytes :=
  if n = 1000 then literal "1000" else literal "1"

private def fixtureCodec : Codec :=
  ⟨fun x => some (fixtureQuote x), fun n => some (fixtureNumber n)⟩

theorem concreteAtoms (f : Fixture) : AtomsOK fixtureCodec (fixtureRequest f) := by
  let t := (fixtureRequest f).tail
  refine ⟨⟨fixtureQuote t.id, rfl, ?_⟩, ?_, ?_, ?_⟩
  · cases f <;> decide
  · intro _
    refine ⟨fixtureNumber t.size, rfl, ?_, ?_⟩ <;> cases f <;> decide
  · intro _
    exact ⟨fixtureQuote t.cursor, rfl, by cases f <;> decide⟩
  · intro _
    exact ⟨fixtureQuote t.destination, rfl, by cases f <;> decide⟩

private def fixtureBytes : Fixture → Bytes
  | .tasksAccount => literal "{\"scope\":{\"accountId\":\"X\"}}"
  | .tasksSize => literal "{\"scope\":{\"folderId\":\"F\"},\"page\":{\"pageSize\":1}}"
  | .tasksCursor => literal "{\"scope\":{\"spaceId\":\"S\"},\"page\":{\"nextPageToken\":\"a\\\"b\\\\c\"}}"
  | .tasksBoth => literal "{\"scope\":{\"projectId\":\"P\"},\"page\":{\"pageSize\":1000,\"nextPageToken\":\"next+? x\"}}"
  | .tasksGet => literal "{\"id\":\"T\"}"
  | .foldersSpace => literal "{\"scope\":{\"spaceId\":\"S\"}}"
  | .foldersGet => literal "{\"id\":\"F\"}"
  | .attachmentsTask => literal "{\"scope\":{\"taskId\":\"T\"}}"
  | .attachmentsGet => literal "{\"id\":\"A\"}"
  | .download => literal "{\"id\":\"A\",\"destination\":\"/tmp/a\\\"b\\\\c\"}"

theorem builderLiteralFixtures (f : Fixture) :
    buildVars fixtureInputs fixtureCodec (fixtureRequest f) = some (fixtureBytes f) := by
  cases f <;> rfl

theorem imageLiteralFixtures (f : Fixture) :
    varImage fixtureCodec (fixtureRequest f) = some (fixtureBytes f) := by
  cases f <;> rfl

/-!
Successful scalar writes from the reviewed dev-2026-12-nightly:709b1cf
core sources in docs/migration/wrike-scalar-correspondence.md.

The source interpretation requires the recorded source hashes, the actual
upstream checks, correctly reflected boxed string and signed int, zero JSON
options, no custom marshaler, and the recorded Darwin arm64/amd64 widths.
For successful storage it requires a usable empty builder with the intended
allocator, full successful writes that append exactly their payloads, an
exact copy into the integer buffer, and a view of the resulting bytes.
The model stops at the return from direct. It makes no claim about allocation
failures, partial publication, or subsequent reader validation.

For scalars above FF, the supplied intervals must agree pointwise with the
pinned core print predicate (including Other_Lowercase and Other_Uppercase).
The fixed decoder-error write also requires the audited printable FFFD entry.
Neither assumption follows from an arbitrary model table or from D.
-/

private abbrev Ranges := List (Nat × Nat)

private def printable (t : Ranges) (c : Nat) : Bool :=
  if c ≤ 255 then
    decide ((32 ≤ c ∧ c ≤ 126) ∨ (161 ≤ c ∧ c ≤ 172) ∨ (174 ≤ c ∧ c ≤ 255))
  else t.any (fun p => decide (p.1 ≤ c ∧ c ≤ p.2))

private def continuation (b : Nat) : Prop := 128 ≤ b ∧ b < 192
private instance (b : Nat) : Decidable (continuation b) := by
  unfold continuation
  infer_instance

-- Low-bit masks are residues modulo the indicated power of two. The fields
-- in the decoder are disjoint, so the shifted ORs are the sums below.
private def decodeTwo (a b : Nat) : Option Nat :=
  if 194 ≤ a ∧ a < 224 ∧ continuation b then
    some (a % 32 * 64 + b % 64)
  else none

private def decodeThree (a b c : Nat) : Option Nat :=
  if 224 ≤ a ∧ a < 240 ∧ continuation b ∧ continuation c ∧
      (a = 224 → 160 ≤ b) ∧ (a = 237 → b < 160) then
    some ((a % 16 * 64 + b % 64) * 64 + c % 64)
  else none

private def decodeFour (a b c d : Nat) : Option Nat :=
  if 240 ≤ a ∧ a < 245 ∧ continuation b ∧ continuation c ∧ continuation d ∧
      (a = 240 → 144 ≤ b) ∧ (a = 244 → b < 144) then
    some (((a % 8 * 64 + b % 64) * 64 + c % 64) * 64 + d % 64)
  else none

-- The reference checks scalar ranges after base-64 reconstruction. In each
-- candidate, the leading tag is subtracted before reading the payload.
private def valueTwo (a b : Nat) : Nat :=
  (a - 192) * 64 + (b - 128)

private def valueThree (a b c : Nat) : Nat :=
  (a - 224) * 4096 + (b - 128) * 64 + (c - 128)

private def valueFour (a b c d : Nat) : Nat :=
  (a - 240) * 262144 + (b - 128) * 4096 + (c - 128) * 64 + (d - 128)

private def canonicalTwo (a b : Nat) : Option Nat :=
  let v := valueTwo a b
  if 192 ≤ a ∧ a < 224 ∧ continuation b ∧ 128 ≤ v then some v else none

private def canonicalThree (a b c : Nat) : Option Nat :=
  let v := valueThree a b c
  if 224 ≤ a ∧ a < 240 ∧ continuation b ∧ continuation c ∧
      2048 ≤ v ∧ (v < 55296 ∨ 57344 ≤ v) then some v else none

private def canonicalFour (a b c d : Nat) : Option Nat :=
  let v := valueFour a b c d
  if 240 ≤ a ∧ a < 248 ∧ continuation b ∧ continuation c ∧ continuation d ∧
      65536 ≤ v ∧ v < 1114112 then some v else none

-- A continuation contributes less than one radix unit. Peel those units
-- before reasoning about the restricted lead and second-byte ranges.
private theorem radixAtLeast (x y n : Nat) (tail : y < 64) :
    n * 64 ≤ x * 64 + y ↔ n ≤ x := by omega

private theorem radixBelow (x y n : Nat) (tail : y < 64) :
    x * 64 + y < n * 64 ↔ x < n := by omega

private theorem twoMinimum (a b : Nat) (lead : 192 ≤ a) (cb : continuation b) :
    128 ≤ valueTwo a b ↔ 194 ≤ a := by
  have digit : b - 128 < 64 := by
    unfold continuation at cb
    omega
  change (2 * 64 ≤ (a - 192) * 64 + (b - 128)) ↔ 194 ≤ a
  rw [radixAtLeast (a - 192) (b - 128) 2 digit]
  omega

private theorem twoGuard (a b : Nat) :
    (194 ≤ a ∧ a < 224 ∧ continuation b) ↔
      (192 ≤ a ∧ a < 224 ∧ continuation b ∧ 128 ≤ valueTwo a b) := by
  constructor
  · rintro ⟨lo, hi, cb⟩
    have lead : 192 ≤ a := by omega
    exact ⟨lead, hi, cb, (twoMinimum a b lead cb).mpr lo⟩
  · rintro ⟨lo, hi, cb, min⟩
    exact ⟨(twoMinimum a b lo cb).mp min, hi, cb⟩

private theorem threeLead (a b : Nat) (lo : 224 ≤ a) (cb : continuation b) :
    (32 ≤ (a - 224) * 64 + (b - 128)) ↔ (a = 224 → 160 ≤ b) := by
  unfold continuation at cb
  by_cases first : a = 224
  · subst a
    simp <;> omega
  · constructor
    · intro _ eq
      exact (first eq).elim
    · intro _
      omega

private theorem threeSurrogate (a b : Nat) (lo : 224 ≤ a) (cb : continuation b) :
    ((a - 224) * 64 + (b - 128) < 864 ∨ 896 ≤ (a - 224) * 64 + (b - 128)) ↔
      (a = 237 → b < 160) := by
  unfold continuation at cb
  by_cases before : a < 237
  · have below : (a - 224) * 64 + (b - 128) < 864 := by omega
    exact ⟨fun _ eq => by omega, fun _ => Or.inl below⟩
  by_cases boundary : a = 237
  · subst a
    constructor
    · intro outside _
      rcases outside with below | above <;> omega
    · intro narrow
      have below := narrow rfl
      exact Or.inl (by omega)
  · have above : 896 ≤ (a - 224) * 64 + (b - 128) := by omega
    exact ⟨fun _ eq => (boundary eq).elim, fun _ => Or.inr above⟩

private theorem threeGuard (a b c : Nat) :
    (224 ≤ a ∧ a < 240 ∧ continuation b ∧ continuation c ∧
      (a = 224 → 160 ≤ b) ∧ (a = 237 → b < 160)) ↔
    (224 ≤ a ∧ a < 240 ∧ continuation b ∧ continuation c ∧
      2048 ≤ valueThree a b c ∧
      (valueThree a b c < 55296 ∨ 57344 ≤ valueThree a b c)) := by
  let high := (a - 224) * 64 + (b - 128)
  have shape : valueThree a b c = high * 64 + (c - 128) := by
    change (a - 224) * 4096 + (b - 128) * 64 + (c - 128) =
      ((a - 224) * 64 + (b - 128)) * 64 + (c - 128)
    simp only [Nat.add_mul, Nat.mul_assoc] <;> rfl
  have ranges (cc : continuation c) :
      (2048 ≤ valueThree a b c ∧ (valueThree a b c < 55296 ∨ 57344 ≤ valueThree a b c)) ↔
        (32 ≤ high ∧ (high < 864 ∨ 896 ≤ high)) := by
    unfold continuation at cc
    have digit : c - 128 < 64 := by omega
    rw [shape]
    change (32 * 64 ≤ high * 64 + (c - 128) ∧
      (high * 64 + (c - 128) < 864 * 64 ∨ 896 * 64 ≤ high * 64 + (c - 128))) ↔ _
    rw [radixAtLeast high _ 32 digit, radixBelow high _ 864 digit,
      radixAtLeast high _ 896 digit]
  constructor
  · rintro ⟨lo, hi, cb, cc, first, surrogate⟩
    exact ⟨lo, hi, cb, cc, (ranges cc).mpr
      ⟨(threeLead a b lo cb).mpr first, (threeSurrogate a b lo cb).mpr surrogate⟩⟩
  · rintro ⟨lo, hi, cb, cc, min, outside⟩
    obtain ⟨first, surrogate⟩ := (ranges cc).mp ⟨min, outside⟩
    exact ⟨lo, hi, cb, cc, (threeLead a b lo cb).mp first, (threeSurrogate a b lo cb).mp surrogate⟩

private theorem fourLead (a b : Nat) (lo : 240 ≤ a) (cb : continuation b) :
    (16 ≤ (a - 240) * 64 + (b - 128)) ↔ (a = 240 → 144 ≤ b) := by
  unfold continuation at cb
  by_cases first : a = 240
  · subst a
    simp <;> omega
  · constructor
    · intro _ eq
      exact (first eq).elim
    · intro _
      omega

private theorem fourMaximum (a b : Nat) (lo : 240 ≤ a) (cb : continuation b) :
    ((a - 240) * 64 + (b - 128) < 272) ↔ (a < 245 ∧ (a = 244 → b < 144)) := by
  unfold continuation at cb
  by_cases before : a < 244
  · have below : (a - 240) * 64 + (b - 128) < 272 := by omega
    exact ⟨fun _ => ⟨by omega, fun eq => by omega⟩, fun _ => below⟩
  by_cases boundary : a = 244
  · subst a
    exact ⟨fun below => ⟨by decide, fun _ => by omega⟩, fun h => by
      have narrow := h.2 rfl
      omega⟩
  · constructor
    · intro below
      omega
    · rintro ⟨hi, _⟩
      omega

private theorem fourGuard (a b c d : Nat) :
    (240 ≤ a ∧ a < 245 ∧ continuation b ∧ continuation c ∧ continuation d ∧
      (a = 240 → 144 ≤ b) ∧ (a = 244 → b < 144)) ↔
    (240 ≤ a ∧ a < 248 ∧ continuation b ∧ continuation c ∧ continuation d ∧
      65536 ≤ valueFour a b c d ∧ valueFour a b c d < 1114112) := by
  let high := (a - 240) * 64 + (b - 128)
  let middle := high * 64 + (c - 128)
  have shape : valueFour a b c d = middle * 64 + (d - 128) := by
    change (a - 240) * 262144 + (b - 128) * 4096 + (c - 128) * 64 + (d - 128) =
      (((a - 240) * 64 + (b - 128)) * 64 + (c - 128)) * 64 + (d - 128)
    simp only [Nat.add_mul, Nat.mul_assoc] <;> rfl
  have ranges (cc : continuation c) (cd : continuation d) :
      (65536 ≤ valueFour a b c d ∧ valueFour a b c d < 1114112) ↔
        (16 ≤ high ∧ high < 272) := by
    unfold continuation at cc cd
    have third : c - 128 < 64 := by omega
    have fourth : d - 128 < 64 := by omega
    rw [shape]
    change (1024 * 64 ≤ middle * 64 + (d - 128) ∧ middle * 64 + (d - 128) < 17408 * 64) ↔ _
    rw [radixAtLeast middle _ 1024 fourth, radixBelow middle _ 17408 fourth]
    change (16 * 64 ≤ high * 64 + (c - 128) ∧ high * 64 + (c - 128) < 272 * 64) ↔ _
    rw [radixAtLeast high _ 16 third, radixBelow high _ 272 third]
  constructor
  · rintro ⟨lo, hi, cb, cc, cd, first, last⟩
    exact ⟨lo, by omega, cb, cc, cd, (ranges cc cd).mpr
      ⟨(fourLead a b lo cb).mpr first, (fourMaximum a b lo cb).mpr ⟨hi, last⟩⟩⟩
  · rintro ⟨lo, _, cb, cc, cd, min, max⟩
    obtain ⟨first, last⟩ := (ranges cc cd).mp ⟨min, max⟩
    obtain ⟨hi, narrow⟩ := (fourMaximum a b lo cb).mp last
    exact ⟨lo, hi, cb, cc, cd, (fourLead a b lo cb).mp first, narrow⟩

private theorem decodeTwoExact (a b : Nat) : decodeTwo a b = canonicalTwo a b := by
  simp only [decodeTwo, canonicalTwo, ← twoGuard]
  split
  · rename_i h
    rcases h with ⟨lo, hi, cont⟩
    unfold continuation at cont
    have payload : a % 32 * 64 + b % 64 = valueTwo a b := by
      unfold valueTwo
      omega
    rw [payload]
  · rfl

private theorem decodeThreeExact (a b c : Nat) : decodeThree a b c = canonicalThree a b c := by
  simp only [decodeThree, canonicalThree, ← threeGuard]
  split
  · rename_i h
    rcases h with ⟨lo, hi, cb, cc, _⟩
    unfold continuation at cb cc
    have payload : (a % 16 * 64 + b % 64) * 64 + c % 64 = valueThree a b c := by
      unfold valueThree
      omega
    rw [payload]
  · rfl

private theorem decodeFourExact (a b c d : Nat) :
    decodeFour a b c d = canonicalFour a b c d := by
  simp only [decodeFour, canonicalFour, ← fourGuard]
  split
  · rename_i h
    rcases h with ⟨lo, hi, cb, cc, cd, _⟩
    unfold continuation at cb cc cd
    have payload :
        ((a % 8 * 64 + b % 64) * 64 + c % 64) * 64 + d % 64 = valueFour a b c d := by
      unfold valueFour
      omega
    rw [payload]
  · rfl

-- The second component counts continuation bytes. The initial byte has
-- already been removed, even on rejection. Truncation matches no candidate.
private def decodeHead (a : UInt8) (rest : Bytes) : Option (Nat × Nat) :=
  if a.toNat < 128 then some (a.toNat, 0)
  else if a.toNat < 224 then
    match rest with
    | b :: _ => (decodeTwo a.toNat b.toNat).map (fun v => (v, 1))
    | _ => none
  else if a.toNat < 240 then
    match rest with
    | b :: c :: _ => (decodeThree a.toNat b.toNat c.toNat).map (fun v => (v, 2))
    | _ => none
  else
    match rest with
    | b :: c :: d :: _ => (decodeFour a.toNat b.toNat c.toNat d.toNat).map (fun v => (v, 3))
    | _ => none

-- Lead tags are disjoint, so each width can be tried in increasing order.
-- A failed candidate cannot hide a canonical prefix of another width.
private def canonicalHead (a : UInt8) (rest : Bytes) : Option (Nat × Nat) :=
  if a.toNat < 128 then some (a.toNat, 0)
  else if a.toNat < 224 then
    match rest with
    | b :: _ => (canonicalTwo a.toNat b.toNat).map (fun v => (v, 1))
    | _ => none
  else if a.toNat < 240 then
    match rest with
    | b :: c :: _ => (canonicalThree a.toNat b.toNat c.toNat).map (fun v => (v, 2))
    | _ => none
  else
    match rest with
    | b :: c :: d :: _ => (canonicalFour a.toNat b.toNat c.toNat d.toNat).map (fun v => (v, 3))
    | _ => none

private theorem headExact (a : UInt8) (rest : Bytes) :
    decodeHead a rest = canonicalHead a rest := by
  simp only [decodeHead, canonicalHead, decodeTwoExact, decodeThreeExact, decodeFourExact]

-- Re-encoding takes the disjoint base-64 fields of the scalar. The source
-- invalid-rune guard is unreachable for values from an accepted prefix.
private def utf8Digits (v : Nat) : List Nat :=
  if v < 128 then [v]
  else if v < 2048 then [192 + v / 64, 128 + v % 64]
  else if v < 65536 then [224 + v / 4096, 128 + (v / 64) % 64, 128 + v % 64]
  else [240 + v / 262144, 128 + (v / 4096) % 64, 128 + (v / 64) % 64, 128 + v % 64]

private def utf8Bytes (v : Nat) : Bytes :=
  (utf8Digits v).map UInt8.ofNat

private theorem byteRoundTrip (a : UInt8) : UInt8.ofNat a.toNat = a := by
  apply UInt8.toNat_inj.mp
  simp

private theorem twoInverse {a b v : Nat} (h : canonicalTwo a b = some v) :
    v < 2048 ∧ utf8Digits v = [a, b] := by
  simp only [canonicalTwo] at h
  split at h
  · rename_i good
    have eq : valueTwo a b = v := Option.some.inj h
    rcases good with ⟨lo, hi, cb, min⟩
    unfold continuation at cb
    unfold valueTwo at eq min
    have low : ¬ v < 128 := by omega
    have high : v < 2048 := by omega
    have lead : 192 + v / 64 = a := by omega
    have next : 128 + v % 64 = b := by omega
    exact ⟨high, by simp only [utf8Digits, ite_eq_right low, ite_eq_left high, lead, next]⟩
  · cases h

private theorem threeInverse {a b c v : Nat} (h : canonicalThree a b c = some v) :
    v < 65536 ∧ (v < 55296 ∨ 57344 ≤ v) ∧ utf8Digits v = [a, b, c] := by
  simp only [canonicalThree] at h
  split at h
  · rename_i good
    have eq : valueThree a b c = v := Option.some.inj h
    rcases good with ⟨lo, hi, cb, cc, min, nonsurrogate⟩
    unfold continuation at cb cc
    unfold valueThree at eq min
    have low : ¬ v < 128 := by omega
    have medium : ¬ v < 2048 := by omega
    have high : v < 65536 := by omega
    have lead : 224 + v / 4096 = a := by omega
    have second : 128 + (v / 64) % 64 = b := by omega
    have third : 128 + v % 64 = c := by omega
    exact ⟨high, by rwa [← eq], by
      simp only [utf8Digits, ite_eq_right low, ite_eq_right medium, ite_eq_left high, lead, second, third]⟩
  · cases h

private theorem fourInverse {a b c d v : Nat} (h : canonicalFour a b c d = some v) :
    65536 ≤ v ∧ v < 1114112 ∧ utf8Digits v = [a, b, c, d] := by
  simp only [canonicalFour] at h
  split at h
  · rename_i good
    have eq : valueFour a b c d = v := Option.some.inj h
    rcases good with ⟨lo, hi, cb, cc, cd, min, max⟩
    unfold continuation at cb cc cd
    unfold valueFour at eq min max
    have small : ¬ v < 128 := by omega
    have medium : ¬ v < 2048 := by omega
    have bmp : ¬ v < 65536 := by omega
    have lead : 240 + v / 262144 = a := by omega
    have second : 128 + (v / 4096) % 64 = b := by omega
    have third : 128 + (v / 64) % 64 = c := by omega
    have fourth : 128 + v % 64 = d := by omega
    exact ⟨by omega, by omega, by
      simp only [utf8Digits, ite_eq_right small, ite_eq_right medium, ite_eq_right bmp, lead, second, third, fourth]⟩
  · cases h

private theorem headInverse {a : UInt8} {rest : Bytes} {v k : Nat}
    (h : canonicalHead a rest = some (v, k)) :
    k ≤ rest.length ∧ (k < 3 → v < 65536) ∧ v < 1114112 ∧
      (v < 55296 ∨ 57344 ≤ v) ∧ utf8Bytes v = a :: rest.take k := by
  unfold canonicalHead at h
  split at h
  · rename_i ascii
    cases h
    refine ⟨by omega, by omega, by omega, Or.inl (by omega), ?_⟩
    simp [utf8Bytes, utf8Digits, ascii]
  · split at h
    · cases rest with
      | nil => cases h
      | cons b rest =>
        cases candidate : canonicalTwo a.toNat b.toNat with
        | none => simp [candidate] at h
        | some n =>
          have fields : (n, 1) = (v, k) := by simpa [candidate] using h
          have scalarEq : n = v := congrArg Prod.fst fields
          have widthEq : 1 = k := congrArg Prod.snd fields
          subst n
          subst k
          obtain ⟨small, bytes⟩ := twoInverse candidate
          exact ⟨by simp only [List.length_cons]; omega, by omega, by omega, Or.inl (by omega), by
            simp [utf8Bytes, bytes, List.take]⟩
    · split at h
      · cases rest with
        | nil => cases h
        | cons b rest =>
          cases rest with
          | nil => cases h
          | cons c rest =>
            cases candidate : canonicalThree a.toNat b.toNat c.toNat with
            | none => simp [candidate] at h
            | some n =>
              have fields : (n, 2) = (v, k) := by simpa [candidate] using h
              have scalarEq : n = v := congrArg Prod.fst fields
              have widthEq : 2 = k := congrArg Prod.snd fields
              subst n
              subst k
              obtain ⟨small, nonsurrogate, bytes⟩ := threeInverse candidate
              exact ⟨by simp only [List.length_cons]; omega, fun _ => small, by omega,
                nonsurrogate, by simp [utf8Bytes, bytes, List.take]⟩
      · cases rest with
        | nil => cases h
        | cons b rest =>
          cases rest with
          | nil => cases h
          | cons c rest =>
            cases rest with
            | nil => cases h
            | cons d rest =>
              cases candidate : canonicalFour a.toNat b.toNat c.toNat d.toNat with
              | none => simp [candidate] at h
              | some n =>
                have fields : (n, 3) = (v, k) := by simpa [candidate] using h
                have scalarEq : n = v := congrArg Prod.fst fields
                have widthEq : 3 = k := congrArg Prod.snd fields
                subst n
                subst k
                obtain ⟨min, max, bytes⟩ := fourInverse candidate
                exact ⟨by simp only [List.length_cons]; omega, by omega, max, Or.inr (by omega), by
                  simp [utf8Bytes, bytes, List.take]⟩

private def writeHexDigit (d : Nat) : UInt8 :=
  (literal "0123456789abcdef").getD d 0

private def hexDigit (d : Nat) : UInt8 :=
  UInt8.ofNat (if d < 10 then 48 + d else 87 + d)

private theorem hexDigitExact (d : Nat) (h : d < 16) : writeHexDigit d = hexDigit d := by
  have index : d = 0 ∨ d = 1 ∨ d = 2 ∨ d = 3 ∨ d = 4 ∨ d = 5 ∨ d = 6 ∨ d = 7 ∨
      d = 8 ∨ d = 9 ∨ d = 10 ∨ d = 11 ∨ d = 12 ∨ d = 13 ∨ d = 14 ∨ d = 15 := by omega
  rcases index with h0 | h1 | h2 | h3 | h4 | h5 | h6 | h7 |
      h8 | h9 | h10 | h11 | h12 | h13 | h14 | h15 <;> subst d <;> rfl

private theorem nibbleExact (n : Nat) :
    writeHexDigit (n % 16) = hexDigit (n % 16) :=
  hexDigitExact _ (Nat.mod_lt _ (by decide))

-- Shifting right by 12, 8, 4 or 0 and masking with F gives these
-- four quotient residues. The writer emits the prefix and each byte separately.
private def unitWrites (u : Nat) : List Bytes :=
  [[92, 117], [writeHexDigit ((u / 4096) % 16)], [writeHexDigit ((u / 256) % 16)],
    [writeHexDigit ((u / 16) % 16)], [writeHexDigit (u % 16)]]

private def hexUnit (u : Nat) : Bytes :=
  let q := u / 16
  let p := q / 16
  [92, 117, hexDigit ((p / 16) % 16), hexDigit (p % 16), hexDigit (q % 16), hexDigit (u % 16)]

private theorem unitExact (u : Nat) : (unitWrites u).flatten = hexUnit u := by
  have h1 : ((u / 16) / 16) = u / 256 := by omega
  have h2 : (u / 256) / 16 = u / 4096 := by omega
  simp only [unitWrites, hexUnit, h1, h2, nibbleExact] <;> rfl

private def controlWrites (v : Nat) : List Bytes :=
  if v = 8 then [[92, 98]]
  else if v = 12 then [[92, 102]]
  else if v = 10 then [[92, 110]]
  else if v = 13 then [[92, 114]]
  else if v = 9 then [[92, 116]]
  else [[92, 117, 48, 48], [writeHexDigit ((v / 16) % 16)], [writeHexDigit (v % 16)]]

private def controlBytes (v : Nat) : Bytes :=
  if v = 8 then [92, 98]
  else if v = 12 then [92, 102]
  else if v = 10 then [92, 110]
  else if v = 13 then [92, 114]
  else if v = 9 then [92, 116]
  else hexUnit v

private theorem controlExact (v : Nat) (small : v < 32) :
    (controlWrites v).flatten = controlBytes v := by
  unfold controlWrites controlBytes
  split <;> try rfl
  split <;> try rfl
  split <;> try rfl
  split <;> try rfl
  split <;> try rfl
  have zero : (v / 16) / 16 = 0 := by omega
  simp only [hexUnit, zero, nibbleExact] <;> rfl

private def runeWrites (t : Ranges) (v : Nat) : List Bytes :=
  if v = 34 ∨ v = 92 then [[92], [UInt8.ofNat v]]
  else if printable t v then [utf8Bytes v]
  else if v < 32 then controlWrites v
  else if v < 65536 then unitWrites v
  else
    let d := v - 65536
    unitWrites (55296 + (d / 1024) % 1024) ++ unitWrites (56320 + d % 1024)

private def quoteSpan (t : Ranges) (v : Nat) (span : Bytes) : Bytes :=
  if v = 34 then [92, 34]
  else if v = 92 then [92, 92]
  else if printable t v then span
  else if v < 32 then controlBytes v
  else if v < 65536 then hexUnit v
  else hexUnit (55296 + (v - 65536) / 1024) ++ hexUnit (56320 + (v - 65536) % 1024)

private theorem spanExact (t : Ranges) (v : Nat) (span : Bytes) (fits : v < 1114112)
    (encoded : utf8Bytes v = span) : (runeWrites t v).flatten = quoteSpan t v span := by
  by_cases quote : v = 34
  · subst v
    rfl
  by_cases slash : v = 92
  · subst v
    rfl
  simp only [runeWrites, quoteSpan, quote, slash, false_or, ite_false]
  split
  · change utf8Bytes v ++ [] = span
    simpa only [List.append_nil] using encoded
  · split
    · exact controlExact v (by assumption)
    · split
      · exact unitExact v
      · have high : ((v - 65536) / 1024) % 1024 = (v - 65536) / 1024 := by omega
        rw [high, List.flatten_append, unitExact, unitExact]

private theorem controlBound (v : Nat) : (controlBytes v).length ≤ 6 := by
  unfold controlBytes
  split <;> try decide
  split <;> try decide
  split <;> try decide
  split <;> try decide
  split
  · decide
  · exact (Nat.le_refl 6 : 6 ≤ 6)

private theorem spanBound (t : Ranges) (v : Nat) (span : Bytes) (width : span.length ≤ 4) :
    (quoteSpan t v span).length ≤ (if v < 65536 then 6 else 12) := by
  by_cases quote : v = 34
  · subst v
    change 2 ≤ 6
    decide
  by_cases slash : v = 92
  · subst v
    change 2 ≤ 6
    decide
  by_cases bmp : v < 65536
  · simp only [quoteSpan, quote, slash, ite_false, ite_eq_left bmp]
    split
    · omega
    · split
      · exact controlBound v
      · simp [hexUnit]
  · simp only [quoteSpan, quote, slash, ite_false, ite_eq_right bmp]
    split
    · omega
    · have large : ¬ v < 32 := by omega
      simp [large, hexUnit]

private def replacement : Bytes := [239, 191, 189]

-- Length is a fuel for the number of iterations, not an input limit.
-- A step consumes one byte plus its accepted continuation count.
private def qBody (t : Ranges) : Nat → Bytes → List Bytes
  | 0, _ | _, [] => []
  | fuel + 1, a :: rest =>
    match decodeHead a rest with
    | none => replacement :: qBody t fuel rest
    | some (v, k) => runeWrites t v ++ qBody t fuel (rest.drop k)

private def quoteBody (t : Ranges) : Nat → Bytes → Bytes
  | 0, _ | _, [] => []
  | fuel + 1, a :: rest =>
    match canonicalHead a rest with
    | none => [239, 191, 189] ++ quoteBody t fuel rest
    | some (v, k) => quoteSpan t v (a :: rest.take k) ++ quoteBody t fuel (rest.drop k)

private def qWrites (t : Ranges) (x : Bytes) : List Bytes :=
  [[34]] ++ qBody t x.length x ++ [[34]]

private def quoted (t : Ranges) (x : Bytes) : Bytes :=
  [34] ++ quoteBody t x.length x ++ [34]

private theorem bodyExact (t : Ranges) (fuel : Nat) (x : Bytes) (enough : x.length ≤ fuel) :
    (qBody t fuel x).flatten = quoteBody t fuel x ∧
      (quoteBody t fuel x).length ≤ 6 * x.length := by
  induction fuel generalizing x with
  | zero =>
    cases x with
    | nil => exact ⟨rfl, Nat.le_refl 0⟩
    | cons a rest => simp at enough
  | succ fuel ih =>
    cases x with
    | nil => exact ⟨rfl, Nat.le_refl 0⟩
    | cons a rest =>
      simp only [List.length_cons] at enough
      have restFuel : rest.length ≤ fuel := by omega
      simp only [qBody, quoteBody, headExact]
      cases step : canonicalHead a rest with
      | none =>
        obtain ⟨equal, bound⟩ := ih rest restFuel
        refine ⟨?_, ?_⟩
        · change replacement ++ (qBody t fuel rest).flatten =
            [239, 191, 189] ++ quoteBody t fuel rest
          rw [equal, replacement]
        · simp only [List.length_append, List.length_cons, List.length_nil]
          omega
      | some p =>
        obtain ⟨v, k⟩ := p
        obtain ⟨hasBytes, small, fits, _, inverse⟩ := headInverse step
        have suffixLength : (rest.drop k).length = rest.length - k := by simp
        have suffixFuel : (rest.drop k).length ≤ fuel := by omega
        obtain ⟨equal, bound⟩ := ih (rest.drop k) suffixFuel
        have spanWidth : (a :: rest.take k).length ≤ 4 := by
          rw [← inverse]
          simp only [utf8Bytes, List.length_map, utf8Digits]
          split
          · exact (by decide : 1 ≤ 4)
          split
          · exact (by decide : 2 ≤ 4)
          split
          · exact (by decide : 3 ≤ 4)
          · exact Nat.le_refl 4
        have cost := spanBound t v (a :: rest.take k) spanWidth
        have charge : (quoteSpan t v (a :: rest.take k)).length ≤ 6 * (k + 1) := by
          by_cases short : k < 3
          · rw [ite_eq_left (small short)] at cost
            omega
          · split at cost <;> omega
        refine ⟨?_, ?_⟩
        · rw [List.flatten_append, spanExact t v _ fits inverse, equal]
        · simp only [List.length_append, List.length_cons]
          omega

private theorem qExact (t : Ranges) (x : Bytes) :
    (qWrites t x).flatten = quoted t x ∧ (quoted t x).length ≤ 2 + 6 * x.length := by
  obtain ⟨equal, bound⟩ := bodyExact t x.length x (Nat.le_refl _)
  constructor
  · simp [qWrites, quoted, List.flatten_append, equal]
  · simp only [quoted, List.length_append, List.length_cons, List.length_nil]
    omega

private theorem identifierBody (t : Ranges) (fuel : Nat) (x : Bytes)
    (enough : x.length ≤ fuel) (id : x.all idByte = true) : quoteBody t fuel x = x := by
  induction fuel generalizing x with
  | zero =>
    cases x with
    | nil => rfl
    | cons a rest => simp at enough
  | succ fuel ih =>
    cases x with
    | nil => rfl
    | cons a rest =>
      simp only [List.all_cons, Bool.and_eq_true] at id
      have good := id.1
      simp only [idByte, decide_eq_true_eq] at good
      have ascii : a.toNat < 128 := by omega
      have latin : a.toNat ≤ 255 := by omega
      have quote : a.toNat ≠ 34 := by omega
      have slash : a.toNat ≠ 92 := by omega
      have print : printable t a.toNat = true := by
        simp only [printable, ite_eq_left latin, decide_eq_true_eq]
        exact Or.inl ⟨by omega, by omega⟩
      have restFuel : rest.length ≤ fuel := by
        simp only [List.length_cons] at enough
        omega
      simp [quoteBody, canonicalHead, ascii, quoteSpan, quote, slash, print,
        ih rest restFuel id.2]

private theorem identifierQuoted (t : Ranges) (x : Bytes) (id : identifier x = true) :
    (qWrites t x).flatten = [34] ++ x ++ [34] := by
  simp only [identifier, Bool.and_eq_true] at id
  rw [(qExact t x).1, quoted, identifierBody t x.length x (Nat.le_refl _) id.2]

-- Actual utf8.valid_string success corresponds to this predicate through
-- the accepted prefix ranges above. Inputs.utf8Valid remains abstract in D.
private inductive CanonicalUtf8 : Bytes → Prop where
  | empty : CanonicalUtf8 []
  | next {a rest v k} : canonicalHead a rest = some (v, k) →
      CanonicalUtf8 (rest.drop k) → CanonicalUtf8 (a :: rest)

-- A certificate for a wholly canonical input gives a successful decode at
-- each step of the native-style scan, including a literal U+FFFD at width 3.
private inductive DecodesWithoutReplacement : Bytes → Prop where
  | empty : DecodesWithoutReplacement []
  | next {a rest v k} : decodeHead a rest = some (v, k) →
      DecodesWithoutReplacement (rest.drop k) → DecodesWithoutReplacement (a :: rest)

private theorem validUtf8Decodes {x : Bytes} (valid : CanonicalUtf8 x) :
    DecodesWithoutReplacement x := by
  induction valid with
  | empty => exact .empty
  | next head _ ih => exact .next ((headExact _ _).trans head) ih

private def writeDecimalDigit (d : Nat) : UInt8 :=
  (literal "0123456789").getD d 0

private def decimalDigit (d : Nat) : UInt8 :=
  UInt8.ofNat (48 + d)

private theorem decimalDigitExact (d : Nat) (h : d < 10) :
    writeDecimalDigit d = decimalDigit d := by
  have index : d = 0 ∨ d = 1 ∨ d = 2 ∨ d = 3 ∨ d = 4 ∨
      d = 5 ∨ d = 6 ∨ d = 7 ∨ d = 8 ∨ d = 9 := by omega
  rcases index with h0 | h1 | h2 | h3 | h4 | h5 | h6 | h7 | h8 | h9 <;> subst d <;> rfl

private def pairDigits (n : Nat) : Bytes :=
  [writeDecimalDigit (n / 10), writeDecimalDigit (n % 10)]

private def leadingDigits (n : Nat) : Bytes :=
  if 10 ≤ n then pairDigits n else [writeDecimalDigit n]

-- The base-100 loop prepends the leading group to the suffix pair. With
-- 1 ≤ n ≤ 1000 the loop has at most one iteration and the final group fits
-- in two slots. These are the populated bytes at the end of the scratch.
private def integerSuffix (n : Nat) : Bytes :=
  if 100 ≤ n then leadingDigits (n / 100) ++ pairDigits (n % 100)
  else leadingDigits n

private def nWrites (n : Int) : Option Bytes :=
  if 1 ≤ n ∧ n ≤ 1000 then some ((integerSuffix n.toNat).take 40) else none

-- Independent decimal specification. Divide by ten until the leading
-- digit, emitting remainders in reverse order of discovery.
private def decimalLoop : Nat → Nat → Bytes
  | 0, _ => []
  | fuel + 1, n =>
    if n < 10 then [decimalDigit n]
    else decimalLoop fuel (n / 10) ++ [decimalDigit (n % 10)]

private def decimal (n : Nat) : Bytes :=
  decimalLoop (n + 1) n

private theorem leadingExact (fuel n : Nat) (h : n < 100) :
    leadingDigits n = decimalLoop (fuel + 2) n := by
  by_cases small : n < 10
  · have first : ¬ 10 ≤ n := by omega
    simp only [leadingDigits, ite_eq_right first, decimalLoop, ite_eq_left small, decimalDigitExact n small]
  · have first : 10 ≤ n := by omega
    have tens : n / 10 < 10 := by omega
    have ones : n % 10 < 10 := by omega
    simp only [leadingDigits, ite_eq_left first, pairDigits, decimalLoop, ite_eq_right small, ite_eq_left tens,
      decimalDigitExact _ tens, decimalDigitExact _ ones] <;> rfl

private theorem lastPair (fuel n : Nat) (h : 100 ≤ n) :
    decimalLoop (fuel + 2) n =
      decimalLoop fuel (n / 100) ++
        [decimalDigit ((n % 100) / 10), decimalDigit ((n % 100) % 10)] := by
  have first : ¬ n < 10 := by omega
  have second : ¬ n / 10 < 10 := by omega
  have q : (n / 10) / 10 = n / 100 := by omega
  have tens : (n / 10) % 10 = (n % 100) / 10 := by omega
  have ones : n % 10 = (n % 100) % 10 := by omega
  simp only [decimalLoop, ite_eq_right first, ite_eq_right second, q, tens, ones, List.append_assoc] <;> rfl

private theorem suffixExact (n : Nat) (lo : 1 ≤ n) (hi : n ≤ 1000) :
    integerSuffix n = decimal n := by
  by_cases paired : 100 ≤ n
  · have fuel : n + 1 = (n - 3 + 2) + 2 := by omega
    have lead : n / 100 < 100 := by omega
    have tens : (n % 100) / 10 < 10 := by omega
    have ones : (n % 100) % 10 < 10 := by omega
    rw [integerSuffix, ite_eq_left paired, decimal, fuel, lastPair _ _ paired,
      ← leadingExact (n - 3) _ lead]
    simp only [pairDigits, decimalDigitExact _ tens, decimalDigitExact _ ones]
  · have fuel : n + 1 = (n - 1) + 2 := by omega
    have lead : n < 100 := by omega
    rw [integerSuffix, ite_eq_right paired, decimal, fuel]
    exact leadingExact _ _ lead

private theorem leadingLength (n : Nat) :
    1 ≤ (leadingDigits n).length ∧ (leadingDigits n).length ≤ 2 := by
  unfold leadingDigits
  split
  · exact (by decide : 1 ≤ 2 ∧ 2 ≤ 2)
  · exact (by decide : 1 ≤ 1 ∧ 1 ≤ 2)

private theorem suffixLength (n : Nat) :
    1 ≤ (integerSuffix n).length ∧ (integerSuffix n).length ≤ 4 := by
  unfold integerSuffix
  split
  · obtain ⟨lo, hi⟩ := leadingLength (n / 100)
    simp only [List.length_append, pairDigits, List.length_cons, List.length_nil]
    constructor <;> omega
  · obtain ⟨lo, hi⟩ := leadingLength n
    exact ⟨lo, by omega⟩

-- Write indices are in 136..139, and the exact populated suffix fits the
-- 40-byte copy target. There is no sign, prefix, or terminator in the view.
private theorem integerStorage (n : Nat) :
    136 ≤ 140 - (integerSuffix n).length ∧
      140 - (integerSuffix n).length ≤ 139 ∧
      1 ≤ (integerSuffix n).length ∧ (integerSuffix n).length ≤ 4 := by
  obtain ⟨lo, hi⟩ := suffixLength n
  exact ⟨by omega, by omega, lo, hi⟩

private theorem copyWhole (xs : Bytes) (room : Nat) (fits : xs.length ≤ room) :
    xs.take room = xs := by
  induction xs generalizing room with
  | nil => cases room <;> rfl
  | cons a xs ih =>
    cases room with
    | zero => simp at fits
    | succ room =>
      have enough : xs.length ≤ room := by
        simp only [List.length_cons] at fits
        omega
      change a :: xs.take room = a :: xs
      rw [ih room enough]

private theorem nExact (n : Int) (lo : 1 ≤ n) (hi : n ≤ 1000) :
    nWrites n = some (decimal n.toNat) ∧
      1 ≤ (decimal n.toNat).length ∧ (decimal n.toNat).length ≤ 4 := by
  have natLo : 1 ≤ n.toNat := by omega
  have natHi : n.toNat ≤ 1000 := by omega
  obtain ⟨_, _, lenLo, lenHi⟩ := integerStorage n.toNat
  have copyFits : (integerSuffix n.toNat).length ≤ 40 := by omega
  have copy := copyWhole (integerSuffix n.toNat) 40 copyFits
  have exactSuffix := suffixExact n.toNat natLo natHi
  refine ⟨by rw [nWrites, ite_eq_left ⟨lo, hi⟩, copy, exactSuffix], ?_⟩
  rw [← exactSuffix]
  exact ⟨lenLo, lenHi⟩

private def scalar (t : Ranges) : Codec :=
  ⟨fun x => some (qWrites t x).flatten, nWrites⟩

private def specifiedScalar (t : Ranges) : Codec :=
  ⟨fun x => some (quoted t x),
    fun n => if 1 ≤ n ∧ n ≤ 1000 then some (decimal n.toNat) else none⟩

private theorem scalarAgrees (t : Ranges) : scalar t = specifiedScalar t := by
  have str : (fun x => some (qWrites t x).flatten) = fun x => some (quoted t x) := by
    funext x
    rw [(qExact t x).1]
  have num : nWrites =
      fun n => if 1 ≤ n ∧ n ≤ 1000 then some (decimal n.toNat) else none := by
    funext n
    by_cases guard : 1 ≤ n ∧ n ≤ 1000
    · rw [ite_eq_left guard]
      exact (nExact n guard.1 guard.2).1
    · simp [nWrites, guard]
  unfold scalar specifiedScalar
  rw [str, num]

private theorem savedAtoms {V : Type} {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} (t : Ranges)
    (saved : D (upstream u) v s r) : AtomsOK (scalar t) r := by
  obtain ⟨op, _, operation, valid, sink⟩ := savedGuard saved
  have facts := savedFacts operation valid sink
  have string (x : Bytes) : StringOK (scalar t) x := by
    obtain ⟨equal, bound⟩ := qExact t x
    exact ⟨quoted t x, congrArg some equal, bound⟩
  refine ⟨string r.tail.id, ?_, fun _ => string r.tail.cursor,
    fun _ => string r.tail.destination⟩
  intro positive
  have limit : r.tail.size ≤ 1000 := by
    by_cases tasks : op = .tasksList
    · have page : 0 ≤ r.tail.size ∧ r.tail.size ≤ 1000 := by
        simpa only [paging, ite_eq_left tasks] using facts.page
      exact page.2
    · have noSize := (noPage facts tasks).1
      omega
  have lo : 1 ≤ r.tail.size := by omega
  exact ⟨decimal r.tail.size.toNat, (nExact r.tail.size lo limit).1,
    (nExact r.tail.size lo limit).2⟩

private theorem savedScalarImage {V : Type} {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} (t : Ranges)
    (saved : D (upstream u) v s r) :
    ∃ op i b, r.readerOp = some op ∧ ByteWitness (upstream u) r s.fields op i ∧
      buildVars u (scalar t) r = some b ∧ varImage (scalar t) r = some b ∧
      buildVars u (specifiedScalar t) r = some b ∧ varImage (specifiedScalar t) r = some b ∧
      0 < b.length ∧ b.length ≤ 65536 := by
  obtain ⟨op, i, b, operation, doc, built, image, positive, bounded⟩ :=
    generatedDocumentAndVariables saved (savedAtoms t saved)
  have eq := scalarAgrees t
  refine ⟨op, i, b, operation, doc, built, image, ?_, ?_, positive, bounded⟩
  · rwa [← eq]
  · rwa [← eq]

-- Same reviewed saved domain and hand-authored image literals. No fixture
-- scalar substitutions are used. These ASCII cases are uniform in t.
private theorem scalarFixtureImage (t : Ranges) (f : Fixture) :
    varImage (scalar t) (fixtureRequest f) = some (fixtureBytes f) := by
  rw [scalarAgrees]
  cases f <;> rfl

private theorem scalarLiteralFixtures (t : Ranges) (f : Fixture) :
    D (upstream fixtureInputs) (fixtureView f) (fixtureSelection f) (fixtureRequest f) ∧
      buildVars fixtureInputs (scalar t) (fixtureRequest f) = some (fixtureBytes f) ∧
      varImage (scalar t) (fixtureRequest f) = some (fixtureBytes f) := by
  have saved := concreteSaved f
  have image := scalarFixtureImage t f
  -- Reuse builder correspondence instead of reducing every buffer append.
  obtain ⟨b, built, observed, _, _⟩ := generatedVariableImage saved (savedAtoms t saved)
  have bytes : b = fixtureBytes f := Option.some.inj (observed.symm.trans image)
  exact ⟨saved, built.trans (congrArg some bytes), image⟩

-- The abstract validity predicate in D can admit a malformed cursor.
-- A production text check rejects it, but the Q lemma still models its bytes.
private def malformedOptions : Options :=
  { fixtureOptions .tasksCursor with
    value := fun k => if k = .cursor then [255] else (fixtureOptions .tasksCursor).value k }

private def malformedSelection : Selection Options :=
  { fixtureSelection .tasksCursor with
    parsed := { fixtureParsed .tasksCursor with tail := malformedOptions } }

private def malformedInputs : Inputs Fixture :=
  { fixtureInputs with
    selectRest := fun _ => some malformedSelection.parsed
    utf8Valid := fun _ => true }

private def malformedRequest : Request R :=
  ⟨some .tasksList, { fixtureTail .tasksCursor with cursor := [255] }⟩

private theorem malformedSaved (t : Ranges) :
    D (upstream malformedInputs) (fixtureView .tasksCursor) malformedSelection malformedRequest ∧
    (scalar t).str malformedRequest.tail.cursor = some [34, 239, 191, 189, 34] := by
  have selected : wrikeSelection (upstream malformedInputs) (fixtureView .tasksCursor) =
      some malformedSelection := rfl
  have requested : directRequest (upstream malformedInputs) malformedSelection =
      some malformedRequest := rfl
  exact ⟨⟨selected, rfl, requested⟩, rfl⟩

-- Literal controls for both encodings. This small table is a mathematical
-- witness only. It does not stand in for the complete audited print table.
private def witnessRanges : Ranges :=
  [(233, 233), (837, 837), (65533, 65533), (128512, 128512)]

private theorem quoteLiteralWitnesses :
    (qWrites witnessRanges [34, 92, 47, 39, 32, 60, 62, 38]).flatten =
      literal "\"\\\"\\\\/' <>&\"" ∧
    (qWrites witnessRanges [8, 12, 10, 13, 9, 31, 127]).flatten =
      literal "\"\\b\\f\\n\\r\\t\\u001f\\u007f\"" ∧
    (qWrites witnessRanges [194, 160, 195, 169, 204, 128, 205, 133, 226, 128, 168,
      226, 128, 169, 239, 187, 191]).flatten =
      literal "\"\\u00a0" ++ [195, 169] ++ literal "\\u0300" ++ [205, 133] ++
        literal "\\u2028\\u2029\\ufeff\"" ∧
    (qWrites witnessRanges [240, 159, 152, 128, 244, 143, 191, 191]).flatten =
      [34, 240, 159, 152, 128] ++ literal "\\udbff\\udfff\"" ∧
    (qWrites witnessRanges [237, 160, 128, 239, 191, 189, 194, 65, 244, 144, 128, 128]).flatten =
      [34, 239, 191, 189, 239, 191, 189, 239, 191, 189, 239, 191, 189, 239, 191, 189,
        65, 239, 191, 189, 239, 191, 189, 239, 191, 189, 239, 191, 189, 34] ∧
    (qWrites [] [239, 191, 189, 255, 240, 159]).flatten =
      literal "\"\\ufffd" ++ [239, 191, 189, 239, 191, 189, 239, 191, 189, 34] :=
  ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩

private theorem numberLiteralWitnesses :
    nWrites (-1) = none ∧ nWrites 0 = none ∧ nWrites 1 = some (literal "1") ∧
    nWrites 9 = some (literal "9") ∧ nWrites 10 = some (literal "10") ∧
    nWrites 42 = some (literal "42") ∧ nWrites 99 = some (literal "99") ∧
    nWrites 100 = some (literal "100") ∧ nWrites 101 = some (literal "101") ∧
    nWrites 109 = some (literal "109") ∧ nWrites 110 = some (literal "110") ∧
    nWrites 999 = some (literal "999") ∧ nWrites 1000 = some (literal "1000") ∧
    nWrites 1001 = none :=
  ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩

-- Read-back reference. The input to repair is the original byte stream.
private def repairLoop : Nat → Bytes → Bytes
  | 0, _ | _, [] => []
  | fuel + 1, a :: rest =>
    match canonicalHead a rest with
    | none => replacement ++ repairLoop fuel rest
    | some (_, k) => (a :: rest.take k) ++ repairLoop fuel (rest.drop k)

private def repair (x : Bytes) : Bytes := repairLoop x.length x

-- A successful head depends only on the bytes it consumed. This is used
-- when the following bytes have been repaired, and also at a token boundary.
private theorem canonicalHeadSuffix {a : UInt8} {rest : Bytes} {v k : Nat}
    (head : canonicalHead a rest = some (v, k)) (suffix : Bytes) :
    canonicalHead a (rest.take k ++ suffix) = some (v, k) := by
  unfold canonicalHead at head ⊢
  split at head
  · rename_i ascii
    cases head
    simp [ascii]
  · rename_i nonAscii
    split at head
    · rename_i two
      cases rest with
      | nil => cases head
      | cons b rest =>
        cases word : canonicalTwo a.toNat b.toNat with
        | none => simp [word] at head
        | some n =>
          have eq : (n, 1) = (v, k) := by simpa [word] using head
          have value : n = v := congrArg Prod.fst eq
          have width : 1 = k := congrArg Prod.snd eq
          subst v
          subst k
          simp only [ite_eq_right nonAscii, ite_eq_left two]
          change Option.map (fun m => (m, 1)) (canonicalTwo a.toNat b.toNat) = some (n, 1)
          rw [word] <;> rfl
    · rename_i notTwo
      split at head
      · rename_i three
        cases rest with
        | nil => cases head
        | cons b rest =>
          cases rest with
          | nil => cases head
          | cons c rest =>
            cases word : canonicalThree a.toNat b.toNat c.toNat with
            | none => simp [word] at head
            | some n =>
              have eq : (n, 2) = (v, k) := by simpa [word] using head
              have value : n = v := congrArg Prod.fst eq
              have width : 2 = k := congrArg Prod.snd eq
              subst v
              subst k
              simp only [ite_eq_right nonAscii, ite_eq_right notTwo, ite_eq_left three]
              change Option.map (fun m => (m, 2)) (canonicalThree a.toNat b.toNat c.toNat) =
                some (n, 2)
              rw [word] <;> rfl
      · rename_i notThree
        cases rest with
        | nil => cases head
        | cons b rest =>
          cases rest with
          | nil => cases head
          | cons c rest =>
            cases rest with
            | nil => cases head
            | cons d rest =>
              cases word : canonicalFour a.toNat b.toNat c.toNat d.toNat with
              | none => simp [word] at head
              | some n =>
                have eq : (n, 3) = (v, k) := by simpa [word] using head
                have value : n = v := congrArg Prod.fst eq
                have width : 3 = k := congrArg Prod.snd eq
                subst v
                subst k
                simp only [ite_eq_right nonAscii, ite_eq_right notTwo, ite_eq_right notThree]
                change Option.map (fun m => (m, 3)) (canonicalFour a.toNat b.toNat c.toNat d.toNat) =
                  some (n, 3)
                rw [word] <;> rfl

private theorem dropTakenPrefix (rest suffix : Bytes) (k : Nat)
    (fits : k ≤ rest.length) : (rest.take k ++ suffix).drop k = suffix := by
  induction k generalizing rest with
  | zero => simp
  | succ k ih =>
    cases rest with
    | nil => simp at fits
    | cons a rest =>
      exact ih rest (by simp only [List.length_cons] at fits; omega)

private theorem canonicalPrepend {a : UInt8} {rest suffix : Bytes} {v k : Nat}
    (head : canonicalHead a rest = some (v, k)) (tail : CanonicalUtf8 suffix) :
    CanonicalUtf8 ((a :: rest.take k) ++ suffix) := by
  apply CanonicalUtf8.next (canonicalHeadSuffix head suffix)
  rwa [dropTakenPrefix rest suffix k (headInverse head).1]

private theorem canonicalReplacement (suffix : Bytes) (tail : CanonicalUtf8 suffix) :
    CanonicalUtf8 (replacement ++ suffix) :=
  canonicalPrepend (a := 239) (rest := [191, 189]) (v := 65533) (k := 2) rfl tail

private theorem repairLoopProperties (fuel : Nat) (x : Bytes) (enough : x.length ≤ fuel) :
    CanonicalUtf8 (repairLoop fuel x) ∧ (repairLoop fuel x).length ≤ 3 * x.length := by
  induction fuel generalizing x with
  | zero =>
    cases x with
    | nil => exact ⟨.empty, by decide⟩
    | cons a rest => simp at enough
  | succ fuel ih =>
    cases x with
    | nil => exact ⟨.empty, Nat.le_refl 0⟩
    | cons a rest =>
      simp only [List.length_cons] at enough
      have restFuel : rest.length ≤ fuel := by omega
      simp only [repairLoop]
      cases head : canonicalHead a rest with
      | none =>
        obtain ⟨valid, bound⟩ := ih rest restFuel
        refine ⟨canonicalReplacement _ valid, ?_⟩
        simp only [List.length_append, replacement, List.length_cons, List.length_nil]
        omega
      | some step =>
        obtain ⟨v, k⟩ := step
        have fits := (headInverse head).1
        have dropped : (rest.drop k).length = rest.length - k := by simp
        have taken : (rest.take k).length = k := by
          simp [Nat.min_eq_left fits]
        obtain ⟨valid, bound⟩ := ih (rest.drop k) (by omega)
        refine ⟨canonicalPrepend head valid, ?_⟩
        simp only [List.length_append, List.length_cons, taken]
        omega

private theorem repairProperties (x : Bytes) :
    CanonicalUtf8 (repair x) ∧ (repair x).length ≤ 3 * x.length :=
  repairLoopProperties x.length x (Nat.le_refl _)

private theorem repairLoopIdentity {x : Bytes} (valid : CanonicalUtf8 x) :
    ∀ fuel, x.length ≤ fuel → repairLoop fuel x = x := by
  induction valid with
  | empty =>
    intro fuel _
    cases fuel <;> rfl
  | @next a rest v k head _ ih =>
    intro fuel enough
    cases fuel with
    | zero => simp at enough
    | succ fuel =>
      simp only [List.length_cons] at enough
      have dropped : (rest.drop k).length = rest.length - k := by simp
      rw [repairLoop, head]
      change a :: (rest.take k ++ repairLoop fuel (rest.drop k)) = a :: rest
      rw [ih fuel (by omega), List.take_append_drop]

private theorem repairIdentity {x : Bytes} (valid : CanonicalUtf8 x) : repair x = x :=
  repairLoopIdentity valid x.length (Nat.le_refl _)

private theorem repairLiteralWitnesses :
    repair [255] = replacement ∧
    repair [237, 160, 128] = replacement ++ replacement ++ replacement ∧
    repair [194, 65, 240, 159] = replacement ++ [65] ++ replacement ++ replacement ∧
    repair [239, 191, 189] = [239, 191, 189] :=
  ⟨rfl, rfl, rfl, rfl⟩

-- Consumers classify bytes and accumulate a positional value independently
-- of the encoder's digit table and bit masks.
private def readHexDigit (c : UInt8) : Option Nat :=
  let n := c.toNat
  if 48 ≤ n ∧ n ≤ 57 then some (n - 48)
  else if 65 ≤ n ∧ n ≤ 70 then some (n - 65 + 10)
  else if 97 ≤ n ∧ n ≤ 102 then some (n - 97 + 10)
  else none

private def readHexDigits : Nat → Nat → Bytes → Option (Nat × Bytes)
  | 0, word, bytes => some (word, bytes)
  | _ + 1, _, [] => none
  | fuel + 1, word, c :: rest => do
    let digit ← readHexDigit c
    readHexDigits fuel (word * 16 + digit) rest

private def shortEscape (c : UInt8) : Option UInt8 :=
  match c.toNat with
  | 34 => some 34
  | 92 => some 92
  | 47 => some 47
  | 98 => some 8
  | 102 => some 12
  | 110 => some 10
  | 114 => some 13
  | 116 => some 9
  | _ => none

private def asciiRunByte (c : UInt8) : Bool :=
  decide (32 ≤ c.toNat ∧ c.toNat < 128 ∧ c ≠ 34 ∧ c ≠ 92)

-- Scalar specification of plain_run_end. The unaligned eight-byte shortcut
-- still requires refinement against these stopping conditions.
private def asciiRun : Bytes → Bytes × Bytes
  | [] => ([], [])
  | c :: rest =>
    if asciiRunByte c then
      let (p, z) := asciiRun rest
      (c :: p, z)
    else ([], c :: rest)

private def runeTail (c : UInt8) (rest : Bytes) : Bytes :=
  match decodeHead c rest with
  | none => rest
  | some (_, k) => rest.drop k

-- A rejected digit stays current. On success the fourth digit also stays
-- current and the plain run sees it. The scanner discards the escape verdict.
private def skipHexForScan : Nat → Bytes → Bytes
  | 0, bytes => bytes
  | _ + 1, [] => []
  | fuel + 1, c :: rest =>
    if (readHexDigit c).isSome && decide (0 < fuel) then skipHexForScan fuel rest
    else c :: rest

-- scan_escape advances past CR and an optional LF even in .JSON.
-- The scanner uses that advance and checks validity separately.
private def scanEscapeTail : Bytes → Bytes
  | [] => []
  | c :: rest =>
    if c == 117 then skipHexForScan 4 rest
    else if c == 13 && rest.head? == some 10 then rest.drop 1
    else runeTail c rest

private structure QuoteCandidate where
  suffix : Bytes
  closed : Bool
  escaped : Bool
  invalid : Bool

-- One iteration of the scalar loop consumes a byte, an escape's scanned
-- prefix or a UTF-8 span. Fuel is derived from the remaining source length.
private def scanCandidate : Nat → Bytes → Bool → Bool → QuoteCandidate
  | 0, bytes, escaped, invalid => ⟨bytes, false, escaped, invalid⟩
  | _, [], escaped, invalid => ⟨[], false, escaped, invalid⟩
  | fuel + 1, c :: rest, escaped, invalid =>
    if c == 10 then ⟨c :: rest, false, escaped, invalid⟩
    else if c == 34 then ⟨rest, true, escaped, invalid⟩
    else if c == 92 then scanCandidate fuel (scanEscapeTail rest) true invalid
    else if c.toNat < 32 then scanCandidate fuel rest escaped true
    else if decide (c.toNat < 128) || escaped then scanCandidate fuel rest escaped invalid
    else
      match decodeHead c rest with
      | none => scanCandidate fuel rest escaped true
      | some (_, k) => scanCandidate fuel (rest.drop k) escaped invalid

private def tokenInterior : Bytes → Option Bytes
  | [] => none
  | c :: rest =>
    if c == 34 && rest.getLast? == some 34 then some (rest.take (rest.length - 1)) else none

-- In .JSON, check_string_literal rejects a backslash followed by CR,
-- including CR followed by LF. The ASCII escape letters r and n are valid.
private def literalBodyOK : Nat → Bytes → Bool
  | _, [] => true
  | 0, _ => false
  | fuel + 1, c :: rest =>
    if c == 92 then
      match rest with
      | [] => false
      | e :: tail =>
        if e == 117 then
          match readHexDigits 4 0 tail with
          | none => false
          | some (_, z) => literalBodyOK fuel z
        else if e == 13 then false
        else (shortEscape e).isSome && literalBodyOK fuel tail
    else if c == 34 || decide (c.toNat < 32) then false
    else
      match decodeHead c rest with
      | none => false
      | some (_, k) => literalBodyOK fuel (rest.drop k)

private def scanSlow (source rest : Bytes) : Option (Bytes × Bytes) :=
  let candidate := scanCandidate rest.length rest false false
  let token := source.take (source.length - candidate.suffix.length)
  if !candidate.closed || candidate.escaped then do
    let body ← tokenInterior token
    if literalBodyOK body.length body then some (token, candidate.suffix) else none
  else if candidate.invalid then none
  else some (token, candidate.suffix)

private def scanQ (source : Bytes) : Option (Bytes × Bytes) :=
  match source with
  | [] => none
  | c :: rest =>
    if c == 34 then
      let (plain, tail) := asciiRun rest
      match tail with
      | [] => scanSlow source rest
      | e :: z =>
        if e == 34 then some (c :: (plain ++ [e]), z)
        else scanSlow source rest
    else none

private def highUnit (word : Nat) : Bool := decide (55296 ≤ word ∧ word < 56320)

private def lowUnit (word : Nat) : Bool := decide (56320 ≤ word ∧ word < 57344)

private def followingUnit : Bytes → Option (Nat × Bytes)
  | slash :: u :: rest =>
    if slash == 92 && u == 117 then readHexDigits 4 0 rest else none
  | _ => none

-- This is the wire walk over a String token. Whole-source UTF-8 and EOF
-- checks sit outside this observer. Only literal backslash-u starts a unit.
private def wireBodyOK : Nat → Bytes → Bool
  | _, [] => true
  | 0, _ => false
  | fuel + 1, c :: rest =>
    if c == 92 then
      match rest with
      | [] => false
      | e :: tail =>
        if e == 117 then
          match readHexDigits 4 0 tail with
          | none => false
          | some (word, z) =>
            if lowUnit word then false
            else if highUnit word then
              match followingUnit z with
              | none => false
              | some (low, suffix) => lowUnit low && wireBodyOK fuel suffix
            else wireBodyOK fuel z
        else (shortEscape e).isSome && wireBodyOK fuel tail
    else decide (32 ≤ c.toNat) && wireBodyOK fuel rest

private def wireString (token : Bytes) : Bool :=
  match tokenInterior token with
  | none => false
  | some body => wireBodyOK body.length body

-- unquote_plain_end copies whole canonical spans before the first escape.
private def clonePrefix : Nat → Bytes → Bytes × Bytes
  | 0, bytes => ([], bytes)
  | _ + 1, [] => ([], [])
  | fuel + 1, c :: rest =>
    if c == 34 || c == 92 || decide (c.toNat < 32) then ([], c :: rest)
    else
      match decodeHead c rest with
      | none => ([], c :: rest)
      | some (_, k) =>
        let (copied, suffix) := clonePrefix fuel (rest.drop k)
        ((c :: rest.take k) ++ copied, suffix)

private def joinUnits (hi lo : Nat) : Nat :=
  65536 + 1024 * (hi - 55296) + (lo - 56320)

private def coreRuneBytes (r : Nat) : Bytes :=
  if 55296 ≤ r ∧ r < 57344 then replacement else utf8Bytes r

private def readCoreUnit (word : Nat) (rest : Bytes) : Bytes × Bytes :=
  if highUnit word then
    match followingUnit rest with
    | some (low, z) =>
      if lowUnit low then (coreRuneBytes (joinUnits word low), z)
      else (replacement, rest)
    | none => (replacement, rest)
  else (coreRuneBytes word, rest)

-- Each step returns exactly what the copy loop writes and where it resumes.
-- A stopped copy projects to none here. This does not model a native error.
private def coreCopyStep : Bytes → Option (Bytes × Bytes)
  | [] => none
  | c :: rest =>
    if c == 92 then
      match rest with
      | [] => none
      | e :: tail =>
        if e == 117 then do
          let (word, z) ← readHexDigits 4 0 tail
          some (readCoreUnit word z)
        else if e == 39 then some ([39], tail)
        else do
          let b ← shortEscape e
          some ([b], tail)
    else if c == 34 || decide (c.toNat < 32) then none
    else
      match decodeHead c rest with
      | none => some (replacement, rest)
      | some (r, k) => some (utf8Bytes r, rest.drop k)

private def coreCopy : Nat → Bytes → Option Bytes
  | _, [] => some []
  | 0, _ => none
  | fuel + 1, c :: rest => do
    let (written, suffix) ← coreCopyStep (c :: rest)
    let tail ← coreCopy fuel suffix
    some (written ++ tail)

private def coreRead (token : Bytes) : Option Bytes := do
  let body ← tokenInterior token
  let (copied, suffix) := clonePrefix body.length body
  match suffix with
  | [] => some copied
  | _ => (coreCopy suffix.length suffix).map (copied ++ ·)

private theorem tokenLiteralWitnesses :
    scanQ (literal "\"\\uD800\\uDC00\"") =
      some (literal "\"\\uD800\\uDC00\"", []) ∧
    wireString (literal "\"\\uD800\\uDC00\"") = true ∧
    coreRead (literal "\"\\uD800\\uDC00\"") = some [240, 144, 128, 128] ∧
    scanQ (literal "\"\\\\ud800\"") = some (literal "\"\\\\ud800\"", []) ∧
    wireString (literal "\"\\\\ud800\"") = true ∧
    coreRead (literal "\"\\\\ud800\"") = some (literal "\\ud800") ∧
    scanQ (literal "\"\\u00g1\"") = none ∧
    scanQ [34, 92, 34] = none ∧
    scanQ [34, 65, 34, 255] = some ([34, 65, 34], [255]) ∧
    coreRead [34, 92, 117, 48, 48, 48, 48, 239, 191, 189, 34] =
      some [0, 239, 191, 189] :=
  ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩

private theorem rejectBackslashCR :
    scanCandidate 3 [92, 13, 34] false false = ⟨[], true, true, false⟩ ∧
    scanQ [34, 92, 13, 34] = none :=
  ⟨rfl, rfl⟩

private theorem rejectBackslashCRLF :
    scanCandidate 4 [92, 13, 10, 34] false false = ⟨[], true, true, false⟩ ∧
    scanQ [34, 92, 13, 10, 34] = none :=
  ⟨rfl, rfl⟩

private theorem readEscapedR :
    scanQ [34, 92, 114, 34] = some ([34, 92, 114, 34], []) ∧
    wireString [34, 92, 114, 34] = true ∧
    coreRead [34, 92, 114, 34] = some [13] :=
  ⟨rfl, rfl, rfl⟩

private theorem readEscapedN :
    scanQ [34, 92, 110, 34] = some ([34, 92, 110, 34], []) ∧
    wireString [34, 92, 110, 34] = true ∧
    coreRead [34, 92, 110, 34] = some [10] :=
  ⟨rfl, rfl, rfl⟩

private theorem readHexDigitBounds {c : UInt8} {n : Nat}
    (digit : readHexDigit c = some n) : 48 ≤ c.toNat ∧ c.toNat ≤ 102 ∧ n < 16 := by
  unfold readHexDigit at digit
  dsimp only at digit
  split at digit
  · cases digit
    omega
  split at digit
  · cases digit
    omega
  split at digit
  · cases digit
    omega
  · cases digit

private theorem readHexDigitInverse (d : Nat) (fits : d < 16) :
    readHexDigit (hexDigit d) = some d := by
  have index : d = 0 ∨ d = 1 ∨ d = 2 ∨ d = 3 ∨ d = 4 ∨ d = 5 ∨ d = 6 ∨ d = 7 ∨
      d = 8 ∨ d = 9 ∨ d = 10 ∨ d = 11 ∨ d = 12 ∨ d = 13 ∨ d = 14 ∨ d = 15 := by omega
  rcases index with h0 | h1 | h2 | h3 | h4 | h5 | h6 | h7 |
    h8 | h9 | h10 | h11 | h12 | h13 | h14 | h15 <;> subst d <;> rfl

private theorem readHexCons (fuel word : Nat) {c : UInt8} {digit : Nat}
    (valid : readHexDigit c = some digit) (rest : Bytes) :
    readHexDigits (fuel + 1) word (c :: rest) = readHexDigits fuel (word * 16 + digit) rest := by
  rw [readHexDigits, valid] <;> rfl

private theorem readFourDigits {a b c d : UInt8} {w x y z : Nat}
    (da : readHexDigit a = some w) (db : readHexDigit b = some x)
    (dc : readHexDigit c = some y) (dd : readHexDigit d = some z) (suffix : Bytes) :
    readHexDigits 4 0 ([a, b, c, d] ++ suffix) =
      some (4096 * w + 256 * x + 16 * y + z, suffix) := by
  have place : (((0 * 16 + w) * 16 + x) * 16 + y) * 16 + z =
      4096 * w + 256 * x + 16 * y + z := by omega
  change readHexDigits 4 0 (a :: b :: c :: d :: suffix) = _
  rw [readHexCons 3 0 da, readHexCons 2 _ db, readHexCons 1 _ dc, readHexCons 0 _ dd]
  change some ((((0 * 16 + w) * 16 + x) * 16 + y) * 16 + z, suffix) = _
  rw [place]

private theorem readHexUnit (word : Nat) (fits : word < 65536) (suffix : Bytes) :
    readHexDigits 4 0 ((hexUnit word).drop 2 ++ suffix) = some (word, suffix) := by
  let w := (word / 16 / 16 / 16) % 16
  let x := (word / 16 / 16) % 16
  let y := (word / 16) % 16
  let z := word % 16
  have place : 4096 * w + 256 * x + 16 * y + z = word := by
    dsimp [w, x, y, z]
    omega
  change readHexDigits 4 0 ([hexDigit w, hexDigit x, hexDigit y, hexDigit z] ++ suffix) = _
  rw [readFourDigits (readHexDigitInverse w (Nat.mod_lt _ (by decide)))
    (readHexDigitInverse x (Nat.mod_lt _ (by decide)))
    (readHexDigitInverse y (Nat.mod_lt _ (by decide)))
    (readHexDigitInverse z (Nat.mod_lt _ (by decide))) suffix, place]

private theorem surrogatePayload (r : Nat) (lo : 65536 ≤ r) (hi : r < 1114112) :
    let d := r - 65536
    let upper := 55296 + d / 1024
    let lower := 56320 + d % 1024
    highUnit upper = true ∧ lowUnit lower = true ∧ joinUnits upper lower = r := by
  dsimp [highUnit, lowUnit, joinUnits]
  simp only [decide_eq_true_eq]
  omega

private def loneUnitToken (a b c d : UInt8) : Bytes := [34, 92, 117, a, b, c, d, 34]

private theorem scanLoneUnit {a b c d : UInt8} {w x y z : Nat}
    (da : readHexDigit a = some w) (db : readHexDigit b = some x)
    (dc : readHexDigit c = some y) (dd : readHexDigit d = some z) :
    scanQ (loneUnitToken a b c d) = some (loneUnitToken a b c d, []) := by
  have bounds := readHexDigitBounds dd
  have lf : (d == 10) = false := by
    have diff : d ≠ 10 := by
      intro eq
      subst d
      exact (by decide : ¬ 48 ≤ (10 : UInt8).toNat) bounds.1
    exact beq_eq_false_iff_ne.mpr diff
  have quote : (d == 34) = false := by
    have diff : d ≠ 34 := by
      intro eq
      subst d
      exact (by decide : ¬ 48 ≤ (34 : UInt8).toNat) bounds.1
    exact beq_eq_false_iff_ne.mpr diff
  have slash : (d == 92) = false := by
    have diff : d ≠ 92 := by
      intro eq
      subst d
      cases dd
    exact beq_eq_false_iff_ne.mpr diff
  have ascii : d.toNat < 128 := by omega
  have control : ¬ d.toNat < 32 := by omega
  have hexTail : skipHexForScan 4 [a, b, c, d, 34] = [d, 34] := by
    simp [skipHexForScan, da, db, dc]
  have endScan : scanCandidate 7 [92, 117, a, b, c, d, 34] false false =
      ⟨[], true, true, false⟩ := by
    change scanCandidate 6 (skipHexForScan 4 [a, b, c, d, 34]) true false = _
    rw [hexTail]
    simp [scanCandidate, lf, quote, slash, ascii, control] <;> rfl
  have digits : readHexDigits 4 0 [a, b, c, d] =
      some (4096 * w + 256 * x + 16 * y + z, []) := by
    simpa using readFourDigits da db dc dd []
  have body : literalBodyOK 6 [92, 117, a, b, c, d] = true := by
    change (match readHexDigits 4 0 [a, b, c, d] with
      | none => false
      | some (_, suffix) => literalBodyOK 5 suffix) = true
    rw [digits] <;> rfl
  have slow : scanQ (loneUnitToken a b c d) =
      scanSlow (loneUnitToken a b c d) [92, 117, a, b, c, d, 34] := rfl
  rw [slow]
  change
    (let candidate := scanCandidate 7 [92, 117, a, b, c, d, 34] false false
     let token := [34, 92, 117, a, b, c, d, 34].take (8 - candidate.suffix.length)
     if !candidate.closed || candidate.escaped then do
       let interior ← tokenInterior token
       if literalBodyOK interior.length interior then some (token, candidate.suffix) else none
     else if candidate.invalid then none
     else some (token, candidate.suffix)) = _
  rw [endScan]
  change (if literalBodyOK 6 [92, 117, a, b, c, d] then
    some ([34, 92, 117, a, b, c, d, 34], []) else none) = _
  rw [body] <;> rfl

private theorem rejectLoneUnit {a b c d : UInt8} {w x y z : Nat}
    (da : readHexDigit a = some w) (db : readHexDigit b = some x)
    (dc : readHexDigit c = some y) (dd : readHexDigit d = some z)
    (lo : 55296 ≤ 4096 * w + 256 * x + 16 * y + z)
    (hi : 4096 * w + 256 * x + 16 * y + z < 57344) :
    scanQ (loneUnitToken a b c d) = some (loneUnitToken a b c d, []) ∧
    wireString (loneUnitToken a b c d) = false := by
  refine ⟨scanLoneUnit da db dc dd, ?_⟩
  change wireBodyOK 6 [92, 117, a, b, c, d] = false
  have digits : readHexDigits 4 0 [a, b, c, d] =
      some (4096 * w + 256 * x + 16 * y + z, []) := by
    simpa using readFourDigits da db dc dd []
  change (match readHexDigits 4 0 [a, b, c, d] with
    | none => false
    | some (word, tail) =>
      if lowUnit word then false
      else if highUnit word then
        match followingUnit tail with
        | none => false
        | some (low, rest) => lowUnit low && wireBodyOK 5 rest
      else wireBodyOK 5 tail) = false
  rw [digits]
  by_cases low : 56320 ≤ 4096 * w + 256 * x + 16 * y + z
  · simp [lowUnit, low, hi]
  · simp [lowUnit, highUnit, low, lo, Nat.lt_of_not_ge low, followingUnit]

private def usedStrings (r : Request R) : List Bytes :=
  ([r.tail.id] ++ (if r.tail.cursor = [] then [] else [r.tail.cursor])) ++
    (if r.tail.destination = [] then [] else [r.tail.destination])

private def SoundText (u : Inputs V) : Prop :=
  ∀ x, u.utf8Valid x = true → CanonicalUtf8 x

-- Byte projection of the frozen UTF-8 validity walk. A width-one decode
-- error refuses the text, whereas a literal replacement rune advances three.
private def utf8ValidityWalk : Nat → Bytes → Bool
  | _, [] => true
  | 0, _ => false
  | fuel + 1, c :: rest =>
    match decodeHead c rest with
    | none => false
    | some (_, k) => utf8ValidityWalk fuel (rest.drop k)

private def frozenUtf8Valid (x : Bytes) : Bool := utf8ValidityWalk x.length x

private theorem utf8ValiditySound (fuel : Nat) (x : Bytes)
    (valid : utf8ValidityWalk fuel x = true) : CanonicalUtf8 x := by
  induction fuel generalizing x with
  | zero =>
    cases x with
    | nil => exact .empty
    | cons a rest => cases valid
  | succ fuel ih =>
    cases x with
    | nil => exact .empty
    | cons a rest =>
      simp only [utf8ValidityWalk, headExact] at valid
      cases head : canonicalHead a rest with
      | none => simp [head] at valid
      | some step =>
        obtain ⟨v, k⟩ := step
        have continues : utf8ValidityWalk fuel (rest.drop k) = true := by
          simpa [head] using valid
        exact .next head (ih _ continues)

private theorem frozenTextSound (u : Inputs V)
    (usesFrozenCheck : u.utf8Valid = frozenUtf8Valid) : SoundText u := by
  intro x valid
  rw [usesFrozenCheck] at valid
  exact utf8ValiditySound x.length x valid

private theorem asciiCanonical (x : Bytes)
    (ascii : x.all (fun c => decide (c.toNat < 128)) = true) : CanonicalUtf8 x := by
  induction x with
  | nil => exact .empty
  | cons c rest ih =>
    simp only [List.all_cons, Bool.and_eq_true, decide_eq_true_eq] at ascii
    have head : canonicalHead c rest = some (c.toNat, 0) := by
      simp [canonicalHead, ascii.1]
    exact .next head (ih ascii.2)

private theorem identifierCanonical {x : Bytes} (id : identifier x = true) :
    CanonicalUtf8 x := by
  apply asciiCanonical
  simp only [identifier, Bool.and_eq_true] at id
  have all := id.2
  clear id
  induction x with
  | nil => rfl
  | cons c rest ih =>
    simp only [List.all_cons, Bool.and_eq_true, idByte, decide_eq_true_eq] at all ⊢
    exact ⟨by omega, ih all.2⟩

private theorem textCanonical {u : Inputs V} (sound : SoundText u) {limit : Nat}
    {x : Bytes} (ok : text u.utf8Valid limit x = true) : CanonicalUtf8 x := by
  cases x with
  | nil => exact .empty
  | cons a rest =>
    apply sound
    change (decide ((a :: rest).length ≤ limit) && (u.utf8Valid (a :: rest) &&
      (a :: rest).all (fun c => decide (32 ≤ c.toNat ∧ c.toNat ≠ 127)))) = true at ok
    simp only [Bool.and_eq_true] at ok
    exact ok.2.1

private theorem savedStringsCanonical {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} (saved : D (upstream u) v s r)
    (sound : SoundText u) : ∀ x ∈ usedStrings r, CanonicalUtf8 x := by
  obtain ⟨op, _, operation, valid, sink⟩ := savedGuard saved
  simp only [requestValidRest, operation, decide_eq_true_eq] at valid
  obtain ⟨_, id, _, cursor, _⟩ := valid
  have dest : CanonicalUtf8 r.tail.destination := by
    cases bytes : r.tail.destination with
    | nil => exact .empty
    | cons a rest =>
      simp only [sinkValid, Bool.and_eq_true] at sink
      have matchesPath : (decide ((a :: rest) = s.parsed.tail.value .sinkGrant) &&
          safePath u.utf8Valid (a :: rest)) = true := by
        simpa [bytes] using sink.2
      simp only [Bool.and_eq_true] at matchesPath
      have path := matchesPath.2
      simp only [safePath, Bool.and_eq_true] at path
      exact textCanonical sound path.2.1
  intro x mem
  unfold usedStrings at mem
  rcases List.mem_append.mp mem with earlier | last
  · rcases List.mem_append.mp earlier with first | middle
    · have eq : x = r.tail.id := by simpa using first
      rw [eq]
      exact identifierCanonical id
    · split at middle
      · simp at middle
      · have eq : x = r.tail.cursor := by simpa using middle
        rw [eq]
        exact textCanonical sound cursor
  · split at last
    · simp at last
    · have eq : x = r.tail.destination := by simpa using last
      rwa [eq]

private theorem fixtureSoundText : SoundText fixtureInputs :=
  fun x valid => asciiCanonical x valid

private theorem malformedSavedRepair (t : Ranges) :
    D (upstream malformedInputs) (fixtureView .tasksCursor) malformedSelection malformedRequest ∧
    (scalar t).str malformedRequest.tail.cursor = some [34, 239, 191, 189, 34] ∧
    repair malformedRequest.tail.cursor ≠ malformedRequest.tail.cursor :=
  ⟨(malformedSaved t).1, (malformedSaved t).2, by decide⟩

private theorem savedRepairIdentity {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} (saved : D (upstream u) v s r)
    (sound : SoundText u) : ∀ x ∈ usedStrings r, repair x = x :=
  fun x mem => repairIdentity (savedStringsCanonical saved sound x mem)

private theorem asciiRunQuoted (x z : Bytes) (plain : x.all asciiRunByte = true) :
    asciiRun (x ++ (34 :: z)) = (x, 34 :: z) := by
  induction x with
  | nil => rfl
  | cons c rest ih =>
    simp only [List.all_cons, Bool.and_eq_true] at plain
    rw [List.cons_append, asciiRun, ite_eq_left plain.1, ih plain.2]

private theorem scanPlainQuoted (x z : Bytes) (plain : x.all asciiRunByte = true) :
    scanQ (34 :: (x ++ (34 :: z))) = some (34 :: (x ++ [34]), z) := by
  change (let (plainBytes, tail) := asciiRun (x ++ (34 :: z))
          match tail with
          | [] => scanSlow (34 :: (x ++ (34 :: z))) (x ++ (34 :: z))
          | e :: suffix =>
            if e == 34 then some (34 :: (plainBytes ++ [e]), suffix)
            else scanSlow (34 :: (x ++ (34 :: z))) (x ++ (34 :: z))) = _
  rw [asciiRunQuoted x z plain] <;> rfl

private theorem identifierPlain {x : Bytes} (id : identifier x = true) :
    x.all asciiRunByte = true := by
  simp only [identifier, Bool.and_eq_true] at id
  have all := id.2
  clear id
  induction x with
  | nil => rfl
  | cons c rest ih =>
    simp only [List.all_cons, Bool.and_eq_true] at all ⊢
    refine ⟨?_, ih all.2⟩
    have good := all.1
    simp only [idByte, decide_eq_true_eq] at good
    simp only [asciiRunByte, decide_eq_true_eq]
    refine ⟨by omega, by omega, ?_, ?_⟩
    · intro eq
      subst c
      have value : (34 : UInt8).toNat = 34 := rfl
      omega
    · intro eq
      subst c
      have value : (92 : UInt8).toNat = 92 := rfl
      omega

private theorem scanQuotedIdentifier (t : Ranges) (x z : Bytes) (id : identifier x = true) :
    let q := (qWrites t x).flatten
    scanQ (q ++ z) = some (q, z) := by
  dsimp only
  rw [identifierQuoted t x id]
  change scanQ (34 :: ((x ++ [34]) ++ z)) = some (34 :: (x ++ [34]), z)
  rw [List.append_assoc]
  exact scanPlainQuoted x z (identifierPlain id)

-- Placement witnesses for the concrete frames. These prefixes follow the
-- framing writes, so equal contents in two fields give two distinct offsets.
private structure StringPlacement where
  original : Bytes
  before : Bytes
  suffix : Bytes

private def placedString (x p z : String) : StringPlacement :=
  ⟨literal x, literal p, literal z⟩

private def fixturePlacements : Fixture → List StringPlacement
  | .tasksAccount => [placedString "X" "{\"scope\":{\"accountId\":" "}}"]
  | .tasksSize => [placedString "F" "{\"scope\":{\"folderId\":" "},\"page\":{\"pageSize\":1}}"]
  | .tasksCursor =>
    [placedString "S" "{\"scope\":{\"spaceId\":" "},\"page\":{\"nextPageToken\":\"a\\\"b\\\\c\"}}",
     placedString "a\"b\\c" "{\"scope\":{\"spaceId\":\"S\"},\"page\":{\"nextPageToken\":" "}}"]
  | .tasksBoth =>
    [placedString "P" "{\"scope\":{\"projectId\":"
        "},\"page\":{\"pageSize\":1000,\"nextPageToken\":\"next+? x\"}}",
     placedString "next+? x" "{\"scope\":{\"projectId\":\"P\"},\"page\":{\"pageSize\":1000,\"nextPageToken\":" "}}"]
  | .tasksGet => [placedString "T" "{\"id\":" "}"]
  | .foldersSpace => [placedString "S" "{\"scope\":{\"spaceId\":" "}}"]
  | .foldersGet => [placedString "F" "{\"id\":" "}"]
  | .attachmentsTask => [placedString "T" "{\"scope\":{\"taskId\":" "}}"]
  | .attachmentsGet => [placedString "A" "{\"id\":" "}"]
  | .download =>
    [placedString "A" "{\"id\":" ",\"destination\":\"/tmp/a\\\"b\\\\c\"}",
     placedString "/tmp/a\"b\\c" "{\"id\":\"A\",\"destination\":" "}"]

private def ObservedPlacement (t : Ranges) (b : Bytes) (p : StringPlacement) : Prop :=
  let q := (qWrites t p.original).flatten
  b = p.before ++ q ++ p.suffix ∧
  scanQ (b.drop p.before.length) = some (q, p.suffix) ∧
  wireString q = true ∧ coreRead q = some p.original ∧
  (p.suffix.head? = some 44 ∨ p.suffix.head? = some 125)

private def OrderedPlacements (t : Ranges) : List StringPlacement → Prop
  | [] => True
  | p :: rest =>
    match rest with
    | [] => True
    | q :: _ =>
      p.before.length + (qWrites t p.original).flatten.length ≤ q.before.length ∧
        OrderedPlacements t rest

private theorem fixturePlacementOrder (t : Ranges) (f : Fixture) :
    (fixturePlacements f).map StringPlacement.original = usedStrings (fixtureRequest f) ∧
      OrderedPlacements t (fixturePlacements f) := by
  cases f <;> constructor
  all_goals
    first
    | rfl
    | exact True.intro
    | exact ⟨(by decide : 23 ≤ 49), True.intro⟩
    | exact ⟨(by decide : 25 ≤ 67), True.intro⟩
    | exact ⟨(by decide : 9 ≤ 24), True.intro⟩

private theorem observedFixturePlacements (t : Ranges) (f : Fixture) :
    ∃ b, varImage (specifiedScalar t) (fixtureRequest f) = some b ∧
      ∀ p ∈ fixturePlacements f, ObservedPlacement t b p := by
  refine ⟨fixtureBytes f, ?_, ?_⟩
  · simpa only [scalarAgrees t] using scalarFixtureImage t f
  · intro p mem
    cases f <;> simp only [fixturePlacements, List.mem_cons, List.not_mem_nil, or_false] at mem
    all_goals first | subst p | rcases mem with h | h <;> subst p
    all_goals refine ⟨rfl, rfl, rfl, rfl, ?_⟩
    all_goals first | exact Or.inl rfl | exact Or.inr rfl

private def repeatedPlacements : List StringPlacement :=
  [placedString "P" "{\"scope\":{\"projectId\":" "},\"page\":{\"pageSize\":1000,\"nextPageToken\":\"P\"}}",
   placedString "P" "{\"scope\":{\"projectId\":\"P\"},\"page\":{\"pageSize\":1000,\"nextPageToken\":" "}}"]

private def repeatedOptions : Options :=
  { fixtureOptions .tasksBoth with
    value := fun k => if k = .cursor then literal "P" else (fixtureOptions .tasksBoth).value k }

private def repeatedSelection : Selection Options :=
  { fixtureSelection .tasksBoth with
    parsed := { fixtureParsed .tasksBoth with tail := repeatedOptions } }

private def repeatedInputs : Inputs Fixture :=
  { fixtureInputs with selectRest := fun _ => some repeatedSelection.parsed }

private def repeatedRequest : Request R :=
  ⟨some .tasksList, { fixtureTail .tasksBoth with cursor := literal "P" }⟩

private theorem repeatedSaved :
    D (upstream repeatedInputs) (fixtureView .tasksBoth) repeatedSelection repeatedRequest :=
  ⟨rfl, rfl, rfl⟩

private theorem repeatedStringPlacement (t : Ranges) :
    let b := literal "{\"scope\":{\"projectId\":\"P\"},\"page\":{\"pageSize\":1000,\"nextPageToken\":\"P\"}}"
    varImage (specifiedScalar t) repeatedRequest = some b ∧
    repeatedPlacements.map StringPlacement.original = usedStrings repeatedRequest ∧
    OrderedPlacements t repeatedPlacements ∧
    ∀ p ∈ repeatedPlacements, ObservedPlacement t b p := by
  refine ⟨rfl, rfl, ⟨(by decide : 25 ≤ 67), True.intro⟩, ?_⟩
  intro p mem
  simp only [repeatedPlacements, List.mem_cons, List.not_mem_nil, or_false] at mem
  rcases mem with h | h <;> subst p <;> exact ⟨rfl, rfl, rfl, rfl, Or.inr rfl⟩

private def KeyRead (name : String) (suffix : Bytes) : Prop :=
  let key := literal ("\"" ++ name ++ "\"")
  scanQ (key ++ (58 :: suffix)) = some (key, 58 :: suffix) ∧
    wireString key = true ∧ coreRead key = some (literal name)

private theorem literalKeysRead (suffix : Bytes) (name : String)
    (mem : name ∈ ["id", "destination", "scope", "accountId", "folderId", "projectId",
      "spaceId", "taskId", "page", "pageSize", "nextPageToken"]) : KeyRead name suffix := by
  simp only [List.mem_cons, List.not_mem_nil, or_false] at mem
  rcases mem with h | h | h | h | h | h | h | h | h | h | h <;> subst name <;>
    exact ⟨rfl, rfl, rfl⟩

-- The interior relation retains each writer span and the bytes it should
-- produce. It has no assumptions about how any reader advances.
private def RawStringByte (c : UInt8) : Prop :=
  32 ≤ c.toNat ∧ c ≠ 34 ∧ c ≠ 92

private inductive QuotedInterior : Bytes → Bytes → Prop where
  | empty : QuotedInterior [] []
  | raw {a : UInt8} {span body out : Bytes} {v : Nat}
      (head : canonicalHead a span = some (v, span.length))
      (safe : ∀ c ∈ a :: span, RawStringByte c)
      (tail : QuotedInterior body out) :
      QuotedInterior ((a :: span) ++ body) ((a :: span) ++ out)
  | short {e b : UInt8} {body out : Bytes}
      (code : shortEscape e = some b) (ascii : e.toNat < 128)
      (notUnit : e ≠ 117) (notCR : e ≠ 13) (notSingle : e ≠ 39)
      (tail : QuotedInterior body out) :
      QuotedInterior (92 :: e :: body) (b :: out)
  | unit {v : Nat} {body out : Bytes}
      (fits : v < 65536) (scalar : v < 55296 ∨ 57344 ≤ v)
      (tail : QuotedInterior body out) :
      QuotedInterior (hexUnit v ++ body) (utf8Bytes v ++ out)
  | pair {hi lo : Nat} {body out : Bytes}
      (upper : highUnit hi = true) (lower : lowUnit lo = true)
      (tail : QuotedInterior body out) :
      QuotedInterior (hexUnit hi ++ (hexUnit lo ++ body)) (utf8Bytes (joinUnits hi lo) ++ out)

private theorem rawNonAscii {c : UInt8} (large : 128 ≤ c.toNat) : RawStringByte c := by
  refine ⟨by omega, ?_, ?_⟩
  · intro eq
    subst c
    exact (by decide : ¬ 128 ≤ (34 : UInt8).toNat) large
  · intro eq
    subst c
    exact (by decide : ¬ 128 ≤ (92 : UInt8).toNat) large

private theorem rawContinuation (v : Nat) : RawStringByte (UInt8.ofNat (128 + v % 64)) := by
  apply rawNonAscii
  have small : 128 + v % 64 < 256 := by omega
  have value : (UInt8.ofNat (128 + v % 64)).toNat = (128 + v % 64) % 256 := by simp
  rw [value, Nat.mod_eq_of_lt small]
  omega

private theorem encodedTailSafe (v : Nat) :
    ∀ c ∈ (utf8Bytes v).tail, RawStringByte c := by
  unfold utf8Bytes utf8Digits
  split
  · change ∀ c ∈ ([] : Bytes), RawStringByte c
    simp
  split
  · change ∀ c ∈ [UInt8.ofNat (128 + v % 64)], RawStringByte c
    simp only [List.mem_cons, List.not_mem_nil, or_false]
    intro c eq
    subst c
    apply rawContinuation
  split
  · change ∀ c ∈ [UInt8.ofNat (128 + (v / 64) % 64), UInt8.ofNat (128 + v % 64)],
      RawStringByte c
    simp only [List.mem_cons, List.not_mem_nil, or_false]
    intro c mem
    rcases mem with eq | eq <;> subst c <;> apply rawContinuation
  · change ∀ c ∈ [UInt8.ofNat (128 + (v / 4096) % 64), UInt8.ofNat (128 + (v / 64) % 64),
      UInt8.ofNat (128 + v % 64)], RawStringByte c
    simp only [List.mem_cons, List.not_mem_nil, or_false]
    intro c mem
    rcases mem with eq | eq | eq <;> subst c <;> apply rawContinuation

private theorem printableHeadSafe (t : Ranges) {a : UInt8} {rest : Bytes} {v k : Nat}
    (head : canonicalHead a rest = some (v, k)) (print : printable t v = true)
    (quote : v ≠ 34) (slash : v ≠ 92) : RawStringByte a := by
  by_cases ascii : a.toNat < 128
  · have step : some (a.toNat, 0) = some (v, k) := by
      simpa only [canonicalHead, ite_eq_left ascii] using head
    have value : a.toNat = v := congrArg (fun r : Option (Nat × Nat) => (r.getD (0, 0)).1) step
    have latin : v ≤ 255 := by omega
    simp only [printable, ite_eq_left latin, decide_eq_true_eq] at print
    refine ⟨by omega, ?_, ?_⟩
    · intro eq
      subst a
      exact quote value.symm
    · intro eq
      subst a
      exact slash value.symm
  · exact rawNonAscii (by omega)

private theorem rawInterior {a : UInt8} {rest body out : Bytes} {v k : Nat}
    (head : canonicalHead a rest = some (v, k)) (safe : RawStringByte a)
    (tail : QuotedInterior body out) :
    QuotedInterior ((a :: rest.take k) ++ body) ((a :: rest.take k) ++ out) := by
  obtain ⟨fits, _, _, _, inverse⟩ := headInverse head
  have width : (rest.take k).length = k := by simp [Nat.min_eq_left fits]
  refine QuotedInterior.raw (by rw [width]; simpa only [List.append_nil] using canonicalHeadSuffix head []) ?_ tail
  intro c mem
  rcases List.mem_cons.mp mem with eq | member
  · rwa [eq]
  · have tailEq : (utf8Bytes v).tail = rest.take k := congrArg List.tail inverse
    exact encodedTailSafe v c (by rwa [tailEq])

private theorem interiorControl {v : Nat} {body out : Bytes} (small : v < 32)
    (tail : QuotedInterior body out) :
    QuotedInterior (controlBytes v ++ body) (utf8Bytes v ++ out) := by
  unfold controlBytes
  split
  · rename_i eq
    subst v
    exact .short (by rfl) (by decide) (by decide) (by decide) (by decide) tail
  split
  · rename_i eq
    subst v
    exact .short (by rfl) (by decide) (by decide) (by decide) (by decide) tail
  split
  · rename_i eq
    subst v
    exact .short (by rfl) (by decide) (by decide) (by decide) (by decide) tail
  split
  · rename_i eq
    subst v
    exact .short (by rfl) (by decide) (by decide) (by decide) (by decide) tail
  split
  · rename_i eq
    subst v
    exact .short (by rfl) (by decide) (by decide) (by decide) (by decide) tail
  · exact .unit (by omega) (Or.inl (by omega)) tail

private theorem quotedSpanInterior (t : Ranges) {a : UInt8} {rest body out : Bytes}
    {v k : Nat} (head : canonicalHead a rest = some (v, k))
    (tail : QuotedInterior body out) :
    QuotedInterior (quoteSpan t v (a :: rest.take k) ++ body)
      ((a :: rest.take k) ++ out) := by
  obtain ⟨_, _, fits, scalar, inverse⟩ := headInverse head
  unfold quoteSpan
  split
  · rename_i eq
    subst v
    rw [← inverse]
    exact .short (by rfl) (by decide) (by decide) (by decide) (by decide) tail
  split
  · rename_i eq
    subst v
    rw [← inverse]
    exact .short (by rfl) (by decide) (by decide) (by decide) (by decide) tail
  split
  · exact rawInterior head (printableHeadSafe t head (by assumption) (by assumption)
      (by assumption)) tail
  rw [← inverse]
  split
  · exact interiorControl (by assumption) tail
  split
  · exact .unit (by assumption) scalar tail
  · obtain ⟨upper, lower, joined⟩ := surrogatePayload v (by omega) fits
    rw [List.append_assoc]
    simpa only [joined] using QuotedInterior.pair upper lower tail

private theorem quoteBodyInterior (t : Ranges) (fuel : Nat) (x : Bytes) :
    QuotedInterior (quoteBody t fuel x) (repairLoop fuel x) := by
  induction fuel generalizing x with
  | zero =>
    cases x <;> exact .empty
  | succ fuel ih =>
    cases x with
    | nil => exact .empty
    | cons a rest =>
      simp only [quoteBody, repairLoop]
      cases head : canonicalHead a rest with
      | none =>
        exact rawInterior (a := 239) (rest := [191, 189]) (v := 65533) (k := 2)
          rfl (rawNonAscii (by decide)) (ih rest)
      | some step =>
        obtain ⟨v, k⟩ := step
        exact quotedSpanInterior t head (ih (rest.drop k))

private theorem takeWrittenPrefix (p z : Bytes) : (p ++ z).take p.length = p := by
  induction p with
  | nil => rfl
  | cons c rest ih =>
    change c :: (rest ++ z).take rest.length = c :: rest
    rw [ih]

private theorem dropWrittenPrefix (p z : Bytes) : (p ++ z).drop p.length = z := by
  induction p with
  | nil => rfl
  | cons c rest ih => exact ih

private theorem takeWholeSpan (p : Bytes) : p.take p.length = p := by
  simpa only [List.append_nil] using takeWrittenPrefix p []

private theorem decodeRawSpan {a : UInt8} {span : Bytes} {v : Nat}
    (head : canonicalHead a span = some (v, span.length)) (tail : Bytes) :
    decodeHead a (span ++ tail) = some (v, span.length) := by
  rw [headExact]
  simpa only [takeWholeSpan] using canonicalHeadSuffix head tail

private theorem rawGuards {c : UInt8} (safe : RawStringByte c) :
    (c == 10) = false ∧ (c == 34) = false ∧ (c == 92) = false ∧ ¬ c.toNat < 32 := by
  have notLF : c ≠ 10 := by
    intro eq
    subst c
    exact (by decide : ¬ 32 ≤ (10 : UInt8).toNat) safe.1
  exact ⟨beq_eq_false_iff_ne.mpr notLF, beq_eq_false_iff_ne.mpr safe.2.1,
    beq_eq_false_iff_ne.mpr safe.2.2, by have h := safe.1; omega⟩

private theorem scanPassRaw {c : UInt8} (safe : RawStringByte c) (fuel : Nat)
    (tail : Bytes) (escaped invalid : Bool)
    (pass : c.toNat < 128 ∨ escaped = true) :
    scanCandidate (fuel + 1) (c :: tail) escaped invalid =
      scanCandidate fuel tail escaped invalid := by
  obtain ⟨lf, quote, slash, control⟩ := rawGuards safe
  have asciiOrEscape : (decide (c.toNat < 128) || escaped) = true := by
    rcases pass with ascii | seen
    · simp [ascii]
    · simp [seen]
  simp [scanCandidate, lf, quote, slash, control, asciiOrEscape]

-- After an escape the tokenizer advances bytewise. Literal validation and
-- the copy loop still decode each raw multibyte span as a whole.
private theorem scanEscapedRaw (p tail : Bytes) (fuel : Nat) (invalid : Bool)
    (safe : ∀ c ∈ p, RawStringByte c) :
    scanCandidate (fuel + p.length) (p ++ tail) true invalid =
      scanCandidate fuel tail true invalid := by
  induction p with
  | nil => rfl
  | cons c rest ih =>
    change scanCandidate ((fuel + rest.length) + 1) (c :: (rest ++ tail)) true invalid = _
    rw [scanPassRaw (safe c (List.mem_cons.mpr (Or.inl rfl))) _ _ _ _ (Or.inr rfl)]
    exact ih (fun b mem => safe b (List.mem_cons.mpr (Or.inr mem)))

private theorem scanRawSpan {a : UInt8} {span : Bytes} {v : Nat}
    (head : canonicalHead a span = some (v, span.length))
    (safe : ∀ c ∈ a :: span, RawStringByte c) (fuel : Nat) (tail : Bytes) :
    scanCandidate (fuel + 1) (a :: (span ++ tail)) false false =
      scanCandidate fuel tail false false := by
  have first := safe a (List.mem_cons.mpr (Or.inl rfl))
  by_cases ascii : a.toNat < 128
  · have step : some (a.toNat, 0) = some (v, span.length) := by
      simpa only [canonicalHead, ite_eq_left ascii] using head
    have len : span.length = 0 :=
      (congrArg (fun r : Option (Nat × Nat) => (r.getD (0, 0)).2) step).symm
    cases span with
    | nil => exact scanPassRaw first fuel tail false false (Or.inl ascii)
    | cons b rest => simp at len
  · obtain ⟨lf, quote, slash, control⟩ := rawGuards first
    simp [scanCandidate, lf, quote, slash, control, ascii, decodeRawSpan head tail]

private theorem scanShortStep {e : UInt8} (ascii : e.toNat < 128)
    (notUnit : e ≠ 117) (notCR : e ≠ 13) (fuel : Nat) (tail : Bytes) (escaped : Bool) :
    scanCandidate (fuel + 1) (92 :: e :: tail) escaped false =
      scanCandidate fuel tail true false := by
  have unit : (e == 117) = false := beq_eq_false_iff_ne.mpr notUnit
  have cr : (e == 13) = false := beq_eq_false_iff_ne.mpr notCR
  change scanCandidate fuel (scanEscapeTail (e :: tail)) true false = _
  simp only [scanEscapeTail, unit, cr, Bool.false_and,
    runeTail, decodeHead, ite_eq_left ascii, List.drop_zero] <;> rfl

private theorem hexByteRaw (n : Nat) (digit : n < 16) : RawStringByte (hexDigit n) := by
  have read := readHexDigitInverse n digit
  have bounds := readHexDigitBounds read
  refine ⟨by omega, ?_, ?_⟩
  · intro eq
    rw [eq] at read
    cases read
  · intro eq
    rw [eq] at read
    cases read

-- The unicode scan leaves its fourth digit current. One more iteration
-- advances past that digit; the literal check later validates all four.
private theorem scanHexStep (v fuel : Nat) (tail : Bytes) (escaped : Bool) :
    scanCandidate (fuel + 2) (hexUnit v ++ tail) escaped false =
      scanCandidate fuel tail true false := by
  let a := (v / 16 / 16 / 16) % 16
  let b := (v / 16 / 16) % 16
  let c := (v / 16) % 16
  let d := v % 16
  have da := readHexDigitInverse a (Nat.mod_lt _ (by decide : 0 < 16))
  have db := readHexDigitInverse b (Nat.mod_lt _ (by decide : 0 < 16))
  have dc := readHexDigitInverse c (Nat.mod_lt _ (by decide : 0 < 16))
  have safe := hexByteRaw d (Nat.mod_lt _ (by decide : 0 < 16))
  change scanCandidate (fuel + 1)
    (skipHexForScan 4 (hexDigit a :: hexDigit b :: hexDigit c :: hexDigit d :: tail))
      true false = _
  have advance : skipHexForScan 4 (hexDigit a :: hexDigit b :: hexDigit c :: hexDigit d :: tail) =
      hexDigit d :: tail := by simp [skipHexForScan, da, db, dc]
  rw [advance]
  exact scanPassRaw safe fuel tail true false (Or.inr rfl)

private theorem hexUnitLength (v : Nat) : (hexUnit v).length = 6 := rfl

private theorem scanInterior {body out : Bytes} (interior : QuotedInterior body out)
    (fuel : Nat) (enough : body.length < fuel) (suffix : Bytes) (escaped : Bool) :
    ∃ seen, scanCandidate fuel (body ++ (34 :: suffix)) escaped false =
      ⟨suffix, true, seen, false⟩ := by
  induction interior generalizing fuel escaped with
  | empty =>
    cases fuel with
    | zero => simp at enough
    | succ n => exact ⟨escaped, rfl⟩
  | @raw a span body out v head safe valid ih =>
    have room : span.length + body.length + 1 < fuel := by
      simp only [List.length_append, List.length_cons] at enough
      omega
    rw [List.append_assoc]
    cases escaped with
    | false =>
      cases fuel with
      | zero => omega
      | succ n =>
        change ∃ seen, scanCandidate (n + 1) (a :: (span ++ (body ++ (34 :: suffix))))
          false false = _
        rw [scanRawSpan head safe]
        exact ih n (by omega) false
    | true =>
      let n := fuel - (span.length + 1)
      have restFuel : body.length < n := by
        dsimp [n]
        omega
      have splitFuel : fuel = n + (span.length + 1) := by
        dsimp [n]
        omega
      obtain ⟨seen, finish⟩ := ih n restFuel true
      refine ⟨seen, ?_⟩
      rw [splitFuel]
      exact (scanEscapedRaw (a :: span) (body ++ (34 :: suffix)) n false safe).trans finish
  | @short e b body out code ascii notUnit notCR notSingle valid ih =>
    simp only [List.length_cons] at enough
    cases fuel with
    | zero => omega
    | succ n =>
      change ∃ seen, scanCandidate (n + 1) (92 :: e :: (body ++ (34 :: suffix))) escaped false = _
      rw [scanShortStep ascii notUnit notCR]
      exact ih n (by omega) true
  | @unit v body out fits scalar valid ih =>
    have room : body.length + 6 < fuel := by
      simp only [List.length_append, hexUnitLength] at enough
      omega
    have splitFuel : fuel = (fuel - 2) + 2 := by omega
    rw [List.append_assoc, splitFuel, scanHexStep]
    exact ih (fuel - 2) (by omega) true
  | @pair hi lo body out upper lower valid ih =>
    have room : body.length + 12 < fuel := by
      simp only [List.length_append, hexUnitLength] at enough
      omega
    have splitFuel : fuel = ((fuel - 4) + 2) + 2 := by omega
    simp only [List.append_assoc]
    rw [splitFuel, scanHexStep, scanHexStep]
    exact ih (fuel - 4) (by omega) true

private theorem tokenInteriorExact (body : Bytes) :
    tokenInterior (34 :: (body ++ [34])) = some body := by
  have last : (body ++ [(34 : UInt8)]).getLast? = some 34 := by
    induction body with
    | nil => rfl
    | cons c rest ih =>
      cases rest with
      | nil => rfl
      | cons b rest => exact ih
  have len : (body ++ [(34 : UInt8)]).length - 1 = body.length := by simp
  rw [tokenInterior, last, len, takeWrittenPrefix] <;> rfl

private theorem literalHexStep (v fuel : Nat) (body : Bytes) (fits : v < 65536) :
    literalBodyOK (fuel + 1) (hexUnit v ++ body) = literalBodyOK fuel body := by
  change (match readHexDigits 4 0 ((hexUnit v).drop 2 ++ body) with
    | none => false
    | some (_, tail) => literalBodyOK fuel tail) = _
  rw [readHexUnit v fits] <;> rfl

private theorem highUnitBounds {v : Nat} (high : highUnit v = true) :
    55296 ≤ v ∧ v < 56320 := by simpa [highUnit] using high

private theorem lowUnitBounds {v : Nat} (low : lowUnit v = true) :
    56320 ≤ v ∧ v < 57344 := by simpa [lowUnit] using low

private theorem scalarUnitFlags {v : Nat} (scalar : v < 55296 ∨ 57344 ≤ v) :
    highUnit v = false ∧ lowUnit v = false := by
  have notHigh : ¬ (55296 ≤ v ∧ v < 56320) := by omega
  have notLow : ¬ (56320 ≤ v ∧ v < 57344) := by omega
  simp [highUnit, lowUnit, notHigh, notLow]

private theorem coreScalarBytes {v : Nat} (scalar : v < 55296 ∨ 57344 ≤ v) :
    coreRuneBytes v = utf8Bytes v := by
  have nonsurrogate : ¬ (55296 ≤ v ∧ v < 57344) := by omega
  simp [coreRuneBytes, nonsurrogate]

private theorem literalInterior {body out : Bytes} (interior : QuotedInterior body out)
    (fuel : Nat) (enough : body.length ≤ fuel) : literalBodyOK fuel body = true := by
  induction interior generalizing fuel with
  | empty =>
    cases fuel <;> rfl
  | @raw a span body out v head safe valid ih =>
    simp only [List.length_append, List.length_cons] at enough
    cases fuel with
    | zero => omega
    | succ n =>
      obtain ⟨_, quote, slash, control⟩ := rawGuards (safe a (List.mem_cons.mpr (Or.inl rfl)))
      change literalBodyOK (n + 1) (a :: (span ++ body)) = true
      simp [literalBodyOK, quote, slash, control, decodeRawSpan head body,
        ih n (by omega)]
  | @short e b body out code ascii notUnit notCR notSingle valid ih =>
    simp only [List.length_cons] at enough
    cases fuel with
    | zero => omega
    | succ n =>
      have unit := beq_eq_false_iff_ne.mpr notUnit
      have cr := beq_eq_false_iff_ne.mpr notCR
      change literalBodyOK (n + 1) (92 :: e :: body) = true
      simpa [literalBodyOK, unit, cr, code] using ih n (by omega)
  | @unit v body out fits scalar valid ih =>
    have room : body.length + 6 ≤ fuel := by
      simp only [List.length_append, hexUnitLength] at enough
      omega
    cases fuel with
    | zero => omega
    | succ n =>
      rw [literalHexStep v n body fits]
      exact ih n (by omega)
  | @pair hi lo body out upper lower valid ih =>
    have highFits : hi < 65536 := by have h := highUnitBounds upper; omega
    have lowFits : lo < 65536 := by have h := lowUnitBounds lower; omega
    have room : body.length + 12 ≤ fuel := by
      simp only [List.length_append, hexUnitLength] at enough
      omega
    have splitFuel : fuel = ((fuel - 2) + 1) + 1 := by omega
    rw [splitFuel, literalHexStep hi _ _ highFits, literalHexStep lo _ _ lowFits]
    exact ih (fuel - 2) (by omega)

private theorem followingHexUnit (v : Nat) (body : Bytes) (fits : v < 65536) :
    followingUnit (hexUnit v ++ body) = some (v, body) := by
  change readHexDigits 4 0 ((hexUnit v).drop 2 ++ body) = _
  exact readHexUnit v fits body

private theorem wireRawAdvance (p body : Bytes) (fuel : Nat)
    (safe : ∀ c ∈ p, RawStringByte c) :
    wireBodyOK (fuel + p.length) (p ++ body) = wireBodyOK fuel body := by
  induction p with
  | nil => rfl
  | cons c rest ih =>
    have first := safe c (List.mem_cons.mpr (Or.inl rfl))
    have slash := beq_eq_false_iff_ne.mpr first.2.2
    change wireBodyOK ((fuel + rest.length) + 1) (c :: (rest ++ body)) = _
    simp [wireBodyOK, slash, first.1, ih (fun b mem => safe b (List.mem_cons.mpr (Or.inr mem)))]

private theorem wireHexStep (v fuel : Nat) (body : Bytes) (fits : v < 65536)
    (scalar : v < 55296 ∨ 57344 ≤ v) :
    wireBodyOK (fuel + 1) (hexUnit v ++ body) = wireBodyOK fuel body := by
  change (match readHexDigits 4 0 ((hexUnit v).drop 2 ++ body) with
    | none => false
    | some (word, z) =>
      if lowUnit word then false
      else if highUnit word then
        match followingUnit z with
        | none => false
        | some (low, rest) => lowUnit low && wireBodyOK fuel rest
      else wireBodyOK fuel z) = _
  obtain ⟨hi, lo⟩ := scalarUnitFlags scalar
  simp [readHexUnit v fits, hi, lo]

private theorem wirePairStep (hi lo fuel : Nat) (body : Bytes)
    (upper : highUnit hi = true) (lower : lowUnit lo = true) :
    wireBodyOK (fuel + 1) (hexUnit hi ++ (hexUnit lo ++ body)) = wireBodyOK fuel body := by
  have bounds := highUnitBounds upper
  have highFits : hi < 65536 := by omega
  have lowFits : lo < 65536 := by have h := lowUnitBounds lower; omega
  have notLow : lowUnit hi = false := by
    have below : ¬ 56320 ≤ hi := by omega
    simp [lowUnit, below]
  change (match readHexDigits 4 0 ((hexUnit hi).drop 2 ++ (hexUnit lo ++ body)) with
    | none => false
    | some (word, z) =>
      if lowUnit word then false
      else if highUnit word then
        match followingUnit z with
        | none => false
        | some (low, rest) => lowUnit low && wireBodyOK fuel rest
      else wireBodyOK fuel z) = _
  simp [readHexUnit hi highFits, notLow, upper, followingHexUnit lo body lowFits, lower]

private theorem wireInterior {body out : Bytes} (interior : QuotedInterior body out)
    (fuel : Nat) (enough : body.length ≤ fuel) : wireBodyOK fuel body = true := by
  induction interior generalizing fuel with
  | empty => cases fuel <;> rfl
  | @raw a span body out v head safe valid ih =>
    have room : span.length + body.length + 1 ≤ fuel := by
      simp only [List.length_append, List.length_cons] at enough
      omega
    let n := fuel - (span.length + 1)
    have restFuel : body.length ≤ n := by
      dsimp [n]
      omega
    have splitFuel : fuel = n + (span.length + 1) := by
      dsimp [n]
      omega
    rw [splitFuel]
    exact (wireRawAdvance (a :: span) body n safe).trans (ih n restFuel)
  | @short e b body out code ascii notUnit notCR notSingle valid ih =>
    simp only [List.length_cons] at enough
    cases fuel with
    | zero => omega
    | succ n =>
      have unit := beq_eq_false_iff_ne.mpr notUnit
      simpa [wireBodyOK, unit, code] using ih n (by omega)
  | @unit v body out fits scalar valid ih =>
    have room : body.length + 6 ≤ fuel := by
      simp only [List.length_append, hexUnitLength] at enough
      omega
    cases fuel with
    | zero => omega
    | succ n =>
      rw [wireHexStep v n body fits scalar]
      exact ih n (by omega)
  | @pair hi lo body out upper lower valid ih =>
    have room : body.length + 12 ≤ fuel := by
      simp only [List.length_append, hexUnitLength] at enough
      omega
    cases fuel with
    | zero => omega
    | succ n =>
      rw [wirePairStep hi lo n body upper lower]
      exact ih n (by omega)

private theorem coreRawStep {a : UInt8} {span : Bytes} {v : Nat}
    (head : canonicalHead a span = some (v, span.length)) (safe : RawStringByte a)
    (body : Bytes) : coreCopyStep (a :: (span ++ body)) = some (a :: span, body) := by
  obtain ⟨_, quote, slash, control⟩ := rawGuards safe
  have encoded := (headInverse head).2.2.2.2
  have spanBytes : utf8Bytes v = a :: span := by simpa only [takeWholeSpan] using encoded
  simp [coreCopyStep, quote, slash, control, decodeRawSpan head body, spanBytes]

private theorem coreShortStep {e b : UInt8} (code : shortEscape e = some b)
    (notUnit : e ≠ 117) (notSingle : e ≠ 39) (body : Bytes) :
    coreCopyStep (92 :: e :: body) = some ([b], body) := by
  have unit := beq_eq_false_iff_ne.mpr notUnit
  have single := beq_eq_false_iff_ne.mpr notSingle
  simp [coreCopyStep, unit, single, code] <;> rfl

private theorem coreHexStep (v : Nat) (body : Bytes) (fits : v < 65536)
    (scalar : v < 55296 ∨ 57344 ≤ v) :
    coreCopyStep (hexUnit v ++ body) = some (utf8Bytes v, body) := by
  change (do
    let (word, z) ← readHexDigits 4 0 ((hexUnit v).drop 2 ++ body)
    some (readCoreUnit word z)) = _
  rw [readHexUnit v fits]
  change some (readCoreUnit v body) = _
  simp [readCoreUnit, (scalarUnitFlags scalar).1, coreScalarBytes scalar]

private theorem corePairStep (hi lo : Nat) (body : Bytes)
    (upper : highUnit hi = true) (lower : lowUnit lo = true) :
    coreCopyStep (hexUnit hi ++ (hexUnit lo ++ body)) =
      some (utf8Bytes (joinUnits hi lo), body) := by
  have highFits : hi < 65536 := by have h := highUnitBounds upper; omega
  have lowFits : lo < 65536 := by have h := lowUnitBounds lower; omega
  have nonSurrogate : 57344 ≤ joinUnits hi lo := by unfold joinUnits; omega
  change (do
    let (word, z) ← readHexDigits 4 0 ((hexUnit hi).drop 2 ++ (hexUnit lo ++ body))
    some (readCoreUnit word z)) = _
  rw [readHexUnit hi highFits]
  change some (readCoreUnit hi (hexUnit lo ++ body)) = _
  simp [readCoreUnit, upper, followingHexUnit lo body lowFits, lower,
    coreScalarBytes (Or.inr nonSurrogate)]

private theorem coreCopyCons {a : UInt8} {bytes written suffix out : Bytes} (fuel : Nat)
    (step : coreCopyStep (a :: bytes) = some (written, suffix))
    (tail : coreCopy fuel suffix = some out) :
    coreCopy (fuel + 1) (a :: bytes) = some (written ++ out) := by
  rw [coreCopy, step]
  change (do
    let rest ← coreCopy fuel suffix
    some (written ++ rest)) = _
  rw [tail] <;> rfl

private theorem coreCopyInterior {body out : Bytes} (interior : QuotedInterior body out)
    (fuel : Nat) (enough : body.length ≤ fuel) : coreCopy fuel body = some out := by
  induction interior generalizing fuel with
  | empty =>
    cases fuel <;> rfl
  | @raw a span body out v head safe valid ih =>
    simp only [List.length_append, List.length_cons] at enough
    cases fuel with
    | zero => omega
    | succ n =>
      exact coreCopyCons n (coreRawStep head (safe a (List.mem_cons.mpr (Or.inl rfl))) body)
        (ih n (by omega))
  | @short e b body out code ascii notUnit notCR notSingle valid ih =>
    simp only [List.length_cons] at enough
    cases fuel with
    | zero => omega
    | succ n => exact coreCopyCons n (coreShortStep code notUnit notSingle body) (ih n (by omega))
  | @unit v body out fits scalar valid ih =>
    have room : body.length + 6 ≤ fuel := by
      simp only [List.length_append, hexUnitLength] at enough
      omega
    cases fuel with
    | zero => omega
    | succ n =>
      exact coreCopyCons n (coreHexStep v body fits scalar) (ih n (by omega))
  | @pair hi lo body out upper lower valid ih =>
    have room : body.length + 12 ≤ fuel := by
      simp only [List.length_append, hexUnitLength] at enough
      omega
    cases fuel with
    | zero => omega
    | succ n =>
      exact coreCopyCons n (corePairStep hi lo body upper lower) (ih n (by omega))

private theorem cloneRawStep {a : UInt8} {span : Bytes} {v : Nat}
    (head : canonicalHead a span = some (v, span.length)) (safe : RawStringByte a)
    (fuel : Nat) (body : Bytes) :
    clonePrefix (fuel + 1) ((a :: span) ++ body) =
      let (copied, suffix) := clonePrefix fuel body
      ((a :: span) ++ copied, suffix) := by
  obtain ⟨_, quote, slash, control⟩ := rawGuards safe
  change clonePrefix (fuel + 1) (a :: (span ++ body)) = _
  simp [clonePrefix, quote, slash, control, decodeRawSpan head body]

private theorem cloneInterior {body out : Bytes} (interior : QuotedInterior body out)
    (fuel : Nat) (enough : body.length ≤ fuel) :
    ∃ p z w, clonePrefix fuel body = (p, z) ∧
      body = p ++ z ∧ QuotedInterior z w ∧ out = p ++ w := by
  induction fuel generalizing body out with
  | zero =>
    cases body with
    | nil => exact ⟨[], [], out, rfl, rfl, interior, rfl⟩
    | cons c rest => simp at enough
  | succ n ih =>
    cases interior with
    | empty => exact ⟨[], [], [], rfl, rfl, .empty, rfl⟩
    | @raw a span body out v head safe valid =>
      simp only [List.length_append, List.length_cons] at enough
      obtain ⟨p, z, w, clone, input, remaining, output⟩ := ih valid (by omega)
      have first := safe a (List.mem_cons.mpr (Or.inl rfl))
      refine ⟨(a :: span) ++ p, z, w, ?_, ?_, remaining, ?_⟩
      · rw [cloneRawStep head first, clone]
      · rw [List.append_assoc, ← input]
      · rw [List.append_assoc, ← output]
    | short code ascii notUnit notCR notSingle valid =>
      exact ⟨[], _, _, rfl, rfl, .short code ascii notUnit notCR notSingle valid, rfl⟩
    | unit fits scalar valid =>
      exact ⟨[], _, _, rfl, rfl, .unit fits scalar valid, rfl⟩
    | @pair hi lo body out upper lower valid =>
      exact ⟨[], hexUnit hi ++ (hexUnit lo ++ body), utf8Bytes (joinUnits hi lo) ++ out,
        rfl, (List.nil_append (hexUnit hi ++ (hexUnit lo ++ body))).symm,
        @QuotedInterior.pair hi lo body out upper lower valid,
        (List.nil_append (utf8Bytes (joinUnits hi lo) ++ out)).symm⟩

private theorem coreReadInterior {body out : Bytes} (interior : QuotedInterior body out) :
    coreRead (34 :: (body ++ [34])) = some out := by
  obtain ⟨p, z, w, clone, _, remaining, output⟩ :=
    cloneInterior interior body.length (Nat.le_refl _)
  unfold coreRead
  rw [tokenInteriorExact]
  change (let (copied, suffix) := clonePrefix body.length body
    match suffix with
    | [] => some copied
    | _ => (coreCopy suffix.length suffix).map (copied ++ ·)) = _
  rw [clone, output]
  cases z with
  | nil =>
    cases remaining
    change some p = some (p ++ [])
    rw [List.append_nil]
  | cons a rest =>
    change (coreCopy (a :: rest).length (a :: rest)).map (p ++ ·) = some (p ++ w)
    rw [coreCopyInterior remaining _ (Nat.le_refl _)] <;> rfl

private theorem utf8BytesBound (v : Nat) : (utf8Bytes v).length ≤ 4 := by
  simp only [utf8Bytes, List.length_map, utf8Digits]
  split
  · exact (by decide : 1 ≤ 4)
  split
  · exact (by decide : 2 ≤ 4)
  split
  · exact (by decide : 3 ≤ 4)
  · exact (by decide : 4 ≤ 4)

private theorem interiorWrittenBound {body out : Bytes} (interior : QuotedInterior body out) :
    out.length ≤ body.length := by
  induction interior with
  | empty => exact Nat.le_refl _
  | raw head safe valid ih => simp only [List.length_append]; omega
  | short code ascii notUnit notCR notSingle valid ih => simp only [List.length_cons]; omega
  | @unit v body out fits scalar valid ih =>
    have width := utf8BytesBound v
    simp only [List.length_append, hexUnitLength]
    omega
  | @pair hi lo body out upper lower valid ih =>
    have width := utf8BytesBound (joinUnits hi lo)
    simp only [List.length_append, hexUnitLength]
    omega

private theorem takeWithoutSuffix (p z : Bytes) :
    (p ++ z).take ((p ++ z).length - z.length) = p := by
  have offset : (p ++ z).length - z.length = p.length := by
    simp only [List.length_append]
    omega
  rw [offset, takeWrittenPrefix]

private theorem scanSlowExact (body suffix : Bytes) (escaped : Bool)
    (position : scanCandidate (body ++ (34 :: suffix)).length
      (body ++ (34 :: suffix)) false false = ⟨suffix, true, escaped, false⟩)
    (valid : literalBodyOK body.length body = true) :
    scanSlow (34 :: (body ++ (34 :: suffix))) (body ++ (34 :: suffix)) =
      some (34 :: (body ++ [34]), suffix) := by
  have source : 34 :: (body ++ (34 :: suffix)) = (34 :: (body ++ [34])) ++ suffix := by
    simp only [List.cons_append, List.append_assoc] <;> rfl
  have slice : (34 :: (body ++ (34 :: suffix))).take
      ((34 :: (body ++ (34 :: suffix))).length - suffix.length) = 34 :: (body ++ [34]) := by
    rw [source, takeWithoutSuffix]
  unfold scanSlow
  dsimp only
  rw [position]
  cases escaped
  · change some ((34 :: (body ++ (34 :: suffix))).take
      ((34 :: (body ++ (34 :: suffix))).length - suffix.length), suffix) = _
    rw [slice]
  · change (do
      let interior ← tokenInterior ((34 :: (body ++ (34 :: suffix))).take
        ((34 :: (body ++ (34 :: suffix))).length - suffix.length))
      if literalBodyOK interior.length interior then
        some ((34 :: (body ++ (34 :: suffix))).take
          ((34 :: (body ++ (34 :: suffix))).length - suffix.length), suffix)
      else none) = _
    rw [slice, tokenInteriorExact]
    change (if literalBodyOK body.length body then some (34 :: (body ++ [34]), suffix)
      else none) = _
    rw [valid] <;> rfl

private theorem asciiRunPartition (bytes : Bytes) :
    bytes = (asciiRun bytes).1 ++ (asciiRun bytes).2 ∧
      (asciiRun bytes).1.all asciiRunByte = true := by
  induction bytes with
  | nil => exact ⟨rfl, rfl⟩
  | cons c rest ih =>
    cases pass : asciiRunByte c with
    | false =>
      simp only [asciiRun, pass] <;> exact ⟨rfl, rfl⟩
    | true =>
      cases run : asciiRun rest with
      | mk p z =>
        simp only [run] at ih
        simp only [asciiRun, pass, run]
        change c :: rest = c :: (p ++ z) ∧ (c :: p).all asciiRunByte = true
        exact ⟨congrArg (List.cons c) ih.1, by simp [pass, ih.2]⟩

private theorem scanAsciiClose (p z : Bytes) (plain : p.all asciiRunByte = true)
    (fuel : Nat) (room : p.length < fuel) :
    scanCandidate fuel (p ++ (34 :: z)) false false = ⟨z, true, false, false⟩ := by
  induction p generalizing fuel with
  | nil =>
    cases fuel with
    | zero => simp at room
    | succ n => rfl
  | cons c rest ih =>
    simp only [List.all_cons, Bool.and_eq_true] at plain
    simp only [List.length_cons] at room
    have byte := plain.1
    simp only [asciiRunByte, decide_eq_true_eq] at byte
    have safe : RawStringByte c := ⟨byte.1, byte.2.2.1, byte.2.2.2⟩
    cases fuel with
    | zero => omega
    | succ n =>
      change scanCandidate (n + 1) (c :: (rest ++ (34 :: z))) false false = _
      rw [scanPassRaw safe n _ false false (Or.inl byte.2.1)]
      exact ih plain.2 n (by omega)

private theorem scanQInterior {body out : Bytes} (interior : QuotedInterior body out)
    (suffix : Bytes) :
    scanQ (34 :: (body ++ (34 :: suffix))) = some (34 :: (body ++ [34]), suffix) := by
  let rest := body ++ (34 :: suffix)
  have room : body.length < rest.length := by
    dsimp [rest]
    simp only [List.length_append, List.length_cons]
    omega
  obtain ⟨seen, endScan⟩ := scanInterior interior rest.length room suffix false
  have slow : scanSlow (34 :: rest) rest = some (34 :: (body ++ [34]), suffix) :=
    scanSlowExact body suffix seen endScan (literalInterior interior _ (Nat.le_refl _))
  have partition := asciiRunPartition rest
  change (let (p, tail) := asciiRun rest
    match tail with
    | [] => scanSlow (34 :: rest) rest
    | e :: z =>
      if e == 34 then some (34 :: (p ++ [e]), z)
      else scanSlow (34 :: rest) rest) = _
  cases run : asciiRun rest with
  | mk p tail =>
    simp only [run] at partition
    try rw [run]
    cases tail with
    | nil => exact slow
    | cons e z =>
      by_cases quote : e = 34
      · subst e
        have parts : rest = p ++ (34 :: z) := partition.1
        have fastRoom : p.length < rest.length := by
          rw [parts]
          simp only [List.length_append, List.length_cons]
          omega
        have fastEnd : scanCandidate rest.length rest false false = ⟨z, true, false, false⟩ := by
          have fast := scanAsciiClose p z partition.2 rest.length fastRoom
          simpa only [← parts] using fast
        have sameSuffix : z = suffix := congrArg QuoteCandidate.suffix (fastEnd.symm.trans endScan)
        subst z
        have fastSource : 34 :: rest = (34 :: (p ++ [34])) ++ suffix := by
          rw [parts]
          simp only [List.cons_append, List.append_assoc] <;> rfl
        have exactSource : 34 :: rest = (34 :: (body ++ [34])) ++ suffix := by
          simp only [rest, List.cons_append, List.append_assoc] <;> rfl
        have token : (34 :: (p ++ [34])) = 34 :: (body ++ [34]) := by
          calc
            _ = (34 :: rest).take ((34 :: rest).length - suffix.length) := by
              rw [fastSource, takeWithoutSuffix]
            _ = _ := by rw [exactSource, takeWithoutSuffix]
        change some (34 :: (p ++ [34]), suffix) = _
        rw [token]
      · have different := beq_eq_false_iff_ne.mpr quote
        simpa only [different, Bool.false_eq_true, ite_false] using slow

private theorem readQuoted (t : Ranges) (x z : Bytes) :
    let q := (qWrites t x).flatten
    scanQ (q ++ z) = some (q, z) ∧ wireString q = true ∧
    coreRead q = some (repair x) ∧ CanonicalUtf8 (repair x) ∧
    (repair x).length ≤ 3 * x.length := by
  dsimp only
  rw [(qExact t x).1]
  let body := quoteBody t x.length x
  have interior : QuotedInterior body (repair x) := quoteBodyInterior t x.length x
  change scanQ (34 :: ((body ++ [34]) ++ z)) = some (34 :: (body ++ [34]), z) ∧
    wireString (34 :: (body ++ [34])) = true ∧
    coreRead (34 :: (body ++ [34])) = some (repair x) ∧
    CanonicalUtf8 (repair x) ∧ (repair x).length ≤ 3 * x.length
  refine ⟨?_, ?_, coreReadInterior interior, repairProperties x⟩
  · rw [List.append_assoc]
    exact scanQInterior interior z
  · unfold wireString
    rw [tokenInteriorExact]
    exact wireInterior interior body.length (Nat.le_refl _)

private theorem savedRead {u : Inputs V} {v : View V} {s : Selection Options} {r : Request R}
    (t : Ranges) (saved : D (upstream u) v s r) (sound : SoundText u) :
    ∀ x ∈ usedStrings r, ∀ z : Bytes,
      let q := (qWrites t x).flatten
      scanQ (q ++ z) = some (q, z) ∧ wireString q = true ∧ coreRead q = some x := by
  intro x mem z
  obtain ⟨scan, wire, copy, _⟩ := readQuoted t x z
  rw [savedRepairIdentity saved sound x mem] at copy
  exact ⟨scan, wire, copy⟩

-- These are byte offsets relative to the opening quote and the start of
-- the interior. The suffix is arbitrary, so it can also be a malformed frame.
private theorem quotedReadOffsets (t : Ranges) (x z : Bytes) :
    let q := (qWrites t x).flatten
    let source := q ++ z
    let endOffset := source.length - z.length
    endOffset = q.length ∧ source.take endOffset = q ∧ source.drop endOffset = z ∧
    2 ≤ endOffset ∧ (repair x).length ≤ endOffset - 2 := by
  dsimp only
  let q := (qWrites t x).flatten
  have offset : (q ++ z).length - z.length = q.length := by
    simp only [List.length_append]
    omega
  have bounds : 2 ≤ q.length ∧ (repair x).length ≤ q.length - 2 := by
    have output := interiorWrittenBound (quoteBodyInterior t x.length x)
    change (repair x).length ≤ (quoteBody t x.length x).length at output
    simp only [q, (qExact t x).1, quoted, List.length_append, List.length_cons, List.length_nil]
    omega
  rw [offset]
  exact ⟨rfl, takeWrittenPrefix q z, dropWrittenPrefix q z, bounds⟩

private theorem observedSavedPlacement {u : Inputs V} {view : View V}
    {s : Selection Options} {r : Request R} (t : Ranges)
    (saved : D (upstream u) view s r) (sound : SoundText u) (b : Bytes) (p : StringPlacement)
    (used : p.original ∈ usedStrings r)
    (frame : b = p.before ++ (qWrites t p.original).flatten ++ p.suffix)
    (separator : p.suffix.head? = some 44 ∨ p.suffix.head? = some 125) :
    ObservedPlacement t b p := by
  obtain ⟨scan, wire, copy⟩ := savedRead t saved sound p.original used p.suffix
  have atOffset : b.drop p.before.length = (qWrites t p.original).flatten ++ p.suffix := by
    rw [frame]
    simpa only [List.append_assoc] using
      dropWrittenPrefix p.before ((qWrites t p.original).flatten ++ p.suffix)
  refine ⟨frame, ?_, wire, copy, separator⟩
  rw [atOffset]
  exact scan

-- Split the independent variable image at its framing literals. The colon
-- belongs to the key piece and the immediate comma or brace to the value
-- piece. No offsets or token contents are recovered by searching the image.
private inductive ValueEnd where
  | comma | brace

private def ValueEnd.byte : ValueEnd → UInt8
  | .comma => 44
  | .brace => 125

private inductive FramePiece where
  | raw (bytes : Bytes)
  | key (name : String)
  | value (original : Bytes) (ending : ValueEnd)

private def keyToken (name : String) : Bytes := literal ("\"" ++ name ++ "\"")

private def FramePiece.bytes (t : Ranges) : FramePiece → Bytes
  | .raw bytes => bytes
  | .key name => keyToken name ++ [58]
  | .value original ending => quoted t original ++ [ending.byte]

private def FramePiece.original : FramePiece → Option Bytes
  | .value x _ => some x
  | _ => none

private def FramePiece.name : FramePiece → Option String
  | .key name => some name
  | _ => none

private def frameBytes (t : Ranges) : List FramePiece → Bytes
  | [] => []
  | piece :: rest => FramePiece.bytes t piece ++ frameBytes t rest

private theorem frameBytesAppend (t : Ranges) (p q : List FramePiece) :
    frameBytes t (p ++ q) = frameBytes t p ++ frameBytes t q := by
  induction p with
  | nil => rfl
  | cons piece rest ih => simp only [List.cons_append, frameBytes, ih, List.append_assoc]

private def pageFrame (r : R) : List FramePiece :=
  if 0 < r.size then
    if r.cursor = [] then
      [.raw [44], .key "page", .raw [123], .key "pageSize", .raw (decimal r.size.toNat),
        .raw [125]]
    else
      [.raw [44], .key "page", .raw [123], .key "pageSize", .raw (decimal r.size.toNat ++ [44]),
        .key "nextPageToken", .value r.cursor .brace]
  else if r.cursor = [] then []
  else [.raw [44], .key "page", .raw [123], .key "nextPageToken", .value r.cursor .brace]

private def savedFrame (op : ReadOp) (r : R) : List FramePiece :=
  if listing op then
    [.raw [123], .key "scope", .raw [123], .key ((scopeKey r.kind).getD ""),
      .value r.id .brace] ++
      (if op = .tasksList then pageFrame r else []) ++ [.raw [125]]
  else if op = .attachmentsDownload then
    [.raw [123], .key "id", .value r.id .comma, .key "destination", .value r.destination .brace]
  else [.raw [123], .key "id", .value r.id .brace]

section
private theorem specifiedString (t : Ranges) (x : Bytes) :
    (specifiedScalar t).str x = some (quoted t x) := rfl

private theorem specifiedNumber (t : Ranges) (n : Int) :
    (specifiedScalar t).num n =
      (if 1 ≤ n ∧ n ≤ 1000 then some (decimal n.toNat) else none) := rfl

attribute [local simp] pageFrame savedFrame listImage getImage downloadImage
  varImage specifiedString specifiedNumber scopeKey listing frameBytes frameBytesAppend FramePiece.bytes
  ValueEnd.byte keyToken List.append_assoc

section
attribute [local simp] pageImage

private theorem pageFrameImage (t : Ranges) (r : R) (bounded : r.size ≤ 1000) :
    pageImage (specifiedScalar t) r = some (frameBytes t (pageFrame r)) := by
  by_cases size : 0 < r.size
  · have numeric : 1 ≤ r.size ∧ r.size ≤ 1000 := ⟨by omega, bounded⟩
    by_cases cursor : r.cursor = [] <;> simp [*] <;> rfl
  · by_cases cursor : r.cursor = [] <;> simp [*] <;> rfl

end

private theorem savedFrameImage (t : Ranges) (r : Request R) (op : ReadOp)
    (operation : r.readerOp = some op) (facts : Facts op r.tail) :
    varImage (specifiedScalar t) r = some (frameBytes t (savedFrame op r.tail)) := by
  have target := facts.target
  cases op
  case tasksList =>
    have bounded : r.tail.size ≤ 1000 := (show 0 ≤ r.tail.size ∧ r.tail.size ≤ 1000 from
      facts.page).2
    have page := pageFrameImage t r.tail bounded
    cases hk : r.tail.kind <;> simp [validTarget, hk] at target
    all_goals simp [*] <;> rfl
  case foldersList =>
    cases hk : r.tail.kind <;> simp [validTarget, hk] at target
    all_goals simp [*] <;> rfl
  case attachmentsList =>
    cases hk : r.tail.kind <;> simp [validTarget, hk] at target
    all_goals simp [*] <;> rfl
  all_goals simp [*] <;> rfl

attribute [local simp] FramePiece.original usedStrings

private theorem savedFrameStrings (r : Request R) (op : ReadOp) (facts : Facts op r.tail) :
    (savedFrame op r.tail).filterMap FramePiece.original = usedStrings r := by
  cases op
  case tasksList =>
    have dest := noDestination facts (by decide)
    by_cases size : 0 < r.tail.size <;> by_cases cursor : r.tail.cursor = [] <;>
      simp [*] <;> rfl
  all_goals
    have cursor := (noPage facts (by decide)).2
    first
    | have dest := noDestination facts (by decide)
      simp [*] <;> rfl
    | have dest := facts.destinationPresent.mpr rfl
      simp [*] <;> rfl
end

private def savedKeyOrder (op : ReadOp) (r : R) : List String :=
  if listing op then
    ["scope", (scopeKey r.kind).getD ""] ++
      (if op = .tasksList then
        if 0 < r.size then
          ["page", "pageSize"] ++ (if r.cursor = [] then [] else ["nextPageToken"])
        else if r.cursor = [] then [] else ["page", "nextPageToken"]
      else [])
  else if op = .attachmentsDownload then ["id", "destination"] else ["id"]

section
attribute [local simp] savedFrame savedKeyOrder listing scopeKey pageFrame FramePiece.name

private theorem savedFrameKeys (op : ReadOp) (r : R) :
    (savedFrame op r).filterMap FramePiece.name = savedKeyOrder op r := by
  cases op
  case tasksList =>
    by_cases size : 0 < r.size <;> by_cases cursor : r.cursor = [] <;>
      simp [*] <;> rfl
  all_goals rfl

private def literalKeyNames : List String :=
  ["id", "destination", "scope", "accountId", "folderId", "projectId", "spaceId", "taskId",
    "page", "pageSize", "nextPageToken"]

private theorem savedKeyAllowed (op : ReadOp) (r : R) (facts : Facts op r)
    (name : String) (mem : name ∈ savedKeyOrder op r) : name ∈ literalKeyNames := by
  have target := facts.target
  cases op <;> cases hk : r.kind <;> simp [validTarget, hk] at target
  all_goals
    by_cases size : 0 < r.size <;> by_cases cursor : r.cursor = [] <;> simp [*] at mem
  all_goals
    first
    | subst name; decide
    | rcases mem with h | h <;> subst name <;> decide
    | rcases mem with h | h | h <;> subst name <;> decide
    | rcases mem with h | h | h | h <;> subst name <;> decide
    | rcases mem with h | h | h | h | h <;> subst name <;> decide
end

private structure LocatedPiece where
  before : Bytes
  piece : FramePiece
  after : Bytes

private def locateFrame (t : Ranges) (startBytes : Bytes) : List FramePiece → List LocatedPiece
  | [] => []
  | piece :: rest =>
    ⟨startBytes, piece, frameBytes t rest⟩ :: locateFrame t (startBytes ++ FramePiece.bytes t piece) rest

private def LocatedPiece.stringPlacement (p : LocatedPiece) : Option StringPlacement :=
  match p.piece with
  | .value x ending => some ⟨x, p.before, ending.byte :: p.after⟩
  | _ => none

private theorem locateFrameNames (t : Ranges) (startBytes : Bytes) (pieces : List FramePiece) :
    (locateFrame t startBytes pieces).filterMap (fun p => p.piece.name) =
      pieces.filterMap FramePiece.name := by
  induction pieces generalizing startBytes with
  | nil => rfl
  | cons piece rest ih =>
    cases piece <;> simp only [locateFrame, List.filterMap_cons, FramePiece.name]
    case raw => exact ih _
    case key name => exact congrArg (List.cons name) (ih _)
    case value => exact ih _

private theorem locateFrameStrings (t : Ranges) (startBytes : Bytes) (pieces : List FramePiece) :
    ((locateFrame t startBytes pieces).filterMap LocatedPiece.stringPlacement).map
        StringPlacement.original = pieces.filterMap FramePiece.original := by
  induction pieces generalizing startBytes with
  | nil => rfl
  | cons piece rest ih =>
    cases piece <;>
      simp only [locateFrame, List.filterMap_cons, LocatedPiece.stringPlacement,
        FramePiece.original, List.map_cons, ih]

-- Every next piece starts at or after the previous piece's end, including
-- across the nested scope and page objects.
private def FrameOffsets (t : Ranges) (start : Nat) : List LocatedPiece → Prop
  | [] => True
  | p :: rest =>
    start ≤ p.before.length ∧ FrameOffsets t (p.before.length + (FramePiece.bytes t p.piece).length) rest

private theorem locateFrameOffsets (t : Ranges) (startBytes : Bytes) (pieces : List FramePiece) :
    FrameOffsets t startBytes.length (locateFrame t startBytes pieces) := by
  induction pieces generalizing startBytes with
  | nil => exact True.intro
  | cons piece rest ih =>
    refine ⟨Nat.le_refl _, ?_⟩
    simpa only [List.length_append] using ih (startBytes ++ FramePiece.bytes t piece)

private def LocatedRead (t : Ranges) (b : Bytes) (p : LocatedPiece) : Prop :=
  b = p.before ++ FramePiece.bytes t p.piece ++ p.after ∧
  match p.piece with
  | .raw _ => True
  | .key name =>
    scanQ (b.drop p.before.length) = some (keyToken name, 58 :: p.after) ∧
      wireString (keyToken name) = true ∧ coreRead (keyToken name) = some (literal name)
  | .value x ending => ObservedPlacement t b ⟨x, p.before, ending.byte :: p.after⟩

private theorem locateFrameRead {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} (t : Ranges)
    (saved : D (upstream u) v s r) (sound : SoundText u) (b startBytes : Bytes)
    (pieces : List FramePiece) (bytes : b = startBytes ++ frameBytes t pieces)
    (strings : ∀ x ∈ pieces.filterMap FramePiece.original, x ∈ usedStrings r)
    (keys : ∀ name ∈ pieces.filterMap FramePiece.name, name ∈ literalKeyNames) :
    ∀ p ∈ locateFrame t startBytes pieces, LocatedRead t b p := by
  induction pieces generalizing startBytes with
  | nil => intro p mem; cases mem
  | cons piece rest ih =>
    intro p mem
    simp only [locateFrame, List.mem_cons] at mem
    have frame : b = (startBytes ++ FramePiece.bytes t piece) ++ frameBytes t rest := by
      simpa only [frameBytes, List.append_assoc] using bytes
    rcases mem with head | tail
    · subst p
      refine ⟨frame, ?_⟩
      cases piece with
      | raw _ => exact True.intro
      | key name =>
        have allowed : name ∈ literalKeyNames := keys name (by
          exact List.mem_cons.mpr (Or.inl rfl))
        obtain ⟨scan, wire, copy⟩ := literalKeysRead (frameBytes t rest) name allowed
        have offset : b.drop startBytes.length = keyToken name ++ (58 :: frameBytes t rest) := by
          rw [bytes]
          change (startBytes ++ ((keyToken name ++ [58]) ++ frameBytes t rest)).drop
            startBytes.length = _
          rw [dropWrittenPrefix, List.append_assoc] <;> rfl
        refine ⟨?_, wire, copy⟩
        rw [offset]
        exact scan
      | value x ending =>
        have used : x ∈ usedStrings r := strings x (by
          exact List.mem_cons.mpr (Or.inl rfl))
        apply observedSavedPlacement t saved sound b _ used
        · simpa only [frameBytes, FramePiece.bytes, (qExact t x).1, List.append_assoc,
            List.cons_append, List.nil_append] using bytes
        · cases ending
          · exact Or.inl rfl
          · exact Or.inr rfl
    · apply ih (startBytes ++ FramePiece.bytes t piece) frame _ _ p tail
      · intro x used
        apply strings x
        cases piece
        case value => exact List.mem_cons.mpr (Or.inr used)
        all_goals exact used
      · intro name used
        apply keys name
        cases piece
        case key => exact List.mem_cons.mpr (Or.inr used)
        all_goals exact used

private theorem savedOccurrenceReadback {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} (t : Ranges)
    (saved : D (upstream u) v s r) (sound : SoundText u) :
    ∃ op i b, r.readerOp = some op ∧ ByteWitness (upstream u) r s.fields op i ∧
      buildVars u (scalar t) r = some b ∧ varImage (scalar t) r = some b ∧
      buildVars u (specifiedScalar t) r = some b ∧ varImage (specifiedScalar t) r = some b ∧
      0 < b.length ∧ b.length ≤ 65536 ∧
      let pieces := locateFrame t [] (savedFrame op r.tail)
      ((pieces.filterMap LocatedPiece.stringPlacement).map StringPlacement.original =
        usedStrings r) ∧
      pieces.filterMap (fun p => p.piece.name) = savedKeyOrder op r.tail ∧
      FrameOffsets t 0 pieces ∧ ∀ p ∈ pieces, LocatedRead t b p := by
  obtain ⟨op, i, b, operation, doc, built, scalarImage, builtSpec, image, positive, bound⟩ :=
    savedScalarImage t saved
  obtain ⟨_, _, _, valid, sink⟩ := savedGuard saved
  have facts := savedFacts operation valid sink
  have bytes := Option.some.inj (image.symm.trans (savedFrameImage t r op operation facts))
  have strings := savedFrameStrings r op facts
  have keys := savedFrameKeys op r.tail
  refine ⟨op, i, b, operation, doc, built, scalarImage, builtSpec, image, positive, bound,
    (locateFrameStrings t [] _).trans strings, (locateFrameNames t [] _).trans keys,
    locateFrameOffsets t [] _, ?_⟩
  apply locateFrameRead t saved sound b []
  · exact bytes
  · intro x used
    rwa [strings] at used
  · intro name mem
    rw [keys] at mem
    exact savedKeyAllowed op r.tail facts name mem

-- These literal placements are independent oracles for the computed prefixes
-- and suffixes. In the repeated fixture both values are P at different offsets.
private theorem savedFixtureFramePositions (t : Ranges) (f : Fixture) :
    (locateFrame t [] (savedFrame (fixtureOp f) (fixtureRequest f).tail)).filterMap
      LocatedPiece.stringPlacement = fixturePlacements f := by
  cases f <;> rfl

private theorem repeatedFramePositions (t : Ranges) :
    (locateFrame t [] (savedFrame .tasksList repeatedRequest.tail)).filterMap
      LocatedPiece.stringPlacement = repeatedPlacements := by
  rfl

-- A bound on the start of the next string survives dropping raw pieces and
-- keys. For a value, the complete piece adds one byte beyond the quoted span.
private def StringOffsets (t : Ranges) (start : Nat) : List StringPlacement → Prop
  | [] => True
  | p :: rest =>
    start ≤ p.before.length ∧
      StringOffsets t (p.before.length + (qWrites t p.original).flatten.length) rest

private theorem weakenStringOffsets {t : Ranges} {lo hi : Nat} {ps : List StringPlacement}
    (le : lo ≤ hi) (offsets : StringOffsets t hi ps) : StringOffsets t lo ps := by
  cases ps with
  | nil => exact True.intro
  | cons p rest => exact ⟨Nat.le_trans le offsets.1, offsets.2⟩

private theorem stringOffsetsOfFrame (t : Ranges) (start : Nat) (ps : List LocatedPiece)
    (offsets : FrameOffsets t start ps) :
    StringOffsets t start (ps.filterMap LocatedPiece.stringPlacement) := by
  induction ps generalizing start with
  | nil => exact True.intro
  | cons p rest ih =>
    obtain ⟨first, later⟩ := offsets
    have tail := ih _ later
    cases p with
    | mk before piece after =>
      cases piece with
      | raw b =>
        exact weakenStringOffsets (Nat.le_trans first (Nat.le_add_right before.length _)) tail
      | key name =>
        exact weakenStringOffsets (Nat.le_trans first (Nat.le_add_right before.length _)) tail
      | value x ending =>
        refine ⟨first, weakenStringOffsets ?_ tail⟩
        change before.length + (qWrites t x).flatten.length ≤
          before.length + (quoted t x ++ [ending.byte]).length
        rw [(qExact t x).1, List.length_append]
        omega

private theorem orderedStringOffsets (t : Ranges) (start : Nat) (ps : List StringPlacement)
    (offsets : StringOffsets t start ps) : OrderedPlacements t ps := by
  induction ps generalizing start with
  | nil => exact True.intro
  | cons p rest ih =>
    have later := offsets.2
    cases rest with
    | nil => exact True.intro
    | cons q qs => exact ⟨later.1, ih _ later⟩

private theorem locatedStringReads {t : Ranges} {b : Bytes} {ps : List LocatedPiece}
    (reads : ∀ p ∈ ps, LocatedRead t b p) :
    ∀ q ∈ ps.filterMap LocatedPiece.stringPlacement, ObservedPlacement t b q := by
  intro q mem
  obtain ⟨p, present, eq⟩ := List.mem_filterMap.mp mem
  have observed := (reads p present).2
  cases hp : p.piece with
  | raw bytes => simp [LocatedPiece.stringPlacement, hp] at eq
  | key name => simp [LocatedPiece.stringPlacement, hp] at eq
  | value x ending =>
    have loc : some (⟨x, p.before, ending.byte :: p.after⟩ : StringPlacement) = some q := by
      simpa only [LocatedPiece.stringPlacement, hp] using eq
    rw [hp] at observed
    rw [← Option.some.inj loc]
    exact observed

private theorem savedStringPositions {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} (t : Ranges)
    (saved : D (upstream u) v s r) (sound : SoundText u) :
    ∃ op i b, r.readerOp = some op ∧ ByteWitness (upstream u) r s.fields op i ∧
      buildVars u (specifiedScalar t) r = some b ∧ varImage (specifiedScalar t) r = some b ∧
      let ps := locateFrame t [] (savedFrame op r.tail)
      let strings := ps.filterMap LocatedPiece.stringPlacement
      strings.map StringPlacement.original = usedStrings r ∧
      OrderedPlacements t strings ∧ (∀ p ∈ strings, ObservedPlacement t b p) ∧
      ps.filterMap (fun p => p.piece.name) = savedKeyOrder op r.tail ∧
      (∀ p ∈ ps, LocatedRead t b p) := by
  obtain ⟨op, i, b, operation, doc, _, _, built, image, _, _, strings, keys, offsets, reads⟩ :=
    savedOccurrenceReadback t saved sound
  exact ⟨op, i, b, operation, doc, built, image, strings,
    orderedStringOffsets t 0 _ (stringOffsetsOfFrame t 0 _ offsets), locatedStringReads reads,
    keys, reads⟩

private theorem savedFixtureOccurrenceReadback (t : Ranges) (f : Fixture) :
    (∀ p ∈ fixturePlacements f, ObservedPlacement t (fixtureBytes f) p) ∧
    ∀ p ∈ locateFrame t [] (savedFrame (fixtureOp f) (fixtureRequest f).tail),
      LocatedRead t (fixtureBytes f) p := by
  obtain ⟨op, _, b, operation, _, _, image, _, _, values, _, reads⟩ :=
    savedStringPositions t (concreteSaved f) fixtureSoundText
  have sameOp : fixtureOp f = op := Option.some.inj operation
  subst op
  have expected : varImage (specifiedScalar t) (fixtureRequest f) = some (fixtureBytes f) := by
    rw [← scalarAgrees t]
    exact scalarFixtureImage t f
  have sameBytes := Option.some.inj (image.symm.trans expected)
  subst b
  rw [savedFixtureFramePositions] at values
  exact ⟨values, reads⟩

private theorem repeatedOccurrenceReadback (t : Ranges) :
    let b := literal "{\"scope\":{\"projectId\":\"P\"},\"page\":{\"pageSize\":1000,\"nextPageToken\":\"P\"}}"
    (∀ p ∈ repeatedPlacements, ObservedPlacement t b p) ∧
    ∀ p ∈ locateFrame t [] (savedFrame .tasksList repeatedRequest.tail), LocatedRead t b p := by
  have sound : SoundText repeatedInputs := fixtureSoundText
  obtain ⟨op, _, b, operation, _, _, image, _, _, values, _, reads⟩ :=
    savedStringPositions t repeatedSaved sound
  have sameOp : ReadOp.tasksList = op := Option.some.inj operation
  subst op
  have sameBytes := Option.some.inj (image.symm.trans (repeatedStringPlacement t).1)
  subst b
  rw [repeatedFramePositions] at values
  exact ⟨values, reads⟩

-- spec.text calls the frozen validity walk even for empty input. The empty
-- shortcut in the abstract text guard agrees once its callback is fixed.
private def frozenSpecText (limit : Nat) (x : Bytes) : Bool :=
  decide (x.length ≤ limit) && (frozenUtf8Valid x &&
    x.all (fun c => decide (32 ≤ c.toNat ∧ c.toNat ≠ 127)))

private theorem frozenSpecTextAgrees (limit : Nat) (x : Bytes) :
    frozenSpecText limit x = text frozenUtf8Valid limit x := by
  cases x <;> rfl

private theorem utf8ValidityComplete {x : Bytes} (canonical : CanonicalUtf8 x) :
    ∀ fuel, x.length ≤ fuel → utf8ValidityWalk fuel x = true := by
  induction canonical with
  | empty =>
    intro fuel _
    cases fuel <;> rfl
  | @next a rest v k head _ ih =>
    intro fuel enough
    cases fuel with
    | zero => simp at enough
    | succ fuel =>
      simp only [List.length_cons] at enough
      have dropped : (rest.drop k).length = rest.length - k := by simp
      rw [utf8ValidityWalk, headExact, head]
      exact ih fuel (by omega)

private theorem frozenUtf8Validity (x : Bytes) :
    frozenUtf8Valid x = true ↔ CanonicalUtf8 x :=
  ⟨utf8ValiditySound x.length x, fun canonical =>
    utf8ValidityComplete canonical x.length (Nat.le_refl _)⟩

private theorem frozenSourceTextSound (u : Inputs V) :
    SoundText { u with utf8Valid := frozenUtf8Valid } :=
  frozenTextSound _ rfl

-- get_u4_rune reads the four ASCII digits after an actual backslash-u.
-- This is its accumulating base-16 computation before any surrogate handling.
private theorem fourDigitScalar (a b c d : UInt8) (w x y z : Nat)
    (da : readHexDigit a = some w) (db : readHexDigit b = some x)
    (dc : readHexDigit c = some y) (dd : readHexDigit d = some z) :
    let value := 4096 * w + 256 * x + 16 * y + z
    readHexDigits 4 0 [a, b, c, d] = some (value, []) ∧ value < 65536 := by
  refine ⟨?_, ?_⟩
  · exact readFourDigits da db dc dd []
  · have wa := (readHexDigitBounds da).2.2
    have xb := (readHexDigitBounds db).2.2
    have yc := (readHexDigitBounds dc).2.2
    have zd := (readHexDigitBounds dd).2.2
    omega

private theorem joinedScalarRange {hi lo : Nat}
    (upper : highUnit hi = true) (lower : lowUnit lo = true) :
    65536 ≤ joinUnits hi lo ∧ joinUnits hi lo < 1114112 := by
  simp only [highUnit, lowUnit, decide_eq_true_eq] at upper lower
  unfold joinUnits
  omega

-- In a subtracted byte lane under bit 7, the first input below the threshold
-- wraps into the high half. Once that lane sets a high bit, later borrows
-- cannot change the block's nonzero verdict.
private def subtractLanes (threshold borrow : Nat) : List Nat → Bool
  | [] => false
  | x :: xs =>
    decide (128 ≤ (x + 256 - (threshold + borrow)) % 256) ||
      subtractLanes threshold (if x < threshold + borrow then 1 else 0) xs

private theorem subtractLanesClear (threshold : Nat) (bound : threshold ≤ 128)
    (lanes : List Nat) (low : ∀ x ∈ lanes, x < 128) :
    subtractLanes threshold 0 lanes = !(lanes.all (fun x => decide (threshold ≤ x))) := by
  induction lanes with
  | nil => rfl
  | cons x xs ih =>
    have small := low x (List.mem_cons.mpr (Or.inl rfl))
    have next := ih (fun y mem => low y (List.mem_cons.mpr (Or.inr mem)))
    by_cases stop : x < threshold
    · have digit : (x + 256 - threshold) % 256 = x + 256 - threshold := by
        omega
      have high : 128 ≤ (x + 256 - threshold) % 256 := by
        rw [digit]
        omega
      have reject : ¬ threshold ≤ x := by omega
      simp only [subtractLanes, Nat.add_zero, List.all_cons]
      simp [high, reject]
    · have digit : (x + 256 - threshold) % 256 = x - threshold := by omega
      have high : ¬ 128 ≤ (x + 256 - threshold) % 256 := by
        rw [digit]
        omega
      have accept : threshold ≤ x := by omega
      simp only [subtractLanes, Nat.add_zero, List.all_cons]
      simp [high, stop, accept, next]


-- Decimal readback for the positive pageSize projection of .JSON.
private inductive K where
  | openBrace | closeBrace | colon | comma | str | integer | float | eof
  deriving DecidableEq

private structure Tok where
  kind : K
  raw : Bytes
  start : Nat

private def Tok.stop (tok : Tok) : Nat :=
  tok.start + tok.raw.length

private inductive DecScan where
  | success (tok : Tok) (rest : Bytes)
  | invalidNumber (tok : Tok) (rest : Bytes)
  | outside

private inductive J where
  | str (bytes : Bytes)
  | integer (value : Int)
  | obj (entries : List (Bytes × J))

private def decimalByte (c : UInt8) : Prop :=
  48 ≤ c.toNat ∧ c.toNat ≤ 57

private instance decimalByteDecidable (c : UInt8) : Decidable (decimalByte c) :=
  inferInstanceAs (Decidable (48 ≤ c.toNat ∧ c.toNat ≤ 57))

private def digitValue (c : UInt8) : Option Nat :=
  if decimalByte c then some (c.toNat - 48) else none

private theorem decimalDigitByte (d : Nat) (small : d < 10) :
    (decimalDigit d).toNat = 48 + d ∧ decimalByte (decimalDigit d) := by
  have repr : (decimalDigit d).toNat = (48 + d) % 256 := by simp [decimalDigit]
  rw [Nat.mod_eq_of_lt (show 48 + d < 256 by omega)] at repr
  refine ⟨repr, ?_⟩
  unfold decimalByte
  rw [repr]
  omega

private theorem digitValueInverse (d : Nat) (small : d < 10) :
    digitValue (decimalDigit d) = some d := by
  obtain ⟨repr, digit⟩ := decimalDigitByte d small
  simp [digitValue, digit, repr]

private def decimalFold (value : Nat) : Bytes → Nat
  | [] => value
  | c :: rest => decimalFold (value * 10 + (c.toNat - 48)) rest

private theorem decimalFoldAppend (value : Nat) (xs ys : Bytes) :
    decimalFold value (xs ++ ys) = decimalFold (decimalFold value xs) ys := by
  induction xs generalizing value with
  | nil => rfl
  | cons c rest ih => exact ih _

private theorem decimalFoldGrows (value : Nat) (xs : Bytes) :
    value ≤ decimalFold value xs := by
  induction xs generalizing value with
  | nil => exact Nat.le_refl _
  | cons c rest ih =>
    exact Nat.le_trans (by omega : value ≤ value * 10 + (c.toNat - 48)) (ih _)

private theorem decimalLoopValue (fuel n : Nat) (enough : n < fuel) (pos : 0 < n) :
    let w := decimalLoop fuel n
    (∀ c ∈ w, decimalByte c) ∧ decimalFold 0 w = n ∧
    ∃ c rest, w = c :: rest ∧ 48 < c.toNat := by
  induction fuel generalizing n with
  | zero => omega
  | succ fuel ih =>
    by_cases small : n < 10
    · obtain ⟨repr, digit⟩ := decimalDigitByte n small
      simp only [decimalLoop, ite_eq_left small]
      refine ⟨?_, ?_, decimalDigit n, [], rfl, by omega⟩
      · intro c mem
        have eq := List.mem_singleton.mp mem
        rwa [eq]
      · change 0 * 10 + ((decimalDigit n).toNat - 48) = n
        rw [repr]
        omega
    · have quotPos : 0 < n / 10 := by omega
      have quotFuel : n / 10 < fuel := by omega
      obtain ⟨digits, value, c, rest, first, nonzero⟩ := ih (n / 10) quotFuel quotPos
      obtain ⟨repr, digit⟩ := decimalDigitByte (n % 10) (by omega)
      simp only [decimalLoop, ite_eq_right small]
      refine ⟨?_, ?_, c, rest ++ [decimalDigit (n % 10)], ?_, nonzero⟩
      · intro b mem
        rcases List.mem_append.mp mem with mem | mem
        · exact digits b mem
        · rwa [List.mem_singleton.mp mem]
      · rw [decimalFoldAppend, value]
        change (n / 10) * 10 + ((decimalDigit (n % 10)).toNat - 48) = n
        rw [repr]
        omega
      · rw [first] <;> rfl

-- digits_end's scalar stop, also used as the specification of its lane scan.
private def digitsEnd : Bytes → Nat
  | [] => 0
  | c :: rest => if decimalByte c then 1 + digitsEnd rest else 0

private theorem digitsEndBound (xs : Bytes) : digitsEnd xs ≤ xs.length := by
  induction xs with
  | nil => exact Nat.le_refl _
  | cons c rest ih =>
    simp only [digitsEnd, List.length_cons]
    split <;> omega

private theorem digitsEndAppend (xs ys : Bytes) :
    digitsEnd (xs ++ ys) =
      if digitsEnd xs = xs.length then xs.length + digitsEnd ys else digitsEnd xs := by
  induction xs with
  | nil => simp [digitsEnd]
  | cons c rest ih =>
    by_cases digit : decimalByte c
    · simp only [List.cons_append, digitsEnd, ite_eq_left digit, List.length_cons]
      by_cases full : digitsEnd rest = rest.length
      · have all : 1 + digitsEnd rest = rest.length + 1 := by omega
        rw [ih, ite_eq_left full, ite_eq_left all]
        omega
      · have notAll : 1 + digitsEnd rest ≠ rest.length + 1 := by omega
        rw [ih, ite_eq_right full, ite_eq_right notAll]
    · simp [digitsEnd, digit]

private theorem digitsEndBefore (w z : Bytes) (digits : ∀ c ∈ w, decimalByte c)
    (stop : digitsEnd z = 0) : digitsEnd (w ++ z) = w.length := by
  induction w with
  | nil => exact stop
  | cons c rest ih =>
    have digit := digits c (List.mem_cons.mpr (Or.inl rfl))
    have later := ih (fun b mem => digits b (List.mem_cons.mpr (Or.inr mem)))
    simp only [List.cons_append, digitsEnd, ite_eq_left digit, List.length_cons, later]
    omega

private theorem digitsEndFirstStop (xs : Bytes) :
    (∀ c ∈ xs.take (digitsEnd xs), decimalByte c) ∧
    digitsEnd (xs.drop (digitsEnd xs)) = 0 := by
  induction xs with
  | nil =>
    constructor
    · intro c mem
      change c ∈ ([] : Bytes) at mem
      exact (List.not_mem_nil mem).elim
    · rfl
  | cons a rest ih =>
    by_cases digit : decimalByte a
    · have step : digitsEnd (a :: rest) = digitsEnd rest + 1 := by
        simp only [digitsEnd, ite_eq_left digit]
        omega
      rw [step]
      constructor
      · intro c mem
        change c ∈ a :: rest.take (digitsEnd rest) at mem
        rcases List.mem_cons.mp mem with rfl | later
        · exact digit
        · exact ih.1 c later
      · exact ih.2
    · have stop : digitsEnd (a :: rest) = 0 := by
        rw [digitsEnd, ite_eq_right digit]
      rw [stop]
      constructor
      · intro c mem
        change c ∈ ([] : Bytes) at mem
        exact (List.not_mem_nil mem).elim
      · exact stop

-- A lane in the guarded u64le load. Masking x with ~0x80 gives x % 128.
-- These additions are below 256, so neither contributes a carry to the
-- next lane. Packing, the unaligned load, ctz >> 3 and move_to stay in
-- the source correspondence audit.
private def digitLaneMarked (x : Nat) : Bool :=
  decide (x % 128 + 80 < 128 ∨ 128 ≤ x % 128 + 70 ∨ 128 ≤ x)

private theorem digitLaneArithmetic (x : Nat) :
    x % 128 + 80 < 256 ∧ x % 128 + 70 < 256 ∧
    (digitLaneMarked x = false ↔ 48 ≤ x ∧ x ≤ 57) := by
  have low := Nat.mod_lt x (by decide : 0 < 128)
  refine ⟨by omega, by omega, ?_⟩
  simp only [digitLaneMarked, decide_eq_false_iff_not]
  by_cases high : 128 ≤ x
  · omega
  · rw [Nat.mod_eq_of_lt (show x < 128 by omega)]
    omega

private def firstMarkedLane : Bytes → Nat
  | [] => 0
  | c :: rest => if digitLaneMarked c.toNat then 0 else 1 + firstMarkedLane rest

private theorem firstMarkedLaneExact (xs : Bytes) :
    firstMarkedLane xs = digitsEnd xs := by
  induction xs with
  | nil => rfl
  | cons c rest ih =>
    have exactLane : digitLaneMarked c.toNat = false ↔ decimalByte c :=
      (digitLaneArithmetic c.toNat).2.2
    cases mark : digitLaneMarked c.toNat
    · have digit := exactLane.mp mark
      simp [firstMarkedLane, digitsEnd, mark, digit, ih]
    · have nondigit : ¬ decimalByte c := by
        intro digit
        have falseMark := exactLane.mpr digit
        rw [mark] at falseMark
        cases falseMark
      simp [firstMarkedLane, digitsEnd, mark, nondigit]

private theorem digitsEndLoadedBlock (xs : Bytes) (guard : 8 ≤ xs.length) :
    let mark := firstMarkedLane (xs.take 8)
    mark ≤ 8 ∧ digitsEnd xs =
      if mark = 8 then 8 + digitsEnd (xs.drop 8) else mark := by
  dsimp only
  rw [firstMarkedLaneExact]
  have len : (xs.take 8).length = 8 := by
    simp [Nat.min_eq_left guard]
  refine ⟨by simpa only [len] using digitsEndBound (xs.take 8), ?_⟩
  have append := digitsEndAppend (xs.take 8) (xs.drop 8)
  rw [List.take_append_drop, len] at append
  exact append

private theorem digitsEndShortTail (w z : Bytes) (digits : ∀ c ∈ w, decimalByte c)
    (short : w.length < 8) (stop : digitsEnd z = 0) (load : 8 ≤ (w ++ z).length) :
    firstMarkedLane ((w ++ z).take 8) = w.length := by
  obtain ⟨_, block⟩ := digitsEndLoadedBlock (w ++ z) load
  rw [digitsEndBefore w z digits stop] at block
  by_cases full : firstMarkedLane ((w ++ z).take 8) = 8
  · rw [ite_eq_left full] at block
    omega
  · rw [ite_eq_right full] at block
    exact block.symm

private def decimalPart (src : Bytes) : Bytes × Bytes :=
  let width := digitsEnd src
  (src.take width, src.drop width)

private theorem decimalPartExact (w z : Bytes) (digits : ∀ c ∈ w, decimalByte c)
    (stop : digitsEnd z = 0) : decimalPart (w ++ z) = (w, z) := by
  change ((w ++ z).take (digitsEnd (w ++ z)), (w ++ z).drop (digitsEnd (w ++ z))) = (w, z)
  rw [digitsEndBefore w z digits stop, takeWrittenPrefix, dropWrittenPrefix]

private def scanFraction : Bytes → Bytes × Bool × Bytes
  | [] => ([], true, [])
  | c :: rest =>
    if c = 46 then
      let (digits, suffix) := decimalPart rest
      (c :: digits, !digits.isEmpty, suffix)
    else ([], true, c :: rest)

private def scanExponent : Bytes → Bytes × Bool × Bytes
  | [] => ([], true, [])
  | c :: rest =>
    if c = 69 ∨ c = 101 then
      let (sign, afterSign) := match rest with
        | s :: more => if s = 43 ∨ s = 45 then ([s], more) else ([], rest)
        | [] => ([], [])
      let (digits, suffix) := decimalPart afterSign
      (c :: (sign ++ digits), !digits.isEmpty, suffix)
    else ([], true, c :: rest)

private def finishDecimal (start : Nat) (first : UInt8) (whole afterWhole : Bytes) : DecScan :=
  let (frac, fracOK, afterFrac) := scanFraction afterWhole
  let (expo, expoOK, suffix) := scanExponent afterFrac
  let kind := if frac.isEmpty && expo.isEmpty then K.integer else K.float
  let token : Tok := ⟨kind, first :: (whole ++ frac ++ expo), start⟩
  if (first.toNat ≠ 48 ∨ whole.length + 1 = 1) ∧ fracOK = true ∧ expoOK = true then
    .success token suffix
  else .invalidNumber token suffix

-- get_token_or_comment has already reached the first byte at start.
-- Unsupported starts, including signed tokens, are outside this projection.
private def scanDec (start : Nat) : Bytes → DecScan
  | [] => .outside
  | first :: rest =>
    if decimalByte first then
      let (whole, afterWhole) := decimalPart rest
      finishDecimal start first whole afterWhole
    else .outside

private def PageNumberEnd (z : Bytes) : Prop :=
  z = [] ∨ ∃ d tail, (d = 44 ∨ d = 125) ∧ z = d :: tail

private theorem scanDecExact (start : Nat) (first : UInt8) (rest z : Bytes)
    (head : decimalByte first) (nonzero : 48 < first.toNat)
    (digits : ∀ c ∈ rest, decimalByte c) (endOfNumber : PageNumberEnd z) :
    scanDec start ((first :: rest) ++ z) = .success ⟨.integer, first :: rest, start⟩ z := by
  have validFirst : first.toNat ≠ 48 := by omega
  have stop : digitsEnd z = 0 := by
    rcases endOfNumber with rfl | ⟨d, tail, sep, rfl⟩
    · rfl
    · rcases sep with rfl | rfl
      · exact ite_eq_right (by decide : ¬ decimalByte 44)
      · exact ite_eq_right (by decide : ¬ decimalByte 125)
  have part := decimalPartExact rest z digits stop
  simp only [List.cons_append, scanDec, ite_eq_left head, part]
  have finish (suffix : Bytes) (frac : scanFraction suffix = ([], true, suffix))
      (expo : scanExponent suffix = ([], true, suffix)) :
      finishDecimal start first rest suffix = .success ⟨.integer, first :: rest, start⟩ suffix := by
    simp [finishDecimal, frac, expo, validFirst]
  rcases endOfNumber with rfl | ⟨d, tail, sep, rfl⟩
  · exact finish [] rfl rfl
  · rcases sep with rfl | rfl <;> exact finish _ rfl rfl

private structure DecimalWalk where
  value : Nat
  index : Nat
  digits : Nat

-- Positive base-ten path in strconv. Every accepted digit here is an ASCII
-- rune of one byte. The source's sign and non-ASCII paths are outside the
-- claim. Underscores advance the byte index without increasing digits.
private def checkedDecimal (cut lim : Nat) : Bytes → DecimalWalk → DecimalWalk
  | [], state => state
  | c :: rest, state =>
    if c = 95 then
      checkedDecimal cut lim rest { state with index := state.index + 1 }
    else
      match digitValue c with
      | none => state
      | some d =>
        if cut < state.value ∨ (cut = state.value ∧ lim < d) then state
        else checkedDecimal cut lim rest
          ⟨state.value * 10 + d, state.index + 1, state.digits + 1⟩

private theorem checkedDecimalExact (cut lim : Nat) (limDigit : lim < 10)
    (xs : Bytes) (state : DecimalWalk) (digits : ∀ c ∈ xs, decimalByte c)
    (fits : decimalFold state.value xs ≤ cut * 10 + lim) :
    checkedDecimal cut lim xs state =
      ⟨decimalFold state.value xs, state.index + xs.length, state.digits + xs.length⟩ := by
  induction xs generalizing state with
  | nil =>
    cases state
    rfl
  | cons c rest ih =>
    have digit : decimalByte c := digits c (List.mem_cons.mpr (Or.inl rfl))
    have ascii : c.toNat ≤ 57 := digit.2
    have noSeparator : c ≠ 95 := by
      intro eq
      subst c
      exact (by decide : ¬ (95 : UInt8).toNat ≤ 57) ascii
    let next : DecimalWalk := ⟨state.value * 10 + (c.toNat - 48), state.index + 1, state.digits + 1⟩
    have bound : decimalFold next.value rest ≤ cut * 10 + lim := fits
    have nextBound : state.value * 10 + (c.toNat - 48) ≤ cut * 10 + lim :=
      Nat.le_trans (decimalFoldGrows next.value rest) bound
    have stepOK : ¬ (cut < state.value ∨ (cut = state.value ∧ lim < c.toNat - 48)) := by omega
    have later : ∀ b ∈ rest, decimalByte b := fun b mem =>
      digits b (List.mem_cons.mpr (Or.inr mem))
    have parsed : digitValue c = some (c.toNat - 48) := ite_eq_left digit
    have walk : checkedDecimal cut lim (c :: rest) state = checkedDecimal cut lim rest next := by
      simp only [checkedDecimal, ite_eq_right noSeparator, parsed, ite_eq_right stepOK, next]
    rw [walk, ih next later bound]
    change ⟨decimalFold next.value rest, (state.index + 1) + rest.length,
      (state.digits + 1) + rest.length⟩ =
      (⟨decimalFold next.value rest, state.index + (rest.length + 1),
        state.digits + (rest.length + 1)⟩ : DecimalWalk)
    rw [Nat.add_assoc state.index 1 rest.length, Nat.add_assoc state.digits 1 rest.length,
      Nat.add_comm 1 rest.length]

private def i64Max : Nat := 9223372036854775807
private def u128Max : Nat := 340282366920938463463374607431768211455

private def readI64 (src : Bytes) : Int × Bool × Nat :=
  let state := checkedDecimal 922337203685477580 7 src ⟨0, 0, 0⟩
  let remaining := if 0 < state.digits then src.drop state.index else src
  (Int.ofNat state.value, remaining.isEmpty && decide (0 < state.digits),
    src.length - remaining.length)

private def wireIntegerOK (width : Nat) (read : Int × Bool × Nat) : Bool :=
  read.2.1 && decide (read.2.2 = width)

private def wireInteger (src : Bytes) : Bool :=
  wireIntegerOK src.length (readI64 src)

private def readU128 (src : Bytes) : Nat × Bool :=
  let state := checkedDecimal (u128Max / 10) (u128Max % 10) src ⟨0, 0, 0⟩
  let remaining := if 0 < state.digits then src.drop state.index else src
  (state.value, remaining.isEmpty && decide (0 < state.digits))

-- The signed core reader uses the short u64 loop in unmarshal, independently
-- of strconv's cut/lim loop. None indicates a path outside this observation.
private def signByte (c : UInt8) : Prop := c = 43 ∨ c = 45

private instance signByteDecidable (c : UInt8) : Decidable (signByte c) :=
  inferInstanceAs (Decidable (c = 43 ∨ c = 45))

private def hasNumberSign : Bytes → Bool
  | [] => false
  | c :: _ => decide (signByte c)

private def hasHexDigits (src : Bytes) : Bool :=
  let body := if hasNumberSign src then src.drop 1 else src
  match body with
  | zero :: x :: _ :: _ => decide (zero = 48 ∧ (x = 120 ∨ x = 88))
  | _ => false

private def shortDecimal (value : Nat) : Bytes → Option Nat
  | [] => some value
  | c :: rest =>
    if c.toNat < 48 ∨ 57 < c.toNat then none
    else shortDecimal (value * 10 + (c.toNat - 48)) rest

private def shortSigned (src : Bytes) : Option Int :=
  if hasHexDigits src || hasNumberSign src || src.isEmpty then none
  else if 18 < src.length then none
  else (shortDecimal 0 src).map Int.ofNat

private def coreUnsigned (src : Bytes) : Nat × Bool :=
  if hasHexDigits src || hasNumberSign src then (0, false) else readU128 src

private def selectCoreInteger (signed : Int × Bool) (unsigned : Nat × Bool) : Int :=
  if !signed.2 && unsigned.2 then Int.ofNat unsigned.1 else signed.1

private def coreIntegerReads (src : Bytes) : Option Int × (Nat × Bool) :=
  (shortSigned src, coreUnsigned src)

-- The caller advances before this conversion. Its lookahead and the cast
-- outside the proved i64 range are separate observations.
private def coreInt (src : Bytes) : Option J :=
  let (signed, unsigned) := coreIntegerReads src
  match signed with
  | none => none
  | some value =>
    let chosen := selectCoreInteger (value, true) unsigned
    if -9223372036854775808 ≤ chosen ∧ chosen ≤ Int.ofNat i64Max then
      some (.integer chosen)
    else none

private theorem decimalNoSign (xs : Bytes) (digits : ∀ c ∈ xs, decimalByte c) :
    hasNumberSign xs = false := by
  cases xs with
  | nil => rfl
  | cons c rest =>
    have digit := digits c (List.mem_cons.mpr (Or.inl rfl))
    have noSign : ¬ signByte c := by
      intro sign
      rcases sign with eq | eq
      · subst c
        exact (by decide : ¬ decimalByte 43) digit
      · subst c
        exact (by decide : ¬ decimalByte 45) digit
    simp [hasNumberSign, noSign]

private theorem decimalNoHex (xs : Bytes) (digits : ∀ c ∈ xs, decimalByte c) :
    hasHexDigits xs = false := by
  unfold hasHexDigits
  rw [decimalNoSign xs digits]
  cases xs with
  | nil => rfl
  | cons a rest =>
    cases rest with
    | nil => rfl
    | cons b rest =>
      cases rest with
      | nil => rfl
      | cons c rest =>
        have digit := digits b (List.mem_cons.mpr (Or.inr (List.mem_cons.mpr (Or.inl rfl))))
        have noHex : ¬ (b = 120 ∨ b = 88) := by
          intro hex
          rcases hex with eq | eq
          · subst b
            exact (by decide : ¬ decimalByte 120) digit
          · subst b
            exact (by decide : ¬ decimalByte 88) digit
        simp [noHex]

private theorem shortDecimalExact (xs : Bytes) (value : Nat)
    (digits : ∀ c ∈ xs, decimalByte c) :
    shortDecimal value xs = some (decimalFold value xs) := by
  induction xs generalizing value with
  | nil => rfl
  | cons c rest ih =>
    have digit : decimalByte c := digits c (List.mem_cons.mpr (Or.inl rfl))
    have accepted : ¬ (c.toNat < 48 ∨ 57 < c.toNat) := by
      intro rejected
      rcases rejected with tooSmall | tooLarge
      · exact (Nat.not_lt.mpr digit.1) tooSmall
      · exact (Nat.not_lt.mpr digit.2) tooLarge
    have later : ∀ b ∈ rest, decimalByte b := fun b mem =>
      digits b (List.mem_cons.mpr (Or.inr mem))
    let next := value * 10 + (c.toNat - 48)
    have shortStep : shortDecimal value (c :: rest) = shortDecimal next rest := by
      simp only [shortDecimal, ite_eq_right accepted, next]
    have foldStep : decimalFold value (c :: rest) = decimalFold next rest := rfl
    calc
      shortDecimal value (c :: rest) = shortDecimal next rest := shortStep
      _ = some (decimalFold next rest) := ih next later
      _ = some (decimalFold value (c :: rest)) := congrArg some foldStep.symm

private theorem readDecimalExact (w : Bytes) (n : Int) (lo : 1 ≤ n) (hi : n ≤ 1000)
    (width : w.length ≤ 4) (positive : 0 < w.length) (digits : ∀ c ∈ w, decimalByte c)
    (value : decimalFold 0 w = n.toNat) :
    readI64 w = (n, true, w.length) ∧ wireInteger w = true ∧
    shortSigned w = some n ∧ readU128 w = (n.toNat, true) ∧
    coreUnsigned w = (n.toNat, true) ∧ coreInt w = some (.integer n) := by
  have signedFits : decimalFold 0 w ≤ 922337203685477580 * 10 + 7 := by omega
  have unsignedFits : decimalFold 0 w ≤ (u128Max / 10) * 10 + u128Max % 10 := by
    unfold u128Max
    omega
  have signedWalk := checkedDecimalExact 922337203685477580 7 (by decide) w
    ⟨0, 0, 0⟩ digits signedFits
  have unsignedWalk := checkedDecimalExact (u128Max / 10) (u128Max % 10)
    (by decide) w ⟨0, 0, 0⟩ digits unsignedFits
  simp only [value, Nat.zero_add] at signedWalk unsignedWalk
  have remaining : w.drop w.length = [] := by
    simpa only [List.append_nil] using dropWrittenPrefix w []
  have nonnegative : 0 ≤ n := by omega
  have asInt : Int.ofNat n.toNat = n := Int.toNat_of_nonneg nonnegative
  have signed : readI64 w = (n, true, w.length) := by
    simp only [readI64, signedWalk, ite_eq_left positive, remaining, asInt,
      decide_eq_true positive] <;> rfl
  have unsigned : readU128 w = (n.toNat, true) := by
    simp only [readU128, unsignedWalk, ite_eq_left positive, remaining,
      decide_eq_true positive] <;> rfl
  have noSign := decimalNoSign w digits
  have noHex := decimalNoHex w digits
  have nonempty : w.isEmpty = false := by
    cases w with
    | nil => simp at positive
    | cons => rfl
  have small : ¬ 18 < w.length := by omega
  have short : shortSigned w = some n := by
    have guard : ¬ ((hasHexDigits w || hasNumberSign w || w.isEmpty) = true) := by
      rw [noHex, noSign, nonempty] <;> decide
    simp only [shortSigned, ite_eq_right guard, ite_eq_right small,
      shortDecimalExact w 0 digits, value, Option.map_some, asInt]
  have coreU : coreUnsigned w = (n.toNat, true) := by
    simp [coreUnsigned, noSign, noHex, unsigned]
  have select : selectCoreInteger (n, true) (n.toNat, true) = n := rfl
  have i64 : -9223372036854775808 ≤ n ∧ n ≤ Int.ofNat i64Max := by
    exact ⟨Int.le_trans (by decide : -9223372036854775808 ≤ (1 : Int)) lo,
      Int.le_trans hi (by decide : (1000 : Int) ≤ Int.ofNat i64Max)⟩
  exact ⟨signed, by simp [wireInteger, wireIntegerOK, signed], short, unsigned, coreU,
    by simp only [coreInt, coreIntegerReads, short, coreU, select, ite_eq_left i64]⟩

-- All prefixes obey the same accumulator and index bounds as the full
-- decimal. Each product and sum fits before the short reader widens u64
-- to i128. The checked readers use their own limits before the addition.
private theorem decimalPrefixRange (w : Bytes) (n : Nat) (hi : n ≤ 1000)
    (digits : ∀ c ∈ w, decimalByte c) (value : decimalFold 0 w = n) :
    (∀ p tail, w = p ++ tail →
      let acc := decimalFold 0 p
      acc ≤ n ∧
      checkedDecimal 922337203685477580 7 p ⟨0, 0, 0⟩ = ⟨acc, p.length, p.length⟩ ∧
      checkedDecimal (u128Max / 10) (u128Max % 10) p ⟨0, 0, 0⟩ =
        ⟨acc, p.length, p.length⟩ ∧
      shortDecimal 0 p = some acc) ∧
    (∀ p c tail, w = p ++ (c :: tail) →
      let acc := decimalFold 0 p
      let d := c.toNat - 48
      digitValue c = some d ∧ acc * 10 ≤ acc * 10 + d ∧ acc * 10 + d ≤ n ∧
      acc * 10 + d < 18446744073709551616 ∧ acc * 10 + d < 170141183460469231731687303715884105728) := by
  constructor
  · intro p tail splitAt
    have bound : decimalFold 0 p ≤ n := by
      have full := value
      rw [splitAt, decimalFoldAppend] at full
      rw [← full]
      exact decimalFoldGrows _ _
    have prefixDigits : ∀ c ∈ p, decimalByte c := by
      intro c mem
      apply digits c
      rw [splitAt]
      exact List.mem_append.mpr (Or.inl mem)
    have fitsSigned : decimalFold 0 p ≤ 922337203685477580 * 10 + 7 := by omega
    have fitsUnsigned : decimalFold 0 p ≤ (u128Max / 10) * 10 + u128Max % 10 := by
      unfold u128Max
      omega
    refine ⟨bound, ?_, ?_, shortDecimalExact p 0 prefixDigits⟩
    · simpa only [Nat.zero_add] using
        checkedDecimalExact 922337203685477580 7 (by decide) p ⟨0, 0, 0⟩ prefixDigits fitsSigned
    · simpa only [Nat.zero_add] using
        checkedDecimalExact (u128Max / 10) (u128Max % 10)
          (by decide) p ⟨0, 0, 0⟩ prefixDigits fitsUnsigned
  · intro p c tail splitAt
    have digit : decimalByte c := by
      apply digits c
      rw [splitAt]
      exact List.mem_append.mpr (Or.inr (List.mem_cons.mpr (Or.inl rfl)))
    let acc := decimalFold 0 p
    let d := c.toNat - 48
    have full : decimalFold (acc * 10 + d) tail = n := by
      rw [splitAt, decimalFoldAppend] at value
      exact value
    have grows : acc * 10 + d ≤ n := by
      calc
        acc * 10 + d ≤ decimalFold (acc * 10 + d) tail := decimalFoldGrows _ _
        _ = n := full
    have parsed : digitValue c = some d := ite_eq_left digit
    have stepBound : acc * 10 + d ≤ 1000 := Nat.le_trans grows hi
    exact ⟨parsed, Nat.le_add_right _ _, grows,
      Nat.lt_of_le_of_lt stepBound (by decide : 1000 < 18446744073709551616),
      Nat.lt_of_le_of_lt stepBound (by decide : 1000 < 170141183460469231731687303715884105728)⟩

private def PageNumberRead (n : Int) (tok : Tok) (next : Nat) : Prop :=
  tok.kind = .integer ∧ tok.stop = next ∧
  readI64 tok.raw = (n, true, tok.raw.length) ∧ wireInteger tok.raw = true ∧
  shortSigned tok.raw = some n ∧ readU128 tok.raw = (n.toNat, true) ∧
  coreUnsigned tok.raw = (n.toNat, true) ∧ coreInt tok.raw = some (.integer n)

private theorem pageNumberWithEnd (n : Int) (lo : 1 ≤ n) (hi : n ≤ 1000)
    (a : Nat) (z : Bytes) (stop : PageNumberEnd z) :
    let w := decimal n.toNat
    nWrites n = some w ∧ 1 ≤ w.length ∧ w.length ≤ 4 ∧
    scanDec a (w ++ z) = .success ⟨.integer, w, a⟩ z ∧
    PageNumberRead n ⟨.integer, w, a⟩ (a + w.length) := by
  obtain ⟨written, minWidth, maxWidth⟩ := nExact n lo hi
  have facts := decimalLoopValue (n.toNat + 1) n.toNat (by omega) (by omega)
  change (∀ c ∈ decimal n.toNat, decimalByte c) ∧
    decimalFold 0 (decimal n.toNat) = n.toNat ∧
    (∃ c rest, decimal n.toNat = c :: rest ∧ 48 < c.toNat) at facts
  obtain ⟨digits, value, first, rest, bytes, nonzero⟩ := facts
  have read := readDecimalExact (decimal n.toNat) n lo hi maxWidth (by omega) digits value
  have scan : scanDec a (decimal n.toNat ++ z) =
      .success ⟨.integer, decimal n.toNat, a⟩ z := by
    have all := digits
    rw [bytes] at all ⊢
    exact scanDecExact a first rest z (all first (List.mem_cons.mpr (Or.inl rfl)))
      nonzero (fun c mem => all c (List.mem_cons.mpr (Or.inr mem))) stop
  exact ⟨written, minWidth, maxWidth, scan, rfl, rfl, read⟩

private theorem pageNumber (n : Int) (lo : 1 ≤ n) (hi : n ≤ 1000)
    (a : Nat) (d : UInt8) (sep : d = 44 ∨ d = 125) (z : Bytes) :
    let w := decimal n.toNat
    nWrites n = some w ∧ 1 ≤ w.length ∧ w.length ≤ 4 ∧
    scanDec a (w ++ (d :: z)) = .success ⟨.integer, w, a⟩ (d :: z) ∧
    PageNumberRead n ⟨.integer, w, a⟩ (a + w.length) :=
  pageNumberWithEnd n lo hi a (d :: z) (Or.inr ⟨d, z, sep, rfl⟩)

private theorem pageNumberAtEnd (n : Int) (lo : 1 ≤ n) (hi : n ≤ 1000) (a : Nat) :
    let w := decimal n.toNat
    nWrites n = some w ∧ 1 ≤ w.length ∧ w.length ≤ 4 ∧
    scanDec a w = .success ⟨.integer, w, a⟩ [] ∧
    PageNumberRead n ⟨.integer, w, a⟩ (a + w.length) := by
  simpa only [List.append_nil] using pageNumberWithEnd n lo hi a [] (Or.inl rfl)

private theorem pageNumberPrefixes (n : Int) (lo : 1 ≤ n) (hi : n ≤ 1000) :
    let w := decimal n.toNat
    (∀ p tail, w = p ++ tail →
      let acc := decimalFold 0 p
      acc ≤ n.toNat ∧
      checkedDecimal 922337203685477580 7 p ⟨0, 0, 0⟩ = ⟨acc, p.length, p.length⟩ ∧
      checkedDecimal (u128Max / 10) (u128Max % 10) p ⟨0, 0, 0⟩ =
        ⟨acc, p.length, p.length⟩ ∧
      shortDecimal 0 p = some acc) ∧
    (∀ p c tail, w = p ++ (c :: tail) →
      let acc := decimalFold 0 p
      let d := c.toNat - 48
      digitValue c = some d ∧ acc * 10 ≤ acc * 10 + d ∧ acc * 10 + d ≤ n.toNat ∧
      acc * 10 + d < 18446744073709551616 ∧ acc * 10 + d < 170141183460469231731687303715884105728) := by
  have facts := decimalLoopValue (n.toNat + 1) n.toNat (by omega) (by omega)
  exact decimalPrefixRange (decimal n.toNat) n.toNat (by omega) facts.1 facts.2.1

private def pageNumberPrefixPieces (r : R) : List FramePiece :=
  [.raw [123], .key "scope", .raw [123], .key ((scopeKey r.kind).getD ""),
    .value r.id .brace, .raw [44], .key "page", .raw [123], .key "pageSize"]

private def pageCursorPieces (r : R) : List FramePiece :=
  [.key "nextPageToken", .value r.cursor .brace, .raw [125]]

private def pageDecimalSuffix (t : Ranges) (r : R) : Bytes :=
  if r.cursor = [] then [125, 125] else 44 :: frameBytes t (pageCursorPieces r)

private theorem pageDecimalFrame (t : Ranges) (r : R) (positive : 0 < r.size) :
    frameBytes t (savedFrame .tasksList r) =
      frameBytes t (pageNumberPrefixPieces r) ++ decimal r.size.toNat ++ pageDecimalSuffix t r := by
  let p := pageNumberPrefixPieces r
  have listed : listing .tasksList = true := rfl
  by_cases empty : r.cursor = []
  · have layout : savedFrame .tasksList r =
        p ++ [.raw (decimal r.size.toNat), .raw [125], .raw [125]] := by
      simp only [p, savedFrame, ite_eq_left listed, pageFrame, ite_eq_left positive,
        ite_eq_left empty, pageNumberPrefixPieces] <;> rfl
    rw [layout, frameBytesAppend, pageDecimalSuffix, ite_eq_left empty,
      List.append_assoc (frameBytes t (pageNumberPrefixPieces r)) (decimal r.size.toNat)
        [125, 125]] <;> rfl
  · have layout : savedFrame .tasksList r =
        p ++ (.raw (decimal r.size.toNat ++ [44]) :: pageCursorPieces r) := by
      simp only [p, savedFrame, ite_eq_left listed, pageFrame, ite_eq_left positive,
        ite_eq_right empty, pageNumberPrefixPieces, pageCursorPieces] <;> rfl
    have suffix :
        frameBytes t (.raw (decimal r.size.toNat ++ [44]) :: pageCursorPieces r) =
          decimal r.size.toNat ++ (44 :: frameBytes t (pageCursorPieces r)) := by
      change (decimal r.size.toNat ++ [44]) ++ frameBytes t (pageCursorPieces r) = _
      rw [List.append_assoc] <;> rfl
    rw [layout, frameBytesAppend, suffix, pageDecimalSuffix, ite_eq_right empty,
      List.append_assoc (frameBytes t (pageNumberPrefixPieces r)) (decimal r.size.toNat)
        (44 :: frameBytes t (pageCursorPieces r))] <;> rfl

private def DecimalSpan (n : Int) (b p z : Bytes) : Prop :=
  let w := decimal n.toNat
  let tok : Tok := ⟨.integer, w, p.length⟩
  b = p ++ w ++ z ∧
  nWrites n = some w ∧ 1 ≤ w.length ∧ w.length ≤ 4 ∧
  (b.drop p.length).take w.length = w ∧ b.drop tok.stop = z ∧
  scanDec p.length (b.drop p.length) = .success tok z ∧
  PageNumberRead n tok (p.length + w.length) ∧
  p.length < tok.stop ∧ tok.stop ≤ b.length ∧ b.length ≤ 65536 ∧
  p.length + 1 + 8 ≤ 65545 ∧ tok.stop + 1 ≤ 65537

private theorem dropDecimalSpan (p w z : Bytes) :
    (p ++ w ++ z).drop (p.length + w.length) = z := by
  simpa only [List.length_append] using dropWrittenPrefix (p ++ w) z

private theorem readDecimalSpan (n : Int) (lo : 1 ≤ n) (hi : n ≤ 1000)
    (b p z : Bytes) (bytes : b = p ++ decimal n.toNat ++ z) (bounded : b.length ≤ 65536)
    (endOfNumber : PageNumberEnd z) : DecimalSpan n b p z := by
  obtain ⟨written, width, maxWidth, scan, read⟩ := pageNumberWithEnd n lo hi p.length z endOfNumber
  have offset : b.drop p.length = decimal n.toNat ++ z := by
    rw [bytes, List.append_assoc]
    exact dropWrittenPrefix p _
  have endOffset : b.drop (p.length + (decimal n.toNat).length) = z := by
    rw [bytes, dropDecimalSpan]
  have len : b.length = p.length + (decimal n.toNat).length + z.length := by
    simp only [bytes, List.length_append]
  refine ⟨bytes, written, width, maxWidth, ?_, endOffset, ?_, read, ?_, ?_, bounded, ?_, ?_⟩
  · rw [offset, takeWrittenPrefix]
  · rw [offset]
    exact scan
  · change p.length < p.length + (decimal n.toNat).length
    omega
  · change p.length + (decimal n.toNat).length ≤ b.length
    omega
  · omega
  · change p.length + (decimal n.toNat).length + 1 ≤ 65537
    omega

private def SavedPageNumber (t : Ranges) (op : ReadOp) (r : R) (b : Bytes) : Prop :=
  if op = .tasksList ∧ 0 < r.size then
    DecimalSpan r.size b (frameBytes t (pageNumberPrefixPieces r)) (pageDecimalSuffix t r)
  else r.size = 0

-- This consumes the existing image equality for the caller's b, with
-- no second serialization or search for the byte offset.
private theorem savedPageNumber (t : Ranges) (op : ReadOp) (r : Request R) (b : Bytes)
    (operation : r.readerOp = some op) (facts : Facts op r.tail)
    (image : varImage (specifiedScalar t) r = some b) (bounded : b.length ≤ 65536) :
    SavedPageNumber t op r.tail b := by
  by_cases task : op = .tasksList
  · subst op
    have range : 0 ≤ r.tail.size ∧ r.tail.size ≤ 1000 := by
      simpa [paging] using facts.page
    by_cases positive : 0 < r.tail.size
    · have framed := Option.some.inj (image.symm.trans (savedFrameImage t r .tasksList operation facts))
      have bytes := framed.trans (pageDecimalFrame t r.tail positive)
      have ending : PageNumberEnd (pageDecimalSuffix t r.tail) := by
        unfold pageDecimalSuffix
        split
        · exact Or.inr ⟨125, [125], Or.inr rfl, rfl⟩
        · exact Or.inr ⟨44, _, Or.inl rfl, rfl⟩
      rw [SavedPageNumber, ite_eq_left (show ReadOp.tasksList = .tasksList ∧ 0 < r.tail.size from
        ⟨rfl, positive⟩)]
      exact readDecimalSpan r.tail.size (by omega) range.2 b _ _ bytes bounded ending
    · have zero : r.tail.size = 0 := by omega
      rwa [SavedPageNumber, ite_eq_right (fun h => positive h.2)]
  · simpa [SavedPageNumber, task] using (noPage facts task).1

private theorem savedOccurrenceWithPageNumber {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} (t : Ranges)
    (saved : D (upstream u) v s r) (sound : SoundText u) :
    ∃ op i b, r.readerOp = some op ∧ ByteWitness (upstream u) r s.fields op i ∧
      buildVars u (scalar t) r = some b ∧ varImage (scalar t) r = some b ∧
      buildVars u (specifiedScalar t) r = some b ∧ varImage (specifiedScalar t) r = some b ∧
      0 < b.length ∧ b.length ≤ 65536 ∧
      let pieces := locateFrame t [] (savedFrame op r.tail)
      ((pieces.filterMap LocatedPiece.stringPlacement).map StringPlacement.original =
        usedStrings r) ∧
      pieces.filterMap (fun p => p.piece.name) = savedKeyOrder op r.tail ∧
      FrameOffsets t 0 pieces ∧ (∀ p ∈ pieces, LocatedRead t b p) ∧
      SavedPageNumber t op r.tail b := by
  obtain ⟨op, i, b, operation, doc, built, scalarImage, builtSpec, image, positive, bound,
    strings, keys, offsets, reads⟩ := savedOccurrenceReadback t saved sound
  obtain ⟨_, _, _, valid, sink⟩ := savedGuard saved
  exact ⟨op, i, b, operation, doc, built, scalarImage, builtSpec, image, positive, bound,
    strings, keys, offsets, reads, savedPageNumber t op r b operation
      (savedFacts operation valid sink) image bound⟩

private theorem savedFixturePageNumbers (t : Ranges) (f : Fixture) :
    SavedPageNumber t (fixtureOp f) (fixtureRequest f).tail (fixtureBytes f) := by
  obtain ⟨op, _, b, operation, _, _, _, _, image, _, _, _, _, _, _, decimalRead⟩ :=
    savedOccurrenceWithPageNumber t (concreteSaved f) fixtureSoundText
  have sameOp : fixtureOp f = op := Option.some.inj operation
  subst op
  have expected : varImage (specifiedScalar t) (fixtureRequest f) = some (fixtureBytes f) := by
    rw [← scalarAgrees t]
    exact scalarFixtureImage t f
  rwa [Option.some.inj (image.symm.trans expected)] at decimalRead

private theorem savedRepeatedPageNumber (t : Ranges) :
    let b := literal "{\"scope\":{\"projectId\":\"P\"},\"page\":{\"pageSize\":1000,\"nextPageToken\":\"P\"}}"
    SavedPageNumber t .tasksList repeatedRequest.tail b := by
  have sound : SoundText repeatedInputs := fixtureSoundText
  obtain ⟨op, _, b, operation, _, _, _, _, image, _, _, _, _, _, _, decimalRead⟩ :=
    savedOccurrenceWithPageNumber t repeatedSaved sound
  have sameOp : ReadOp.tasksList = op := Option.some.inj operation
  subst op
  rwa [Option.some.inj (image.symm.trans (repeatedStringPlacement t).1)] at decimalRead

-- Literal oracles for isolated scanner, reader and selection controls.
private theorem scanDecimalComma109 :
    scanDec 46 (literal "109,\"nextPageToken\":") =
      .success ⟨.integer, [49, 48, 57], 46⟩ (literal ",\"nextPageToken\":") := rfl

private theorem scanDecimalBraces1000 :
    scanDec 45 (literal "1000}}") = .success ⟨.integer, [49, 48, 48, 48], 45⟩ [125, 125] := rfl

private def decimalKindWidth (src : Bytes) : Option (K × Nat) :=
  match scanDec 0 src with
  | .success tok _ => some (tok.kind, tok.raw.length)
  | _ => none

private theorem scanDecimalWidth9 :
    decimalKindWidth (literal "9}") = some (.integer, 1) := rfl
private theorem scanDecimalWidth10 :
    decimalKindWidth (literal "10}") = some (.integer, 2) := rfl
private theorem scanDecimalWidth99 :
    decimalKindWidth (literal "99}") = some (.integer, 2) := rfl
private theorem scanDecimalWidth100 :
    decimalKindWidth (literal "100}") = some (.integer, 3) := rfl
private theorem scanDecimalWidth999 :
    decimalKindWidth (literal "999}") = some (.integer, 3) := rfl
private theorem scanDecimalWidth1000 :
    decimalKindWidth (literal "1000}") = some (.integer, 4) := rfl

private theorem scanDecimalInvalidLeadingZero :
    scanDec 0 (literal "01}") = .invalidNumber ⟨.integer, [48, 49], 0⟩ [125] := rfl

private theorem scanDecimalInvalidDot :
    scanDec 0 (literal "1.}") = .invalidNumber ⟨.float, [49, 46], 0⟩ [125] := rfl

private theorem scanDecimalInvalidExponent :
    scanDec 0 (literal "1e}") = .invalidNumber ⟨.float, [49, 101], 0⟩ [125] := rfl

private theorem scanDecimalFraction :
    scanDec 0 (literal "1.0}") = .success ⟨.float, [49, 46, 48], 0⟩ [125] := rfl

private theorem scanDecimalExponent :
    scanDec 0 (literal "1e2}") = .success ⟨.float, [49, 101, 50], 0⟩ [125] := rfl

private theorem scanDecimalSignedExponent :
    scanDec 0 (literal "1E-2}") = .success ⟨.float, [49, 69, 45, 50], 0⟩ [125] := rfl

private theorem scanDecimalOutside :
    scanDec 0 [125] = .outside := rfl

private theorem decimalMarkedComma :
    firstMarkedLane [48, 57, 44, 48, 49, 50, 51, 52] = 2 := rfl

private theorem decimalMarkedHighByte :
    firstMarkedLane [48, 176, 57, 48, 49, 50, 51, 52] = 1 := rfl

private theorem signedDecimal109 :
    readI64 (literal "109") = (109, true, 3) := rfl

private theorem signedDecimalSuffix :
    readI64 (literal "109x") = (109, false, 3) := rfl

private theorem signedDecimalOverflow :
    readI64 (literal "9223372036854775808") = (922337203685477580, false, 18) := rfl

private theorem wireDecimalShortConsumption :
    wireIntegerOK 3 (109, true, 2) = false := rfl

private theorem wireDecimalFailedConversion :
    wireIntegerOK 3 (109, false, 3) = false := rfl

private theorem coreShort109 :
    shortSigned (literal "109") = some 109 := rfl

private theorem coreInteger1000 :
    coreInt (literal "1000") = some (.integer 1000) := rfl

private theorem decimalConsumption1000 :
    readI64 (literal "1000") = (1000, true, 4) := rfl

private theorem coreSignedPriority :
    selectCoreInteger (7, true) (8, true) = 7 := rfl

private theorem coreUnsignedFallback :
    selectCoreInteger (7, false) (8, true) = 8 := rfl

private theorem jsonIntegerOutsideWriterRange :
    scanDec 0 (literal "0}") = .success ⟨.integer, [48], 0⟩ [125] ∧
    coreInt (literal "0") = some (.integer 0) ∧
    scanDec 0 (literal "1001}") = .success ⟨.integer, [49, 48, 48, 49], 0⟩ [125] ∧
    coreInt (literal "1001") = some (.integer 1001) := ⟨rfl, rfl, rfl, rfl⟩

private theorem savedSizeOnlyDecimal :
    let b := fixtureBytes .tasksSize
    scanDec 45 (b.drop 45) = .success ⟨.integer, [49], 45⟩ [125, 125] ∧
    (b.drop 45).take 1 = [49] ∧ b.drop 46 = [125, 125] ∧
    readI64 [49] = (1, true, 1) ∧ coreInt [49] = some (.integer 1) :=
  ⟨rfl, rfl, rfl, rfl, rfl⟩

private theorem savedRepeatedDecimal :
    let b := literal "{\"scope\":{\"projectId\":\"P\"},\"page\":{\"pageSize\":1000,\"nextPageToken\":\"P\"}}"
    scanDec 46 (b.drop 46) =
      .success ⟨.integer, [49, 48, 48, 48], 46⟩ (literal ",\"nextPageToken\":\"P\"}}") ∧
    (b.drop 46).take 4 = [49, 48, 48, 48] ∧
    b.drop 50 = literal ",\"nextPageToken\":\"P\"}}" ∧
    readI64 [49, 48, 48, 48] = (1000, true, 4) ∧
    coreInt [49, 48, 48, 48] = some (.integer 1000) :=
  ⟨rfl, rfl, rfl, rfl, rfl⟩

-- Object readback uses separate preflight and allocating-parser walks.
-- Both start from the source bytes. The shared lexer models the tokenizer
-- projection, leaving unsupported tokens and their lookahead errors outside.
private structure C where
  offset : Nat
  rest : Bytes

private inductive TokenError where
  | eof
  deriving DecidableEq

private structure Look where
  token : Tok
  after : C
  error : Option TokenError

private inductive Site where
  | empty | limit | utf8 | bom | token | nodes | depth | key
  | keyWidth | keyCount | keyUtf8 | duplicate | colon | separator | close
  | finish | object
  deriving DecidableEq

private inductive Step (α : Type) where
  | success (value : α)
  | refuse (site : Site) (offset : Nat)
  | outside

private def Step.bind (x : Step α) (f : α → Step β) : Step β :=
  match x with
  | .success a => f a
  | .refuse site offset => .refuse site offset
  | .outside => .outside

private instance stepMonad : Monad Step where
  pure := Step.success
  bind := Step.bind

private def jsonSpace (c : UInt8) : Bool :=
  c == 32 || c == 9 || c == 13 || c == 10

private def splitSpace : Bytes → Bytes × Bytes
  | [] => ([], [])
  | c :: rest =>
    if jsonSpace c then
      let (ws, suffix) := splitSpace rest
      (c :: ws, suffix)
    else ([], c :: rest)

private def tokenLook (tok : Tok) (rest : Bytes) (err : Option TokenError := none) : Look :=
  ⟨tok, ⟨tok.stop, rest⟩, err⟩

private def nextBare (offset : Nat) : Bytes → Step Look
  | [] => .success (tokenLook ⟨.eof, [], offset⟩ [] (some .eof))
  | c :: rest =>
    if c = 0 then .success (tokenLook ⟨.eof, [0], offset⟩ rest (some .eof))
    else if c = 123 then .success (tokenLook ⟨.openBrace, [123], offset⟩ rest)
    else if c = 125 then .success (tokenLook ⟨.closeBrace, [125], offset⟩ rest)
    else if c = 58 then .success (tokenLook ⟨.colon, [58], offset⟩ rest)
    else if c = 44 then .success (tokenLook ⟨.comma, [44], offset⟩ rest)
    else if c = 34 then
      match scanQ (c :: rest) with
      | some (raw, tail) => .success (tokenLook ⟨.str, raw, offset⟩ tail)
      | none => .outside
    else
      match scanDec offset (c :: rest) with
      | .success tok tail => .success (tokenLook tok tail)
      | .invalidNumber _ _ | .outside => .outside

private def next (cursor : C) : Step Look :=
  let (ws, suffix) := splitSpace cursor.rest
  nextBare (cursor.offset + ws.length) suffix

private def bom (b : Bytes) : Bool :=
  b.take 3 == [239, 187, 191]

private def tokenizerStart (b : Bytes) : C :=
  if bom b then ⟨3, b.drop 3⟩ else ⟨0, b⟩

private structure EntryEvent where
  level : Nat
  key : Bytes
  count : Nat

private structure W where
  nodes : Nat
  peak : Nat
  events : List EntryEvent

private structure P where
  depth : Nat
  peak : Nat
  events : List EntryEvent

private def wireToken (look : Look) : Step Look :=
  if look.error = none then .success look else .refuse .token look.token.start

private def wireKey (look : Look) (keys : List Bytes) : Step Bytes :=
  let tok := look.token
  if look.error ≠ none ∨ tok.kind ≠ .str ∨ wireString tok.raw = false then
    .refuse .key tok.start
  else if 512 < tok.raw.length then .refuse .keyWidth tok.start
  else if keys.length = 128 then .refuse .keyCount tok.start
  else
    match coreRead tok.raw with
    | none => .outside
    | some key =>
      if !frozenUtf8Valid key then .refuse .keyUtf8 tok.start
      else if key ∈ keys then .refuse .duplicate tok.start
      else .success key

-- Fuel bounds the recursion along a path. Each member transition passes a
-- strictly smaller budget to its child and to any following member.
mutual
private def wireValue : Nat → Nat → Nat → Look → Step (W × C)
  | 0, _, _, _ => .outside
  | fuel + 1, depth, nodes, first => do
    let first ← wireToken first
    if nodes = 200000 then .refuse .nodes first.token.start
    else
      let done : Step (W × C) := .success (⟨nodes + 1, depth, []⟩, first.after)
      match first.token.kind with
      | .str =>
        if wireString first.token.raw then done else .refuse .token first.token.start
      | .integer =>
        if wireInteger first.token.raw then done else .refuse .token first.token.start
      | .openBrace =>
        if depth = 32 then .refuse .depth first.token.start
        else
          let key ← next first.after
          if key.token.kind = .closeBrace then
            .success (⟨nodes + 1, depth + 1, []⟩, key.after)
          else wireMembers fuel (depth + 1) (nodes + 1) [] key
      | .float => .outside
      | _ => .refuse .token first.token.start

private def wireMembers : Nat → Nat → Nat → List Bytes → Look → Step (W × C)
  | 0, _, _, _, _ => .outside
  | fuel + 1, level, nodes, keys, current => do
    let key ← wireKey current keys
    let colon ← next current.after
    if colon.token.kind ≠ .colon then .refuse .colon colon.token.start
    else
      let first ← next colon.after
      let (child, rest) ← wireValue fuel level nodes first
      let sep ← next rest
      let entry : EntryEvent := ⟨level, key, keys.length + 1⟩
      if sep.token.kind = .closeBrace then
        .success (⟨child.nodes, child.peak, entry :: child.events⟩, sep.after)
      else if sep.token.kind = .comma then
        let following ← next sep.after
        let (tail, after) ← wireMembers fuel level child.nodes (key :: keys) following
        .success (⟨tail.nodes, max child.peak tail.peak, entry :: (child.events ++ tail.events)⟩,
          after)
      else .refuse .separator sep.token.start
end

private def preflight (limit : Nat) (b : Bytes) : Step (W × Tok) := do
  if b.isEmpty then .refuse .empty 0
  else if b.length > limit then .refuse .limit 0
  else if !frozenUtf8Valid b then .refuse .utf8 0
  else if bom b then .refuse .bom 0
  else
    let first ← next (tokenizerStart b)
    let (walk, rest) ← wireValue (b.length + 1) 0 0 first
    let last ← next rest
    if last.error = some .eof ∧ last.token.start = b.length then
      .success (walk, last.token)
    else .refuse .finish last.token.start

-- A successful core insert is recorded in source order. Its duplicate check
-- happens after the child, using the independently decoded key.
private def coreInsert (key : Bytes) (value : J) (entries : List (Bytes × J))
    (offset : Nat) : Step (List (Bytes × J)) :=
  if key ∈ entries.map Prod.fst then .refuse .duplicate offset
  else .success (entries ++ [(key, value)])

private def coreClose (close : Look) (afterComma : Bool) : Step Look :=
  if afterComma || decide (close.token.kind ≠ .closeBrace) then
    .refuse .close close.token.start
  else next close.after

mutual
private def coreValue : Nat → Nat → Look → Step (J × P × Look)
  | 0, _, _ => .outside
  | fuel + 1, depth, first => do
    match first.token.kind with
    | .str =>
      let following ← next first.after
      match coreRead first.token.raw with
      | some value => .success (.str value, ⟨depth, depth, []⟩, following)
      | none => .outside
    | .integer =>
      let following ← next first.after
      match coreInt first.token.raw with
      | some value => .success (value, ⟨depth, depth, []⟩, following)
      | none => .outside
    | .openBrace =>
      let key ← next first.after
      let level := depth + 1
      if level > 128 then .refuse .depth first.token.start
      else
        let (entries, peak, events, close, afterComma) ← coreMembers fuel level [] false key
        let following ← coreClose close afterComma
        .success (.obj entries, ⟨depth, peak, events⟩, following)
    | .float => .outside
    | _ => .refuse .token first.token.start

private def coreMembers : Nat → Nat → List (Bytes × J) → Bool → Look →
    Step (List (Bytes × J) × Nat × List EntryEvent × Look × Bool)
  | 0, _, _, _, _ => .outside
  | fuel + 1, level, entries, afterComma, current => do
    if current.token.kind = .closeBrace then
      .success (entries, level, [], current, afterComma)
    else if current.token.kind ≠ .str then .refuse .key current.token.start
    else
      let colon ← next current.after
      match coreRead current.token.raw with
      | none => .outside
      | some key =>
        let entry : EntryEvent := ⟨level, key, entries.length + 1⟩
        let first ← next colon.after
        if colon.token.kind ≠ .colon then .refuse .colon colon.token.start
        else
          let (value, child, sep) ← coreValue fuel level first
          let inserted ← coreInsert key value entries sep.token.start
          if sep.token.kind = .comma then
            let following ← next sep.after
            let (tail, peak, events, close, trailingComma) ←
              coreMembers fuel child.depth inserted true following
            .success (tail, max child.peak peak, entry :: (child.events ++ events),
              close, trailingComma)
          else .success (inserted, child.peak, entry :: child.events, sep, false)
end

private def coreAtEnd (b : Bytes) (last : Look) : Bool :=
  decide (last.token.kind = .eof) && (b.drop last.token.start).all (· == 0)

private def parseCore (b : Bytes) : Step (J × P × Tok) := do
  let first ← next (tokenizerStart b)
  let (value, walk, last) ← coreValue (b.length + 1) 0 first
  if coreAtEnd b last then .success (value, walk, last.token)
  else .refuse .finish last.token.start

private def wireObject (limit : Nat) (b : Bytes) : Step J := do
  let _ ← preflight limit b
  let (value, _, last) ← parseCore b
  match value with
  | .obj _ => .success value
  | _ => .refuse .object last.start

private theorem splitSpaceExact (b : Bytes) :
    b = (splitSpace b).1 ++ (splitSpace b).2 ∧
    (splitSpace b).1.all jsonSpace = true ∧
    (∀ c rest, (splitSpace b).2 = c :: rest → jsonSpace c = false) := by
  induction b with
  | nil => exact ⟨rfl, rfl, by intro c rest h; cases h⟩
  | cons c rest ih =>
    by_cases white : jsonSpace c = true
    · cases h : splitSpace rest with
      | mk ws suffix =>
        rw [h] at ih
        obtain ⟨parts, all, stop⟩ := ih
        simp only [splitSpace, if_pos white, h, List.cons_append, List.all_cons,
          white, Bool.true_and]
        exact ⟨congrArg (List.cons c) parts, all, stop⟩
    · have stop : jsonSpace c = false := Bool.eq_false_iff.mpr white
      simp only [splitSpace, if_neg white]
      refine ⟨rfl, rfl, ?_⟩
      intro a tail eq
      cases eq
      exact stop

private theorem nextWithoutSpace (offset : Nat) (c : UInt8) (rest : Bytes)
    (stop : jsonSpace c = false) :
    next ⟨offset, c :: rest⟩ = nextBare offset (c :: rest) := by
  simp [next, splitSpace, stop]

private theorem nextBracesAndSeparators (a : Nat) (z : Bytes) :
    next ⟨a, 123 :: z⟩ = .success (tokenLook ⟨.openBrace, [123], a⟩ z) ∧
    next ⟨a, 125 :: z⟩ = .success (tokenLook ⟨.closeBrace, [125], a⟩ z) ∧
    next ⟨a, 58 :: z⟩ = .success (tokenLook ⟨.colon, [58], a⟩ z) ∧
    next ⟨a, 44 :: z⟩ = .success (tokenLook ⟨.comma, [44], a⟩ z) :=
  ⟨rfl, rfl, rfl, rfl⟩

private theorem nextEnd (a : Nat) (z : Bytes) :
    next ⟨a, []⟩ = .success (tokenLook ⟨.eof, [], a⟩ [] (some .eof)) ∧
    next ⟨a, 0 :: z⟩ = .success (tokenLook ⟨.eof, [0], a⟩ z (some .eof)) :=
  ⟨rfl, rfl⟩

private theorem nextQuote (a : Nat) (raw z : Bytes) (begins : raw.head? = some 34)
    (scanned : scanQ (raw ++ z) = some (raw, z)) :
    next ⟨a, raw ++ z⟩ = .success (tokenLook ⟨.str, raw, a⟩ z) := by
  cases raw with
  | nil => cases begins
  | cons first rest =>
    have h : first = 34 := Option.some.inj begins
    subst first
    rw [List.cons_append, nextWithoutSpace a 34 _ rfl]
    change (match scanQ ((34 :: rest) ++ z) with
      | some (token, suffix) => Step.success (tokenLook ⟨.str, token, a⟩ suffix)
      | none => Step.outside) = _
    rw [scanned]

private theorem nextDigits (a : Nat) (c : UInt8) (rest z : Bytes)
    (digit : decimalByte c)
    (scanned : scanDec a ((c :: rest) ++ z) = .success ⟨.integer, c :: rest, a⟩ z) :
    next ⟨a, (c :: rest) ++ z⟩ = .success (tokenLook ⟨.integer, c :: rest, a⟩ z) := by
  have different (v : UInt8) (small : v.toNat < 48 ∨ 57 < v.toNat) : c ≠ v := by
    intro eq
    subst c
    unfold decimalByte at digit
    omega
  have stop : jsonSpace c = false := by
    have n32 := different 32 (Or.inl (by decide))
    have n9 := different 9 (Or.inl (by decide))
    have n13 := different 13 (Or.inl (by decide))
    have n10 := different 10 (Or.inl (by decide))
    simp [jsonSpace, beq_eq_false_iff_ne.mpr n32, beq_eq_false_iff_ne.mpr n9,
      beq_eq_false_iff_ne.mpr n13, beq_eq_false_iff_ne.mpr n10]
  rw [List.cons_append, nextWithoutSpace a c _ stop]
  have n0 := different 0 (Or.inl (by decide))
  have n123 := different 123 (Or.inr (by decide))
  have n125 := different 125 (Or.inr (by decide))
  have n58 := different 58 (Or.inr (by decide))
  have n44 := different 44 (Or.inl (by decide))
  have n34 := different 34 (Or.inl (by decide))
  simp only [nextBare, if_neg n0, if_neg n123, if_neg n125, if_neg n58,
    if_neg n44, if_neg n34]
  change (match scanDec a ((c :: rest) ++ z) with
    | .success tok tail => Step.success (tokenLook tok tail)
    | .invalidNumber _ _ | .outside => Step.outside) = _
  rw [scanned]

-- Exact source slice at a cursor already known to be following the prefix.
-- The caller supplies the observed raw token, never an expected key or value
-- to the reader.
private theorem tokenLookSlice (prefix raw suffix : Bytes) (kind : K)
    (err : Option TokenError) :
    let b := prefix ++ raw ++ suffix
    let look := tokenLook ⟨kind, raw, prefix.length⟩ suffix err
    (b.drop prefix.length).take look.token.raw.length = look.token.raw ∧
    b.drop look.after.offset = look.after.rest ∧
    look.after.offset = look.token.stop ∧
    look.after.offset ≤ b.length := by
  dsimp [tokenLook, Tok.stop]
  refine ⟨?_, ?_, rfl, ?_⟩
  · rw [List.append_assoc, dropWrittenPrefix, takeWrittenPrefix]
  · rw [← List.length_append, dropWrittenPrefix]
  · simp only [List.length_append]
    omega

private theorem canonicalAppend {x y : Bytes} (left : CanonicalUtf8 x)
    (right : CanonicalUtf8 y) : CanonicalUtf8 (x ++ y) := by
  induction left with
  | empty => exact right
  | @next a rest v k head _ ih =>
    have combined := canonicalPrepend head ih
    change CanonicalUtf8 (a :: (rest.take k ++ (rest.drop k ++ y))) at combined
    rw [← List.append_assoc, List.take_append_drop] at combined
    exact combined

private theorem hexUnitCanonical (n : Nat) : CanonicalUtf8 (hexUnit n) := by
  apply asciiCanonical
  have bound (d : Nat) (small : d < 16) : (hexDigit d).toNat < 128 := by
    -- A hex digit is formed by adding either the ASCII zero or 'a' bias.
    by_cases first : d < 10
    · have repr : (hexDigit d).toNat = (48 + d) % 256 := by simp [hexDigit, first]
      rw [repr, Nat.mod_eq_of_lt (by omega)]
      omega
    · have repr : (hexDigit d).toNat = (87 + d) % 256 := by simp [hexDigit, first]
      rw [repr, Nat.mod_eq_of_lt (by omega)]
      omega
  apply List.all_eq_true.mpr
  intro c mem
  simp only [hexUnit, List.mem_cons, List.not_mem_nil, or_false] at mem
  rcases mem with h | h | h | h | h | h <;> subst c
  · rfl
  · rfl
  all_goals exact decide_eq_true (bound _ (by omega))

private theorem quotedInteriorCanonical {body decoded : Bytes}
    (interior : QuotedInterior body decoded) : CanonicalUtf8 body := by
  induction interior with
  | empty => exact .empty
  | @raw a span body out v head _ _ ih =>
    have extended := canonicalPrepend head ih
    rwa [List.take_of_length_le (Nat.le_refl span.length)] at extended
  | @short e b body out _ ascii _ _ _ _ ih =>
    have escaped : CanonicalUtf8 [92, e] :=
      asciiCanonical _ (by simp [ascii])
    exact canonicalAppend escaped ih
  | @unit v body out _ _ _ ih => exact canonicalAppend (hexUnitCanonical v) ih
  | @pair hi lo body out _ _ _ ih =>
    exact canonicalAppend (hexUnitCanonical hi) (canonicalAppend (hexUnitCanonical lo) ih)

private theorem quotedCanonical (t : Ranges) (x : Bytes) : CanonicalUtf8 (quoted t x) :=
  canonicalAppend (asciiCanonical [34] rfl)
    (canonicalAppend (quotedInteriorCanonical (quoteBodyInterior t x.length x))
      (asciiCanonical [34] rfl))

private theorem decimalCanonical (n : Nat) (positive : 0 < n) : CanonicalUtf8 (decimal n) := by
  apply asciiCanonical
  have digits := (decimalLoopValue (n + 1) n (by omega) positive).1
  apply List.all_eq_true.mpr
  intro c mem
  have digit : decimalByte c := digits c mem
  unfold decimalByte at digit
  exact decide_eq_true (by omega)

private theorem wireGuardPass (b : Bytes) (limit : Nat) (canonical : CanonicalUtf8 b)
    (starts : b.head? = some 123) (bound : b.length ≤ limit) :
    preflight limit b = (do
      let first ← next ⟨0, b⟩
      let (walk, rest) ← wireValue (b.length + 1) 0 0 first
      let last ← next rest
      if last.error = some .eof ∧ last.token.start = b.length then
        .success (walk, last.token)
      else .refuse .finish last.token.start) := by
  cases b with
  | nil => cases starts
  | cons c rest =>
    have h : c = 123 := Option.some.inj starts
    subst c
    have valid := (frozenUtf8Validity (123 :: rest)).2 canonical
    have noBOM : bom (123 :: rest) = false := rfl
    simp [preflight, tokenizerStart, valid, noBOM, Nat.not_lt.mpr bound]

private theorem nextSavedQuote {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} (t : Ranges)
    (saved : D (upstream u) v s r) (sound : SoundText u)
    (x : Bytes) (used : x ∈ usedStrings r) (z : Bytes) (a : Nat) :
    let q := quoted t x
    next ⟨a, q ++ z⟩ = .success (tokenLook ⟨.str, q, a⟩ z) ∧
    wireString q = true ∧ coreRead q = some x := by
  obtain ⟨scan, wire, core⟩ := savedRead t saved sound x used z
  rw [(qExact t x).1] at scan wire core
  exact ⟨nextQuote a (quoted t x) z rfl scan, wire, core⟩

private theorem nextPageDecimal (n : Int) (lo : 1 ≤ n) (hi : n ≤ 1000)
    (a : Nat) (z : Bytes) (endOfNumber : PageNumberEnd z) :
    let raw := decimal n.toNat
    next ⟨a, raw ++ z⟩ = .success (tokenLook ⟨.integer, raw, a⟩ z) ∧
    wireInteger raw = true ∧ coreInt raw = some (.integer n) := by
  obtain ⟨_, _, _, scan, reads⟩ := pageNumberWithEnd n lo hi a z endOfNumber
  have readWire := reads.2.2.2.1
  have readCore := reads.2.2.2.2.2.2.2
  have digits := decimalLoopValue (n.toNat + 1) n.toNat (by omega) (by omega)
  change (∀ c ∈ decimal n.toNat, decimalByte c) ∧
    decimalFold 0 (decimal n.toNat) = n.toNat ∧
    (∃ c rest, decimal n.toNat = c :: rest ∧ 48 < c.toNat) at digits
  obtain ⟨all, _, first, rest, eq, _⟩ := digits
  refine ⟨?_, readWire, readCore⟩
  rw [eq] at scan ⊢
  rw [eq] at all
  exact nextDigits a first rest z (all first (List.mem_cons.mpr (Or.inl rfl))) scan

private theorem stringPasses (fuel depth nodes a : Nat) (raw value z : Bytes) (look : Look)
    (room : nodes ≠ 200000) (wire : wireString raw = true) (read : coreRead raw = some value)
    (following : next ⟨a + raw.length, z⟩ = .success look) :
    wireValue (fuel + 1) depth nodes (tokenLook ⟨.str, raw, a⟩ z) =
      .success (⟨nodes + 1, depth, []⟩, ⟨a + raw.length, z⟩) ∧
    coreValue (fuel + 1) depth (tokenLook ⟨.str, raw, a⟩ z) =
      .success (.str value, ⟨depth, depth, []⟩, look) := by
  constructor
  · simp [wireValue, wireToken, tokenLook, Tok.stop, Step.bind, room, wire]
  · simp [coreValue, tokenLook, Tok.stop, Step.bind, following, read]

private theorem integerPasses (fuel depth nodes a : Nat) (raw z : Bytes) (n : Int) (look : Look)
    (room : nodes ≠ 200000) (wire : wireInteger raw = true)
    (read : coreInt raw = some (.integer n))
    (following : next ⟨a + raw.length, z⟩ = .success look) :
    wireValue (fuel + 1) depth nodes (tokenLook ⟨.integer, raw, a⟩ z) =
      .success (⟨nodes + 1, depth, []⟩, ⟨a + raw.length, z⟩) ∧
    coreValue (fuel + 1) depth (tokenLook ⟨.integer, raw, a⟩ z) =
      .success (.integer n, ⟨depth, depth, []⟩, look) := by
  constructor
  · simp [wireValue, wireToken, tokenLook, Tok.stop, Step.bind, room, wire]
  · simp [coreValue, tokenLook, Tok.stop, Step.bind, following, read]

private def expectedScopeKey : ReadOp → Kind → Option Bytes
  | .tasksList, .account | .foldersList, .account | .attachmentsList, .account =>
    some (literal "accountId")
  | .tasksList, .folder | .foldersList, .folder | .attachmentsList, .folder =>
    some (literal "folderId")
  | .tasksList, .project | .attachmentsList, .project => some (literal "projectId")
  | .tasksList, .space | .foldersList, .space => some (literal "spaceId")
  | .attachmentsList, .task => some (literal "taskId")
  | _, _ => none

private def expected (op : ReadOp) (r : R) : J :=
  match op with
  | .tasksGet | .foldersGet | .attachmentsGet => .obj [(literal "id", .str r.id)]
  | .attachmentsDownload => .obj [(literal "id", .str r.id),
    (literal "destination", .str r.destination)]
  | .tasksList | .foldersList | .attachmentsList =>
    match expectedScopeKey op r.kind with
    | none => .obj [] -- Unreachable for a saved listing.
    | some key =>
      let scope : Bytes × J := (literal "scope", .obj [(key, .str r.id)])
      let size := if 0 < r.size then [(literal "pageSize", J.integer r.size)] else []
      let cursor := if r.cursor = [] then [] else [(literal "nextPageToken", J.str r.cursor)]
      if op = .tasksList ∧ (0 < r.size ∨ r.cursor ≠ []) then
        .obj [scope, (literal "page", .obj (size ++ cursor))]
      else .obj [scope]

private theorem expectedScopeReachable (op : ReadOp) (r : R) (facts : Facts op r)
    (listOp : listing op = true) :
    ∃ name, scopeKey r.kind = some name ∧ expectedScopeKey op r.kind = some (literal name) := by
  have target := facts.target
  cases op <;> cases kind : r.kind <;>
    simp_all [listing, validTarget, scopeKey, expectedScopeKey]

private def measureMembers (measureChild : J → Option (W × List Bytes))
    (level : Nat) : Nat → List (Bytes × J) → Option (W × List Bytes)
  | _, [] => some (⟨0, level, []⟩, [])
  | count, (key, child) :: rest => do
    let (first, leaves) ← measureChild child
    let (tail, others) ← measureMembers measureChild level (count + 1) rest
    let entry : EntryEvent := ⟨level, key, count + 1⟩
    some (⟨first.nodes + tail.nodes, max first.peak tail.peak,
      entry :: (first.events ++ tail.events)⟩, leaves ++ others)

-- Independent tree measurement takes a structural depth allowance. Saved
-- shapes have at most two containers on a path and one terminal value.
private def measureTree : Nat → Nat → J → Option (W × List Bytes)
  | 0, _, _ => none
  | fuel + 1, level, j =>
    match j with
    | .str value => some (⟨1, level, []⟩, [value])
    | .integer _ => some (⟨1, level, []⟩, [])
    | .obj entries => do
      let (members, leaves) ← measureMembers (measureTree fuel (level + 1))
        (level + 1) 0 entries
      some ({ members with nodes := members.nodes + 1 }, leaves)

private def lookupEntry (name : Bytes) : List (Bytes × J) → Option J
  | [] => none
  | (key, value) :: rest => if name = key then some value else lookupEntry name rest

private theorem lookupEntryAppend (name : Bytes) (entries tail : List (Bytes × J)) :
    lookupEntry name (entries ++ tail) = (lookupEntry name entries).orElse
      (fun _ => lookupEntry name tail) := by
  induction entries with
  | nil => rfl
  | cons entry rest ih =>
    rcases entry with ⟨key, value⟩
    by_cases eq : name = key
    · simp [lookupEntry, eq]
    · simpa [lookupEntry, eq] using ih

private theorem lookupEntryAbsent (name : Bytes) (entries : List (Bytes × J))
    (fresh : name ∉ entries.map Prod.fst) : lookupEntry name entries = none := by
  induction entries with
  | nil => rfl
  | cons entry rest ih =>
    rcases entry with ⟨key, value⟩
    have different : name ≠ key := fun eq => fresh (List.mem_cons.mpr (Or.inl eq))
    have tail : name ∉ rest.map Prod.fst := fun mem => fresh (List.mem_cons.mpr (Or.inr mem))
    simpa [lookupEntry, different] using ih tail

private theorem freshCoreInsert (key : Bytes) (value : J) (entries : List (Bytes × J))
    (offset : Nat) (fresh : key ∉ entries.map Prod.fst) :
    let inserted := entries ++ [(key, value)]
    coreInsert key value entries offset = .success inserted ∧
    inserted.length = entries.length + 1 ∧
    lookupEntry key inserted = some value ∧
    ∀ name, name ≠ key → lookupEntry name inserted = lookupEntry name entries := by
  dsimp only
  refine ⟨by simp [coreInsert, fresh], by simp, ?_, ?_⟩
  · rw [lookupEntryAppend, lookupEntryAbsent key entries fresh]
    simp [lookupEntry]
  · intro name other
    rw [lookupEntryAppend]
    cases h : lookupEntry name entries <;> simp [Option.orElse, lookupEntry, other]

private def fixtureObject : Fixture → J
  | .tasksAccount => .obj [(literal "scope", .obj [(literal "accountId", .str (literal "X"))])]
  | .tasksSize => .obj [(literal "scope", .obj [(literal "folderId", .str (literal "F"))]),
      (literal "page", .obj [(literal "pageSize", .integer 1)])]
  | .tasksCursor => .obj [(literal "scope", .obj [(literal "spaceId", .str (literal "S"))]),
      (literal "page", .obj [(literal "nextPageToken", .str (literal "a\"b\\c"))])]
  | .tasksBoth => .obj [(literal "scope", .obj [(literal "projectId", .str (literal "P"))]),
      (literal "page", .obj [(literal "pageSize", .integer 1000),
        (literal "nextPageToken", .str (literal "next+? x"))])]
  | .tasksGet => .obj [(literal "id", .str (literal "T"))]
  | .foldersSpace => .obj [(literal "scope", .obj [(literal "spaceId", .str (literal "S"))])]
  | .foldersGet => .obj [(literal "id", .str (literal "F"))]
  | .attachmentsTask => .obj [(literal "scope", .obj [(literal "taskId", .str (literal "T"))])]
  | .attachmentsGet => .obj [(literal "id", .str (literal "A"))]
  | .download => .obj [(literal "id", .str (literal "A")),
      (literal "destination", .str (literal "/tmp/a\"b\\c"))]

private def namedEvent (level : Nat) (key : String) (count : Nat) : EntryEvent :=
  ⟨level, literal key, count⟩

private def fixtureWalk : Fixture → W
  | .tasksAccount => ⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "accountId" 1]⟩
  | .tasksSize => ⟨5, 2, [namedEvent 1 "scope" 1, namedEvent 2 "folderId" 1,
      namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1]⟩
  | .tasksCursor => ⟨5, 2, [namedEvent 1 "scope" 1, namedEvent 2 "spaceId" 1,
      namedEvent 1 "page" 2, namedEvent 2 "nextPageToken" 1]⟩
  | .tasksBoth => ⟨6, 2, [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1,
      namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩
  | .tasksGet | .foldersGet | .attachmentsGet => ⟨2, 1, [namedEvent 1 "id" 1]⟩
  | .foldersSpace => ⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "spaceId" 1]⟩
  | .attachmentsTask => ⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "taskId" 1]⟩
  | .download => ⟨3, 1, [namedEvent 1 "id" 1, namedEvent 1 "destination" 2]⟩

private def fixtureEOF : Fixture → Nat
  | .tasksAccount => 27
  | .tasksSize => 48
  | .tasksCursor => 60
  | .tasksBoth => 79
  | .tasksGet | .foldersGet | .attachmentsGet => 10
  | .foldersSpace => 25
  | .attachmentsTask => 24
  | .download => 39

private theorem fixtureTypedResult (t : Ranges) (f : Fixture) :
    D (upstream fixtureInputs) (fixtureView f) (fixtureSelection f) (fixtureRequest f) ∧
    SoundText fixtureInputs ∧
    buildVars fixtureInputs (scalar t) (fixtureRequest f) = some (fixtureBytes f) ∧
    expected (fixtureOp f) (fixtureRequest f).tail = fixtureObject f ∧
    let b := fixtureBytes f
    let walk := fixtureWalk f
    let finish : Tok := ⟨.eof, [], fixtureEOF f⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject f, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject f) ∧
    measureTree 3 0 (fixtureObject f) = some (walk, usedStrings (fixtureRequest f)) := by
  refine ⟨concreteSaved f, fixtureSoundText, (scalarLiteralFixtures t f).2.1, ?_, ?_⟩
  · cases f <;> rfl
  · cases f <;> exact ⟨rfl, rfl, rfl, rfl⟩

private def repeatedBytes : Bytes :=
  literal "{\"scope\":{\"projectId\":\"P\"},\"page\":{\"pageSize\":1000,\"nextPageToken\":\"P\"}}"

private def repeatedObject : J :=
  .obj [(literal "scope", .obj [(literal "projectId", .str (literal "P"))]),
    (literal "page", .obj [(literal "pageSize", .integer 1000),
      (literal "nextPageToken", .str (literal "P"))])]

private theorem repeatedTypedResult (t : Ranges) :
    D (upstream repeatedInputs) (fixtureView .tasksBoth) repeatedSelection repeatedRequest ∧
    SoundText repeatedInputs ∧
    varImage (specifiedScalar t) repeatedRequest = some repeatedBytes ∧
    expected .tasksList repeatedRequest.tail = repeatedObject ∧
    let events := [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1,
      namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]
    let finish : Tok := ⟨.eof, [], 72⟩
    preflight 65536 repeatedBytes = .success (⟨6, 2, events⟩, finish) ∧
    parseCore repeatedBytes = .success (repeatedObject, ⟨0, 2, events⟩, finish) ∧
    wireObject 65536 repeatedBytes = .success repeatedObject ∧
    measureTree 3 0 repeatedObject = some (⟨6, 2, events⟩, [[80], [80]]) := by
  exact ⟨repeatedSaved, fixtureSoundText, (repeatedStringPlacement t).1, rfl, rfl, rfl, rfl, rfl⟩

private theorem repeatedTokenStops :
    next ⟨22, repeatedBytes.drop 22⟩ =
      .success (tokenLook ⟨.str, [34, 80, 34], 22⟩
        (literal "},\"page\":{\"pageSize\":1000,\"nextPageToken\":\"P\"}}")) ∧
    next ⟨46, repeatedBytes.drop 46⟩ =
      .success (tokenLook ⟨.integer, [49, 48, 48, 48], 46⟩
        (literal ",\"nextPageToken\":\"P\"}}")) ∧
    next ⟨50, repeatedBytes.drop 50⟩ =
      .success (tokenLook ⟨.comma, [44], 50⟩ (literal "\"nextPageToken\":\"P\"}}")) ∧
    next ⟨67, repeatedBytes.drop 67⟩ = .success (tokenLook ⟨.str, [34, 80, 34], 67⟩ [125, 125]) ∧
    next ⟨70, repeatedBytes.drop 70⟩ = .success (tokenLook ⟨.closeBrace, [125], 70⟩ [125]) ∧
    next ⟨71, repeatedBytes.drop 71⟩ = .success (tokenLook ⟨.closeBrace, [125], 71⟩ []) ∧
    next ⟨72, repeatedBytes.drop 72⟩ = .success (tokenLook ⟨.eof, [], 72⟩ [] (some .eof)) :=
  ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩

private theorem sizeOnlyTokenStops :
    let b := fixtureBytes .tasksSize
    next ⟨45, b.drop 45⟩ = .success (tokenLook ⟨.integer, [49], 45⟩ [125, 125]) ∧
    next ⟨46, b.drop 46⟩ = .success (tokenLook ⟨.closeBrace, [125], 46⟩ [125]) ∧
    next ⟨47, b.drop 47⟩ = .success (tokenLook ⟨.closeBrace, [125], 47⟩ []) :=
  ⟨rfl, rfl, rfl⟩

private def escapedDuplicateBytes : Bytes := literal "{\"id\":\"A\",\"\\u0069d\":\"B\"}"

private theorem wireDuplicateControl :
    preflight 65536 escapedDuplicateBytes = .refuse .duplicate 10 := rfl

private theorem coreDuplicateControl :
    parseCore escapedDuplicateBytes = .refuse .duplicate 23 := rfl

private theorem distinctEscapedKeyControl :
    let b := literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}"
    let entries : List (Bytes × J) := [(literal "id", .str [65]), (literal "iD", .str [66])]
    let events := [namedEvent 1 "id" 1, namedEvent 1 "iD" 2]
    preflight 65536 b = .success (⟨3, 1, events⟩, ⟨.eof, [], 24⟩) ∧
    parseCore b = .success (.obj entries, ⟨0, 1, events⟩, ⟨.eof, [], 24⟩) :=
  ⟨rfl, rfl⟩

private theorem localKeyControl :
    let b := literal "{\"id\":{\"id\":\"A\"}}"
    let j := J.obj [(literal "id", .obj [(literal "id", .str [65])])]
    let events := [namedEvent 1 "id" 1, namedEvent 2 "id" 1]
    preflight 65536 b = .success (⟨3, 2, events⟩, ⟨.eof, [], 17⟩) ∧
    parseCore b = .success (j, ⟨0, 2, events⟩, ⟨.eof, [], 17⟩) :=
  ⟨rfl, rfl⟩

private theorem nonAsciiDuplicateControl :
    let b := [123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}"
    preflight 65536 b = .refuse .duplicate 10 ∧
    parseCore b = .refuse .duplicate 22 :=
  ⟨rfl, rfl⟩

private theorem trailingCommaControl :
    let b := literal "{\"id\":\"A\",}"
    preflight 65536 b = .refuse .key 10 ∧ parseCore b = .refuse .close 10 :=
  ⟨rfl, rfl⟩

private theorem missingColonControl :
    let b := literal "{\"id\",\"A\"}"
    preflight 65536 b = .refuse .colon 5 ∧ parseCore b = .refuse .colon 5 :=
  ⟨rfl, rfl⟩

private theorem missingCommaControl :
    let b := literal "{\"id\":\"A\"\"k\":\"B\"}"
    preflight 65536 b = .refuse .separator 9 ∧ parseCore b = .refuse .close 9 :=
  ⟨rfl, rfl⟩

private theorem missingCloseControl :
    let b := literal "{\"id\":\"A\""
    preflight 65536 b = .refuse .separator 9 ∧ parseCore b = .refuse .close 9 :=
  ⟨rfl, rfl⟩

private theorem wireSourceGuardControls :
    let b := literal "{\"id\":\"T\"}"
    preflight 65536 [] = .refuse .empty 0 ∧
    preflight 10 b = .success (⟨2, 1, [namedEvent 1 "id" 1]⟩, ⟨.eof, [], 10⟩) ∧
    preflight 9 b = .refuse .limit 0 ∧
    preflight 65536 ([239, 187, 191] ++ b) = .refuse .bom 0 ∧
    preflight 65536 (literal "{\"id\":\"" ++ [255] ++ literal "\"}") = .refuse .utf8 0 :=
  ⟨rfl, rfl, rfl, rfl, rfl⟩

private theorem coreInitialBOMControl :
    parseCore ([239, 187, 191] ++ literal "{}") =
      .success (.obj [], ⟨0, 1, []⟩, ⟨.eof, [], 5⟩) := rfl

private theorem jsonWhitespaceEndControl :
    preflight 65536 [123, 125, 32, 10] = .success (⟨1, 1, []⟩, ⟨.eof, [], 4⟩) ∧
    parseCore [123, 125, 32, 10] = .success (.obj [], ⟨0, 1, []⟩, ⟨.eof, [], 4⟩) :=
  ⟨rfl, rfl⟩

private theorem jsonNulEndControl :
    preflight 65536 [123, 125, 0] = .refuse .finish 2 ∧
    parseCore [123, 125, 0] = .success (.obj [], ⟨0, 1, []⟩, ⟨.eof, [0], 2⟩) ∧
    parseCore [123, 125, 0, 123, 125] = .refuse .finish 2 :=
  ⟨rfl, rfl, rfl⟩

private theorem jsonSecondValueControl :
    preflight 65536 (literal "{}{}") = .refuse .finish 2 ∧
    parseCore (literal "{}{}") = .refuse .finish 2 :=
  ⟨rfl, rfl⟩

private theorem objectAssertionControl :
    let b := literal "\"T\""
    preflight 65536 b = .success (⟨1, 0, []⟩, ⟨.eof, [], 3⟩) ∧
    parseCore b = .success (.str [84], ⟨0, 0, []⟩, ⟨.eof, [], 3⟩) ∧
    wireObject 65536 b = .refuse .object 3 :=
  ⟨rfl, rfl, rfl⟩

private theorem wireSeededBudgetControls :
    let str := tokenLook ⟨.str, [34, 65, 34], 0⟩ []
    let obj := tokenLook ⟨.openBrace, [123], 0⟩ [125]
    wireValue 1 0 199999 str = .success (⟨200000, 0, []⟩, ⟨3, []⟩) ∧
    wireValue 1 0 200000 str = .refuse .nodes 0 ∧
    wireValue 1 31 0 obj = .success (⟨1, 32, []⟩, ⟨2, []⟩) ∧
    wireValue 1 32 0 obj = .refuse .depth 0 ∧
    wireValue 1 32 0 str = .success (⟨1, 32, []⟩, ⟨3, []⟩) ∧
    wireValue 0 0 0 str = .outside :=
  ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩

private theorem coreSeededBudgetControls :
    let obj := tokenLook ⟨.openBrace, [123], 0⟩ [125]
    coreValue 2 127 obj = .success (.obj [], ⟨127, 128, []⟩,
      tokenLook ⟨.eof, [], 2⟩ [] (some .eof)) ∧
    coreValue 2 128 obj = .refuse .depth 0 ∧
    coreValue 1 127 obj = .outside :=
  ⟨rfl, rfl, rfl⟩

private def priorKeys (count : Nat) : List Bytes :=
  (List.range count).map (fun n => List.replicate (n + 1) 66)

private theorem freshSeedKey (count : Nat) : [65] ∉ priorKeys count := by
  intro mem
  obtain ⟨n, _, eq⟩ := List.mem_map.mp mem
  change 66 :: List.replicate n 66 = [65] at eq
  have first : some (66 : UInt8) = some 65 := congrArg List.head? eq
  exact (by decide : (66 : UInt8) ≠ 65) (Option.some.inj first)

private theorem wireKeyCountControls :
    let key := tokenLook ⟨.str, [34, 65, 34], 0⟩ [58]
    wireKey key (priorKeys 127) = .success [65] ∧
    wireKey key (priorKeys 128) = .refuse .keyCount 0 := by
  dsimp only
  constructor
  · have distinct := freshSeedKey 127
    have accepts : (priorKeys 127).length ≠ 128 := by simp [priorKeys]
    have well : wireString [34, 65, 34] = true := rfl
    have read : coreRead [34, 65, 34] = some [65] := rfl
    have valid : frozenUtf8Valid [65] = true := rfl
    simp [wireKey, tokenLook, accepts, distinct, well, read, valid]
  · rfl

private theorem wireKeyAccepted (a : Nat) (raw key z : Bytes) (keys : List Bytes)
    (well : wireString raw = true) (width : raw.length ≤ 512) (room : keys.length ≠ 128)
    (read : coreRead raw = some key) (text : CanonicalUtf8 key) (fresh : key ∉ keys) :
    wireKey (tokenLook ⟨.str, raw, a⟩ z) keys = .success key := by
  have valid := (frozenUtf8Validity key).2 text
  simp [wireKey, tokenLook, Nat.not_lt.mpr width, room, well, read, valid, fresh]

private theorem repeatedAsciiInterior (n : Nat) :
    QuotedInterior (List.replicate n 65) (List.replicate n 65) := by
  induction n with
  | zero => exact .empty
  | succ n ih =>
    have safe : ∀ c ∈ ([65] : Bytes), RawStringByte c := by
      intro c mem
      rw [List.mem_singleton.mp mem]
      change 32 ≤ (65 : UInt8).toNat ∧ (65 : UInt8) ≠ 34 ∧ (65 : UInt8) ≠ 92
      decide
    exact .raw (span := []) (v := 65) rfl safe ih

private theorem wireKeyWidthControls :
    let good := 34 :: (List.replicate 510 65 ++ [34])
    let tooWide := 34 :: (List.replicate 511 65 ++ [34])
    wireKey (tokenLook ⟨.str, good, 0⟩ [58]) [] = .success (List.replicate 510 65) ∧
    wireKey (tokenLook ⟨.str, tooWide, 0⟩ [58]) [] = .refuse .keyWidth 0 := by
  have well (n : Nat) : wireString (34 :: (List.replicate n 65 ++ [34])) = true := by
    unfold wireString
    rw [tokenInteriorExact]
    exact wireInterior (repeatedAsciiInterior n) _ (Nat.le_refl _)
  refine ⟨wireKeyAccepted 0 _ _ [58] [] (well 510) (by simp) (by decide)
    (coreReadInterior (repeatedAsciiInterior 510))
    (quotedInteriorCanonical (repeatedAsciiInterior 510)) (by simp), ?_⟩
  have wide : 512 < (34 :: (List.replicate 511 65 ++ [34]) : Bytes).length := by simp
  simp [wireKey, tokenLook, well, wide]

private theorem literalKeyBounds (name : String) (mem : name ∈ literalKeyNames) :
    (keyToken name).head? = some 34 ∧ (keyToken name).length ≤ 15 ∧
    CanonicalUtf8 (keyToken name ++ [58]) ∧ CanonicalUtf8 (literal name) := by
  simp only [literalKeyNames, List.mem_cons, List.not_mem_nil, or_false] at mem
  rcases mem with h | h | h | h | h | h | h | h | h | h | h <;> subst name <;>
    exact ⟨rfl, by decide, asciiCanonical _ rfl, asciiCanonical _ rfl⟩

private theorem nextLiteralKey (name : String) (mem : name ∈ literalKeyNames) (a : Nat)
    (z : Bytes) :
    next ⟨a, keyToken name ++ (58 :: z)⟩ =
      .success (tokenLook ⟨.str, keyToken name, a⟩ (58 :: z)) ∧
    wireString (keyToken name) = true ∧ coreRead (keyToken name) = some (literal name) := by
  obtain ⟨scan, wire, core⟩ := literalKeysRead z name mem
  exact ⟨nextQuote a (keyToken name) (58 :: z) (literalKeyBounds name mem).1 scan, wire, core⟩

private def rawPieceCanonical : FramePiece → Prop
  | .raw b => CanonicalUtf8 b
  | _ => True

private theorem savedRawPiecesCanonical (op : ReadOp) (r : R) :
    ∀ piece ∈ savedFrame op r, rawPieceCanonical piece := by
  have opening := asciiCanonical [123] rfl
  have closing := asciiCanonical [125] rfl
  have comma := asciiCanonical [44] rfl
  cases op
  case tasksList =>
    by_cases positive : 0 < r.size
    · have digits : CanonicalUtf8 (decimal r.size.toNat) := decimalCanonical _ (by omega)
      have followed := canonicalAppend digits comma
      by_cases cursor : r.cursor = [] <;>
        simp [savedFrame, pageFrame, listing, positive, cursor, List.forall_mem_cons,
          rawPieceCanonical, opening, closing, comma, digits, followed]
    · by_cases cursor : r.cursor = [] <;>
        simp [savedFrame, pageFrame, listing, positive, cursor, List.forall_mem_cons,
          rawPieceCanonical, opening, closing, comma]
  all_goals
    simp [savedFrame, listing, List.forall_mem_cons, rawPieceCanonical, opening, closing]

private theorem canonicalFrame (t : Ranges) (pieces : List FramePiece)
    (raw : ∀ p ∈ pieces, rawPieceCanonical p)
    (keys : ∀ n ∈ pieces.filterMap FramePiece.name, n ∈ literalKeyNames) :
    CanonicalUtf8 (frameBytes t pieces) := by
  induction pieces with
  | nil => exact .empty
  | cons p rest ih =>
    have first : CanonicalUtf8 (FramePiece.bytes t p) := by
      cases p with
      | raw b => exact raw (.raw b) (List.mem_cons.mpr (Or.inl rfl))
      | key name =>
        have mem := keys name (List.mem_cons.mpr (Or.inl rfl))
        exact (literalKeyBounds name mem).2.2.1
      | value text e =>
        have sep : CanonicalUtf8 [e.byte] := by
          cases e <;> exact asciiCanonical _ rfl
        exact canonicalAppend (quotedCanonical t text) sep
    apply canonicalAppend first
    apply ih
    · intro p h
      exact raw p (List.mem_cons.mpr (Or.inr h))
    · intro name h
      apply keys name
      cases p
      case key => exact List.mem_cons.mpr (Or.inr h)
      all_goals exact h

private theorem savedFrameCanonical (t : Ranges) (op : ReadOp) (r : R) (facts : Facts op r) :
    CanonicalUtf8 (frameBytes t (savedFrame op r)) ∧
    (frameBytes t (savedFrame op r)).head? = some 123 := by
  constructor
  · apply canonicalFrame t _ (savedRawPiecesCanonical op r)
    intro name mem
    rw [savedFrameKeys] at mem
    exact savedKeyAllowed op r facts name mem
  · cases op <;> rfl

-- Carry the actual byte witness used by occurrence and decimal readback.
private theorem savedObjectStart {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} {op : ReadOp} (t : Ranges) (b : Bytes)
    (saved : D (upstream u) v s r) (operation : r.readerOp = some op)
    (image : varImage (specifiedScalar t) r = some b) :
    b = frameBytes t (savedFrame op r.tail) ∧ CanonicalUtf8 b ∧ b.head? = some 123 := by
  obtain ⟨_, _, _, valid, sink⟩ := savedGuard saved
  have facts := savedFacts operation valid sink
  have bytes := Option.some.inj (image.symm.trans (savedFrameImage t r op operation facts))
  refine ⟨bytes, ?_⟩
  rw [bytes]
  exact savedFrameCanonical t op r.tail facts

-- One member consumes its key and colon, the child's complete source span,
-- then the closing delimiter. The remaining cursor belongs to the close.
private theorem wireLastMember (fuel level nodes : Nat) (keys : List Bytes)
    (current colon first close : Look) (key : Bytes) (child : W) (rest : C)
    (readKey : wireKey current keys = .success key)
    (readColon : next current.after = .success colon) (isColon : colon.token.kind = .colon)
    (readFirst : next colon.after = .success first)
    (readChild : wireValue fuel level nodes first = .success (child, rest))
    (readClose : next rest = .success close) (isClose : close.token.kind = .closeBrace) :
    wireMembers (fuel + 1) level nodes keys current =
      .success (⟨child.nodes, child.peak, ⟨level, key, keys.length + 1⟩ :: child.events⟩,
        close.after) := by
  simp [wireMembers, stepMonad, Step.bind, readKey, readColon, isColon, readFirst,
    readChild, readClose, isClose]

-- After a comma the loop keeps the parent's keys and the child's node total.
-- Instantiating the tail by wireLastMember gives the two-member case.
private theorem wireMoreMembers (fuel level nodes : Nat) (keys : List Bytes)
    (current colon first comma following : Look) (key : Bytes) (child tail : W) (rest after : C)
    (readKey : wireKey current keys = .success key)
    (readColon : next current.after = .success colon) (isColon : colon.token.kind = .colon)
    (readFirst : next colon.after = .success first)
    (readChild : wireValue fuel level nodes first = .success (child, rest))
    (readComma : next rest = .success comma) (isComma : comma.token.kind = .comma)
    (readFollowing : next comma.after = .success following)
    (readTail : wireMembers fuel level child.nodes (key :: keys) following = .success (tail, after)) :
    wireMembers (fuel + 1) level nodes keys current =
      .success (⟨tail.nodes, max child.peak tail.peak,
        ⟨level, key, keys.length + 1⟩ :: (child.events ++ tail.events)⟩, after) := by
  simp [wireMembers, stepMonad, Step.bind, readKey, readColon, isColon, readFirst,
    readChild, readComma, isComma, readFollowing, readTail]

-- Core already holds the close as the child's lookahead. The body returns
-- that token without consuming it, and the caller advances at restored depth.
private theorem coreLastMember (fuel level : Nat) (entries : List (Bytes × J)) (afterComma : Bool)
    (current colon first close : Look) (key : Bytes) (value : J) (child : P)
    (isKey : current.token.kind = .str) (readKey : coreRead current.token.raw = some key)
    (readColon : next current.after = .success colon) (isColon : colon.token.kind = .colon)
    (readFirst : next colon.after = .success first)
    (readChild : coreValue fuel level first = .success (value, child, close))
    (isClose : close.token.kind = .closeBrace) (fresh : key ∉ entries.map Prod.fst) :
    coreMembers (fuel + 1) level entries afterComma current =
      .success (entries ++ [(key, value)], child.peak,
        ⟨level, key, entries.length + 1⟩ :: child.events, close, false) := by
  simp [coreMembers, stepMonad, Step.bind, isKey, readKey, readColon, isColon, readFirst,
    readChild, isClose, coreInsert, fresh]

private theorem coreMoreMembers (fuel level : Nat) (entries tail : List (Bytes × J))
    (afterComma trailingComma : Bool) (current colon first comma following close : Look)
    (key : Bytes) (value : J) (child : P) (peak : Nat) (events : List EntryEvent)
    (isKey : current.token.kind = .str) (readKey : coreRead current.token.raw = some key)
    (readColon : next current.after = .success colon) (isColon : colon.token.kind = .colon)
    (readFirst : next colon.after = .success first)
    (readChild : coreValue fuel level first = .success (value, child, comma))
    (isComma : comma.token.kind = .comma) (fresh : key ∉ entries.map Prod.fst)
    (readFollowing : next comma.after = .success following)
    (readTail : coreMembers fuel child.depth (entries ++ [(key, value)]) true following =
      .success (tail, peak, events, close, trailingComma)) :
    coreMembers (fuel + 1) level entries afterComma current =
      .success (tail, max child.peak peak,
        ⟨level, key, entries.length + 1⟩ :: (child.events ++ events), close, trailingComma) := by
  simp [coreMembers, stepMonad, Step.bind, isKey, readKey, readColon, isColon, readFirst,
    readChild, isComma, coreInsert, fresh, readFollowing, readTail]

private theorem wireNonemptyObject (fuel depth nodes a : Nat) (z : Bytes)
    (firstKey : Look) (walk : W) (after : C)
    (nodeRoom : nodes ≠ 200000) (depthRoom : depth ≠ 32)
    (readKey : next ⟨a + 1, z⟩ = .success firstKey)
    (notClose : firstKey.token.kind ≠ .closeBrace)
    (body : wireMembers fuel (depth + 1) (nodes + 1) [] firstKey = .success (walk, after)) :
    wireValue (fuel + 1) depth nodes (tokenLook ⟨.openBrace, [123], a⟩ z) =
      .success (walk, after) := by
  simp [wireValue, wireToken, tokenLook, Tok.stop, stepMonad, Step.bind, nodeRoom, depthRoom,
    readKey, notClose, body]

private theorem coreObject (fuel depth a : Nat) (z : Bytes) (firstKey close following : Look)
    (entries : List (Bytes × J)) (peak : Nat) (events : List EntryEvent) (depthRoom : depth < 128)
    (readKey : next ⟨a + 1, z⟩ = .success firstKey)
    (body : coreMembers fuel (depth + 1) [] false firstKey =
      .success (entries, peak, events, close, false))
    (isClose : close.token.kind = .closeBrace) (advance : next close.after = .success following) :
    coreValue (fuel + 1) depth (tokenLook ⟨.openBrace, [123], a⟩ z) =
      .success (.obj entries, ⟨depth, peak, events⟩, following) := by
  have within : ¬ depth + 1 > 128 := by omega
  simp [coreValue, tokenLook, Tok.stop, stepMonad, Step.bind, readKey, within, body,
    coreClose, isClose, advance]

-- The prefix uses the same witnesses as the accepted occurrence and
-- decimal theorems. Both passes obtain the opening brace at byte zero.
private theorem savedObjectPrefix {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} (t : Ranges)
    (saved : D (upstream u) v s r) (sound : SoundText u) :
    ∃ op i b, r.readerOp = some op ∧ ByteWitness (upstream u) r s.fields op i ∧
      buildVars u (scalar t) r = some b ∧ varImage (scalar t) r = some b ∧
      buildVars u (specifiedScalar t) r = some b ∧ varImage (specifiedScalar t) r = some b ∧
      0 < b.length ∧ b.length ≤ 65536 ∧
      let pieces := locateFrame t [] (savedFrame op r.tail)
      ((pieces.filterMap LocatedPiece.stringPlacement).map StringPlacement.original =
        usedStrings r) ∧
      pieces.filterMap (fun p => p.piece.name) = savedKeyOrder op r.tail ∧
      FrameOffsets t 0 pieces ∧ (∀ p ∈ pieces, LocatedRead t b p) ∧
      SavedPageNumber t op r.tail b ∧
      b = frameBytes t (savedFrame op r.tail) ∧ CanonicalUtf8 b ∧ b.head? = some 123 ∧
      next (tokenizerStart b) = .success (tokenLook ⟨.openBrace, [123], 0⟩ (b.drop 1)) := by
  obtain ⟨op, i, b, operation, doc, built, scalarImage, builtSpec, image, positive, bound,
    strings, keys, offsets, reads, number⟩ := savedOccurrenceWithPageNumber t saved sound
  obtain ⟨bytes, canonical, starts⟩ := savedObjectStart t b saved operation image
  refine ⟨op, i, b, operation, doc, built, scalarImage, builtSpec, image, positive, bound,
    strings, keys, offsets, reads, number, bytes, canonical, starts, ?_⟩
  cases b with
  | nil => cases starts
  | cons head tail =>
    have brace : head = 123 := Option.some.inj starts
    subst head
    rfl

private theorem parseFinishFromWalks (b : Bytes) (limit : Nat) (first : Look)
    (walk : W) (core : P) (entries : List (Bytes × J))
    (starts : b.head? = some 123) (canonical : CanonicalUtf8 b) (bound : b.length ≤ limit)
    (begin : next ⟨0, b⟩ = .success first)
    (wire : wireValue (b.length + 1) 0 0 first = .success (walk, ⟨b.length, []⟩))
    (parsed : coreValue (b.length + 1) 0 first =
      .success (.obj entries, core, tokenLook ⟨.eof, [], b.length⟩ [] (some .eof))) :
    preflight limit b = .success (walk, ⟨.eof, [], b.length⟩) ∧
    parseCore b = .success (.obj entries, core, ⟨.eof, [], b.length⟩) ∧
    wireObject limit b = .success (.obj entries) := by
  have pf : preflight limit b = .success (walk, ⟨.eof, [], b.length⟩) := by
    rw [wireGuardPass b limit canonical starts bound]
    simp [stepMonad, Step.bind, begin, wire, (nextEnd b.length []).1, tokenLook]
  have start : tokenizerStart b = ⟨0, b⟩ := by
    cases b with
    | nil => cases starts
    | cons head tail =>
      have brace : head = 123 := Option.some.inj starts
      subst head
      rfl
  have suffix : b.drop b.length = [] := by simp
  have pc : parseCore b = .success (.obj entries, core, ⟨.eof, [], b.length⟩) := by
    simp [parseCore, stepMonad, Step.bind, start, begin, parsed, coreAtEnd, tokenLook, suffix]
  exact ⟨pf, pc, by simp [wireObject, stepMonad, Step.bind, pf, pc]⟩

-- The budgets are relative to the incoming counters. A wire value leaves
-- the cursor before the separator and a core value returns that lookahead.
private structure WalkShape where
  need : Nat
  nodes : Nat
  peak : Nat
  events : Nat → List EntryEvent

private def atomShape : WalkShape := ⟨1, 1, 0, fun _ => []⟩

private def singleShape (name : String) (child : WalkShape) : WalkShape :=
  ⟨child.need + 2, child.nodes + 1, child.peak + 1,
    fun depth => namedEvent (depth + 1) name 1 :: child.events (depth + 1)⟩

private def pairShape (name₁ name₂ : String) (one two : WalkShape) : WalkShape :=
  ⟨max (one.need + 2) (two.need + 3), 1 + one.nodes + two.nodes,
    max one.peak two.peak + 1, fun depth =>
      namedEvent (depth + 1) name₁ 1 ::
        (one.events (depth + 1) ++ namedEvent (depth + 1) name₂ 2 :: two.events (depth + 1))⟩

-- Each edge consumes a nonempty token with no skipped bytes. Its endpoint
-- supplies the untouched suffix used for the next edge.
private inductive TokenChain : C → C → List Tok → Prop where
  | done (cursor : C) : TokenChain cursor cursor []
  | step (a : Nat) (raw z : Bytes) (kind : K) (last : C) (tokens : List Tok)
      (width : 0 < raw.length)
      (lexed : next ⟨a, raw ++ z⟩ = .success (tokenLook ⟨kind, raw, a⟩ z))
      (tail : TokenChain ⟨a + raw.length, z⟩ last tokens) :
      TokenChain ⟨a, raw ++ z⟩ last (⟨kind, raw, a⟩ :: tokens)

private theorem appendTokenChains {first mid last : C} {head tail : List Tok}
    (left : TokenChain first mid head) (right : TokenChain mid last tail) :
    TokenChain first last (head ++ tail) := by
  induction left with
  | done => exact right
  | step a raw z kind _ tokens width lexed _ ih =>
    exact .step a raw z kind last (tokens ++ tail) width lexed (ih right)

private def TokenSlice (b : Bytes) (tok : Tok) : Prop :=
  ∃ z, next ⟨tok.start, b.drop tok.start⟩ = .success (tokenLook tok z) ∧
    (b.drop tok.start).take tok.raw.length = tok.raw ∧ b.drop tok.stop = z ∧
    tok.start < tok.stop ∧ tok.stop ≤ b.length

private theorem tokenChainSource {first last : C} {tokens : List Tok}
    (chain : TokenChain first last tokens) (b : Bytes) :
    ∀ p : Bytes, first.offset = p.length → b = p ++ first.rest →
      b = (p ++ (tokens.map Tok.raw).flatten) ++ last.rest ∧
      last.offset = p.length + (tokens.map Tok.raw).flatten.length ∧
      ∀ tok ∈ tokens, TokenSlice b tok := by
  induction chain with
  | done cursor =>
    intro p offset bytes
    simpa using (show b = p ++ cursor.rest ∧ cursor.offset = p.length ∧
      ∀ tok ∈ ([] : List Tok), TokenSlice b tok from ⟨bytes, offset, by simp⟩)
  | step a raw z kind last tokens width lexed tail ih =>
    intro p offset bytes
    change a = p.length at offset
    subst a
    have state : (⟨p.length + raw.length, z⟩ : C).offset = (p ++ raw).length := by
      simp
    have atTail : b = (p ++ raw) ++ z := by
      simpa only [List.append_assoc] using bytes
    obtain ⟨joined, endAt, slices⟩ := ih (p ++ raw) state atTail
    change b = (p ++ (raw ++ (tokens.map Tok.raw).flatten)) ++ last.rest ∧
      last.offset = p.length + (raw ++ (tokens.map Tok.raw).flatten).length ∧
      ∀ tok ∈ (⟨kind, raw, p.length⟩ : Tok) :: tokens, TokenSlice b tok
    refine ⟨by simpa only [List.append_assoc] using joined, ?_, ?_⟩
    · simpa only [List.length_append, Nat.add_assoc] using endAt
    · intro tok mem
      rcases List.mem_cons.mp mem with first | later
      · subst tok
        have atToken : b.drop p.length = raw ++ z := by rw [bytes, dropWrittenPrefix]
        have stopped : b.drop (p.length + raw.length) = z := by
          rw [atTail, ← List.length_append, dropWrittenPrefix]
        have total := congrArg List.length atTail
        simp only [List.length_append] at total
        refine ⟨z, ?_, ?_, stopped, ?_, ?_⟩
        · change next ⟨p.length, b.drop p.length⟩ = _
          rw [atToken]
          exact lexed
        · change (b.drop p.length).take raw.length = raw
          rw [atToken, takeWrittenPrefix]
        · change p.length < p.length + raw.length
          omega
        · change p.length + raw.length ≤ b.length
          omega
      · exact slices tok later

private theorem appendNoLF {x y : Bytes} (left : 10 ∉ x) (right : 10 ∉ y) :
    10 ∉ x ++ y := by
  intro mem
  exact (List.mem_append.mp mem).elim left right

private theorem hexUnitNoLF (n : Nat) : (10 : UInt8) ∉ hexUnit n := by
  have noDigit (d : Nat) (small : d < 16) : hexDigit d ≠ 10 := by
    intro eq
    have value := congrArg UInt8.toNat eq
    change (hexDigit d).toNat = 10 at value
    by_cases low : d < 10
    · have repr : (hexDigit d).toNat = (48 + d) % 256 := by simp [hexDigit, low]
      rw [repr, Nat.mod_eq_of_lt (by omega)] at value
      omega
    · have repr : (hexDigit d).toNat = (87 + d) % 256 := by simp [hexDigit, low]
      rw [repr, Nat.mod_eq_of_lt (by omega)] at value
      omega
  intro mem
  simp only [hexUnit, List.mem_cons, List.not_mem_nil, or_false] at mem
  rcases mem with h | h | h | h | h | h
  · exact (by decide : (10 : UInt8) ≠ 92) h
  · exact (by decide : (10 : UInt8) ≠ 117) h
  all_goals exact noDigit _ (by omega) h.symm

private theorem quotedInteriorNoLF {body out : Bytes} (form : QuotedInterior body out) :
    10 ∉ body := by
  induction form with
  | empty => simp
  | raw _ safe _ ih =>
    apply appendNoLF _ ih
    intro mem
    exact (by decide : ¬ 32 ≤ (10 : UInt8).toNat) (safe 10 mem).1
  | @short e b body out code _ _ _ _ _ ih =>
    have notLF : (10 : UInt8) ≠ e := by
      intro eq
      subst e
      cases code
    simp [notLF, ih]
  | unit _ _ _ ih => exact appendNoLF (hexUnitNoLF _) ih
  | pair _ _ _ ih => exact appendNoLF (hexUnitNoLF _) (appendNoLF (hexUnitNoLF _) ih)

private theorem quotedNoLF (t : Ranges) (x : Bytes) : (10 : UInt8) ∉ quoted t x := by
  apply appendNoLF (by decide : (10 : UInt8) ∉ [34])
  exact appendNoLF (quotedInteriorNoLF (quoteBodyInterior t x.length x)) (by decide)

private theorem decimalNoLF (n : Nat) (positive : 0 < n) : (10 : UInt8) ∉ decimal n := by
  intro mem
  have digits := (decimalLoopValue (n + 1) n (by omega) positive).1
  exact (by decide : ¬ decimalByte 10) (digits 10 mem)

private theorem savedFrameNoLF (t : Ranges) (op : ReadOp) (r : R) (facts : Facts op r) :
    (10 : UInt8) ∉ frameBytes t (savedFrame op r) := by
  have keyNoLF (name : String) (known : name ∈ literalKeyNames) :
      (10 : UInt8) ∉ keyToken name := by
    simp only [literalKeyNames, List.mem_cons, List.not_mem_nil, or_false] at known
    rcases known with h | h | h | h | h | h | h | h | h | h | h <;> subst name <;> decide
  have assemble (pieces : List FramePiece)
      (raw : ∀ bytes, FramePiece.raw bytes ∈ pieces → (10 : UInt8) ∉ bytes)
      (keys : ∀ name ∈ pieces.filterMap FramePiece.name, name ∈ literalKeyNames) :
      (10 : UInt8) ∉ frameBytes t pieces := by
    induction pieces with
    | nil => simp [frameBytes]
    | cons p tail ih =>
      have first : (10 : UInt8) ∉ FramePiece.bytes t p := by
        cases p with
        | raw b => exact raw b (List.mem_cons.mpr (Or.inl rfl))
        | key name =>
          exact appendNoLF (keyNoLF name (keys name (List.mem_cons.mpr (Or.inl rfl)))) (by decide)
        | value x ending =>
          exact appendNoLF (quotedNoLF t x) (by cases ending <;> decide)
      refine appendNoLF first (ih ?_ ?_)
      · intro bytes mem
        exact raw bytes (List.mem_cons.mpr (Or.inr mem))
      · intro name mem
        apply keys name
        cases p
        case key => exact List.mem_cons.mpr (Or.inr mem)
        all_goals exact mem
  apply assemble
  · intro bytes
    have opening : (10 : UInt8) ∉ [123] := by decide
    have closing : (10 : UInt8) ∉ [125] := by decide
    have comma : (10 : UInt8) ∉ [44] := by decide
    -- The raw pieces are either punctuation or the page decimal and its comma.
    let rawNoLF (p : FramePiece) : Prop :=
      match p with
      | .raw b => (10 : UInt8) ∉ b
      | _ => True
    suffices pieces : ∀ p ∈ savedFrame op r, rawNoLF p by
      exact pieces (.raw bytes)
    cases op
    case tasksList =>
      by_cases positive : 0 < r.size
      · have digits : (10 : UInt8) ∉ decimal r.size.toNat := decimalNoLF _ (by omega)
        have followed := appendNoLF digits comma
        by_cases cursor : r.cursor = [] <;>
          simp [savedFrame, pageFrame, listing, positive, cursor, List.forall_mem_cons,
            rawNoLF, opening, closing, comma, digits, followed]
      · by_cases cursor : r.cursor = [] <;>
          simp [savedFrame, pageFrame, listing, positive, cursor, List.forall_mem_cons,
            rawNoLF, opening, closing, comma]
    all_goals simp [savedFrame, listing, List.forall_mem_cons, rawNoLF, opening, closing]
  · intro name mem
    rw [savedFrameKeys] at mem
    exact savedKeyAllowed op r facts name mem

private theorem savedTokenArithmetic (b : Bytes) (bound : b.length ≤ 65536)
    (tok : Tok) (slice : TokenSlice b tok) :
    tok.start + 1 ≤ 65537 ∧ tok.stop + 1 ≤ 65537 ∧
    tok.start + 8 ≤ 65544 ∧ tok.stop + 8 ≤ 65544 ∧
    (∀ malformed : Nat, malformed ≤ tok.raw.length - 2 →
      (tok.raw.length - 2) + 8 + 2 * malformed ≤ 196616) := by
  obtain ⟨_, _, _, _, progress, stop⟩ := slice
  have length : tok.raw.length ≤ b.length := by
    unfold Tok.stop at stop
    omega
  refine ⟨by omega, by omega, by omega, by omega, ?_⟩
  intro malformed count
  omega

private theorem wholeTokenPartition (b : Bytes) (bound : b.length ≤ 65536)
    (tokens : List Tok) (chain : TokenChain ⟨0, b⟩ ⟨b.length, []⟩ tokens) :
    (tokens.map Tok.raw).flatten = b ∧
    ∀ tok ∈ tokens, TokenSlice b tok ∧
      tok.start + 1 ≤ 65537 ∧ tok.stop + 1 ≤ 65537 ∧
      tok.start + 8 ≤ 65544 ∧ tok.stop + 8 ≤ 65544 ∧
      (∀ malformed : Nat, malformed ≤ tok.raw.length - 2 →
        (tok.raw.length - 2) + 8 + 2 * malformed ≤ 196616) := by
  obtain ⟨joined, _, slices⟩ := tokenChainSource chain b [] rfl rfl
  refine ⟨?_, ?_⟩
  · simpa using joined.symm
  · intro tok mem
    exact ⟨slices tok mem, savedTokenArithmetic b bound tok (slices tok mem)⟩

private theorem keyTokenPositive (name : String) (known : name ∈ literalKeyNames) :
    0 < (keyToken name).length := by
  have head := (literalKeyBounds name known).1
  cases eq : keyToken name with
  | nil => simp [eq] at head
  | cons => simp

-- Rows describe semantic actions with a token as their anchor. Core's
-- expect_token fetches the first key before make(Object), and the colon
-- before unquoting a key. Consuming a scalar or a nested close fetches
-- the parent's separator as lookahead. The parent inserts after the
-- value returns, before acting on that separator. A close row combines
-- that object's last insertion and depth restoration before consuming
-- its already fetched close.
private structure WireTransition where
  token : Tok
  nodesBefore : Nat
  nodesAfter : Nat
  depthBefore : Nat
  depthAfter : Nat
  keysBefore : Nat
  keysAfter : Nat

private structure CoreTransition where
  token : Tok
  depthBefore : Nat
  depthAfter : Nat
  entriesBefore : Nat
  entriesAfter : Nat

private def SavedStringToken (tok : Tok) : Prop :=
  ∃ body out, tok.raw = 34 :: (body ++ [34]) ∧ QuotedInterior body out

private theorem savedKeyInterior (name : String) (known : name ∈ literalKeyNames) :
    SavedStringToken ⟨.str, keyToken name, a⟩ := by
  have ascii (bs : Bytes) (safe : bs.all (fun c =>
      decide (c.toNat < 128 ∧ 32 ≤ c.toNat ∧ c ≠ 34 ∧ c ≠ 92)) = true) : QuotedInterior bs bs := by
    induction bs with
    | nil => exact .empty
    | cons c rest ih =>
      simp only [List.all_cons, Bool.and_eq_true, decide_eq_true_eq] at safe
      exact .raw (span := []) (v := c.toNat) (by simp [canonicalHead, safe.1.1])
        (by simpa [RawStringByte] using safe.1.2) (ih safe.2)
  refine ⟨literal name, literal name, ?_, ascii _ ?_⟩
  all_goals
    simp only [literalKeyNames, List.mem_cons, List.not_mem_nil, or_false] at known
    rcases known with h | h | h | h | h | h | h | h | h | h | h <;> subst name
  all_goals first | rfl | decide

private inductive SavedTransitions : WalkShape → Type where
  | atom (tok : Tok) (string : tok.kind = .str → SavedStringToken tok) :
      SavedTransitions atomShape
  | single (name : String) (known : name ∈ literalKeyNames) (openAt closeAt : Nat)
      {child : WalkShape} (value : SavedTransitions child) :
      SavedTransitions (singleShape name child)
  | pair (name₁ name₂ : String) (known₁ : name₁ ∈ literalKeyNames)
      (known₂ : name₂ ∈ literalKeyNames) (openAt commaAt closeAt : Nat)
      {one two : WalkShape} (left : SavedTransitions one) (right : SavedTransitions two) :
      SavedTransitions (pairShape name₁ name₂ one two)

private def opening (atByte : Nat) : Tok := ⟨.openBrace, [123], atByte⟩
private def closing (atByte : Nat) : Tok := ⟨.closeBrace, [125], atByte⟩
private def commaAt (atByte : Nat) : Tok := ⟨.comma, [44], atByte⟩
private def memberKey (name : String) (previous : Tok) : Tok :=
  ⟨.str, keyToken name, previous.stop⟩
private def memberColon (name : String) (previous : Tok) : Tok :=
  ⟨.colon, [58], (memberKey name previous).stop⟩

private def SavedTransitions.tokens : {shape : WalkShape} → SavedTransitions shape → List Tok
  | _, .atom tok _ => [tok]
  | _, .single name _ start stop value =>
    [opening start, memberKey name (opening start), memberColon name (opening start)] ++
      value.tokens ++ [closing stop]
  | _, .pair n₁ n₂ _ _ start mid stop left right =>
    [opening start, memberKey n₁ (opening start), memberColon n₁ (opening start)] ++
      left.tokens ++ [commaAt mid, memberKey n₂ (commaAt mid), memberColon n₂ (commaAt mid)] ++
      right.tokens ++ [closing stop]

private def SavedTransitions.wire : {shape : WalkShape} → SavedTransitions shape →
    Nat → Nat → List WireTransition
  | _, .atom tok _, depth, nodes => [⟨tok, nodes, nodes + 1, depth, depth, 0, 0⟩]
  | _, @SavedTransitions.single name _ start stop child value, depth, nodes =>
    let level := depth + 1
    let root := opening start
    let total := nodes + 1 + child.nodes
    [⟨root, nodes, nodes + 1, depth, level, 0, 0⟩,
     ⟨memberKey name root, nodes + 1, nodes + 1, level, level, 0, 1⟩,
     ⟨memberColon name root, nodes + 1, nodes + 1, level, level, 1, 1⟩] ++
      value.wire level (nodes + 1) ++ [⟨closing stop, total, total, level, depth, 1, 1⟩]
  | _, @SavedTransitions.pair n₁ n₂ _ _ start mid stop one two left right, depth, nodes =>
    let level := depth + 1
    let root := opening start
    let sep := commaAt mid
    let afterLeft := nodes + 1 + one.nodes
    let total := afterLeft + two.nodes
    [⟨root, nodes, nodes + 1, depth, level, 0, 0⟩,
     ⟨memberKey n₁ root, nodes + 1, nodes + 1, level, level, 0, 1⟩,
     ⟨memberColon n₁ root, nodes + 1, nodes + 1, level, level, 1, 1⟩] ++
      left.wire level (nodes + 1) ++
      [⟨sep, afterLeft, afterLeft, level, level, 1, 1⟩,
       ⟨memberKey n₂ sep, afterLeft, afterLeft, level, level, 1, 2⟩,
       ⟨memberColon n₂ sep, afterLeft, afterLeft, level, level, 2, 2⟩] ++
      right.wire level afterLeft ++ [⟨closing stop, total, total, level, depth, 2, 2⟩]

private def SavedTransitions.core : {shape : WalkShape} → SavedTransitions shape →
    Nat → List CoreTransition
  | _, .atom tok _, depth => [⟨tok, depth, depth, 0, 0⟩]
  | _, .single name _ start stop value, depth =>
    let level := depth + 1
    let root := opening start
    [⟨root, depth, level, 0, 0⟩, ⟨memberKey name root, level, level, 0, 0⟩,
     ⟨memberColon name root, level, level, 0, 0⟩] ++ value.core level ++
      [⟨closing stop, level, depth, 0, 1⟩]
  | _, .pair n₁ n₂ _ _ start mid stop left right, depth =>
    let level := depth + 1
    let root := opening start
    let sep := commaAt mid
    [⟨root, depth, level, 0, 0⟩, ⟨memberKey n₁ root, level, level, 0, 0⟩,
     ⟨memberColon n₁ root, level, level, 0, 0⟩] ++ left.core level ++
      [⟨sep, level, level, 0, 1⟩, ⟨memberKey n₂ sep, level, level, 1, 1⟩,
       ⟨memberColon n₂ sep, level, level, 1, 1⟩] ++ right.core level ++
      [⟨closing stop, level, depth, 1, 2⟩]

private theorem wireTransitionTokens {shape : WalkShape} (trace : SavedTransitions shape)
    (depth nodes : Nat) : (trace.wire depth nodes).map WireTransition.token = trace.tokens := by
  induction trace generalizing depth nodes with
  | atom => rfl
  | single _ _ _ _ _ ih =>
    simp only [SavedTransitions.wire, SavedTransitions.tokens, List.map_append, List.map_cons,
      List.map_nil, ih]
  | pair _ _ _ _ _ _ _ _ _ left right =>
    simp only [SavedTransitions.wire, SavedTransitions.tokens, List.map_append, List.map_cons,
      List.map_nil, left, right]

private theorem coreTransitionTokens {shape : WalkShape} (trace : SavedTransitions shape)
    (depth : Nat) : (trace.core depth).map CoreTransition.token = trace.tokens := by
  induction trace generalizing depth with
  | atom => rfl
  | single _ _ _ _ _ ih =>
    simp only [SavedTransitions.core, SavedTransitions.tokens, List.map_append, List.map_cons,
      List.map_nil, ih]
  | pair _ _ _ _ _ _ _ _ _ left right =>
    simp only [SavedTransitions.core, SavedTransitions.tokens, List.map_append, List.map_cons,
      List.map_nil, left, right]

private def WireTransition.bounded (row : WireTransition) (nodes depth : Nat) : Prop :=
  row.nodesBefore ≤ row.nodesAfter ∧ row.nodesAfter ≤ row.nodesBefore + 1 ∧
  row.nodesAfter ≤ nodes ∧ row.depthBefore ≤ depth ∧ row.depthAfter ≤ depth ∧
  row.keysBefore ≤ row.keysAfter ∧ row.keysAfter ≤ row.keysBefore + 1 ∧ row.keysAfter ≤ 2

private def CoreTransition.bounded (row : CoreTransition) (depth : Nat) : Prop :=
  row.depthBefore ≤ depth ∧ row.depthAfter ≤ depth ∧
  row.entriesBefore ≤ row.entriesAfter ∧ row.entriesAfter ≤ row.entriesBefore + 1 ∧
  row.entriesAfter ≤ 2

private theorem WireTransition.weaken {row : WireTransition} {n d n' d' : Nat}
    (h : row.bounded n d) (nodes : n ≤ n') (depth : d ≤ d') : row.bounded n' d' :=
  ⟨h.1, h.2.1, Nat.le_trans h.2.2.1 nodes, Nat.le_trans h.2.2.2.1 depth,
    Nat.le_trans h.2.2.2.2.1 depth, h.2.2.2.2.2⟩

private theorem CoreTransition.weaken {row : CoreTransition} {d d' : Nat}
    (h : row.bounded d) (depth : d ≤ d') : row.bounded d' :=
  ⟨Nat.le_trans h.1 depth, Nat.le_trans h.2.1 depth, h.2.2⟩

private theorem wireTransitionBounds {shape : WalkShape} (trace : SavedTransitions shape)
    (depth nodes : Nat) :
    ∀ row ∈ trace.wire depth nodes, row.bounded (nodes + shape.nodes) (depth + shape.peak) := by
  induction trace generalizing depth nodes with
  | atom tok _ =>
    intro row mem
    change row ∈ [_] at mem
    have eq := List.mem_singleton.mp mem
    subst row
    simp [SavedTransitions.wire, WireTransition.bounded, atomShape] <;> omega
  | @single name known start stop child value ih =>
    intro row mem
    simp only [SavedTransitions.wire, List.mem_append, List.mem_cons, List.not_mem_nil,
      or_false, or_assoc] at mem
    rcases mem with h | h | h | h | h
    · subst row; simp [WireTransition.bounded, singleShape] <;> omega
    · subst row; simp [WireTransition.bounded, singleShape] <;> omega
    · subst row; simp [WireTransition.bounded, singleShape] <;> omega
    · exact (ih (depth + 1) (nodes + 1) row h).weaken
        (by simp only [singleShape]; omega) (by simp only [singleShape]; omega)
    · subst row; simp [WireTransition.bounded, singleShape] <;> omega
  | @pair n₁ n₂ k₁ k₂ start mid stop one two left right ih₁ ih₂ =>
    intro row mem
    have d₁ := Nat.le_max_left one.peak two.peak
    have d₂ := Nat.le_max_right one.peak two.peak
    simp only [SavedTransitions.wire, List.mem_append, List.mem_cons, List.not_mem_nil,
      or_false, or_assoc] at mem
    rcases mem with h | h | h | h | h | h | h | h | h
    · subst row; simp [WireTransition.bounded, pairShape] <;> omega
    · subst row; simp [WireTransition.bounded, pairShape] <;> omega
    · subst row; simp [WireTransition.bounded, pairShape] <;> omega
    · exact (ih₁ (depth + 1) (nodes + 1) row h).weaken
        (by simp only [pairShape]; omega) (by simp only [pairShape]; omega)
    · subst row; simp [WireTransition.bounded, pairShape] <;> omega
    · subst row; simp [WireTransition.bounded, pairShape] <;> omega
    · subst row; simp [WireTransition.bounded, pairShape] <;> omega
    · exact (ih₂ (depth + 1) (nodes + 1 + one.nodes) row h).weaken
        (by simp only [pairShape]; omega) (by simp only [pairShape]; omega)
    · subst row; simp [WireTransition.bounded, pairShape] <;> omega

private theorem coreTransitionBounds {shape : WalkShape} (trace : SavedTransitions shape)
    (depth : Nat) : ∀ row ∈ trace.core depth, row.bounded (depth + shape.peak) := by
  induction trace generalizing depth with
  | atom tok _ =>
    intro row mem
    change row ∈ [_] at mem
    have eq := List.mem_singleton.mp mem
    subst row
    simp [SavedTransitions.core, CoreTransition.bounded, atomShape] <;> omega
  | @single name known start stop child value ih =>
    intro row mem
    simp only [SavedTransitions.core, List.mem_append, List.mem_cons, List.not_mem_nil,
      or_false, or_assoc] at mem
    rcases mem with h | h | h | h | h
    · subst row; simp [CoreTransition.bounded, singleShape] <;> omega
    · subst row; simp [CoreTransition.bounded, singleShape] <;> omega
    · subst row; simp [CoreTransition.bounded, singleShape] <;> omega
    · exact (ih (depth + 1) row h).weaken (by simp only [singleShape]; omega)
    · subst row; simp [CoreTransition.bounded, singleShape] <;> omega
  | @pair n₁ n₂ k₁ k₂ start mid stop one two left right ih₁ ih₂ =>
    intro row mem
    have d₁ := Nat.le_max_left one.peak two.peak
    have d₂ := Nat.le_max_right one.peak two.peak
    simp only [SavedTransitions.core, List.mem_append, List.mem_cons, List.not_mem_nil,
      or_false, or_assoc] at mem
    rcases mem with h | h | h | h | h | h | h | h | h
    · subst row; simp [CoreTransition.bounded, pairShape] <;> omega
    · subst row; simp [CoreTransition.bounded, pairShape] <;> omega
    · subst row; simp [CoreTransition.bounded, pairShape] <;> omega
    · exact (ih₁ (depth + 1) row h).weaken (by simp only [pairShape]; omega)
    · subst row; simp [CoreTransition.bounded, pairShape] <;> omega
    · subst row; simp [CoreTransition.bounded, pairShape] <;> omega
    · subst row; simp [CoreTransition.bounded, pairShape] <;> omega
    · exact (ih₂ (depth + 1) row h).weaken (by simp only [pairShape]; omega)
    · subst row; simp [CoreTransition.bounded, pairShape] <;> omega

private theorem transitionStringInterior {shape : WalkShape} (trace : SavedTransitions shape) :
    ∀ tok ∈ trace.tokens, tok.kind = .str → SavedStringToken tok := by
  induction trace with
  | atom tok string =>
    intro row mem
    change row ∈ [tok] at mem
    have eq := List.mem_singleton.mp mem
    subst row
    exact string
  | single name known start stop value ih =>
    intro tok mem str
    simp only [SavedTransitions.tokens, List.mem_append, List.mem_cons, List.not_mem_nil,
      or_false, or_assoc] at mem
    rcases mem with h | h | h | h | h
    · subst tok; cases str
    · subst tok; exact savedKeyInterior name known
    · subst tok; cases str
    · exact ih _ h str
    · subst tok; cases str
  | pair n₁ n₂ k₁ k₂ start mid stop left right ih₁ ih₂ =>
    intro tok mem str
    simp only [SavedTransitions.tokens, List.mem_append, List.mem_cons, List.not_mem_nil,
      or_false, or_assoc] at mem
    rcases mem with h | h | h | h | h | h | h | h | h
    · subst tok; cases str
    · subst tok; exact savedKeyInterior n₁ k₁
    · subst tok; cases str
    · exact ih₁ _ h str
    · subst tok; cases str
    · subst tok; exact savedKeyInterior n₂ k₂
    · subst tok; cases str
    · exact ih₂ _ h str
    · subst tok; cases str

private structure WalkSpan (raw : Bytes) (value : J) (shape : WalkShape) : Prop where
  positive : 0 < shape.nodes
  fuelBound : shape.need ≤ raw.length
  partition : ∀ (a : Nat) (z : Bytes), PageNumberEnd z →
    ∃ trace : SavedTransitions shape,
      TokenChain ⟨a, raw ++ z⟩ ⟨a + raw.length, z⟩ trace.tokens
  runs : ∀ (fuel depth nodes a : Nat) (z : Bytes),
    shape.need ≤ fuel → depth + shape.peak ≤ 32 → nodes + shape.nodes ≤ 200000 →
    PageNumberEnd z →
    ∃ first, next ⟨a, raw ++ z⟩ = .success first ∧
      wireValue fuel depth nodes first =
        .success (⟨nodes + shape.nodes, depth + shape.peak, shape.events depth⟩,
          ⟨a + raw.length, z⟩) ∧
      ∀ following, next ⟨a + raw.length, z⟩ = .success following →
        coreValue fuel depth first =
          .success (value, ⟨depth, depth + shape.peak, shape.events depth⟩, following)

private theorem savedStringWalk {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} (t : Ranges)
    (saved : D (upstream u) v s r) (sound : SoundText u)
    (x : Bytes) (used : x ∈ usedStrings r) : WalkSpan (quoted t x) (.str x) atomShape := by
  refine ⟨by decide, ?_, ?_, ?_⟩
  · simp only [atomShape, quoted, List.length_append, List.length_cons, List.length_nil]
    omega
  · intro a z _
    have width : 0 < (quoted t x).length := by
      simp only [quoted, List.length_append, List.length_cons, List.length_nil]
      omega
    let tok : Tok := ⟨.str, quoted t x, a⟩
    have string : SavedStringToken tok :=
      ⟨_, _, rfl, quoteBodyInterior t x.length x⟩
    exact ⟨.atom tok (fun _ => string),
      .step a _ z .str _ [] width (nextSavedQuote t saved sound x used z a).1 (.done _)⟩
  · intro fuel depth nodes a z enough _ budget _
    cases fuel with
    | zero => simp [atomShape] at enough
    | succ k =>
      obtain ⟨read, wire, core⟩ := nextSavedQuote t saved sound x used z a
      have room : nodes ≠ 200000 := by
        change nodes + 1 ≤ 200000 at budget
        omega
      refine ⟨_, read, ?_, ?_⟩
      · simp [atomShape, wireValue, wireToken, tokenLook, Tok.stop, stepMonad, Step.bind, room, wire]
      · intro following advance
        exact (stringPasses k depth nodes a _ x z following room wire core advance).2

private theorem savedIntegerWalk (n : Int) (lo : 1 ≤ n) (hi : n ≤ 1000) :
    WalkSpan (decimal n.toNat) (.integer n) atomShape := by
  refine ⟨by decide, (pageNumberAtEnd n lo hi 0).2.1, ?_, ?_⟩
  · intro a z ending
    have width := (pageNumberAtEnd n lo hi 0).2.1
    exact ⟨.atom ⟨.integer, decimal n.toNat, a⟩ (by intro h; cases h),
      .step a _ z .integer _ [] width (nextPageDecimal n lo hi a z ending).1 (.done _)⟩
  · intro fuel depth nodes a z enough _ budget ending
    cases fuel with
    | zero => simp [atomShape] at enough
    | succ k =>
      obtain ⟨read, wire, core⟩ := nextPageDecimal n lo hi a z ending
      have room : nodes ≠ 200000 := by
        change nodes + 1 ≤ 200000 at budget
        omega
      refine ⟨_, read, ?_, ?_⟩
      · simp [atomShape, wireValue, wireToken, tokenLook, Tok.stop, stepMonad, Step.bind, room, wire]
      · intro following advance
        exact (integerPasses k depth nodes a _ z n following room wire core advance).2

private def memberBytes (name : String) (raw : Bytes) : Bytes :=
  keyToken name ++ 58 :: raw

private def memberValueStart (a : Nat) (name : String) : Nat :=
  a + (keyToken name).length + 1

private theorem prependMemberTokens (a : Nat) (name : String) (known : name ∈ literalKeyNames)
    {raw : Bytes} {last : C} {tokens : List Tok}
    (tail : TokenChain ⟨memberValueStart a name, raw⟩ last tokens) :
    TokenChain ⟨a, memberBytes name raw⟩ last
      (⟨.str, keyToken name, a⟩ :: ⟨.colon, [58], a + (keyToken name).length⟩ :: tokens) := by
  have key := (nextLiteralKey name known a raw).1
  have colon := (nextBracesAndSeparators (a + (keyToken name).length) raw).2.2.1
  exact .step a _ _ .str last _ (keyTokenPositive name known) key
    (.step _ [58] raw .colon last _ (by decide) colon tail)

private theorem memberPrefix (a : Nat) (name : String) (known : name ∈ literalKeyNames)
    (z : Bytes) (keys : List Bytes) (room : keys.length ≠ 128) (fresh : literal name ∉ keys) :
    let colon := tokenLook ⟨.colon, [58], a + (keyToken name).length⟩ z
    let key := tokenLook ⟨.str, keyToken name, a⟩ (58 :: z)
    next ⟨a, memberBytes name z⟩ = .success key ∧
    wireKey key keys = .success (literal name) ∧
    coreRead key.token.raw = some (literal name) ∧
    next key.after = .success colon ∧
    colon.after = ⟨memberValueStart a name, z⟩ := by
  obtain ⟨read, wire, core⟩ := nextLiteralKey name known a z
  have bounds := literalKeyBounds name known
  have width : (keyToken name).length ≤ 512 := by have small := bounds.2.1; omega
  exact ⟨read, wireKeyAccepted a _ _ _ keys wire width room core bounds.2.2.2 fresh, core, (nextBracesAndSeparators _ z).2.2.1, rfl⟩

private def singletonBytes (name : String) (raw : Bytes) : Bytes :=
  123 :: (memberBytes name raw ++ [125])

private def pairBytes (name₁ name₂ : String) (raw₁ raw₂ : Bytes) : Bytes :=
  123 :: (memberBytes name₁ raw₁ ++ 44 :: (memberBytes name₂ raw₂ ++ [125]))

private theorem singleWalk (name : String) (known : name ∈ literalKeyNames)
    {raw : Bytes} {value : J} {child : WalkShape} (read : WalkSpan raw value child) :
    WalkSpan (singletonBytes name raw) (.obj [(literal name, value)]) (singleShape name child) := by
  have positive := read.positive
  have fuelBound := read.fuelBound
  refine ⟨by simp [singleShape], ?_, ?_, ?_⟩
  · simp only [singleShape, singletonBytes, memberBytes, List.length_append,
      List.length_cons, List.length_nil]
    omega
  · intro a z _
    let start := memberValueStart (a + 1) name
    let stop := start + raw.length
    obtain ⟨valueTokens, valueChain⟩ :=
      read.partition start (125 :: z) (Or.inr ⟨125, z, Or.inr rfl, rfl⟩)
    have closed : TokenChain ⟨stop, 125 :: z⟩ ⟨stop + 1, z⟩
        [⟨.closeBrace, [125], stop⟩] :=
      .step stop [125] z .closeBrace _ [] (by decide)
        (nextBracesAndSeparators stop z).2.1 (.done _)
    have members := prependMemberTokens (a + 1) name known (appendTokenChains valueChain closed)
    have opened : TokenChain ⟨a, 123 :: memberBytes name (raw ++ 125 :: z)⟩
        ⟨stop + 1, z⟩ (SavedTransitions.single name known a stop valueTokens).tokens :=
      .step a [123] _ .openBrace _ _ (by decide) (nextBracesAndSeparators a _).1 members
    have endAt : a + (singletonBytes name raw).length = stop + 1 := by
      simp only [singletonBytes, memberBytes, stop, start, memberValueStart,
        List.length_append, List.length_cons, List.length_nil]
      omega
    exact ⟨.single name known a stop valueTokens, by simpa only [endAt, singletonBytes, memberBytes, List.cons_append,
      List.append_assoc, List.nil_append] using opened⟩
  · intro fuel depth nodes a z enough depths budget _
    change child.need + 2 ≤ fuel at enough
    change depth + (child.peak + 1) ≤ 32 at depths
    change nodes + (child.nodes + 1) ≤ 200000 at budget
    cases fuel with
    | zero => omega
    | succ fuel =>
      cases fuel with
      | zero => omega
      | succ k =>
        let endBytes : Bytes := 125 :: z
        let rest := raw ++ endBytes
        let start := memberValueStart (a + 1) name
        let stop := start + raw.length
        let close := tokenLook ⟨.closeBrace, [125], stop⟩ z
        let first := tokenLook ⟨.openBrace, [123], a⟩ (memberBytes name rest)
        obtain ⟨readKey, keyWire, keyCore, readColon, colonAfter⟩ :=
          memberPrefix (a + 1) name known rest [] (by decide) (by simp)
        obtain ⟨valueLook, readValue, wireValueRun, coreValueRun⟩ :=
          read.runs k (depth + 1) (nodes + 1) start endBytes
            (by omega) (by omega) (by omega) (Or.inr ⟨125, z, Or.inr rfl, rfl⟩)
        have readClose : next ⟨stop, endBytes⟩ = .success close :=
          (nextBracesAndSeparators stop z).2.1
        have readFirst : next ⟨a, singletonBytes name raw ++ z⟩ = .success first := by
          simpa only [singletonBytes, memberBytes, List.cons_append, List.append_assoc,
            List.nil_append, first, rest, endBytes] using
              (nextBracesAndSeparators a (memberBytes name rest)).1
        have endAt : a + (singletonBytes name raw).length = stop + 1 := by
          simp only [singletonBytes, memberBytes, stop, start, memberValueStart,
            List.length_append, List.length_cons, List.length_nil]
          omega
        refine ⟨first, readFirst, ?_, ?_⟩
        · have body := wireLastMember k (depth + 1) (nodes + 1) [] _ _ valueLook close _
            _ _ keyWire readColon rfl (by rw [colonAfter]; exact readValue) wireValueRun readClose rfl
          have result := wireNonemptyObject (k + 1) depth nodes a (memberBytes name rest)
            _ _ _ (by omega) (by omega) readKey (show K.str ≠ K.closeBrace by decide) body
          rw [endAt]
          simpa [first, singleShape, namedEvent, tokenLook, Tok.stop, close,
            Nat.add_assoc, Nat.add_comm, Nat.add_left_comm] using result
        · intro following advance
          have afterClose : next close.after = .success following := by
            rw [endAt] at advance
            exact advance
          have body := coreLastMember k (depth + 1) [] false _ _ valueLook close _ _ _
            rfl keyCore readColon rfl (by rw [colonAfter]; exact readValue) (coreValueRun close readClose)
            rfl (by simp)
          have result := coreObject (k + 1) depth a (memberBytes name rest) _ close following
            _ _ _ (by omega) readKey body rfl afterClose
          simpa [first, singleShape, namedEvent, Nat.add_assoc, Nat.add_comm, Nat.add_left_comm]
            using result

private theorem pairWalk (name₁ name₂ : String)
    (known₁ : name₁ ∈ literalKeyNames) (known₂ : name₂ ∈ literalKeyNames)
    (distinct : literal name₂ ≠ literal name₁)
    {raw₁ raw₂ : Bytes} {j₁ j₂ : J} {one two : WalkShape}
    (left : WalkSpan raw₁ j₁ one) (right : WalkSpan raw₂ j₂ two) :
    WalkSpan (pairBytes name₁ name₂ raw₁ raw₂)
      (.obj [(literal name₁, j₁), (literal name₂, j₂)]) (pairShape name₁ name₂ one two) := by
  have leftPositive := left.positive
  have rightPositive := right.positive
  have leftFuel := left.fuelBound
  have rightFuel := right.fuelBound
  refine ⟨by simp only [pairShape]; omega, ?_, ?_, ?_⟩
  · change max (one.need + 2) (two.need + 3) ≤ _
    simp only [pairBytes, memberBytes, List.length_append, List.length_cons, List.length_nil,
      Nat.max_def]
    split <;> omega
  · intro a z _
    let tail := memberBytes name₂ (raw₂ ++ 125 :: z)
    let head := memberBytes name₁ (raw₁ ++ 44 :: tail)
    let start₁ := memberValueStart (a + 1) name₁
    let stop₁ := start₁ + raw₁.length
    let start₂ := memberValueStart (stop₁ + 1) name₂
    let stop₂ := start₂ + raw₂.length
    obtain ⟨leftTrace, value₁⟩ := left.partition start₁ (44 :: tail) (Or.inr ⟨44, tail, Or.inl rfl, rfl⟩)
    obtain ⟨rightTrace, value₂⟩ := right.partition start₂ (125 :: z) (Or.inr ⟨125, z, Or.inr rfl, rfl⟩)
    have closed : TokenChain ⟨stop₂, 125 :: z⟩ ⟨stop₂ + 1, z⟩
        [⟨.closeBrace, [125], stop₂⟩] :=
      .step stop₂ [125] z .closeBrace _ [] (by decide)
        (nextBracesAndSeparators stop₂ z).2.1 (.done _)
    have lastMember :=
      prependMemberTokens (stop₁ + 1) name₂ known₂ (appendTokenChains value₂ closed)
    have comma : TokenChain ⟨stop₁, 44 :: tail⟩ ⟨stop₂ + 1, z⟩
        (⟨.comma, [44], stop₁⟩ :: _) :=
      .step stop₁ [44] tail .comma _ _ (by decide)
        (nextBracesAndSeparators stop₁ tail).2.2.2 lastMember
    have members := prependMemberTokens (a + 1) name₁ known₁ (appendTokenChains value₁ comma)
    have opened : TokenChain ⟨a, 123 :: head⟩ ⟨stop₂ + 1, z⟩
        (SavedTransitions.pair name₁ name₂ known₁ known₂ a stop₁ stop₂ leftTrace rightTrace).tokens := by
      have source := TokenChain.step a [123] head .openBrace _ _ (by decide)
        (nextBracesAndSeparators a head).1 members
      simpa only [SavedTransitions.tokens, opening, closing, commaAt, memberKey, memberColon,
        Tok.stop, List.length_cons, List.length_nil, List.cons_append, List.nil_append,
        List.append_assoc] using source
    have endAt : a + (pairBytes name₁ name₂ raw₁ raw₂).length = stop₂ + 1 := by
      simp only [pairBytes, memberBytes, stop₂, stop₁, start₂, start₁, memberValueStart,
        List.length_append, List.length_cons, List.length_nil]
      omega
    exact ⟨.pair name₁ name₂ known₁ known₂ a stop₁ stop₂ leftTrace rightTrace,
      by simpa only [endAt, head, tail, pairBytes, memberBytes, List.cons_append,
      List.append_assoc, List.nil_append] using opened⟩
  · intro fuel depth nodes a z enough depths budget _
    change max (one.need + 2) (two.need + 3) ≤ fuel at enough
    change depth + (max one.peak two.peak + 1) ≤ 32 at depths
    change nodes + (1 + one.nodes + two.nodes) ≤ 200000 at budget
    have f₁ : one.need + 2 ≤ fuel := Nat.le_trans (Nat.le_max_left _ _) enough
    have f₂ : two.need + 3 ≤ fuel := Nat.le_trans (Nat.le_max_right _ _) enough
    have d₁ : one.peak ≤ max one.peak two.peak := Nat.le_max_left _ _
    have d₂ : two.peak ≤ max one.peak two.peak := Nat.le_max_right _ _
    cases fuel with
    | zero => omega
    | succ fuel =>
      cases fuel with
      | zero => omega
      | succ fuel =>
        cases fuel with
        | zero => omega
        | succ k =>
          let endBytes : Bytes := 125 :: z
          let rest₂ := raw₂ ++ endBytes
          let tail := memberBytes name₂ rest₂
          let midBytes : Bytes := 44 :: tail
          let rest₁ := raw₁ ++ midBytes
          let head := memberBytes name₁ rest₁
          let start₁ := memberValueStart (a + 1) name₁
          let stop₁ := start₁ + raw₁.length
          let start₂ := memberValueStart (stop₁ + 1) name₂
          let stop₂ := start₂ + raw₂.length
          let comma := tokenLook ⟨.comma, [44], stop₁⟩ tail
          let close := tokenLook ⟨.closeBrace, [125], stop₂⟩ z
          let first := tokenLook ⟨.openBrace, [123], a⟩ head
          obtain ⟨headKey, headWire, headCore, headColon, headAfter⟩ :=
            memberPrefix (a + 1) name₁ known₁ rest₁ [] (by decide) (by simp)
          obtain ⟨tailKey, tailWire, tailCore, tailColon, tailAfter⟩ :=
            memberPrefix (stop₁ + 1) name₂ known₂ rest₂ [literal name₁]
              (by decide) (by simpa using distinct)
          obtain ⟨firstValue, readFirstValue, leftWire, leftCore⟩ :=
            left.runs (k + 1) (depth + 1) (nodes + 1) start₁ midBytes
              (by omega) (by omega) (by omega) (Or.inr ⟨44, tail, Or.inl rfl, rfl⟩)
          obtain ⟨secondValue, readSecondValue, rightWire, rightCore⟩ :=
            right.runs k (depth + 1) (nodes + 1 + one.nodes) start₂ endBytes
              (by omega) (by omega) (by omega) (Or.inr ⟨125, z, Or.inr rfl, rfl⟩)
          have readComma : next ⟨stop₁, midBytes⟩ = .success comma :=
            (nextBracesAndSeparators stop₁ tail).2.2.2
          have readClose : next ⟨stop₂, endBytes⟩ = .success close :=
            (nextBracesAndSeparators stop₂ z).2.1
          have readFirst : next ⟨a, pairBytes name₁ name₂ raw₁ raw₂ ++ z⟩ = .success first := by
            simpa only [pairBytes, memberBytes, List.cons_append, List.append_assoc,
              List.nil_append, first, head, rest₁, midBytes, tail, rest₂, endBytes] using
                (nextBracesAndSeparators a head).1
          have endAt : a + (pairBytes name₁ name₂ raw₁ raw₂).length = stop₂ + 1 := by
            simp only [pairBytes, memberBytes, stop₂, stop₁, start₂, start₁, memberValueStart,
              List.length_append, List.length_cons, List.length_nil]
            omega
          have peakEq : max (depth + 1 + one.peak) (depth + 1 + two.peak) =
              depth + (max one.peak two.peak + 1) := by
            by_cases order : one.peak ≤ two.peak
            · rw [Nat.max_eq_right (show depth + 1 + one.peak ≤ depth + 1 + two.peak by omega),
                Nat.max_eq_right order]
              omega
            · rw [Nat.max_eq_left (show depth + 1 + two.peak ≤ depth + 1 + one.peak by omega),
                Nat.max_eq_left (show two.peak ≤ one.peak by omega)]
              omega
          refine ⟨first, readFirst, ?_, ?_⟩
          · have last := wireLastMember k (depth + 1) (nodes + 1 + one.nodes)
              [literal name₁] _ _ secondValue close _ _ _ tailWire tailColon rfl
              (by rw [tailAfter]; exact readSecondValue) rightWire readClose rfl
            have body := wireMoreMembers (k + 1) (depth + 1) (nodes + 1) [] _ _
              firstValue comma _ _ _ _ _ _ headWire headColon rfl
              (by rw [headAfter]; exact readFirstValue) leftWire readComma rfl tailKey last
            have result := wireNonemptyObject (k + 2) depth nodes a head _ _ _
              (by omega) (by omega) headKey (show K.str ≠ K.closeBrace by decide) body
            rw [endAt]
            rw [peakEq] at result
            simpa [first, pairShape, namedEvent, tokenLook, Tok.stop, close,
              Nat.add_assoc, Nat.add_comm, Nat.add_left_comm] using result
          · intro following advance
            have afterClose : next close.after = .success following := by
              rw [endAt] at advance
              exact advance
            have fresh : literal name₂ ∉ ([(literal name₁, j₁)] : List (Bytes × J)).map Prod.fst :=
              by simpa using distinct
            have last := coreLastMember k (depth + 1) [(literal name₁, j₁)] true
              _ _ secondValue close _ _ _ rfl tailCore tailColon rfl
              (by rw [tailAfter]; exact readSecondValue) (rightCore close readClose) rfl fresh
            have body := coreMoreMembers (k + 1) (depth + 1) [] _ false false _ _
              firstValue comma _ close _ _ _ _ _ rfl headCore headColon rfl
              (by rw [headAfter]; exact readFirstValue) (leftCore comma readComma) rfl
              (by simp) tailKey last
            have result := coreObject (k + 2) depth a head _ close following _ _ _
              (by omega) headKey body rfl afterClose
            rw [peakEq] at result
            simpa [first, pairShape, namedEvent] using result

private def savedTotals (op : ReadOp) (r : R) : Nat × Nat :=
  if listing op then
    if op = .tasksList then
      if 0 < r.size then
        if r.cursor = [] then (5, 2) else (6, 2)
      else if r.cursor = [] then (3, 2) else (5, 2)
    else (3, 2)
  else if op = .attachmentsDownload then (3, 1) else (2, 1)

private structure SavedLayout (t : Ranges) (op : ReadOp) (r : Request R)
    (entries : List (Bytes × J)) (shape : WalkShape) : Prop where
  span : WalkSpan (frameBytes t (savedFrame op r.tail)) (.obj entries) shape
  tree : J.obj entries = expected op r.tail
  totals : (shape.nodes, shape.peak) = savedTotals op r.tail
  headroom : shape.nodes ≤ 6 ∧ shape.peak ≤ 2
  measure : measureTree 3 0 (.obj entries) =
    some (⟨shape.nodes, shape.peak, shape.events 0⟩, usedStrings r)
  keys : (shape.events 0).map EntryEvent.key = (savedKeyOrder op r.tail).map literal

private theorem savedLayouts {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} (t : Ranges) (op : ReadOp)
    (saved : D (upstream u) v s r) (sound : SoundText u) (facts : Facts op r.tail) :
    ∃ entries shape, SavedLayout t op r entries shape := by
  have idUsed : r.tail.id ∈ usedStrings r := by simp [usedStrings]
  have id := savedStringWalk t saved sound r.tail.id idUsed
  have getWalk := singleWalk "id" (by decide) id
  by_cases listOp : listing op = true
  · obtain ⟨name, scope, scopeExpected⟩ := expectedScopeReachable op r.tail facts listOp
    have nameKnown : name ∈ literalKeyNames := by
      apply savedKeyAllowed op r.tail facts
      simp [savedKeyOrder, listOp, scope]
    have scopeWalk := singleWalk name nameKnown id
    have noDest := noDestination facts (show op ≠ .attachmentsDownload by
      intro h
      subst op
      cases listOp)
    have plain := singleWalk "scope" (by decide) scopeWalk
    by_cases task : op = .tasksList
    · subst op
      have range : 0 ≤ r.tail.size ∧ r.tail.size ≤ 1000 := by
        simpa [paging] using facts.page
      by_cases size : 0 < r.tail.size
      · have sizeWalk := savedIntegerWalk r.tail.size (by omega) range.2
        by_cases cursor : r.tail.cursor = []
        · have page := singleWalk "pageSize" (by decide) sizeWalk
          have full := pairWalk "scope" "page" (by decide) (by decide) (by decide) scopeWalk page
          refine ⟨_, _, ⟨?_, ?_, ?_, ?_, ?_, ?_⟩⟩
          · simpa [savedFrame, listing, scope, pageFrame, size, cursor, if_pos, frameBytes,
              FramePiece.bytes, ValueEnd.byte, pairBytes, singletonBytes, memberBytes,
              List.cons_append, List.nil_append, List.append_assoc] using full
          · simp [expected, scopeExpected, size, cursor]
          · simp [savedTotals, listing, size, cursor, pairShape, singleShape, atomShape]
          · simp [pairShape, singleShape, atomShape]
          · simp [usedStrings, cursor, noDest, if_true, List.append_nil] <;> rfl
          · simp [savedKeyOrder, listing, scope, Option.getD, size, cursor, if_true] <;> rfl
        · have cursorUsed : r.tail.cursor ∈ usedStrings r := by simp [usedStrings, cursor]
          have cursorWalk := savedStringWalk t saved sound r.tail.cursor cursorUsed
          have page := pairWalk "pageSize" "nextPageToken" (by decide) (by decide) (by decide)
            sizeWalk cursorWalk
          have full := pairWalk "scope" "page" (by decide) (by decide) (by decide) scopeWalk page
          refine ⟨_, _, ⟨?_, ?_, ?_, ?_, ?_, ?_⟩⟩
          · simpa [savedFrame, listing, scope, pageFrame, size, if_neg cursor, if_pos,
              frameBytes, FramePiece.bytes, ValueEnd.byte, pairBytes, singletonBytes, memberBytes,
              List.cons_append, List.nil_append, List.append_assoc] using full
          · simp [expected, scopeExpected, size, cursor]
          · simp [savedTotals, listing, size, cursor, pairShape, singleShape, atomShape]
          · simp [pairShape, singleShape, atomShape]
          · simp [usedStrings, if_neg cursor, noDest, if_true, List.append_nil] <;> rfl
          · simp [savedKeyOrder, listing, scope, Option.getD, size, if_neg cursor, if_true] <;> rfl
      · by_cases cursor : r.tail.cursor = []
        · refine ⟨_, _, ⟨?_, ?_, ?_, ?_, ?_, ?_⟩⟩
          · simpa [savedFrame, listing, scope, pageFrame, if_neg size, cursor, if_pos,
              frameBytes, FramePiece.bytes, ValueEnd.byte, singletonBytes, memberBytes,
              List.cons_append, List.nil_append, List.append_assoc] using plain
          · simp [expected, scopeExpected, size, cursor]
          · simp [savedTotals, listing, size, cursor, singleShape, atomShape]
          · simp [pairShape, singleShape, atomShape]
          · simp [usedStrings, cursor, noDest, if_true, List.append_nil] <;> rfl
          · simp [savedKeyOrder, listing, scope, Option.getD, if_neg size, cursor, if_true] <;> rfl
        · have cursorUsed : r.tail.cursor ∈ usedStrings r := by simp [usedStrings, cursor]
          have cursorWalk := savedStringWalk t saved sound r.tail.cursor cursorUsed
          have page := singleWalk "nextPageToken" (by decide) cursorWalk
          have full := pairWalk "scope" "page" (by decide) (by decide) (by decide) scopeWalk page
          refine ⟨_, _, ⟨?_, ?_, ?_, ?_, ?_, ?_⟩⟩
          · simpa [savedFrame, listing, scope, pageFrame, if_neg size, if_neg cursor, if_pos,
              frameBytes, FramePiece.bytes, ValueEnd.byte, pairBytes, singletonBytes, memberBytes,
              List.cons_append, List.nil_append, List.append_assoc] using full
          · simp [expected, scopeExpected, size, cursor]
          · simp [savedTotals, listing, size, cursor, pairShape, singleShape, atomShape]
          · simp [pairShape, singleShape, atomShape]
          · simp [usedStrings, if_neg cursor, noDest, if_true, List.append_nil] <;> rfl
          · simp [savedKeyOrder, listing, scope, Option.getD, if_neg size, if_neg cursor,
              if_true] <;> rfl
    · have cursor := (noPage facts task).2
      cases op <;> simp [listing] at listOp
      all_goals try exact False.elim (task rfl)
      all_goals
        refine ⟨_, _, ⟨?_, ?_, ?_, ?_, ?_, ?_⟩⟩
        · simpa [savedFrame, listing, scope, frameBytes, FramePiece.bytes, ValueEnd.byte,
            singletonBytes, memberBytes, List.append_assoc] using plain
        · simp [expected, scopeExpected]
        · rfl
        · simp [pairShape, singleShape, atomShape]
        · simp [usedStrings, cursor, noDest, if_true, List.append_nil] <;> rfl
        · simp [savedKeyOrder, listing, scope, singleShape, atomShape, namedEvent]
  · by_cases download : op = .attachmentsDownload
    · subst op
      have present := facts.destinationPresent.mpr rfl
      have cursor := (noPage facts (by decide)).2
      have used : r.tail.destination ∈ usedStrings r := by simp [usedStrings, present]
      have destination := savedStringWalk t saved sound r.tail.destination used
      have full := pairWalk "id" "destination" (by decide) (by decide) (by decide) id destination
      refine ⟨_, _, ⟨?_, ?_, ?_, ?_, ?_, ?_⟩⟩
      · simpa [savedFrame, listing, frameBytes, FramePiece.bytes, ValueEnd.byte, pairBytes,
          memberBytes, List.append_assoc] using full
      · rfl
      · rfl
      · simp [pairShape, singleShape, atomShape]
      · simp [usedStrings, cursor, if_true, if_neg present, List.append_nil] <;> rfl
      · rfl
    · have noDest := noDestination facts download
      have cursor := (noPage facts (by intro eq; subst op; exact listOp rfl)).2
      cases op <;> simp [listing] at listOp <;> try contradiction
      all_goals
        refine ⟨_, _, ⟨?_, ?_, ?_, ?_, ?_, ?_⟩⟩
        · simpa [savedFrame, listing, frameBytes, FramePiece.bytes, ValueEnd.byte,
            singletonBytes, memberBytes, List.append_assoc] using getWalk
        · rfl
        · rfl
        · simp [pairShape, singleShape, atomShape]
        · simp [usedStrings, cursor, noDest, if_true, List.append_nil] <;> rfl
        · rfl

private theorem finishSavedSpan (b : Bytes) (entries : List (Bytes × J)) (shape : WalkShape)
    (run : WalkSpan b (.obj entries) shape) (nodes : shape.nodes ≤ 6) (peak : shape.peak ≤ 2)
    (starts : b.head? = some 123) (canonical : CanonicalUtf8 b) (bound : b.length ≤ 65536) :
    let finish : Tok := ⟨.eof, [], b.length⟩
    preflight 65536 b = .success (⟨shape.nodes, shape.peak, shape.events 0⟩, finish) ∧
    parseCore b = .success (.obj entries, ⟨0, shape.peak, shape.events 0⟩, finish) ∧
    wireObject 65536 b = .success (.obj entries) := by
  have fuel := run.fuelBound
  obtain ⟨first, begin, wire, core⟩ := run.runs (b.length + 1) 0 0 0 []
    (by omega) (by omega) (by omega) (Or.inl rfl)
  have parsed := core (tokenLook ⟨.eof, [], b.length⟩ [] (some .eof))
    (by simpa using (nextEnd b.length []).1)
  exact parseFinishFromWalks b 65536 first _ _ entries starts canonical bound
    (by simpa using begin) (by simpa using wire) (by simpa using parsed)

-- Lookup is characterized at every object, including omitted names.
private theorem lookupEntryPresent (entries : List (Bytes × J))
    (unique : (entries.map Prod.fst).Nodup) (key : Bytes) (value : J) :
    lookupEntry key entries = some value ↔ (key, value) ∈ entries := by
  induction entries with
  | nil => simp [lookupEntry]
  | cons pair tail ih =>
    rcases pair with ⟨name, child⟩
    have localKeys : name ∉ tail.map Prod.fst ∧ (tail.map Prod.fst).Nodup :=
      List.nodup_cons.mp unique
    by_cases same : key = name
    · subst key
      have absent : (name, value) ∉ tail := by
        intro mem
        exact localKeys.1 (List.mem_map.mpr ⟨(name, value), mem, rfl⟩)
      simp [lookupEntry, absent, eq_comm]
    · simp [lookupEntry, same, ih localKeys.2]

private theorem lookupEntryMissing (entries : List (Bytes × J))
    (key : Bytes) : lookupEntry key entries = none ↔ key ∉ entries.map Prod.fst := by
  refine ⟨?_, lookupEntryAbsent key entries⟩
  induction entries with
  | nil => simp
  | cons pair tail ih =>
    rcases pair with ⟨name, child⟩
    by_cases same : key = name
    · simp [lookupEntry, same]
    · simp only [lookupEntry, if_neg same, List.map_cons, List.mem_cons, not_or]
      intro read
      exact ⟨same, ih read⟩

private inductive ExactTree : J → Prop where
  | text (x : Bytes) : ExactTree (.str x)
  | number (n : Int) (lo : (-9223372036854775808 : Int) ≤ n) (hi : n < 9223372036854775808) :
      ExactTree (.integer n)
  | object (entries : List (Bytes × J))
      (limit : entries.length ≤ 2) (unique : (entries.map Prod.fst).Nodup)
      (present : ∀ key value, lookupEntry key entries = some value ↔ (key, value) ∈ entries)
      (absent : ∀ key, lookupEntry key entries = none ↔ key ∉ entries.map Prod.fst)
      (children : ∀ entry ∈ entries, ExactTree entry.2) : ExactTree (.obj entries)

private theorem exactLocalObject (entries : List (Bytes × J)) (limit : entries.length ≤ 2)
    (unique : (entries.map Prod.fst).Nodup) (children : ∀ entry ∈ entries, ExactTree entry.2) :
    ExactTree (.obj entries) :=
  .object entries limit unique (lookupEntryPresent entries unique) (lookupEntryMissing entries)
    children

private theorem exactSingle (key : Bytes) (j : J) (child : ExactTree j) :
    ExactTree (.obj [(key, j)]) := by
  apply exactLocalObject
  · change (1 : Nat) ≤ 2
    decide
  · simp
  · intro entry mem
    have eq : entry = (key, j) := by simpa using mem
    subst entry
    exact child

private theorem exactPair (key₁ key₂ : Bytes) (j₁ j₂ : J) (distinct : key₁ ≠ key₂)
    (one : ExactTree j₁) (two : ExactTree j₂) : ExactTree (.obj [(key₁, j₁), (key₂, j₂)]) := by
  apply exactLocalObject
  · change (2 : Nat) ≤ 2
    decide
  · simp [distinct]
  · intro entry mem
    have casesMem : entry = (key₁, j₁) ∨ entry = (key₂, j₂) := by simpa using mem
    rcases casesMem with first | second
    · subst entry
      exact one
    · subst entry
      exact two

-- The reference tree fixes the cardinality of each local object separately.
-- ExactTree gives lookup equivalences for arbitrary names at each such object.
private def ExactObject (op : ReadOp) (r : R) (j : J) : Prop :=
  ∃ entries, j = .obj entries ∧ J.obj entries = expected op r ∧ ExactTree (.obj entries)

private def lookupPath : List Bytes → J → Option J
  | [], j => some j
  | key :: path, .obj entries => (lookupEntry key entries).bind (lookupPath path)
  | _ :: _, _ => none

private theorem exactTreeAt (path : List Bytes) {j found : J}
    (tree : ExactTree j) (read : lookupPath path j = some found) : ExactTree found := by
  induction path generalizing j with
  | nil =>
    have eq : j = found := Option.some.inj read
    exact eq ▸ tree
  | cons key path ih =>
    cases tree with
    | text => cases read
    | number => cases read
    | object entries limit unique present absent children =>
      cases entry : lookupEntry key entries with
      | none => simp [lookupPath, entry] at read
      | some child =>
        have member := (present key child).mp entry
        exact ih (children (key, child) member) (by simpa [lookupPath, entry] using read)

private theorem exactObjectAt {op : ReadOp} {r : R} {j : J}
    (agreement : ExactObject op r j) (path : List Bytes) (entries : List (Bytes × J))
    (read : lookupPath path j = some (.obj entries)) :
    (∃ reference, lookupPath path (expected op r) = some (.obj reference) ∧
      entries.length = reference.length) ∧
    entries.length ≤ 2 ∧ (entries.map Prod.fst).Nodup ∧
    (∀ key value, lookupEntry key entries = some value ↔ (key, value) ∈ entries) ∧
    (∀ key, lookupEntry key entries = none ↔ key ∉ entries.map Prod.fst) := by
  obtain ⟨root, actual, reference, tree⟩ := agreement
  have model : j = expected op r := actual.trans reference
  have expectedRead : lookupPath path (expected op r) = some (.obj entries) := by
    rw [← model]
    exact read
  rw [actual] at read
  have nested := exactTreeAt path tree read
  cases nested
  rename_i limit unique present absent children
  exact ⟨⟨entries, expectedRead, rfl⟩, limit, unique, present, absent⟩

private theorem expectedExact (op : ReadOp) (r : R) (facts : Facts op r) :
    ExactObject op r (expected op r) := by
  by_cases listOp : listing op = true
  · obtain ⟨name, _, key⟩ := expectedScopeReachable op r facts listOp
    let j := J.obj [(literal name, .str r.id)]
    have scope : ExactTree j := exactSingle _ _ (.text _)
    by_cases task : op = .tasksList
    · subst op
      have range : 0 ≤ r.size ∧ r.size ≤ 1000 := by simpa [paging] using facts.page
      by_cases size : 0 < r.size
      · have integer : ExactTree (.integer r.size) := .number _ (by omega) (by omega)
        by_cases cursor : r.cursor = []
        · have page := exactSingle (literal "pageSize") _ integer
          refine ⟨_, ?_, ?_, exactPair (literal "scope") (literal "page") _ _ (by decide)
            scope page⟩ <;> simp [expected, key, size, cursor, j]
        · have page := exactPair (literal "pageSize") (literal "nextPageToken") _ _
            (by decide) integer (.text r.cursor)
          refine ⟨_, ?_, ?_, exactPair (literal "scope") (literal "page") _ _ (by decide)
            scope page⟩ <;> simp [expected, key, size, cursor, j]
      · by_cases cursor : r.cursor = []
        · refine ⟨_, ?_, ?_, exactSingle (literal "scope") _ scope⟩ <;>
            simp [expected, key, size, cursor, j]
        · have page := exactSingle (literal "nextPageToken") _ (.text r.cursor)
          refine ⟨_, ?_, ?_, exactPair (literal "scope") (literal "page") _ _ (by decide)
            scope page⟩ <;> simp [expected, key, size, cursor, j]
    · cases op <;> simp [listing] at listOp
      all_goals try exact False.elim (task rfl)
      all_goals
        refine ⟨_, ?_, ?_, exactSingle (literal "scope") _ scope⟩ <;> simp [expected, key, j]
  · cases op <;> simp [listing] at listOp
    case attachmentsDownload =>
      exact ⟨_, rfl, rfl, exactPair (literal "id") (literal "destination") _ _
        (by decide) (.text r.id) (.text r.destination)⟩
    all_goals exact ⟨_, rfl, rfl, exactSingle (literal "id") _ (.text r.id)⟩

private structure TokenizerPosition where
  offset : Nat
  line : Nat
  lineOffset : Nat
  column : Nat

-- get_token_or_comment and scan_string derive line updates from input LF
-- bytes. This also covers scan_string's data[i-1] check after scan_escape.
private def scanLines : Bytes → Nat → Nat → Nat → Nat × Nat
  | [], _, line, base => (line, base)
  | c :: rest, offset, line, base =>
    if c = 10 then scanLines rest (offset + 1) (line + 1) (offset + 1)
    else scanLines rest (offset + 1) line base

private theorem scanLinesWithoutLF (raw : Bytes) (noLF : (10 : UInt8) ∉ raw)
    (offset line base : Nat) : scanLines raw offset line base = (line, base) := by
  induction raw generalizing offset line base with
  | nil => rfl
  | cons c rest ih =>
    have head : c ≠ 10 := by
      intro eq
      exact noLF (List.mem_cons.mpr (Or.inl eq.symm))
    have tail : (10 : UInt8) ∉ rest := fun mem =>
      noLF (List.mem_cons.mpr (Or.inr mem))
    rw [scanLines, if_neg head]
    exact ih tail _ _ _

private def moveTokenizer (pos : TokenizerPosition) (offset : Nat) : TokenizerPosition :=
  ⟨offset, pos.line, pos.lineOffset, offset - pos.lineOffset + 1⟩

private def tokenPosition (tok : Tok) (line base : Nat) : TokenizerPosition :=
  ⟨tok.start, line, base, tok.start - base + 1⟩

private def tokenPositionAfter (tok : Tok) (line base : Nat) : TokenizerPosition :=
  let (line', base') := scanLines tok.raw tok.start line base
  moveTokenizer ⟨tok.start, line', base', tok.start - base + 1⟩ tok.stop

private theorem savedTokenizerStep (tok : Tok) (noLF : (10 : UInt8) ∉ tok.raw)
    (room : tok.stop ≤ 65536) :
    tokenPosition tok 1 0 = ⟨tok.start, 1, 0, tok.start + 1⟩ ∧
    tokenPositionAfter tok 1 0 = ⟨tok.stop, 1, 0, tok.stop + 1⟩ ∧
    ∀ i, tok.start ≤ i → i ≤ tok.stop →
      (moveTokenizer (tokenPosition tok 1 0) i).column = i + 1 ∧
      i + 1 ≤ 65537 ∧ i + 8 ≤ 65544 := by
  refine ⟨rfl, ?_, ?_⟩
  · simp [tokenPositionAfter, scanLinesWithoutLF tok.raw noLF, moveTokenizer]
  · intro i _ le
    exact ⟨rfl, by omega, by omega⟩

private theorem tokenChainNoLF {first last : C} {tokens : List Tok}
    (chain : TokenChain first last tokens) (noLF : (10 : UInt8) ∉ first.rest) :
    ∀ tok ∈ tokens, (10 : UInt8) ∉ tok.raw := by
  induction chain with
  | done => simp
  | step a raw z kind last tokens width lexed tail ih =>
    intro tok mem
    change (10 : UInt8) ∉ raw ++ z at noLF
    rcases List.mem_cons.mp mem with head | later
    · subst tok
      exact fun lf => noLF (List.mem_append.mpr (Or.inl lf))
    · exact ih (fun lf => noLF (List.mem_append.mpr (Or.inr lf))) tok later

-- unquote_size walks one byte for ASCII, a whole UTF-8 span for success,
-- and one byte plus two replacement bytes on a failed decode.
private inductive UnquoteSizeScan : Bytes → Nat → Prop where
  | done : UnquoteSizeScan [] 0
  | rune {c rest value k malformed} (head : decodeHead c rest = some (value, k))
      (tail : UnquoteSizeScan (rest.drop k) malformed) :
      UnquoteSizeScan (c :: rest) malformed
  | malformed {c rest count} (head : decodeHead c rest = none)
      (tail : UnquoteSizeScan rest count) : UnquoteSizeScan (c :: rest) (count + 1)

private theorem unquoteSizeCount {body : Bytes} {count : Nat}
    (scan : UnquoteSizeScan body count) : count ≤ body.length := by
  induction scan with
  | done => decide
  | @rune c rest value k malformed head tail ih =>
    simp only [List.length_drop] at ih
    simp only [List.length_cons]
    omega
  | malformed _ _ ih => simpa using Nat.succ_le_succ ih

private theorem canonicalUnquoteSize {body : Bytes} (valid : CanonicalUtf8 body) :
    UnquoteSizeScan body 0 := by
  induction valid with
  | empty => exact .done
  | next head _ ih => exact .rune ((headExact _ _).trans head) ih

private def escapedAllocation (bodyLength malformed : Nat) : Nat :=
  bodyLength + 2 * 4 + 2 * malformed

private theorem escapedAllocationBound {body suffix : Bytes} {malformed : Nat}
    (scan : UnquoteSizeScan suffix malformed) (remaining : suffix.length ≤ body.length)
    (length : body.length ≤ 65536) :
    body.length ≤ escapedAllocation body.length malformed ∧
    escapedAllocation body.length malformed ≤ 196616 := by
  have count := unquoteSizeCount scan
  unfold escapedAllocation
  omega

-- Copy either writes one short escape, copies a raw span, or encodes a
-- unit/pair. Capacity is measured before the native copy or store.
private inductive BoundedUnquoteCopy (capacity : Nat) :
    Nat → Nat → Bytes → Bytes → Prop where
  | done (read written : Nat) (room : written ≤ capacity) :
      BoundedUnquoteCopy capacity read written [] []
  | step {read written : Nat} {body part suffix out : Bytes}
      (step : coreCopyStep body = some (part, suffix))
      (progress : suffix.length < body.length)
      (room : written + part.length ≤ capacity)
      (copyWhole : min (capacity - written) part.length = part.length)
      (endPreserved : read + (body.length - suffix.length) + suffix.length =
        read + body.length)
      (tail : BoundedUnquoteCopy capacity (read + (body.length - suffix.length))
        (written + part.length) suffix out) :
      BoundedUnquoteCopy capacity read written body (part ++ out)

private theorem boundedUnquoteStep {capacity read written : Nat} {body part suffix out : Bytes}
    (step : coreCopyStep body = some (part, suffix))
    (progress : suffix.length < body.length)
    (fits : written + (part ++ out).length ≤ capacity)
    (tail : BoundedUnquoteCopy capacity (read + (body.length - suffix.length))
      (written + part.length) suffix out) :
    BoundedUnquoteCopy capacity read written body (part ++ out) := by
  simp only [List.length_append] at fits
  exact .step step progress (by omega) (Nat.min_eq_right (by omega)) (by omega) tail

private theorem boundedUnquoteInterior {body out : Bytes} (form : QuotedInterior body out)
    (capacity read written : Nat) (room : written + out.length ≤ capacity) :
    BoundedUnquoteCopy capacity read written body out := by
  induction form generalizing read written with
  | empty => exact .done read written (by simpa using room)
  | @raw a span body out v head safe tail ih =>
    apply boundedUnquoteStep
      (coreRawStep head (safe a (List.mem_cons.mpr (Or.inl rfl))) body)
      (by simp only [List.length_cons, List.length_append]; omega) room
    apply ih
    simpa only [List.length_append, Nat.add_assoc] using room
  | @short e b body out code ascii notUnit notCR notSingle tail ih =>
    apply boundedUnquoteStep (coreShortStep code notUnit notSingle body)
      (by simp only [List.length_cons]; omega) room
    apply ih
    simpa only [List.cons_append, List.nil_append, List.length_cons, List.length_nil,
      Nat.add_assoc, Nat.zero_add] using room
  | @unit v body out fits scalar tail ih =>
    apply boundedUnquoteStep (coreHexStep v body fits scalar)
      (by simp only [List.length_append, hexUnitLength]; omega) room
    apply ih
    simpa only [List.length_append, Nat.add_assoc] using room
  | @pair hi lo body out upper lower tail ih =>
    apply boundedUnquoteStep (corePairStep hi lo body upper lower)
      (by simp only [List.length_append, hexUnitLength]; omega) room
    apply ih
    simpa only [List.length_append, Nat.add_assoc] using room

private theorem copyContiguousUnquoteRun (capacity written : Nat) (first second : Bytes)
    (room : written + (first ++ second).length ≤ capacity) :
    (first ++ second).take (capacity - written) = first ++ second ∧
    min (capacity - written) (first ++ second).length =
      min (capacity - written) first.length +
        min (capacity - (written + first.length)) second.length := by
  have all : (first ++ second).length ≤ capacity - written := by omega
  have widths : first.length + second.length ≤ capacity - written := by
    simpa only [List.length_append] using all
  refine ⟨copyWhole _ _ all, ?_⟩
  rw [Nat.min_eq_right all, Nat.min_eq_right (show first.length ≤ capacity - written by omega),
    Nat.min_eq_right (show second.length ≤ capacity - (written + first.length) by omega),
    List.length_append]

private def SavedUnquote (tok : Tok) : Prop :=
  ∃ body out prefix suffix copied,
    tok.raw = 34 :: (body ++ [34]) ∧
    clonePrefix body.length body = (prefix, suffix) ∧
    body = prefix ++ suffix ∧ out = prefix ++ copied ∧ coreRead tok.raw = some out ∧
    (if body.isEmpty then
      out = []
    else if suffix.isEmpty then
      body.length + 1 ≤ 65537 ∧ min (body.length + 1) body.length = body.length
    else
      UnquoteSizeScan suffix 0 ∧
      let capacity := escapedAllocation body.length 0
      capacity ≤ 196616 ∧ min capacity prefix.length = prefix.length ∧
      BoundedUnquoteCopy capacity prefix.length prefix.length suffix copied ∧
      out.length ≤ capacity ∧
      ∀ first second : Bytes, prefix = first ++ second →
        (first ++ second).take capacity = prefix)

private theorem savedUnquoteBounds (tok : Tok) (string : SavedStringToken tok)
    (width : tok.raw.length ≤ 65536) : SavedUnquote tok := by
  obtain ⟨body, out, raw, interior⟩ := string
  obtain ⟨p, z, w, clone, parts, suffix, output⟩ :=
    cloneInterior interior body.length (Nat.le_refl _)
  have bodyLength : body.length ≤ 65536 := by
    rw [raw] at width
    simp only [List.length_cons, List.length_append, List.length_nil] at width
    omega
  have decoded : coreRead tok.raw = some out := by rw [raw]; exact coreReadInterior interior
  refine ⟨body, out, p, z, w, raw, clone, parts, output, decoded, ?_⟩
  have outputFits := interiorWrittenBound interior
  cases empty : body.isEmpty with
  | true =>
    simp only [empty, if_true]
    have bodyEmpty : body = [] := by cases body <;> simp_all
    cases out with
    | nil => rfl
    | cons c rest =>
      rw [bodyEmpty] at outputFits
      simp at outputFits
  | false =>
    simp only [empty, Bool.false_eq_true, ite_false]
    cases z with
    | nil =>
      change body.length + 1 ≤ 65537 ∧ min (body.length + 1) body.length = body.length
      exact ⟨by omega, Nat.min_eq_right (by omega)⟩
    | cons c z =>
      change UnquoteSizeScan (c :: z) 0 ∧
        escapedAllocation body.length 0 ≤ 196616 ∧
        min (escapedAllocation body.length 0) p.length = p.length ∧
        BoundedUnquoteCopy (escapedAllocation body.length 0) p.length p.length (c :: z) w ∧
        out.length ≤ escapedAllocation body.length 0 ∧
        ∀ first second : Bytes, p = first ++ second →
          (first ++ second).take (escapedAllocation body.length 0) = p
      have scan := canonicalUnquoteSize (quotedInteriorCanonical suffix)
      have sizes := congrArg List.length parts
      simp only [List.length_append] at sizes
      have cap := escapedAllocationBound scan (by omega : (c :: z).length ≤ body.length) bodyLength
      have capacityFloor := cap.1
      have written := congrArg List.length output
      simp only [List.length_append] at written
      exact ⟨scan, cap.2, Nat.min_eq_right (by omega),
        boundedUnquoteInterior suffix _ _ _ (by omega), by omega, ?_⟩
      intro first second split
      have prefixRoom : 0 + (first ++ second).length ≤ escapedAllocation body.length 0 := by
        rw [← split]
        omega
      simpa only [Nat.sub_zero, ← split] using
        (copyContiguousUnquoteRun _ 0 first second prefixRoom).1

-- Relative storage arithmetic at the successful allocation boundary.
private theorem mapSlotExtent (base stride capacity slot allocation : Nat)
    (indexed : slot < capacity) (storage : base + capacity * stride ≤ allocation)
    (machine : allocation < 9223372036854775808) :
    base + slot * stride ≤ base + slot * stride + stride ∧
    base + slot * stride + stride ≤ allocation ∧
    base + slot * stride + stride < 9223372036854775808 := by
  have room := Nat.mul_le_mul_right stride (show slot + 1 ≤ capacity by omega)
  rw [Nat.add_mul, Nat.one_mul] at room
  omega

-- base/runtime/core.odin and wabi165.odin, darwin_arm64, Odin 709b1cf.
-- These are the element size and Map_Cell packing used by Map_Info for
-- string, json.Value, and Map_Hash. Hashes fill the cache line (64 / 8).
private structure SavedMapCell where
  width : Nat
  perCell : Nat
  bytes : Nat

private def mapLine : Nat := 64
private def mapKeyCell : SavedMapCell := ⟨16, 4, mapLine⟩
private def mapValueCell : SavedMapCell := ⟨48, 1, mapLine⟩
private def mapHashCell : SavedMapCell := ⟨8, mapLine / 8, mapLine⟩

private def SavedMapCell.stride (cell : SavedMapCell) : Nat :=
  if cell.perCell = 1 then cell.bytes else cell.width

private def SavedMapCell.padding (cell : SavedMapCell) : Nat :=
  cell.bytes - cell.perCell * cell.stride

-- map_cell_index_dynamic omits the reciprocal computation for all three
-- cells: padding is zero with the stride choice above, including for Value.
private def mapCellEnd (base count : Nat) (cell : SavedMapCell) : Nat :=
  base + count * cell.stride

-- The darwin_arm64 Wide guard in map_total_allocation_size_fits (u128).
private def mapWideCells (count : Nat) (cell : SavedMapCell) : Nat :=
  count * cell.stride + (count / cell.perCell + 1) * cell.padding + mapLine

private def mapWideSize (capacity : Nat) : Nat :=
  mapWideCells capacity mapKeyCell + mapWideCells capacity mapValueCell +
    mapWideCells capacity mapHashCell + mapWideCells 2 mapKeyCell + mapWideCells 2 mapValueCell

-- (value + CACHE_MASK) &~ CACHE_MASK rounds down to a multiple of the
-- cache line after adding the mask. The caller proves the addition fits.
private def mapRoundInput (value : Nat) : Nat := value + (mapLine - 1)
private def mapRound (value : Nat) : Nat := mapRoundInput value / mapLine * mapLine

private structure SavedMapLayout where
  values : Nat
  hashes : Nat
  scratchKeys : Nat
  scratchValues : Nat
  extent : Nat

-- map_kvh_data_dynamic uses identity. map_total_allocation_size rounds
-- at every step, including after the two scratch keys and scratch values.
private def mapLayout (finish : Nat → Nat) (capacity : Nat) : SavedMapLayout :=
  let values := finish (mapCellEnd 0 capacity mapKeyCell)
  let hashes := finish (mapCellEnd values capacity mapValueCell)
  let scratchKeys := finish (mapCellEnd hashes capacity mapHashCell)
  let scratchValues := finish (mapCellEnd scratchKeys 2 mapKeyCell)
  ⟨values, hashes, scratchKeys, scratchValues, finish (mapCellEnd scratchValues 2 mapValueCell)⟩

-- make_map sets the allocator on zero storage and leaves both len and
-- data zero. The two components below are len and map_log2_cap(data).
private def mapObjectMake : Nat × Nat := (0, 0)
private def mapMinLog2 : Nat := 3
private def mapLoadPercent : Nat := 75

private def mapGrowLog2 (log2 : Nat) : Nat :=
  max (log2 + 1) mapMinLog2

-- map_grow_dynamic requests 1 << log2; __ceil_log2 of this power of two
-- is exactly log2. map_reserve_dynamic and map_alloc_dynamic clamp again.
private def mapReserveLog2 (growLog2 : Nat) : Nat :=
  max (max mapMinLog2 growLog2) mapMinLog2

private def mapFirstLog2 : Nat := mapReserveLog2 (mapGrowLog2 mapObjectMake.2)

private def mapEntryLog2Before (entries : Nat) : Nat :=
  if entries = mapObjectMake.1 then mapObjectMake.2 else mapFirstLog2

-- map_cap checks for zero data separately from decoding the exponent.
private def mapEntryCapacityBefore (entries : Nat) : Nat :=
  if entries = mapObjectMake.1 then 0 else 2 ^ mapEntryLog2Before entries

private def mapEntryThreshold (entries : Nat) : Nat :=
  2 ^ mapEntryLog2Before entries * mapLoadPercent / 100

private def mapEntryGrows (entries : Nat) : Bool :=
  decide (mapEntryThreshold entries ≤ entries)

-- The growth arm represents the capacity available after a successful
-- reserve. In the reuse arm the earlier successful reserve still owns it.
private def mapEntryLog2 (entries : Nat) : Nat :=
  if mapEntryGrows entries then mapReserveLog2 (mapGrowLog2 (mapEntryLog2Before entries))
  else mapEntryLog2Before entries

private def mapEntryCapacity (entries : Nat) : Nat := 2 ^ mapEntryLog2 entries

-- Each input to mask clearing, as evaluated using the preceding rounded
-- region ends, fits before the uintptr additions and the signed int cast.
private def SavedMapAllocation (capacity : Nat) : Prop :=
  let layout := mapLayout mapRound capacity
  mapWideSize capacity ≤ 9223372036854775807 ∧
  mapRoundInput (mapCellEnd 0 capacity mapKeyCell) < 9223372036854775808 ∧
  mapRoundInput (mapCellEnd layout.values capacity mapValueCell) < 9223372036854775808 ∧
  mapRoundInput (mapCellEnd layout.hashes capacity mapHashCell) < 9223372036854775808 ∧
  mapRoundInput (mapCellEnd layout.scratchKeys 2 mapKeyCell) < 9223372036854775808 ∧
  mapRoundInput (mapCellEnd layout.scratchValues 2 mapValueCell) < 9223372036854775808 ∧
  0 < layout.extent ∧ layout.extent ≤ mapWideSize capacity ∧ layout.extent % mapLine = 0

-- At the actual aligned, nonnull allocation, relative offsets suffice.
-- A stride bound accounts for the entire slot including Value padding;
-- stores and copies themselves only use width bytes.
private def SavedMapSlot (base : Nat) (cell : SavedMapCell) (slot finish : Nat) : Prop :=
  (base + slot * cell.stride) % 8 = 0 ∧
  base + slot * cell.stride + cell.width ≤ finish ∧
  base + slot * cell.stride + cell.stride ≤ finish ∧
  base + slot * cell.stride + cell.stride < 9223372036854775808

private theorem savedMapSlot (base capacity slot finish : Nat) (cell : SavedMapCell)
    (indexed : slot < capacity) (storage : base + capacity * cell.stride ≤ finish)
    (machine : finish < 9223372036854775808) (width : cell.width ≤ cell.stride)
    (alignedBase : base % 8 = 0) (alignedStride : cell.stride % 8 = 0) :
    SavedMapSlot base cell slot finish := by
  obtain ⟨_, room, limit⟩ := mapSlotExtent base cell.stride capacity slot finish indexed storage machine
  refine ⟨?_, ?_, room, limit⟩
  · rw [Nat.add_mod, Nat.mul_mod, alignedBase, alignedStride] <;> simp
  · have fits := Nat.add_le_add_left width (base + slot * cell.stride)
    exact Nat.le_trans fits room

private def SavedMapCell.packed (cell : SavedMapCell) : Prop :=
  0 < cell.perCell ∧ cell.perCell * cell.stride = cell.bytes ∧ cell.padding = 0

private def SavedMapRegions (capacity : Nat) : Prop :=
  let layout := mapLayout id capacity
  let allocation := (mapLayout mapRound capacity).extent
  mapKeyCell.packed ∧ mapValueCell.packed ∧ mapHashCell.packed ∧
  -- map_clear_dynamic zeros the contiguous hashes before any insertion.
  layout.hashes + capacity * mapHashCell.width = layout.scratchKeys ∧
  layout.extent ≤ allocation ∧
  -- map_desired_position and the probe advance mask by capacity - 1.
  -- For this power of two the mask selects the residue modulo capacity.
  (∀ index : Nat, index % capacity < capacity) ∧
  (∀ slot < capacity,
    SavedMapSlot 0 mapKeyCell slot layout.values ∧
    SavedMapSlot layout.values mapValueCell slot layout.hashes ∧
    SavedMapSlot layout.hashes mapHashCell slot layout.scratchKeys) ∧
  (∀ slot < 2,
    SavedMapSlot layout.scratchKeys mapKeyCell slot layout.scratchValues ∧
    SavedMapSlot layout.scratchValues mapValueCell slot allocation)

private theorem savedMapRegions : SavedMapRegions 8 := by
  refine ⟨⟨by decide, rfl, rfl⟩, ⟨by decide, rfl, rfl⟩, ⟨by decide, rfl, rfl⟩,
    rfl, by decide, fun index => Nat.mod_lt index (by decide), ?_, ?_⟩
  · intro slot indexed
    exact ⟨savedMapSlot 0 8 slot 128 mapKeyCell indexed (by decide) (by decide)
        (by decide) (by decide) (by decide),
      savedMapSlot 128 8 slot 640 mapValueCell indexed (by decide) (by decide)
        (by decide) (by decide) (by decide),
      savedMapSlot 640 8 slot 704 mapHashCell indexed (by decide) (by decide)
        (by decide) (by decide) (by decide)⟩
  · intro slot indexed
    exact ⟨savedMapSlot 704 2 slot 736 mapKeyCell indexed (by decide) (by decide)
        (by decide) (by decide) (by decide),
      savedMapSlot 736 2 slot 896 mapValueCell indexed (by decide) (by decide)
        (by decide) (by decide) (by decide)⟩

-- Only distinct-key insertions reach these branches on the saved walk.
-- The zero-length lookup touches no slots. The first grow reserves from
-- zero (no rehash), clears the hashes and recomputes the hash with the new
-- seed. The second lookup and insertion use the same block. This gives
-- arithmetic through the call to mem_alloc_non_zeroed, and extents for its
-- usable result. Allocation, nonnullness, alignment and faithful stores
-- remain at the existing successful native storage boundary.
private def SavedMapEntry (before : Nat) : Prop :=
  (before = 0 → mapEntryCapacityBefore before = 0 ∧ mapEntryLog2Before before = 0 ∧
    mapEntryGrows before = true ∧
    mapEntryCapacityBefore before < 2 ^ mapGrowLog2 (mapEntryLog2Before before) ∧
    2 ^ mapGrowLog2 (mapEntryLog2Before before) = 8 ∧
    0 < mapEntryLog2 before ∧ mapEntryLog2 before < 8 * 8 ∧ mapEntryLog2 before < mapLine ∧
    SavedMapAllocation (mapEntryCapacity before)) ∧
  (before = 1 → mapEntryLog2Before before = mapEntryLog2 before ∧
    mapEntryCapacityBefore before = mapEntryCapacity before ∧ mapEntryGrows before = false) ∧
  mapEntryCapacity before = 8 ∧ mapLine = 64 ∧ SavedMapRegions (mapEntryCapacity before)

private theorem savedMapEntry (before : Nat) (small : before < 2) : SavedMapEntry before := by
  have paths : before = 0 ∨ before = 1 := by omega
  have capacity : mapEntryCapacity before = 8 := by
    rcases paths with h | h <;> subst before <;> rfl
  refine ⟨?_, ?_, capacity, rfl, ?_⟩
  · intro empty
    subst before
    refine ⟨rfl, rfl, rfl, by decide, rfl, by decide, by decide, by decide, ?_⟩
    change SavedMapAllocation 8
    unfold SavedMapAllocation
    decide
  · intro one
    subst before
    exact ⟨rfl, rfl, rfl⟩
  · rw [capacity]
    exact savedMapRegions

private def SavedTransitionBounds (b : Bytes) (shape : WalkShape)
    (tokens : List Tok) : Prop :=
  ∃ trace : SavedTransitions shape, trace.tokens = tokens ∧
    let finish : Tok := ⟨.eof, [], b.length⟩
    let wire := trace.wire 0 0 ++ [⟨finish, shape.nodes, shape.nodes, 0, 0, 0, 0⟩]
    let core := trace.core 0 ++ [⟨finish, 0, 0, 0, 0⟩]
    wire.map WireTransition.token = tokens ++ [finish] ∧
    core.map CoreTransition.token = tokens ++ [finish] ∧
    (∀ row ∈ wire, row.bounded 6 2) ∧
    (∀ row ∈ core, row.bounded 2 ∧
      (row.entriesBefore < row.entriesAfter → row.entriesBefore + 1 = row.entriesAfter) ∧
      (∀ base stride capacity slot allocation : Nat,
        slot < capacity → base + capacity * stride ≤ allocation →
        allocation < 9223372036854775808 →
        base + slot * stride + stride ≤ allocation ∧
        base + slot * stride + stride < 9223372036854775808) ∧
      (row.entriesBefore < row.entriesAfter → SavedMapEntry row.entriesBefore)) ∧
    (∀ tok ∈ tokens ++ [finish],
      tokenPosition tok 1 0 = ⟨tok.start, 1, 0, tok.start + 1⟩ ∧
      tokenPositionAfter tok 1 0 = ⟨tok.stop, 1, 0, tok.stop + 1⟩ ∧
      ∀ i, tok.start ≤ i → i ≤ tok.stop →
        (moveTokenizer (tokenPosition tok 1 0) i).column = i + 1 ∧
        i + 1 ≤ 65537 ∧ i + 8 ≤ 65544) ∧
    (∀ tok ∈ tokens, tok.kind = .str → SavedUnquote tok)

private theorem savedTransitionBounds (b : Bytes) (shape : WalkShape)
    (trace : SavedTransitions shape) (noLF : (10 : UInt8) ∉ b) (limit : b.length ≤ 65536)
    (nodes : shape.nodes ≤ 6) (peak : shape.peak ≤ 2)
    (chain : TokenChain ⟨0, b⟩ ⟨b.length, []⟩ trace.tokens) :
    SavedTransitionBounds b shape trace.tokens := by
  obtain ⟨_, _, slices⟩ := tokenChainSource chain b [] rfl rfl
  refine ⟨trace, rfl, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · simp [wireTransitionTokens]
  · simp [coreTransitionTokens]
  · intro row mem
    rcases List.mem_append.mp mem with inside | finish
    · exact (wireTransitionBounds trace 0 0 row inside).weaken (by simpa using nodes)
        (by simpa using peak)
    · have eq := List.mem_singleton.mp finish
      subst row
      simp [WireTransition.bounded, nodes] <;> omega
  · intro row mem
    have count : row.bounded 2 := by
      rcases List.mem_append.mp mem with inside | finish
      · exact (coreTransitionBounds trace 0 row inside).weaken (by simpa using peak)
      · have eq := List.mem_singleton.mp finish
        subst row
        decide
    refine ⟨count, ?_, ?_, ?_⟩
    · intro inserted
      have increment := count.2.2.2.1
      omega
    · intro base stride capacity slot allocation indexed storage machine
      exact (mapSlotExtent base stride capacity slot allocation indexed storage machine).2
    · intro inserted
      have bound := count.2.2.2.2
      exact savedMapEntry row.entriesBefore (by omega)
  · intro tok mem
    rcases List.mem_append.mp mem with inside | finish
    · obtain ⟨_, _, _, _, _, stop⟩ := slices tok inside
      exact savedTokenizerStep tok (tokenChainNoLF chain noLF tok inside) (by omega)
    · have eq := List.mem_singleton.mp finish
      subst tok
      exact savedTokenizerStep _ (by simp) (by simpa [Tok.stop] using limit)
  · intro tok mem str
    obtain ⟨_, _, _, _, _, stop⟩ := slices tok mem
    apply savedUnquoteBounds tok (transitionStringInterior trace tok mem str)
    unfold Tok.stop at stop
    omega

private theorem savedObjectWalks {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} (t : Ranges)
    (saved : D (upstream u) v s r) (sound : SoundText u) :
    ∃ op i b shape, r.readerOp = some op ∧ ByteWitness (upstream u) r s.fields op i ∧
      buildVars u (scalar t) r = some b ∧ varImage (scalar t) r = some b ∧
      buildVars u (specifiedScalar t) r = some b ∧ varImage (specifiedScalar t) r = some b ∧
      0 < b.length ∧ b.length ≤ 65536 ∧
      let pieces := locateFrame t [] (savedFrame op r.tail)
      ((pieces.filterMap LocatedPiece.stringPlacement).map StringPlacement.original =
        usedStrings r) ∧
      pieces.filterMap (fun p => p.piece.name) = savedKeyOrder op r.tail ∧
      FrameOffsets t 0 pieces ∧ (∀ p ∈ pieces, LocatedRead t b p) ∧
      SavedPageNumber t op r.tail b ∧ CanonicalUtf8 b ∧ b.head? = some 123 ∧
      (10 : UInt8) ∉ b ∧
      (∃ tokens, TokenChain ⟨0, b⟩ ⟨b.length, []⟩ tokens ∧
        (tokens.map Tok.raw).flatten = b ∧ (∀ tok ∈ tokens, TokenSlice b tok ∧
          tok.start + 1 ≤ 65537 ∧ tok.stop + 1 ≤ 65537 ∧
          tok.start + 8 ≤ 65544 ∧ tok.stop + 8 ≤ 65544 ∧
          (∀ malformed : Nat, malformed ≤ tok.raw.length - 2 →
            (tok.raw.length - 2) + 8 + 2 * malformed ≤ 196616)) ∧
        SavedTransitionBounds b shape tokens) ∧
      let j := expected op r.tail
      WalkSpan b j shape ∧
      let finish : Tok := ⟨.eof, [], b.length⟩
      preflight 65536 b = .success (⟨shape.nodes, shape.peak, shape.events 0⟩, finish) ∧
      parseCore b = .success (j, ⟨0, shape.peak, shape.events 0⟩, finish) ∧
      wireObject 65536 b = .success j ∧
      (shape.nodes, shape.peak) = savedTotals op r.tail ∧
      measureTree 3 0 j = some (⟨shape.nodes, shape.peak, shape.events 0⟩, usedStrings r) ∧
      (shape.events 0).map EntryEvent.key = (savedKeyOrder op r.tail).map literal ∧
      ExactObject op r.tail j := by
  obtain ⟨op, i, b, operation, doc, built, scalarImage, builtSpec, image, positive, bound,
    strings, names, offsets, reads, number, bytes, canonical, starts, _⟩ :=
    savedObjectPrefix t saved sound
  obtain ⟨_, _, _, valid, sink⟩ := savedGuard saved
  have facts := savedFacts operation valid sink
  obtain ⟨entries, shape, layout⟩ := savedLayouts t op saved sound facts
  have noLF : (10 : UInt8) ∉ b := by
    rw [bytes]
    exact savedFrameNoLF t op r.tail facts
  have run : WalkSpan b (.obj entries) shape := by
    rw [bytes]
    exact layout.span
  obtain ⟨trace, chain⟩ := run.partition 0 [] (Or.inl rfl)
  have gapless : TokenChain ⟨0, b⟩ ⟨b.length, []⟩ trace.tokens := by simpa using chain
  obtain ⟨joined, slices⟩ := wholeTokenPartition b bound trace.tokens gapless
  obtain ⟨wire, core, result⟩ := finishSavedSpan b entries shape run
    layout.headroom.1 layout.headroom.2 starts canonical bound
  refine ⟨op, i, b, shape, operation, doc, built, scalarImage, builtSpec, image, positive, bound,
    strings, names, offsets, reads, number, canonical, starts, noLF,
    ⟨trace.tokens, gapless, joined, slices,
      savedTransitionBounds b shape trace noLF bound layout.headroom.1 layout.headroom.2 gapless⟩,
    ?_, wire, ?_, ?_, layout.totals, ?_, layout.keys, expectedExact op r.tail facts⟩
  · rw [← layout.tree]
    exact run
  · rw [← layout.tree]
    exact core
  · rw [← layout.tree]
    exact result
  · rw [← layout.tree]
    exact layout.measure

private theorem reversedDistinctKeyControl :
    let b := literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}"
    let j := J.obj [(literal "destination", .str (literal "/tmp/a\"b\\c")),
      (literal "id", .str [65])]
    let events := [namedEvent 1 "destination" 1, namedEvent 1 "id" 2]
    preflight 65536 b = .success (⟨3, 1, events⟩, ⟨.eof, [], 39⟩) ∧
    parseCore b = .success (j, ⟨0, 1, events⟩, ⟨.eof, [], 39⟩) ∧
    events.map EntryEvent.key ≠ (savedKeyOrder .attachmentsDownload (fixtureTail .download)).map literal :=
  ⟨rfl, rfl, by decide⟩

private def repeatedTransitionTrace :
    SavedTransitions (pairShape "scope" "page" (singleShape "projectId" atomShape)
      (pairShape "pageSize" "nextPageToken" atomShape atomShape)) :=
  let p (offset : Nat) : SavedTransitions atomShape :=
    .atom ⟨.str, [34, 80, 34], offset⟩ (fun _ =>
      ⟨[80], [80], rfl, .raw (span := []) (v := 80) rfl (by
        intro c mem
        rw [List.mem_singleton.mp mem]
        unfold RawStringByte
        decide) .empty⟩)
  let n : SavedTransitions atomShape :=
    .atom ⟨.integer, [49, 48, 48, 48], 46⟩ (by intro h; cases h)
  .pair "scope" "page" (by decide) (by decide) 0 26 71
    (.single "projectId" (by decide) 9 25 (p 22))
    (.pair "pageSize" "nextPageToken" (by decide) (by decide) 34 50 70 n (p 67))

private theorem repeatedWireTransitionControl :
    ((repeatedTransitionTrace.wire 0 0).filterMap fun row =>
      if row.nodesBefore < row.nodesAfter then
        some (row.token.start, row.nodesBefore, row.nodesAfter)
      else none) = [(0, 0, 1), (9, 1, 2), (22, 2, 3), (34, 3, 4), (46, 4, 5), (67, 5, 6)] ∧
    ((repeatedTransitionTrace.wire 0 0).filterMap fun row =>
      if row.keysBefore < row.keysAfter then
        some (row.token.start, row.depthAfter, row.keysAfter)
      else none) = [(1, 1, 1), (10, 2, 1), (27, 1, 2), (35, 2, 1), (51, 2, 2)] :=
  ⟨rfl, rfl⟩

private theorem repeatedCoreTransitionControl :
    ((repeatedTransitionTrace.core 0).filterMap fun row =>
      if row.entriesBefore < row.entriesAfter then
        some (row.token.start, row.entriesBefore, row.entriesAfter)
      else none) = [(25, 0, 1), (26, 0, 1), (50, 0, 1), (70, 1, 2), (71, 1, 2)] ∧
    ((repeatedTransitionTrace.core 0).filterMap fun row =>
      if row.depthAfter < row.depthBefore then
        some (row.token.start, row.depthBefore, row.depthAfter)
      else none) = [(25, 2, 1), (70, 2, 1), (71, 1, 0)] :=
  ⟨rfl, rfl⟩

private theorem tokenizerColumnControl :
    tokenPositionAfter ⟨.integer, [49, 48, 48, 48], 46⟩ 1 0 = ⟨50, 1, 0, 51⟩ :=
  rfl

private theorem escapedAllocationControl :
    escapedAllocation 6 0 = 14 ∧ escapedAllocation 6 1 = 16 :=
  ⟨rfl, rfl⟩

private theorem mapEntryPathControl :
    (mapObjectMake, mapEntryCapacityBefore 0, mapEntryThreshold 0, mapEntryGrows 0,
      mapReserveLog2 (mapGrowLog2 0), mapEntryCapacity 0) = ((0, 0), 0, 0, true, 3, 8) ∧
    (mapEntryCapacityBefore 1, mapEntryThreshold 1, mapEntryGrows 1, mapEntryCapacity 1) =
      (8, 6, false, 8) :=
  ⟨rfl, rfl⟩

private theorem mapCellABIControl :
    (mapKeyCell.width, mapKeyCell.perCell, mapKeyCell.stride, mapKeyCell.padding) =
      (16, 4, 16, 0) ∧
    (mapValueCell.width, mapValueCell.perCell, mapValueCell.stride, mapValueCell.padding) =
      (48, 1, 64, 0) ∧
    (mapHashCell.width, mapHashCell.perCell, mapHashCell.stride, mapHashCell.padding) =
      (8, 8, 8, 0) :=
  ⟨rfl, rfl, rfl⟩

private theorem mapLayoutControl :
    mapLayout id 8 = ⟨128, 640, 704, 736, 864⟩ ∧
    mapLayout mapRound 8 = ⟨128, 640, 704, 768, 896⟩ ∧
    mapRoundInput 896 = 959 ∧ mapLine = 64 ∧ mapWideSize 8 = 1184 :=
  ⟨rfl, rfl, rfl, rfl, rfl⟩

private theorem repeatedMapEntryControl :
    ((repeatedTransitionTrace.core 0).filterMap fun row =>
      if row.entriesBefore < row.entriesAfter then
        some (row.token.start, mapEntryGrows row.entriesBefore, mapEntryCapacity row.entriesBefore)
      else none) = [(25, true, 8), (26, true, 8), (50, true, 8), (70, false, 8), (71, false, 8)] :=
  rfl

#print axioms wireTransitionTokens
#print axioms coreTransitionTokens
#print axioms savedTokenizerStep
#print axioms boundedUnquoteInterior
#print axioms copyContiguousUnquoteRun
#print axioms savedUnquoteBounds
#print axioms mapSlotExtent
#print axioms savedMapRegions
#print axioms savedMapEntry
#print axioms mapEntryPathControl
#print axioms mapCellABIControl
#print axioms mapLayoutControl
#print axioms repeatedMapEntryControl
#print axioms savedTransitionBounds
#print axioms savedObjectWalks

/-!
Coordinator negative-copy plan. Use the named equalities and their literal
right sides above. In a conjunctive witness, emit each selected equality on
its own and keep the original before its changed counterpart. Copy and
rename the modified definition and only the dependents on the path to
the observer. The two parser passes must never be mutated together.

* wireDuplicateControl and coreDuplicateControl: compare raw spellings in
  the tested pass, while still observing decoded bytes in its event and
  object output. Use nonAsciiDuplicateControl as a second collision.
  Keep distinctEscapedKeyControl and localKeyControl as clean comparisons.
* trailingCommaControl: allow the wire loop to close immediately after
  fetching the post-comma key. Independently omit coreClose's afterComma
  rejection. For missingColonControl, accept a comma in place of colon;
  for missingCommaControl, treat a string at that site as the next key
  in each loop. For missingCloseControl, accept EOF as the missing close
  without advancing into a new value.
* wireSourceGuardControls: independently change the byte-limit strictness
  at 10, skip the cap at 9, skip BOM refusal and skip the UTF-8 refusal.
  Judge the guard site even where the changed walk goes outside. Retain
  coreInitialBOMControl separately. jsonNulEndControl changes wire's
  offset test or core's zero-suffix test on the mixed NUL case.
  jsonSecondValueControl changes the end check in each wrapper separately.
  Keep jsonWhitespaceEndControl and objectAssertionControl clean, and
  isolate bypass of the object assertion on its scalar witness.
* wireSeededBudgetControls: move the node and depth thresholds by one,
  in both directions, independently. coreSeededBudgetControls moves the
  depth threshold by one in both directions. wireKeyWidthControls and
  wireKeyCountControls do the same for key width and local cardinality.
  Keep the insufficient-fuel observations and change the zero fuel arm
  to a false success in an additional isolated copy for each pass.
* repeatedTypedResult and fixtureTypedResult/tasksSize: change child node
  threading, charge a key as a node, leak the local key count, omit core's
  depth restoration, reverse insertion order, drop the second P or replace
  the integer tag with a string in separate copies. Use the appropriate
  pass's equality, with the same right side. repeatedTokenStops and
  sizeOnlyTokenStops expose an isolated delimiter swallow. Use six-to-five
  nodes as an independent wrong oracle on the clean repeated walk.
  Keep fixtureTypedResult/download and reversedDistinctKeyControl as
  independent typed and order comparisons.

In repeatedWireTransitionControl isolate charging a key as a node and
leaking the first child's key count into the second child. In
repeatedCoreTransitionControl independently move insertion to the key
row and suppress the close's depth restoration. In tokenizerColumnControl
omit the final column increment, and in escapedAllocationControl vary
both the fixed slack and the malformed-byte multiplier independently.

Use mapEntryPathControl to isolate the zero arm in mapEntryCapacityBefore
(0 → 2 ^ mapFirstLog2), the minimum growth exponent 3 → 4, and the grow
comparison ≤ → < at length zero.
Mutate mapLoadPercent 75 → 50 in the second equality independently.
Use mapCellABIControl to isolate key width 16 → 8, value width 48 → 64,
value stride using width in the one-per-cell branch, and hash width 8 → 4.
Use mapLayoutControl to isolate scratch key and scratch value counts 2 → 1
in each mapLayout step, rounding the actual scratch value base, skipping the
allocation round between scratch regions, mapRoundInput's mask 63 → 62,
mapLine 64 → 32 in the alignment equality, and removal of the + mapLine
guard term in mapWideCells. Keep repeatedMapEntryControl as the nested
comparison for fresh first reserves and second-entry reuse. Change each
expression on its own and retain the literal right sides.

Retain and recompose all 33 earlier controls, including consumed 3 for
1000. Include scanFraction and scanExponent in the renamed closure for a
digitsEnd mutation reaching either. Require successful clean equalities,
then only the intended failing equalities with mapped diagnostics, the
expected nonzero exit and a complete log. No control verdict is implied
by these source declarations.
-/

end WrikeVariables
