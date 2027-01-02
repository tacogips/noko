-- Proofs for the legacy default policy of `odin/memoryrecordcli`
-- (`decide_legacy_policy` with the store's `absent_action` table).
--   1. An explicit root decides without regard to HOME.
--   2. retire-history never proceeds without an explicit absolute root.
--   3. Only an ambient save without links creates directories.
--   4. A missing or unsafe HOME refuses an ambient request without effects.
--   5. Two payload sources are a usage refusal.
--   6. Anything but save creates neither directories nor a database.
--   7. Text output is refused and JSON output is admitted on version verbs.
-- Out of scope are the filesystem walk, SQLite and Odin compilation. The Quint
-- replay and the process checks cover the Odin code.

namespace MemoryDefaults

inductive Verb
  | save | load | update | search | tags | relatedIds | metadata
  | history | showVersion | restoreVersion | undo | redo | retireHistory
  deriving DecidableEq

inductive RootArg | absent | absolute | relative
  deriving DecidableEq

inductive Home | ready | missingDirs | unsafeHome
  deriving DecidableEq

inductive Source | absent | inline | file | both
  deriving DecidableEq

inductive Output | absent | json | text
  deriving DecidableEq

inductive Outcome | proceed | usageBad | usageIncomplete | unsafeHome | link | notFound
  deriving DecidableEq

inductive Choice | none | explicit | ambient
  deriving DecidableEq

inductive DbEffect | none | create | use
  deriving DecidableEq

inductive Mode | none | inline | file
  deriving DecidableEq

inductive Absent | create | unresolvedLink | describe | emptyQuery | notFound
  deriving DecidableEq

structure Facts where
  verb : Verb
  root : RootArg
  home : Home
  dbExists : Bool
  hasLinks : Bool
  payload : Source
  output : Output

structure Decision where
  outcome : Outcome
  choice : Choice
  dirCreated : Bool
  db : DbEffect
  mode : Mode

def refused (why : Outcome) : Decision := ⟨why, .none, false, .none, .none⟩

def writes : Verb → Bool
  | .save | .update => true
  | _ => false

def versioned : Verb → Bool
  | .history | .showVersion | .restoreVersion | .undo | .redo => true
  | _ => false

def absentAction : Verb → Bool → Absent
  | .save, true => .unresolvedLink
  | .save, false => .create
  | .metadata, _ => .describe
  | .load, _ | .search, _ | .tags, _ | .relatedIds, _ => .emptyQuery
  | _, _ => .notFound

def badOutput (f : Facts) : Bool :=
  decide (f.output = .text) || (decide (f.output ≠ .absent) && !versioned f.verb)

def badPayload (f : Facts) : Bool :=
  decide (f.payload = .both) || (writes f.verb != decide (f.payload ≠ .absent))

def payloadMode (f : Facts) : Mode :=
  match f.payload with
  | .inline => .inline
  | .file => .file
  | _ => .none

def settle (f : Facts) (c : Choice) : Decision :=
  if f.dbExists = true ∧ ¬(c = .ambient ∧ f.home = .missingDirs) then
    ⟨.proceed, c, false, .use, payloadMode f⟩
  else
    match absentAction f.verb f.hasLinks with
    | .create => ⟨.proceed, c, decide (c = .ambient ∧ f.home = .missingDirs), .create, payloadMode f⟩
    | .unresolvedLink => refused .link
    | .notFound => refused .notFound
    | .describe => ⟨.proceed, c, false, .none, payloadMode f⟩
    | .emptyQuery => ⟨.proceed, c, false, .none, payloadMode f⟩

def policy (f : Facts) : Decision :=
  if badOutput f = true then refused .usageBad
  else if badPayload f = true then refused .usageBad
  else if f.verb = .retireHistory ∧ f.root ≠ .absolute then refused .usageIncomplete
  else if f.root = .relative then refused .usageBad
  else if f.root = .absolute then settle f .explicit
  else if f.home = .unsafeHome then refused .unsafeHome
  else settle f .ambient

theorem explicit_ignores_home (f : Facts) (h : Home) (explicit : f.root = .absolute) :
    policy f = policy { f with home := h } := by
  obtain ⟨v, r, hm, d, l, p, o⟩ := f
  have root : r = .absolute := explicit
  subst root
  cases d <;> rfl

theorem retire_requires_explicit (f : Facts) (verb : f.verb = .retireHistory)
    (root : f.root ≠ .absolute) : (policy f).outcome ≠ .proceed := by
  unfold policy
  cases badOutput f <;> cases badPayload f <;> simp [verb, root, refused]

theorem create_only_save (v : Verb) (l : Bool) (h : absentAction v l = .create) :
    v = .save ∧ l = false := by
  cases v <;> cases l <;> first | exact ⟨rfl, rfl⟩ | cases h

theorem settle_creates (f : Facts) (c : Choice) (h : (settle f c).dirCreated = true) :
    c = .ambient ∧ f.home = .missingDirs ∧ absentAction f.verb f.hasLinks = .create := by
  unfold settle at h
  split at h
  · cases h
  · split at h
    · rename_i action
      have both := of_decide_eq_true h
      exact ⟨both.1, both.2, action⟩
    · cases h
    · cases h
    · cases h
    · cases h

theorem only_ambient_save_creates (f : Facts) (h : (policy f).dirCreated = true) :
    f.verb = .save ∧ f.hasLinks = false ∧ f.root = .absent ∧ f.home = .missingDirs := by
  unfold policy at h
  split at h
  · cases h
  · split at h
    · cases h
    · split at h
      · cases h
      · split at h
        · cases h
        · rename_i notRelative
          split at h
          · have s := settle_creates f .explicit h
            cases s.1
          · rename_i notAbsolute
            split at h
            · cases h
            · have s := settle_creates f .ambient h
              have save := create_only_save _ _ s.2.2
              have absent : f.root = .absent := by
                cases root : f.root
                · rfl
                · exact absurd root notAbsolute
                · exact absurd root notRelative
              exact ⟨save.1, save.2, absent, s.2.1⟩

theorem unsafe_home_fails_closed (f : Facts) (root : f.root = .absent)
    (home : f.home = .unsafeHome) :
    (policy f).outcome ≠ .proceed ∧ (policy f).dirCreated = false ∧ (policy f).db = .none := by
  unfold policy
  by_cases retire : f.verb = .retireHistory <;>
    cases badOutput f <;> cases badPayload f <;> simp [retire, root, home, refused]

theorem payload_sources_exclusive (f : Facts) (both : f.payload = .both) :
    (policy f).outcome = .usageBad := by
  have bad : badPayload f = true := by simp [badPayload, both]
  unfold policy
  cases badOutput f <;> simp [bad, refused]

theorem settle_creates_nothing (f : Facts) (c : Choice) (verb : f.verb ≠ .save)
    (absent : f.dbExists = false) :
    (settle f c).db = .none ∨ (settle f c).db = .use := by
  have never : absentAction f.verb f.hasLinks ≠ .create := fun h => verb (create_only_save _ _ h).1
  unfold settle
  rw [absent]
  cases action : absentAction f.verb f.hasLinks
  · exact absurd action never
  all_goals exact Or.inl rfl

theorem absent_reads_create_nothing (f : Facts) (verb : f.verb ≠ .save)
    (absent : f.dbExists = false) :
    (policy f).db ≠ .create ∧ (policy f).dirCreated = false := by
  constructor
  · intro h
    have settled : ∀ c, (settle f c).db ≠ .create := by
      intro c created
      cases settle_creates_nothing f c verb absent with
      | inl untouched => rw [untouched] at created; cases created
      | inr used => rw [used] at created; cases created
    unfold policy at h
    repeat' split at h
    all_goals first | exact settled _ h | cases h
  · cases created : (policy f).dirCreated
    · rfl
    · exact absurd (only_ambient_save_creates f created).1 verb

theorem output_rules (f : Facts) :
    (f.output = .text → (policy f).outcome = .usageBad) ∧
    (f.output = .json → versioned f.verb = true → badOutput f = false) := by
  constructor
  · intro text
    have bad : badOutput f = true := by simp [badOutput, text]
    simp [policy, bad, refused]
  · intro json admitted
    simp [badOutput, json, admitted]

end MemoryDefaults
