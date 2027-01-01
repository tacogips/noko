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

end WrikeVariables
