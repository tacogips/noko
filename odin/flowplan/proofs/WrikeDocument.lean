/-!
Generated saved Wrike document bytes, before JSON transport.
Frozen sources at db733bb15: flowplan/native_wrike.odin:107–153,
connectors/wrike/spec/{cli,spec}.odin, operands/operands.odin:13–51,
reader/request/types.odin:26–56 and reader/{query,schema}.odin.

The remaining upstream computations are parameters. The theorem is uniform
in them. The source projection keeps the Select operand check and the exact
copy into the parsed selection, the read-mode check, the request operation
copied from the selection, and the request guard shared by direct_request
and direct. No property of the residual parsing or construction is needed.
The document component models successful storage at the concatenation step.
-/

namespace WrikeDocument

abbrev Bytes := List UInt8

-- Only fixed ASCII source literals use this conversion. Input is already bytes.
private def ascii (s : String) : Bytes :=
  s.toList.map (fun c => UInt8.ofNat c.toNat)

inductive ReadOp where
  | tasksList | tasksGet | foldersList | foldersGet
  | attachmentsList | attachmentsGet | attachmentsDownload
  deriving DecidableEq

structure View (Tail : Type) where
  selectSeen : Bool
  fields : Bytes
  tail : Tail

structure Parsed (Tail : Type) where
  isRead : Bool
  readerOp : Option ReadOp
  tail : Tail

structure Selection (Tail : Type) where
  parsed : Parsed Tail
  fields : Bytes

structure Request (Tail : Type) where
  readerOp : Option ReadOp
  tail : Tail

structure Upstream (V S R : Type) where
  -- All remaining wrike_selection checks and parsed data other than Select.
  selectRest : View V → Option (Parsed S)
  -- The target and paging construction through the cursor/destination assignment.
  requestRest : Selection S → Option R
  requestValidRest : Request R → Bool
  sinkValid : Selection S → Request R → Bool

private def selectAllowed (v : View V) : Prop :=
  if v.selectSeen then v.fields.length ≤ 4096 ∧ v.fields ≠ [] else v.fields = []

private instance (v : View V) : Decidable (selectAllowed v) := by
  unfold selectAllowed
  split <;> infer_instance

def wrikeSelection (u : Upstream V S R) (v : View V) : Option (Selection S) :=
  if selectAllowed v then
    (u.selectRest v).map (fun parsed => ⟨parsed, v.fields⟩)
  else none

-- req.valid first requires a Reader role. The frozen spec table has exactly
-- the seven ReadOp rows with that role. None represents every other ID.
def validRead (u : Upstream V S R) (r : Request R) : Option ReadOp :=
  if u.requestValidRest r then r.readerOp else none

def directRequest (u : Upstream V S R) (s : Selection S) : Option (Request R) := do
  if !s.parsed.isRead then none else
    let tail ← u.requestRest s
    let r : Request R := ⟨s.parsed.readerOp, tail⟩
    let _ ← validRead u r
    if u.sinkValid s r then some r else none

def D (u : Upstream V S R) (v : View V) (s : Selection S) (r : Request R) : Prop :=
  wrikeSelection u v = some s ∧ s.parsed.isRead = true ∧ directRequest u s = some r

private theorem selectedBound {u : Upstream V S R} {v : View V} {s : Selection S}
    (h : wrikeSelection u v = some s) : s.fields.length ≤ 4096 := by
  by_cases allowed : selectAllowed v
  · cases parsed : u.selectRest v with
    | none => simp [wrikeSelection, allowed, parsed] at h
    | some p =>
      have hs : (⟨p, v.fields⟩ : Selection S) = s := by
        simpa [wrikeSelection, allowed, parsed] using h
      subst s
      cases seen : v.selectSeen with
      | false =>
        have empty : v.fields = [] := by simpa [selectAllowed, seen] using allowed
        simp [empty]
      | true =>
        have checked : v.fields.length ≤ 4096 ∧ v.fields ≠ [] := by
          simpa [selectAllowed, seen] using allowed
        exact checked.1
  · simp [wrikeSelection, allowed] at h

private theorem constructedGuard {u : Upstream V S R} {s : Selection S} {r : Request R}
    (read : s.parsed.isRead = true) (h : directRequest u s = some r) :
    ∃ op, validRead u r = some op ∧ r.readerOp = some op := by
  cases built : u.requestRest s with
  | none => simp [directRequest, read, built] at h
  | some tail =>
    let candidate : Request R := ⟨s.parsed.readerOp, tail⟩
    have h' : (validRead u candidate >>= fun _ =>
        if u.sinkValid s candidate then some candidate else none) = some r := by
      simpa [directRequest, read, built, candidate] using h
    cases guard : validRead u candidate with
    | none => simp [guard] at h'
    | some op =>
      cases sink : u.sinkValid s candidate with
      | false => simp [guard, sink] at h'
      | true =>
        have hr : candidate = r := by simpa [guard, sink] using h'
        subst r
        refine ⟨op, guard, ?_⟩
        cases valid : u.requestValidRest candidate with
        | false => simp [validRead, valid] at guard
        | true => simpa [validRead, valid] using guard

-- Frozen direct builder (reader/query.odin:179–197). It reconstructs its
-- layout from listing, download and tasks-list branches and the spec field.
private def rowField : ReadOp → String
  | .tasksList => "tasks"
  | .tasksGet => "task"
  | .foldersList => "folders"
  | .foldersGet => "folder"
  | .attachmentsList => "attachments"
  | .attachmentsGet => "attachment"
  | .attachmentsDownload => "attachmentDownload"

private def listing : ReadOp → Bool
  | .tasksList | .foldersList | .attachmentsList => true
  | _ => false

private def referenceArgs (op : ReadOp) : String × String × String :=
  if listing op then
    if op = .tasksList then
      ("($scope: ScopeInput!, $page: PageInput)", "(scope: $scope, page: $page)", "id title")
    else
      ("($scope: ScopeInput!)", "(scope: $scope)",
        if op = .attachmentsList then "id name" else "id title")
  else if op = .attachmentsDownload then
    ("($id: ID!, $destination: String!)", "(id: $id, destination: $destination)",
      "path byteCount contentType")
  else
    ("($id: ID!)", "(id: $id)", "id")

private def referencePre (op : ReadOp) : Bytes :=
  let (declarations, refs, _) := referenceArgs op
  ascii "query " ++ ascii declarations ++ ascii " { " ++ ascii (rowField op) ++ ascii refs ++
    ascii (if op = .tasksList then " { nodes { " else " { ")

private def referencePost (op : ReadOp) : Bytes :=
  ascii (if op = .tasksList then " } pageInfo { resultCount nextPageToken } } }" else " } }")

def buildDoc (u : Upstream V S R) (r : Request R) (fields : Bytes) : Option Bytes := do
  let op ← validRead u r
  let body := if fields = [] then ascii (referenceArgs op).2.2 else fields
  some (referencePre op ++ body ++ referencePost op)

inductive ObjectType where
  | task | folder | attachment | downloadedFile
  deriving DecidableEq

structure Image where
  pre : Bytes
  body : Bytes
  post : Bytes
  root : String
  object : ObjectType
  depth : Nat

-- Each descriptor has the full literal frame, its default insertion and
-- the context of the insertion. No builder fragment is used here.
private def descriptor : ReadOp → Image
  | .tasksList =>
    ⟨ascii "query ($scope: ScopeInput!, $page: PageInput) { tasks(scope: $scope, page: $page) { nodes { ",
      ascii "id title", ascii " } pageInfo { resultCount nextPageToken } } }", "tasks", .task, 3⟩
  | .tasksGet =>
    ⟨ascii "query ($id: ID!) { task(id: $id) { ", ascii "id", ascii " } }", "task", .task, 2⟩
  | .foldersList =>
    ⟨ascii "query ($scope: ScopeInput!) { folders(scope: $scope) { ",
      ascii "id title", ascii " } }", "folders", .folder, 2⟩
  | .foldersGet =>
    ⟨ascii "query ($id: ID!) { folder(id: $id) { ", ascii "id", ascii " } }", "folder", .folder, 2⟩
  | .attachmentsList =>
    ⟨ascii "query ($scope: ScopeInput!) { attachments(scope: $scope) { ",
      ascii "id name", ascii " } }", "attachments", .attachment, 2⟩
  | .attachmentsGet =>
    ⟨ascii "query ($id: ID!) { attachment(id: $id) { ",
      ascii "id", ascii " } }", "attachment", .attachment, 2⟩
  | .attachmentsDownload =>
    ⟨ascii "query ($id: ID!, $destination: String!) { attachmentDownload(id: $id, destination: $destination) { ",
      ascii "path byteCount contentType", ascii " } }", "attachmentDownload", .downloadedFile, 2⟩

private def insert (d : Image) : Bytes → Image
  | [] => d
  | b :: bs => { d with body := b :: bs }

def image (op : Option ReadOp) (fields : Bytes) : Option Image :=
  op.map (fun op => insert (descriptor op) fields)

def frozenDefault : ReadOp → Bytes
  | .tasksList => ascii "id title"
  | .tasksGet => ascii "id"
  | .foldersList => ascii "id title"
  | .foldersGet => ascii "id"
  | .attachmentsList => ascii "id name"
  | .attachmentsGet => ascii "id"
  | .attachmentsDownload => ascii "path byteCount contentType"

def frozenContext (op : ReadOp) (i : Image) : Prop :=
  match op with
  | .tasksList =>
    i.pre = ascii "query ($scope: ScopeInput!, $page: PageInput) { tasks(scope: $scope, page: $page) { nodes { " ∧
    i.post = ascii " } pageInfo { resultCount nextPageToken } } }" ∧
    i.root = "tasks" ∧ i.object = .task ∧ i.depth = 3
  | .tasksGet =>
    i.pre = ascii "query ($id: ID!) { task(id: $id) { " ∧ i.post = ascii " } }" ∧
    i.root = "task" ∧ i.object = .task ∧ i.depth = 2
  | .foldersList =>
    i.pre = ascii "query ($scope: ScopeInput!) { folders(scope: $scope) { " ∧ i.post = ascii " } }" ∧
    i.root = "folders" ∧ i.object = .folder ∧ i.depth = 2
  | .foldersGet =>
    i.pre = ascii "query ($id: ID!) { folder(id: $id) { " ∧ i.post = ascii " } }" ∧
    i.root = "folder" ∧ i.object = .folder ∧ i.depth = 2
  | .attachmentsList =>
    i.pre = ascii "query ($scope: ScopeInput!) { attachments(scope: $scope) { " ∧ i.post = ascii " } }" ∧
    i.root = "attachments" ∧ i.object = .attachment ∧ i.depth = 2
  | .attachmentsGet =>
    i.pre = ascii "query ($id: ID!) { attachment(id: $id) { " ∧ i.post = ascii " } }" ∧
    i.root = "attachment" ∧ i.object = .attachment ∧ i.depth = 2
  | .attachmentsDownload =>
    i.pre = ascii "query ($id: ID!, $destination: String!) { attachmentDownload(id: $id, destination: $destination) { " ∧
    i.post = ascii " } }" ∧ i.root = "attachmentDownload" ∧ i.object = .downloadedFile ∧ i.depth = 2

private theorem descriptorBytes (op : ReadOp) :
    referencePre op = (descriptor op).pre ∧
    referencePost op = (descriptor op).post ∧
    ascii (referenceArgs op).2.2 = frozenDefault op ∧
    (descriptor op).body = frozenDefault op ∧
    (descriptor op).pre.length + (descriptor op).post.length ≤ 61440 ∧
    (frozenDefault op).length ≤ 4096 := by
  cases op <;> decide

private theorem insertionSlice (pre body post : Bytes) :
    ((pre ++ body ++ post).drop pre.length).take body.length = body ∧
    (pre ++ body ++ post).drop (pre.length + body.length) = post := by
  constructor
  · simp [List.append_assoc]
  · rw [← List.length_append]
    simp

def ByteWitness (u : Upstream V S R) (r : Request R) (fields : Bytes)
    (op : ReadOp) (i : Image) : Prop :=
  image r.readerOp fields = some i ∧
  buildDoc u r fields = some (i.pre ++ i.body ++ i.post) ∧
  i.body = (if fields = [] then frozenDefault op else fields) ∧
  i.pre.length + i.body.length + i.post.length ≤ 65536 ∧
  frozenContext op i ∧
  ((i.pre ++ i.body ++ i.post).drop i.pre.length).take i.body.length = i.body ∧
  (i.pre ++ i.body ++ i.post).drop (i.pre.length + i.body.length) = i.post

-- The larger domain needs only the successful request guard and the field
-- length. In particular this applies to every content of a bounded byte list.
theorem documentImage {u : Upstream V S R} {r : Request R} {op : ReadOp} (fields : Bytes)
    (guard : validRead u r = some op) (bounded : fields.length ≤ 4096) :
    ∃ i, ByteWitness u r fields op i := by
  have operation : r.readerOp = some op := by
    cases valid : u.requestValidRest r with
    | false => simp [validRead, valid] at guard
    | true => simpa [validRead, valid] using guard
  obtain ⟨pre, post, defaults, body, frameBound, defaultBound⟩ := descriptorBytes op
  let i := insert (descriptor op) fields
  have ipre : i.pre = (descriptor op).pre := by cases fields <;> rfl
  have ipost : i.post = (descriptor op).post := by cases fields <;> rfl
  have ibody : i.body = (if fields = [] then frozenDefault op else fields) := by
    cases fields <;> simp [i, insert, body]
  have bodyBound : i.body.length ≤ 4096 := by
    rw [ibody]
    split
    · exact defaultBound
    · exact bounded
  have frame : frozenContext op i := by
    cases op <;> cases fields <;> simp [frozenContext, i, insert, descriptor]
  refine ⟨i, ?_, ?_, ibody, ?_, frame, insertionSlice i.pre i.body i.post⟩
  · simp [image, operation, i]
  · unfold buildDoc
    rw [guard]
    change some (referencePre op ++
      (if fields = [] then ascii (referenceArgs op).2.2 else fields) ++ referencePost op) = _
    rw [pre, post, defaults, ← ipre, ← ipost, ← ibody]
  · rw [ipre, ipost]
    omega

theorem generatedDocumentImage {u : Upstream V S R} {v : View V}
    {s : Selection S} {r : Request R} (saved : D u v s r) :
    ∃ op i, r.readerOp = some op ∧ ByteWitness u r s.fields op i := by
  obtain ⟨selection, read, request⟩ := saved
  obtain ⟨op, guard, operation⟩ := constructedGuard read request
  obtain ⟨i, witness⟩ := documentImage s.fields guard (selectedBound selection)
  exact ⟨op, i, operation, witness⟩

end WrikeDocument
