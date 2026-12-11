import Lean

/-! Decision models for Apple automation and privacy boundaries. -/
namespace NokoSpec.Plugins.Apple.Automation

/-- A failed unsignalled OSA invocation supplies pre-dispatch evidence only for
    the three documented transient Apple event errors. Launch failures may also
    carry independent transient evidence. A dispatch marker overrides both. -/
def osaPreDispatch (launchTransient signaled marker : Bool) (errorNumber : Int) : Bool :=
  !marker && (launchTransient || (!signaled &&
    (errorNumber == -1712 || errorNumber == -600 || errorNumber == -609)))

theorem osa_success_requires_evidence_before_marker
    (launchTransient signaled marker : Bool) (errorNumber : Int)
    (h : osaPreDispatch launchTransient signaled marker errorNumber = true) :
    marker = false ∧ (launchTransient = true ∨
      (signaled = false ∧ (errorNumber = -1712 ∨ errorNumber = -600 ∨ errorNumber = -609))) := by
  simp only [osaPreDispatch, Bool.and_eq_true, Bool.not_eq_true', Bool.or_eq_true, beq_iff_eq] at h
  simpa [or_assoc] using h

theorem unknown_osa_error_never_success (number : Int) (marker signaled : Bool)
    (a : number ≠ -1712) (b : number ≠ -600) (c : number ≠ -609) :
    osaPreDispatch false signaled marker number = false := by
  simp [osaPreDispatch, a, b, c]

#guard osaPreDispatch false false false (-1712)
#guard !(osaPreDispatch false false true (-1712))
#guard !(osaPreDispatch false false false (-1))

def frameWriteScript (script : String) : String :=
  "function appleGatewayWillWrite() { console.log('appleGatewayWillWrite'); }\n" ++ script

#guard frameWriteScript "x" == "function appleGatewayWillWrite() { console.log('appleGatewayWillWrite'); }\nx"

/-- String inputs to the JXA templates are serialized as JSON literals. -/
private def scriptLiteralChar (c : Char) : String :=
  if c == '\t' then "\\t"
  else if c == '\x08' then "\\b"
  else if c == '\x0c' then "\\f"
  else
    let encoded := (Lean.Json.str (String.singleton c)).compress
    ((encoded.drop 1).dropEnd 1).toString

def scriptLiteral (value : String) : String :=
  "\"" ++ String.join (value.toList.map scriptLiteralChar) ++ "\""

def notesFolders (account : String) : String :=
  "const app = Application('Notes');\nconst account = app.accounts.byId(" ++
    scriptLiteral account ++
    "); JSON.stringify(account.folders().map(x => ({id: x.id(), name: x.name()})))"

def notesCreateNote (folder name body : String) : String :=
  frameWriteScript ("const app = Application('Notes');\nappleGatewayWillWrite();\n" ++
    "const note = app.Note({name: " ++ scriptLiteral name ++ ", body: " ++
    scriptLiteral body ++ "}); app.folders.byId(" ++ scriptLiteral folder ++
    ").notes.push(note); note.id();")

/-- Public Notes script templates, with each dynamic argument encoded as a literal. -/
private def notesScriptLiterals (operation a b c : String) : Option String :=
  let read (body : String) := "const app = Application('Notes');\n" ++ body
  let write (body : String) := frameWriteScript ("const app = Application('Notes');\nappleGatewayWillWrite();\n" ++ body)
  match operation with
  | "accounts" => some (read ("JSON.stringify(app.accounts().map(x => ({id: x.id(), name: x.name()})))"))
  | "folders" => some (read ("const account = app.accounts.byId(" ++ a ++ "); JSON.stringify(account.folders().map(x => ({id: x.id(), name: x.name()})))"))
  | "hydrate_metadata" => some (read ("const folder = app.folders.byId(" ++ a ++ "); const ns = folder.notes; const ids = ns.id(), names = ns.name(), mods = ns.modificationDate(); JSON.stringify(ids.map((id, i) => ({id, name: names[i], modificationDate: mods[i]})))"))
  | "note_get" => some (read ("const note = app.notes.byId(" ++ a ++ "); JSON.stringify({id: note.id(), name: note.name(), body: note.body()})"))
  | "body_search" => some (read ("const q = " ++ a ++ "; JSON.stringify(app.notes().flatMap(x => { const body = x.body(), i = body.indexOf(q); return i < 0 ? [] : [{id: x.id(), name: x.name(), snippet: body.slice(Math.max(0, i - 40), i + q.length + 40)}]; }))"))
  | "attachment_export" => some (read ("const attachment = app.attachments.byId(" ++ a ++ "); app.save(attachment, {in: Path(" ++ b ++ ")});"))
  | "create_folder" => some (write ("const folder = app.Folder({name: " ++ b ++ "}); app.accounts.byId(" ++ a ++ ").folders.push(folder); folder.id();"))
  | "replace_folder" => some (write ("app.folders.byId(" ++ a ++ ").name = " ++ b ++ ";"))
  | "move_folder" => some (write ("app.move(app.folders.byId(" ++ a ++ "), {to: app.folders.byId(" ++ b ++ ")});"))
  | "delete_folder" => some (write ("app.delete(app.folders.byId(" ++ a ++ "));"))
  | "create_note" => some (write ("const note = app.Note({name: " ++ b ++ ", body: " ++ c ++ "}); app.folders.byId(" ++ a ++ ").notes.push(note); note.id();"))
  | "replace_note" => some (write ("app.notes.byId(" ++ a ++ ").body = " ++ b ++ ";"))
  | "move_note" => some (write ("app.move(app.notes.byId(" ++ a ++ "), {to: app.folders.byId(" ++ b ++ ")});"))
  | "delete_note" => some (write ("app.delete(app.notes.byId(" ++ a ++ "));"))
  | "add_attachment" => some (write ("const attachment = app.Attachment({fileName: " ++ b ++ "}); app.notes.byId(" ++ a ++ ").attachments.push(attachment);"))
  | "delete_attachment" => some (write ("app.delete(app.attachments.byId(" ++ a ++ "));"))
  | _ => none

/-- The public builder applies literal encoding before selecting a template. -/
def notesScript (operation a b c : String) : Option String :=
  notesScriptLiterals operation (scriptLiteral a) (scriptLiteral b) (scriptLiteral c)

theorem script_builders_embed_only_escaped_literals (operation a b c : String) :
    notesScript operation a b c =
      notesScriptLiterals operation (scriptLiteral a) (scriptLiteral b) (scriptLiteral c) := by
  rfl

def clockEnabled (configured : Bool) : Bool := configured

/-- Raw TCC codes outside the known denied and granted values are undetermined. -/
def permissionState (code : Int) : String :=
  if code == 1 || code == 2 then "denied"
  else if code == 3 || code == 4 then "granted"
  else "undetermined"

theorem permission_state_total (code : Int) :
    permissionState code = "denied" ∨ permissionState code = "granted" ∨
      permissionState code = "undetermined" := by
  unfold permissionState
  split
  · exact Or.inl rfl
  · split
    · exact Or.inr (Or.inl rfl)
    · exact Or.inr (Or.inr rfl)

#guard permissionState 0 == "undetermined"
#guard permissionState 1 == "denied"
#guard permissionState 4 == "granted"

/-- The helper response decoder accepts only protocol version one after JSON
    decoding succeeds. -/
def notifierVersionAccepted (jsonValid : Bool) (version : Nat) : Bool :=
  jsonValid && version == 1

#guard notifierVersionAccepted true 1
#guard !(notifierVersionAccepted true 2)

/-- Privacy policy for an audio directory, independent of the filesystem
    implementation whose use of create_dir_all is a known divergence. -/
def audioDirectoryPrivate (mode : Nat) (followedSymlink : Bool) : Bool :=
  mode == 448 && !followedSymlink

theorem audio_dirs_private (mode : Nat) (followedSymlink : Bool)
    (h : audioDirectoryPrivate mode followedSymlink = true) :
    mode = 448 ∧ followedSymlink = false := by
  simpa [audioDirectoryPrivate] using h

/-- Reject a symlink before creation; otherwise request owner-only access. -/
private def audioCreationPolicy (symlinkFixture : Bool) : Option Nat :=
  if symlinkFixture then none else some 448

def audioCreationPrivate (symlinkFixture : Bool) : Bool :=
  match audioCreationPolicy symlinkFixture with
  | none => true
  | some mode => audioDirectoryPrivate mode symlinkFixture

/-- Discovery considers the current and compatibility bundle names at each
    location. The transport exposes fixed diagnostics, not the chosen path. -/
def helperCandidates : List String :=
  ["NokoAppleNotifier.app", "AppleGatewayNotifier.app",
   "NokoAppleNotifier.app", "AppleGatewayNotifier.app",
   "NokoAppleNotifier.app", "AppleGatewayNotifier.app"]

private def notifierUserDiagnostic (success : Bool) : String :=
  if success then "" else "Notification helper failed"

theorem notifier_candidates_exclude_legacy_gateway_name_on_user_surface (success : Bool) :
    notifierUserDiagnostic success = "" ∨
    notifierUserDiagnostic success = "Notification helper failed" := by
  cases success <;> simp [notifierUserDiagnostic]


/-- Existing listener storage counts the events file and all chunk files,
    rejecting a sum that cannot be represented in a u64. The adapter must
    independently establish that all examined entries are regular files. -/
def listenerExistingBytes (events : Nat) (chunks : List Nat) : Option Nat :=
  let total := events + chunks.sum
  if total ≤ 18446744073709551615 then some total else none

theorem listener_resume_offset_le_existing (events total : Nat) (chunks : List Nat)
    (h : listenerExistingBytes events chunks = some total) : events ≤ total := by
  simp only [listenerExistingBytes] at h
  split at h
  · simp only [Option.some.injEq] at h
    subst total
    exact Nat.le_add_right _ _
  · contradiction

#guard listenerExistingBytes 3 [2, 4] == some 9
end NokoSpec.Plugins.Apple.Automation
