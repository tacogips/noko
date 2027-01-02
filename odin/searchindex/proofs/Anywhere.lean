import Std

/-!
# Search-index induction from arbitrary tuples

The contracts below concern this Lean interpretation. Acceptance still requires
a checked correspondence to the typed Quint source, exact mutation, harness,
and generated guards, and independent Raven native evidence.

* Every tuple gives a defined initial row. An enabled row is inductive for
  its selected frame. Every raw choice gives a defined successor. The strong
  frame preserves the entire inductive predicate, including history.
* The weak frame admits the documented failing pair and the strong frame
  excludes its predecessor. Bounded traces have exactly the constructed rows,
  including the depth-zero case, and there is no step at counter one.
* From blank, project each predecessor at depth at most seven to an anywhere
  tuple. This gives inductiveness through depth eight.
-/

namespace Searchindex.Anywhere

inductive Source where
  | board | notes
  deriving DecidableEq

inductive Key where
  | task | first | second
  deriving DecidableEq

structure Two (α : Type) where
  first : α
  second : α
  deriving DecidableEq

structure Three (α : Type) where
  first : α
  second : α
  third : α
  deriving DecidableEq

def Source.index : Source → Nat
  | .board => 0
  | .notes => 1

def Key.index : Key → Nat
  | .task => 0
  | .first => 1
  | .second => 2

def Key.source : Key → Source
  | .task => .board
  | _ => .notes

def Two.list (v : Two α) : List α := [v.first, v.second]
def Three.list (v : Three α) : List α := [v.first, v.second, v.third]

def Two.get (v : Two α) : Source → α
  | .board => v.first
  | .notes => v.second

def Two.put (v : Two α) (i : Source) (x : α) : Two α :=
  match i with
  | .board => { v with first := x }
  | .notes => { v with second := x }

def Three.get (v : Three α) : Key → α
  | .task => v.first
  | .first => v.second
  | .second => v.third

def Three.put (v : Three α) (i : Key) (x : α) : Three α :=
  match i with
  | .task => { v with first := x }
  | .first => { v with second := x }
  | .second => { v with third := x }

theorem source_index (v : Two α) (i : Source) : i.index < v.list.length := by
  cases i <;> change _ < 2 <;> decide

theorem key_index (v : Three α) (i : Key) : i.index < v.list.length := by
  cases i <;> change _ < 3 <;> decide

theorem source_get (v : Two α) (i : Source) :
    v.list[i.index]'(source_index v i) = v.get i := by
  cases i <;> rfl

theorem key_get (v : Three α) (i : Key) :
    v.list[i.index]'(key_index v i) = v.get i := by
  cases i <;> rfl

theorem source_put (v : Two α) (i : Source) (x : α) :
    v.list.set i.index x = (v.put i x).list := by
  cases i <;> rfl

theorem key_put (v : Three α) (i : Key) (x : α) :
    v.list.set i.index x = (v.put i x).list := by
  cases i <;> rfl

structure Src where
  ver : Int
  img : Int
  available : Bool
  deriving DecidableEq

structure World where
  sources : Two Src
  present : Three Bool
  content : Three Int
  perm : Two Int
  principal : Int
  epoch : Int
  active : Bool
  deriving DecidableEq

structure Head where
  hasHead : Bool
  gen : Int
  sources : Two Src
  principal : Int
  epoch : Int
  keys : Three Bool
  content : Three Int
  deriving DecidableEq

structure Shadow where
  on : Bool
  gen : Int
  base : Int
  mode : Int
  target : Head
  lit : Three Bool
  word : Three Bool
  litdone : Bool
  worddone : Bool
  deriving DecidableEq

structure Book where
  head : Head
  sh : Shadow
  gens : List Int
  nextgen : Int
  pin : Int
  pinv : Head
  pending : Bool
  prior : Head
  deriving DecidableEq

structure Snapshot where
  w : World
  book : Book
  deriving DecidableEq

structure State where
  snap : Snapshot
  visible : List Int
  deriving DecidableEq

inductive Input where
  | init
  | add (key : Key) | edit (key : Key) | remove (key : Key)
  | replace (src : Source) | rollback (src : Source)
  | revoke | restore
  | regrant (src : Source) (grant : Bool)
  | capture (sync : Bool)
  | buildLit | buildWord | interrupt
  | publish (fault : Bool) | rival | pin | release
  | query (pinned : Bool) (scope : Key)
  | cleanup | principal (src : Source) | source (src : Source) (available : Bool)
  | recover (restart : Bool) (choice : Key)
  deriving DecidableEq

def bit (b : Bool) : Int := if b then 1 else 0

structure InputFields where
  op : String
  a : Int
  b : Int
  deriving DecidableEq

def Input.fields : Input → InputFields
  | .init => ⟨"init", 0, 0⟩
  | .add k => ⟨"add", k.index, 0⟩
  | .edit k => ⟨"edit", k.index, 0⟩
  | .remove k => ⟨"remove", k.index, 0⟩
  | .replace i => ⟨"replace", i.index, 0⟩
  | .rollback i => ⟨"rollback", i.index, 0⟩
  | .revoke => ⟨"revoke", 0, 0⟩
  | .restore => ⟨"restore", 0, 0⟩
  | .regrant i b => ⟨"regrant", i.index, bit b⟩
  | .capture b => ⟨"capture", bit b, 0⟩
  | .buildLit => ⟨"build_lit", 0, 0⟩
  | .buildWord => ⟨"build_word", 0, 0⟩
  | .interrupt => ⟨"interrupt", 0, 0⟩
  | .publish b => ⟨"publish", bit b, 0⟩
  | .rival => ⟨"rival", 0, 0⟩
  | .pin => ⟨"pin", 0, 0⟩
  | .release => ⟨"release", 0, 0⟩
  | .query b k => ⟨"query", bit b, k.index⟩
  | .cleanup => ⟨"cleanup", 0, 0⟩
  | .principal i => ⟨"principal", i.index, 0⟩
  | .source i b => ⟨"source", i.index, bit b⟩
  | .recover b k => ⟨"recover", bit b, k.index⟩

inductive Status where
  | ok | unavailable | denied | incomplete | pins | grant | base | publish
  | missing | refused | apply | uncertain | widening | revoked | stale | allow
  deriving DecidableEq

def Status.text : Status → String
  | .ok => "Ok"
  | .unavailable => "Unavailable"
  | .denied => "Denied"
  | .incomplete => "Incomplete"
  | .pins => "Pins"
  | .grant => "Grant"
  | .base => "Base"
  | .publish => "Publish"
  | .missing => "Missing"
  | .refused => "Refused"
  | .apply => "Apply"
  | .uncertain => "Uncertain"
  | .widening => "Widening"
  | .revoked => "Revoked"
  | .stale => "Stale"
  | .allow => "Allow"

structure Out where
  state : State
  status : Status
  deriving DecidableEq

structure Row where
  cur : State
  prev : State
  inp : Input
  status : Status
  deriving DecidableEq

structure Bounded where
  row : Row
  used : Nat
  deriving DecidableEq

structure Raw where
  selector : Fin 22
  a : Fin 3
  b : Fin 3

def Raw.signed (r : Raw) : Int × Int × Int :=
  (r.selector.val, r.a.val, r.b.val)

theorem raw_exact (k a b : Int) :
    (∃ r : Raw, r.signed = (k, a, b)) ↔
    (0 ≤ k ∧ k ≤ 21) ∧ (0 ≤ a ∧ a ≤ 2) ∧ (0 ≤ b ∧ b ≤ 2) := by
  constructor
  · rintro ⟨⟨⟨i, hi⟩, ⟨j, hj⟩, ⟨l, hl⟩⟩, eq⟩
    change ((i : Int), (j : Int), (l : Int)) = (k, a, b) at eq
    have ek := congrArg Prod.fst eq
    have ea := congrArg (fun x : Int × Int × Int => x.2.1) eq
    have eb := congrArg (fun x : Int × Int × Int => x.2.2) eq
    change (i : Int) = k at ek
    change (j : Int) = a at ea
    change (l : Int) = b at eb
    omega
  · rintro ⟨⟨klo, khi⟩, ⟨alo, ahi⟩, ⟨blo, bhi⟩⟩
    have ek : (k.toNat : Int) = k := by omega
    have ea : (a.toNat : Int) = a := by omega
    have eb : (b.toNat : Int) = b := by omega
    exact ⟨⟨⟨k.toNat, by omega⟩, ⟨a.toNat, by omega⟩, ⟨b.toNat, by omega⟩⟩,
      by simp [Raw.signed, ek, ea, eb]⟩

def rawKey (i : Fin 3) : Key :=
  match i.val with
  | 0 => .task
  | 1 => .first
  | _ => .second

def parity (i : Fin 3) : Bool := i.val % 2 == 1
def rawSource (i : Fin 3) : Source := if parity i then .notes else .board

theorem mod_two_nonzero : (2 : Int) ≠ 0 := by decide

theorem key_choice_exact (i : Fin 3) : (rawKey i).index = i.val := by
  obtain ⟨n, hn⟩ := i
  have h : n = 0 ∨ n = 1 ∨ n = 2 := by omega
  rcases h with rfl | rfl | rfl <;> rfl

theorem modulo_choice_exact (i : Fin 3) :
    bit (parity i) = (i.val : Int) % 2 ∧
    ((rawSource i).index : Int) = (i.val : Int) % 2 := by
  obtain ⟨n, hn⟩ := i
  have h : n = 0 ∨ n = 1 ∨ n = 2 := by omega
  rcases h with rfl | rfl | rfl <;> simp [bit, rawSource, parity, Source.index] <;> decide

def choose (r : Raw) : Input :=
  match r.selector.val with
  | 0 => .add (rawKey r.a)
  | 1 => .edit (rawKey r.a)
  | 2 => .remove (rawKey r.a)
  | 3 => .replace (rawSource r.a)
  | 4 => .rollback (rawSource r.a)
  | 5 => .revoke
  | 6 => .restore
  | 7 => .regrant (rawSource r.a) (parity r.b)
  | 8 => .capture (parity r.a)
  | 9 => .buildLit
  | 10 => .buildWord
  | 11 => .interrupt
  | 12 => .publish false
  | 13 => .rival
  | 14 => .pin
  | 15 => .release
  | 16 => .query (parity r.a) (rawKey r.b)
  | 17 => .cleanup
  | 18 => .principal (rawSource r.a)
  | 19 => .source (rawSource r.a) (parity r.b)
  | 20 => .recover (parity r.a) (rawKey r.b)
  | _ => .publish true

-- The original three-field tuples retain both publish selectors and all
-- modulo aliases. The final arm can only be selector 21 for a Raw choice.
def chooseFields (k : Nat) (a b : Int) : InputFields :=
  match k with
  | 0 => ⟨"add", a, 0⟩
  | 1 => ⟨"edit", a, 0⟩
  | 2 => ⟨"remove", a, 0⟩
  | 3 => ⟨"replace", a % 2, 0⟩
  | 4 => ⟨"rollback", a % 2, 0⟩
  | 5 => ⟨"revoke", 0, 0⟩
  | 6 => ⟨"restore", 0, 0⟩
  | 7 => ⟨"regrant", a % 2, b % 2⟩
  | 8 => ⟨"capture", a % 2, 0⟩
  | 9 => ⟨"build_lit", 0, 0⟩
  | 10 => ⟨"build_word", 0, 0⟩
  | 11 => ⟨"interrupt", 0, 0⟩
  | 12 => ⟨"publish", 0, 0⟩
  | 13 => ⟨"rival", 0, 0⟩
  | 14 => ⟨"pin", 0, 0⟩
  | 15 => ⟨"release", 0, 0⟩
  | 16 => ⟨"query", a % 2, b⟩
  | 17 => ⟨"cleanup", 0, 0⟩
  | 18 => ⟨"principal", a % 2, 0⟩
  | 19 => ⟨"source", a % 2, b % 2⟩
  | 20 => ⟨"recover", a % 2, b⟩
  | _ => ⟨"publish", 1, 0⟩

theorem choose_exact (r : Raw) :
    (choose r).fields = chooseFields r.selector.val r.a.val r.b.val := by
  obtain ⟨⟨k, hk⟩, a, b⟩ := r
  have h : k = 0 ∨ k = 1 ∨ k = 2 ∨ k = 3 ∨ k = 4 ∨ k = 5 ∨ k = 6 ∨ k = 7 ∨ k = 8 ∨ k = 9 ∨ k = 10 ∨ k = 11 ∨ k = 12 ∨ k = 13 ∨ k = 14 ∨ k = 15 ∨ k = 16 ∨ k = 17 ∨ k = 18 ∨ k = 19 ∨ k = 20 ∨ k = 21 := by omega
  rcases h with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;>
    simp [choose, chooseFields, Input.fields, key_choice_exact, (modulo_choice_exact a).1,
      (modulo_choice_exact a).2, (modulo_choice_exact b).1] <;> rfl

def absent : Src := ⟨0, 0, false⟩
def none3 : Three Bool := ⟨false, false, false⟩
def nohead : Head := ⟨false, 0, ⟨absent, absent⟩, 0, 0, none3, ⟨0, 0, 0⟩⟩
def noshadow : Shadow := ⟨false, 0, 0, 0, nohead, none3, none3, false, false⟩
def world0 : World :=
  ⟨⟨⟨1, 1, true⟩, ⟨1, 1, true⟩⟩, ⟨true, true, true⟩, ⟨1, 1, 1⟩, ⟨1, 1⟩, 1, 1, true⟩
def blank : State := ⟨⟨world0, ⟨nohead, noshadow, [], 1, 0, nohead, false, nohead⟩⟩, []⟩

def initial (s : State) : Row := ⟨s, s, .init, .ok⟩
def keep (s : Snapshot) (status : Status) : Out := ⟨⟨s, []⟩, status⟩

def eligible (w : World) (k : Key) : Bool :=
  w.present.get k && (w.sources.get k.source).available && w.active &&
    decide (w.perm.get k.source = 1)

def keysNow (w : World) : Three Bool :=
  ⟨eligible w .task, eligible w .first, eligible w .second⟩

def bump (w : World) (k : Key) (present : Bool) : World :=
  let old := w.sources.get k.source
  { w with sources := w.sources.put k.source { old with ver := old.ver + 1, img := old.img + 1 }
           present := w.present.put k present
           content := w.content.put k (w.content.get k + 1) }

def eitherSource (p : Source → Bool) : Bool := p .board || p .notes

def syncVerdict (base target : Head) : Status :=
  if !base.hasHead then .missing
  else if decide (base.principal ≠ target.principal) ||
    eitherSource (fun i => decide ((base.sources.get i).available ≠ (target.sources.get i).available))
  then .refused
  else if eitherSource (fun i => (target.sources.get i).available &&
    decide ((target.sources.get i).ver < (base.sources.get i).ver))
  then .refused
  else if target.epoch < base.epoch then .refused
  else if eitherSource (fun i => (target.sources.get i).available &&
    decide ((target.sources.get i).ver = (base.sources.get i).ver) &&
    decide ((target.sources.get i).img ≠ (base.sources.get i).img))
  then .refused
  else .apply

def wantOf : Key → Two Bool
  | .task => ⟨true, true⟩
  | .first => ⟨true, false⟩
  | .second => ⟨false, true⟩

def readVerdict (h : Head) (now : World) (want : Two Bool) : Status :=
  if !h.hasHead then .missing
  else if eitherSource (fun i => want.get i && !(h.sources.get i).available) then .widening
  else if !now.active then .revoked
  else if h.epoch ≠ now.epoch ∨ h.principal ≠ now.principal then .stale
  else if eitherSource (fun i => want.get i && decide (h.sources.get i ≠ now.sources.get i))
  then .stale
  else .allow

def targetOf (w : World) (g : Int) : Head :=
  ⟨true, g, w.sources, w.principal, w.epoch, keysNow w, w.content⟩

def baseOf (h : Head) : Int := if h.hasHead then h.gen else 0

def captureBook (s : Snapshot) (sync : Bool) : Book :=
  let b := s.book
  { b with sh := ⟨true, b.nextgen, baseOf b.head, bit sync, targetOf s.w b.nextgen,
                   none3, none3, false, false⟩
           nextgen := b.nextgen + 1
           gens := b.gens ++ [b.nextgen] }

def doCapture (s : Snapshot) (sync : Bool) : Out :=
  if s.book.sh.on then keep s .unavailable
  else if !s.w.active then keep s .denied
  else
    let verdict := syncVerdict s.book.head (targetOf s.w s.book.nextgen)
    if sync && decide (verdict ≠ .apply) then keep s verdict
    else keep { s with book := captureBook s sync } .ok

def pubVerdict (lit word ver pins grant base : Bool) : Status :=
  if !(lit && word && ver) then .incomplete
  else if !pins then .pins
  else if !grant then .grant
  else if !base then .base
  else .publish

def guard (s : Snapshot) : Status :=
  let sh := s.book.sh
  pubVerdict sh.litdone sh.worddone
    ((!sh.litdone || decide (sh.lit = sh.target.keys)) &&
      (!sh.worddone || decide (sh.word = sh.target.keys)))
    (decide (sh.target.sources = s.w.sources))
    (decide (sh.target.principal = s.w.principal) &&
      decide (sh.target.epoch = s.w.epoch) && s.w.active)
    (decide (baseOf s.book.head = sh.base))

def installAllowed (s : Snapshot) : Prop :=
  let b := s.book
  b.pending = false ∧ b.sh.on = true ∧ b.sh.litdone = true ∧ b.sh.worddone = true ∧
  b.sh.lit = b.sh.target.keys ∧ b.sh.word = b.sh.target.keys ∧
  s.w.sources = b.sh.target.sources ∧ s.w.active = true ∧
  s.w.principal = b.sh.target.principal ∧ s.w.epoch = b.sh.target.epoch ∧
  baseOf b.head = b.sh.base

def discardBook (b : Book) : Book :=
  { b with sh := noshadow, gens := b.gens.filter (fun g => decide (g ≠ b.sh.gen)) }

def installBook (b : Book) (fault : Bool) : Book :=
  let installed := { b with head := b.sh.target, sh := noshadow }
  if fault then { installed with pending := true, prior := b.head } else installed

def doPublish (s : Snapshot) (fault : Bool) : Out :=
  if !s.book.sh.on then keep s .unavailable
  else if guard s ≠ .publish then
    keep { s with book := discardBook s.book } (guard s)
  else keep { s with book := installBook s.book fault } (if fault then .uncertain else .ok)

def recoverBook (b : Book) (restart : Bool) (choice : Key) : Book :=
  if !restart then { b with pending := false, prior := nohead }
  else if choice = .second then b
  else { b with head := if choice = .task then b.prior else b.head
                pin := 0, pinv := nohead, pending := false, prior := nohead }

def recover (s : Snapshot) (restart : Bool) (choice : Key) : Out :=
  keep { s with book := recoverBook s.book restart choice }
    (if restart && decide (choice = .second) then .refused else .ok)

def inScope (scope k : Key) : Bool :=
  match scope with
  | .task => true
  | .first => decide (k.source = .board)
  | .second => decide (k.source = .notes)

def queryMatch (w : World) (h : Head) (scope k : Key) : Bool :=
  inScope scope k && h.keys.get k && decide (h.content.get k = w.content.get k) && eligible w k

def keyId (k : Key) : Int := (k.index : Int) + 1

def hits (w : World) (h : Head) (scope : Key) : List Int :=
  ([Key.task, .first, .second].filter (queryMatch w h scope)).map keyId

def doQuery (s : Snapshot) (pinned : Bool) (scope : Key) : Out :=
  if pinned && decide (s.book.pin = 0) then keep s .unavailable
  else
    let h := if pinned then s.book.pinv else s.book.head
    let verdict := readVerdict h s.w (wantOf scope)
    if verdict ≠ .allow then keep s verdict
    else ⟨⟨s, hits s.w h scope⟩, .ok⟩

def rivalBook (s : Snapshot) : Book :=
  let b := s.book
  { b with head := targetOf s.w b.nextgen, nextgen := b.nextgen + 1
           gens := b.gens ++ [b.nextgen] }

def retain (b : Book) (g : Int) : Bool :=
  (b.head.hasHead && decide (g = b.head.gen)) || decide (g = b.pin)

def cleanBook (b : Book) : Book :=
  { b with gens := b.gens.filter (retain b) }

def readyAdvance (s : Snapshot) (a : Input) : Out :=
  let b := s.book
  match a with
  | .principal i => keep { s with w := { s.w with principal := (i.index : Int) + 1 } } .ok
  | .source i available =>
    let old := s.w.sources.get i
    let sources := s.w.sources.put i { old with available := available }
    keep { s with w := { s.w with sources := sources } } .ok
  | .add k => keep { s with w := bump s.w k true } .ok
  | .edit k => keep { s with w := bump s.w k (s.w.present.get k) } .ok
  | .remove k => keep { s with w := bump s.w k false } .ok
  | .replace i =>
    let old := s.w.sources.get i
    keep { s with w := { s.w with sources := s.w.sources.put i { old with img := old.img + 1 } } } .ok
  | .rollback i =>
    let old := s.w.sources.get i
    if old.ver = 0 then keep s .unavailable
    else
      let sources := s.w.sources.put i { old with ver := old.ver - 1, img := old.img + 1 }
      keep { s with w := { s.w with sources := sources } } .ok
  | .revoke => keep { s with w := { s.w with active := false, epoch := s.w.epoch + 1 } } .ok
  | .restore => keep { s with w := { s.w with active := true, epoch := s.w.epoch + 1 } } .ok
  | .regrant i grant =>
    keep { s with w := { s.w with perm := s.w.perm.put i (bit grant), epoch := s.w.epoch + 1 } } .ok
  | .capture sync => doCapture s sync
  | .buildLit =>
    if !b.sh.on || b.sh.litdone then keep s .unavailable
    else keep { s with book := { b with sh := { b.sh with lit := b.sh.target.keys, litdone := true } } } .ok
  | .buildWord =>
    if !b.sh.on || !b.sh.litdone || b.sh.worddone then keep s .unavailable
    else keep { s with book := { b with sh := { b.sh with word := b.sh.target.keys, worddone := true } } } .ok
  | .interrupt =>
    if !b.sh.on then keep s .unavailable
    else keep { s with book := { b with sh := noshadow } } .ok
  | .publish fault => doPublish s fault
  | .rival => keep { s with book := rivalBook s } .ok
  | .pin =>
    if !b.head.hasHead || decide (b.pin ≠ 0) then keep s .unavailable
    else keep { s with book := { b with pin := b.head.gen, pinv := b.head } } .ok
  | .release =>
    if b.pin = 0 then keep s .unavailable
    else keep { s with book := { b with pin := 0, pinv := nohead } } .ok
  | .query pinned scope => doQuery s pinned scope
  | .cleanup =>
    if b.sh.on then keep s .unavailable
    else keep { s with book := cleanBook b } .ok
  | .recover _ _ | .init => keep s .unavailable

def advance (s : Snapshot) (a : Input) : Out :=
  if s.book.pending then
    match a with
    | .recover restart choice => recover s restart choice
    | _ => keep s .unavailable
  else readyAdvance s a

def act (s : State) (a : Input) : Row :=
  let d := advance s.snap a
  ⟨d.state, s, a, d.status⟩

def Ledger (b : Book) : Prop :=
  1 ≤ b.nextgen ∧ ∀ g ∈ b.gens, 1 ≤ g ∧ g < b.nextgen

def HeadKept (b : Book) : Prop := b.head.hasHead = true → b.head.gen ∈ b.gens
def PinKept (b : Book) : Prop :=
  b.pin ≠ 0 → b.pin ∈ b.gens ∧ b.pinv.hasHead = true ∧ b.pinv.gen = b.pin
def Pending (b : Book) : Prop :=
  b.pending = true → b.head.hasHead = true ∧ b.sh.on = false ∧
    (b.prior.hasHead = true → b.prior.gen ∈ b.gens)
def ShadowKept (strong : Bool) (b : Book) : Prop :=
  b.sh.on = true → b.sh.target.hasHead = true ∧ b.sh.target.gen = b.sh.gen ∧
    b.sh.gen ∈ b.gens ∧ b.sh.gen ≠ b.pin ∧
    (strong = true → b.head.hasHead = true → b.head.gen ≠ b.sh.gen)

def Frame (strong : Bool) (b : Book) : Prop :=
  Ledger b ∧ 0 ≤ b.pin ∧ HeadKept b ∧ PinKept b ∧ Pending b ∧ ShadowKept strong b

def has (xs : List Int) (g : Int) : Bool := xs.any (fun x => decide (x = g))

theorem has_exact (xs : List Int) (g : Int) : has xs g = true ↔ g ∈ xs := by
  induction xs with
  | nil => simp [has]
  | cons x xs ih =>
    simp only [has, List.any_cons, Bool.or_eq_true, decide_eq_true_eq, List.mem_cons]
    change (x = g ∨ has xs g = true) ↔ (g = x ∨ g ∈ xs)
    rw [ih]
    exact or_congr ⟨Eq.symm, Eq.symm⟩ Iff.rfl

def frameCheck (strong : Bool) (b : Book) : Bool :=
  decide (1 ≤ b.nextgen) && decide (0 ≤ b.pin) &&
  b.gens.all (fun g => decide (1 ≤ g) && decide (g < b.nextgen)) &&
  (!b.head.hasHead || has b.gens b.head.gen) &&
  (decide (b.pin = 0) || (has b.gens b.pin && b.pinv.hasHead && decide (b.pinv.gen = b.pin))) &&
  (!b.pending || (b.head.hasHead && !b.sh.on && (!b.prior.hasHead || has b.gens b.prior.gen))) &&
  (!b.sh.on || (b.sh.target.hasHead && decide (b.sh.target.gen = b.sh.gen) &&
    has b.gens b.sh.gen && decide (b.sh.gen ≠ b.pin) &&
    (!strong || (!b.head.hasHead || decide (b.head.gen ≠ b.sh.gen)))))

private theorem bool_implies (x y : Bool) : (!x || y) = true ↔ (x = true → y = true) := by
  cases x <;> cases y <;> decide

private theorem zero_implies (x : Int) (y : Bool) :
    (decide (x = 0) || y) = true ↔ (x ≠ 0 → y = true) := by
  by_cases eq : x = 0 <;> simp [eq]

private theorem bounds_all (xs : List Int) (next : Int) :
    (xs.all (fun g => decide (1 ≤ g) && decide (g < next))) = true ↔
    ∀ g ∈ xs, 1 ≤ g ∧ g < next := by
  induction xs with
  | nil => simp
  | cons x xs ih =>
    simp only [List.all_cons, Bool.and_eq_true, decide_eq_true_eq, ih]
    constructor
    · rintro ⟨⟨lo, hi⟩, tail⟩ g m
      rcases List.mem_cons.mp m with rfl | m
      · exact ⟨lo, hi⟩
      · exact tail g m
    · intro all
      exact ⟨all x (by simp), fun g m => all g (List.mem_cons.mpr (.inr m))⟩

theorem frame_check_exact (strong : Bool) (b : Book) :
    frameCheck strong b = true ↔ Frame strong b := by
  simp only [frameCheck, bool_implies, zero_implies, bounds_all, Bool.and_eq_true,
    decide_eq_true_eq, has_exact, Bool.not_eq_true', Frame, Ledger, HeadKept, PinKept,
    Pending, ShadowKept, and_assoc, and_left_comm, and_comm]

def HeadChange (prev : Snapshot) : Input → Status → Prop
  | .rival, _ => True
  | .publish _, st => st = .ok ∨ st = .uncertain
  | .recover true .task, st => prev.book.pending = true ∧ st = .ok
  | _, _ => False

def PublishRule (s : Snapshot) (t : Book) (a : Input) (st : Status) : Prop :=
  match a with
  | .publish fault =>
    (st = .ok ↔ installAllowed s ∧ fault = false) ∧
    (st = .uncertain ↔ installAllowed s ∧ fault = true) ∧
    t.head = (if st = .ok ∨ st = .uncertain then s.book.sh.target else s.book.head) ∧
    (st = .uncertain → t.pending = true ∧ t.prior = s.book.head ∧ t.gens = s.book.gens)
  | _ => True

def RecoveryRule (b t : Book) (a : Input) (st : Status) : Prop :=
  match a with
  | .recover restart choice =>
    st = .ok → b.pending = true ∧ t.pending = false ∧ t.gens = b.gens ∧
      t.head = (if restart && decide (choice = .task) then b.prior else b.head) ∧
      (restart = true → t.pin = 0)
  | _ => True

def History (s : Snapshot) (t : Book) (a : Input) (st : Status) : Prop :=
  let b := s.book
  (t.head ≠ b.head → HeadChange s a st) ∧
  PublishRule s t a st ∧ RecoveryRule b t a st ∧
  (b.pending = true → st ≠ .ok → t.pending = true ∧ t.prior = b.prior ∧ t.head = b.head) ∧
  (b.pin ≠ 0 → t.pin ≠ 0 → t.pin = b.pin ∧ t.pinv = b.pinv) ∧
  (a = .interrupt → t.head = b.head)

def IsQuery : Input → Prop
  | .query _ _ => True
  | _ => False

def Visible (s : State) (a : Input) (st : Status) : Prop :=
  (st ≠ .ok → s.visible = []) ∧
  (s.visible ≠ [] → IsQuery a) ∧
  (∀ id ∈ s.visible, ∃ k, keyId k = id ∧ eligible s.snap.w k = true) ∧
  (IsQuery a → st = .revoked ∨ st = .stale → s.visible = [])

def Safe (r : Row) : Prop :=
  let b := r.cur.snap.book
  HeadKept b ∧ (b.pin ≠ 0 → b.pin ∈ b.gens) ∧ (b.sh.on = true → b.sh.gen ∈ b.gens) ∧
  History r.prev.snap b r.inp r.status ∧ Visible r.cur r.inp r.status

def Inductive (strong : Bool) (r : Row) : Prop :=
  Safe r ∧ Frame strong r.cur.snap.book

theorem install_iff_guard (s : Snapshot) :
    installAllowed s ↔ s.book.pending = false ∧ s.book.sh.on = true ∧ guard s = .publish := by
  have pv (l w v p g b : Bool) :
      pubVerdict l w v p g b = .publish ↔
      l = true ∧ w = true ∧ v = true ∧ p = true ∧ g = true ∧ b = true := by
    cases l <;> cases w <;> cases v <;> cases p <;> cases g <;> cases b <;> decide
  simp only [installAllowed, guard, pv]
  constructor
  · rintro ⟨pending, on, lit, word, litKeys, wordKeys, sources, active, principal, epoch, base⟩
    exact ⟨pending, on, lit, word, by simp [litKeys, wordKeys],
      by simp [sources.symm], by simp [principal.symm, epoch.symm, active], by simp [base]⟩
  · rintro ⟨pending, on, lit, word, verified, sources, grant, base⟩
    have keys : s.book.sh.lit = s.book.sh.target.keys ∧ s.book.sh.word = s.book.sh.target.keys := by
      simpa [lit, word] using verified
    have granted : (s.book.sh.target.principal = s.w.principal ∧
        s.book.sh.target.epoch = s.w.epoch) ∧ s.w.active = true := by
      simpa only [Bool.and_eq_true, decide_eq_true_eq] using grant
    exact ⟨pending, on, lit, word, keys.1, keys.2, (of_decide_eq_true sources).symm,
      granted.2, granted.1.1.symm, granted.1.2.symm, of_decide_eq_true base⟩

private theorem fresh (b : Book) (h : Ledger b) (g : Int) (hg : g ∈ b.gens) :
    g ≠ b.nextgen := by
  have := (h.2 g hg).2
  omega

private theorem allocatedLedger {b : Book} (h : Ledger b) :
    1 ≤ b.nextgen + 1 ∧ ∀ g ∈ b.gens ++ [b.nextgen], 1 ≤ g ∧ g < b.nextgen + 1 := by
  refine ⟨by have := h.1; omega, ?_⟩
  intro g hg
  rcases List.mem_append.mp hg with old | last
  · have := h.2 g old
    omega
  · have eq : g = b.nextgen := by simpa using last
    have := h.1
    omega

private theorem freshPin {b : Book} (h : Ledger b) (hp : PinKept b) : b.nextgen ≠ b.pin := by
  by_cases z : b.pin = 0
  · have := h.1
    omega
  · exact Ne.symm (fresh b h b.pin (hp z).1)

private theorem captureFrame (s : Snapshot) (sync : Bool) (f : Frame true s.book)
    (ready : s.book.pending = false) : Frame true (captureBook s sync) := by
  obtain ⟨ledger, pin, head, pinned, _, _⟩ := f
  refine ⟨allocatedLedger ledger, pin, ?_, ?_, ?_, ?_⟩
  · exact fun e => List.mem_append_left _ (head e)
  · intro nonzero
    obtain ⟨mem, hasHead, id⟩ := pinned nonzero
    exact ⟨List.mem_append_left _ mem, hasHead, id⟩
  · simp [Pending, captureBook, ready]
  · intro _
    refine ⟨rfl, rfl, List.mem_append_right _ (by simp [captureBook]), freshPin ledger pinned, ?_⟩
    exact fun _ e => fresh s.book ledger s.book.head.gen (head e)

private theorem rivalFrame (s : Snapshot) (f : Frame true s.book)
    (ready : s.book.pending = false) : Frame true (rivalBook s) := by
  obtain ⟨ledger, pin, _, pinned, _, shadow⟩ := f
  refine ⟨allocatedLedger ledger, pin, ?_, ?_, ?_, ?_⟩
  · exact fun _ => List.mem_append_right _ (by simp [rivalBook, targetOf])
  · intro nonzero
    obtain ⟨mem, hasHead, id⟩ := pinned nonzero
    exact ⟨List.mem_append_left _ mem, hasHead, id⟩
  · simp [Pending, rivalBook, ready]
  · intro on
    obtain ⟨hasHead, id, mem, sep, _⟩ := shadow on
    exact ⟨hasHead, id, List.mem_append_left _ mem, sep,
      fun _ _ => Ne.symm (fresh s.book ledger s.book.sh.gen mem)⟩

private theorem discardFrame {b : Book} (f : Frame true b) (on : b.sh.on = true)
    (ready : b.pending = false) : Frame true (discardBook b) := by
  obtain ⟨ledger, pin, head, pinned, _, shadow⟩ := f
  obtain ⟨_, _, _, sep, distinct⟩ := shadow on
  refine ⟨⟨ledger.1, fun g m => ledger.2 g (List.mem_filter.mp m).1⟩, pin, ?_, ?_, ?_, ?_⟩
  · intro e
    exact List.mem_filter.mpr ⟨head e, decide_eq_true (distinct rfl e)⟩
  · intro nz
    obtain ⟨mem, hasHead, id⟩ := pinned nz
    exact ⟨List.mem_filter.mpr ⟨mem, decide_eq_true (Ne.symm sep)⟩, hasHead, id⟩
  · simp [Pending, discardBook, ready]
  · simp [ShadowKept, discardBook, noshadow]

private theorem installFrame {b : Book} (f : Frame true b) (on : b.sh.on = true)
    (ready : b.pending = false) (fault : Bool) : Frame true (installBook b fault) := by
  obtain ⟨ledger, pin, head, pinned, _, shadow⟩ := f
  obtain ⟨hasHead, id, mem, _, _⟩ := shadow on
  have targetMem : b.sh.target.gen ∈ b.gens := id.symm ▸ mem
  cases fault
  · refine ⟨ledger, pin, fun _ => targetMem, pinned, ?_, ?_⟩
    · simp [Pending, installBook, ready]
    · simp [ShadowKept, installBook, noshadow]
  · exact ⟨ledger, pin, fun _ => targetMem, pinned, fun _ => ⟨hasHead, rfl, head⟩,
      by simp [ShadowKept, installBook, noshadow]⟩

private theorem recoverFrame {b : Book} (f : Frame true b) (pending : b.pending = true)
    (restart : Bool) (choice : Key) : Frame true (recoverBook b restart choice) := by
  obtain ⟨ledger, pin, head, pinned, hp, shadow⟩ := f
  obtain ⟨_, off, prior⟩ := hp pending
  cases restart
  · exact ⟨ledger, pin, head, pinned, by simp [Pending, recoverBook], shadow⟩
  · cases choice
    · exact ⟨ledger, (by decide : (0 : Int) ≤ 0), prior, by simp [PinKept, recoverBook],
        by simp [Pending, recoverBook], by simp [ShadowKept, recoverBook, off]⟩
    · exact ⟨ledger, (by decide : (0 : Int) ≤ 0), head, by simp [PinKept, recoverBook],
        by simp [Pending, recoverBook], by simp [ShadowKept, recoverBook, off]⟩
    · exact ⟨ledger, pin, head, pinned, hp, shadow⟩

private theorem interruptFrame {b : Book} (f : Frame true b)
    (ready : b.pending = false) : Frame true { b with sh := noshadow } := by
  obtain ⟨ledger, pin, head, pinned, _, _⟩ := f
  exact ⟨ledger, pin, head, pinned, by simp [Pending, ready], by simp [ShadowKept, noshadow]⟩

private theorem pinFrame {b : Book} (f : Frame true b) (e : b.head.hasHead = true) :
    Frame true { b with pin := b.head.gen, pinv := b.head } := by
  obtain ⟨ledger, _, head, _, pending, shadow⟩ := f
  have positive : 1 ≤ b.head.gen := (ledger.2 _ (head e)).1
  exact ⟨ledger, by change 0 ≤ b.head.gen; omega, head, fun _ => ⟨head e, e, rfl⟩,
    pending, fun on => by
      obtain ⟨hasHead, gen, mem, _, separate⟩ := shadow on
      exact ⟨hasHead, gen, mem, Ne.symm (separate rfl e), separate⟩⟩

private theorem releaseFrame {b : Book} (f : Frame true b) :
    Frame true { b with pin := 0, pinv := nohead } := by
  obtain ⟨ledger, _, head, _, pending, shadow⟩ := f
  refine ⟨ledger, (by decide : (0 : Int) ≤ 0), head, by simp [PinKept], pending, ?_⟩
  intro on
  obtain ⟨hasHead, gen, mem, _, separate⟩ := shadow on
  have positive : 1 ≤ b.sh.gen := (ledger.2 _ mem).1
  exact ⟨hasHead, gen, mem, by change b.sh.gen ≠ 0; omega, separate⟩

private theorem cleanFrame {b : Book} (f : Frame true b) (off : b.sh.on = false)
    (ready : b.pending = false) : Frame true (cleanBook b) := by
  obtain ⟨ledger, pin, head, pinned, _, _⟩ := f
  refine ⟨⟨ledger.1, fun g m => ledger.2 g (List.mem_filter.mp m).1⟩, pin, ?_, ?_, ?_, ?_⟩
  · intro e
    change b.head.hasHead = true at e
    exact List.mem_filter.mpr ⟨head e, show retain b b.head.gen = true by simp [retain, e]⟩
  · intro nz
    obtain ⟨mem, hasHead, id⟩ := pinned nz
    exact ⟨List.mem_filter.mpr ⟨mem, show retain b b.pin = true by simp [retain]⟩, hasHead, id⟩
  · simp [Pending, cleanBook, ready]
  · simp [ShadowKept, cleanBook, off]

private theorem advance_ready (s : Snapshot) (a : Input) (ready : s.book.pending = false) :
    advance s a = readyAdvance s a := by
  simp only [advance, ready, Bool.false_eq_true, ite_false]

private theorem query_unblocked (s : Snapshot) (pinned : Bool) (scope : Key)
    (openRead : ¬ (pinned && decide (s.book.pin = 0)) = true) :
    doQuery s pinned scope =
      let h := if pinned then s.book.pinv else s.book.head
      let verdict := readVerdict h s.w (wantOf scope)
      if verdict ≠ .allow then keep s verdict
      else ⟨⟨s, hits s.w h scope⟩, .ok⟩ := by
  simp only [doQuery, openRead, Bool.false_eq_true, ite_false]

private theorem query_book (s : Snapshot) (pinned : Bool) (scope : Key) :
    (doQuery s pinned scope).state.snap.book = s.book := by
  by_cases blocked : (pinned && decide (s.book.pin = 0)) = true
  · simp only [doQuery, blocked, ite_true, keep]
  · cases pinned <;>
      simp only [query_unblocked s _ scope blocked, Bool.false_eq_true, ite_false, eq_self, ite_true] <;>
      split <;> rfl

theorem frame_advance (s : Snapshot) (a : Input) (f : Frame true s.book) :
    Frame true (advance s a).state.snap.book := by
  cases hp : s.book.pending
  · rw [advance_ready s a hp]
    cases a <;> simp only [readyAdvance]
    case rollback =>
      split <;> exact f
    case capture sync =>
      simp only [doCapture]
      split
      · exact f
      · split
        · exact f
        · split
          · exact f
          · exact captureFrame s sync f hp
    case buildLit => split <;> exact f
    case buildWord => split <;> exact f
    case interrupt =>
      split
      · exact f
      · exact interruptFrame f hp
    case publish fault =>
      cases on : s.book.sh.on
      · simpa [doPublish, on, keep] using f
      · simp only [doPublish, on, Bool.not_true, Bool.false_eq_true, ite_false]
        split
        · exact discardFrame f on hp
        · exact installFrame f on hp fault
    case rival => exact rivalFrame s f hp
    case pin =>
      cases he : s.book.head.hasHead
      · simpa [he, keep] using f
      · by_cases z : s.book.pin = 0
        · simpa [he, z, keep] using pinFrame f he
        · simpa [he, z, keep] using f
    case release =>
      split
      · exact f
      · exact releaseFrame f
    case query pinned scope =>
      rw [query_book s pinned scope]
      exact f
    case cleanup =>
      cases on : s.book.sh.on
      · simpa [on, keep] using cleanFrame f on hp
      · simpa [on, keep] using f
    all_goals exact f
  · cases a <;> (unfold advance; rw [hp])
    all_goals first | exact f | exact recoverFrame f hp _ _

private theorem guard_status (s : Snapshot) : guard s ≠ .ok ∧ guard s ≠ .uncertain := by
  have verdict (l w v p g b : Bool) :
      pubVerdict l w v p g b ≠ .ok ∧ pubVerdict l w v p g b ≠ .uncertain := by
    cases l <;> cases w <;> cases v <;> cases p <;> cases g <;> cases b <;> decide
  exact verdict _ _ _ _ _ _

private theorem publish_history (s : Snapshot) (fault : Bool) (hp : s.book.pending = false) :
    History s (doPublish s fault).state.snap.book (.publish fault) (doPublish s fault).status := by
  cases on : s.book.sh.on
  · have no : ¬ installAllowed s := by simp [install_iff_guard, on]
    simp [doPublish, on, keep, History, PublishRule, RecoveryRule, hp, no]
  · by_cases ok : guard s = .publish
    · have yes := (install_iff_guard s).2 ⟨hp, on, ok⟩
      cases fault <;>
        simp [doPublish, on, ok, keep, installBook, History, HeadChange,
          PublishRule, RecoveryRule, hp, yes]
    · have no : ¬ installAllowed s := by simp [install_iff_guard, ok]
      have status := guard_status s
      simp [doPublish, on, ok, keep, discardBook, History, PublishRule, RecoveryRule,
        hp, no, status.1, status.2]

theorem history_advance (s : Snapshot) (a : Input) :
    History s (advance s a).state.snap.book a (advance s a).status := by
  cases hp : s.book.pending
  · rw [advance_ready s a hp]
    cases a
    case publish fault => exact publish_history s fault hp
    case query pinned scope =>
      change History s (doQuery s pinned scope).state.snap.book (.query pinned scope)
        (doQuery s pinned scope).status
      rw [query_book]
      simp [History, PublishRule, RecoveryRule, hp]
    case capture sync =>
      simp only [readyAdvance, doCapture]
      split
      · simp [keep, History, PublishRule, RecoveryRule, hp]
      · split
        · simp [keep, History, PublishRule, RecoveryRule, hp]
        · split
          · simp [keep, History, PublishRule, RecoveryRule, hp]
          · simp [captureBook, keep, History, PublishRule, RecoveryRule, hp]
    case pin =>
      cases he : s.book.head.hasHead
      · simp [readyAdvance, he, keep, History, PublishRule, RecoveryRule, hp]
      · by_cases z : s.book.pin = 0
        · simp [readyAdvance, he, z, keep, History, PublishRule, RecoveryRule, hp]
        · simp [readyAdvance, he, z, keep, History, PublishRule, RecoveryRule, hp]
    case release =>
      simp only [readyAdvance]
      split <;> simp [keep, History, PublishRule, RecoveryRule, hp]
    case rollback =>
      simp only [readyAdvance]
      split <;> simp [keep, History, PublishRule, RecoveryRule, hp]
    case buildLit =>
      simp only [readyAdvance]
      split <;> simp [keep, History, PublishRule, RecoveryRule, hp]
    case buildWord =>
      simp only [readyAdvance]
      split <;> simp [keep, History, PublishRule, RecoveryRule, hp]
    case interrupt =>
      simp only [readyAdvance]
      split <;> simp [keep, History, PublishRule, RecoveryRule, hp]
    case cleanup =>
      simp only [readyAdvance]
      split <;> simp [cleanBook, keep, History, PublishRule, RecoveryRule, hp]
    all_goals
      simp [readyAdvance, rivalBook, keep, History, HeadChange, PublishRule, RecoveryRule, hp]
  · cases a <;> (unfold advance; rw [hp])
    case recover restart choice =>
      cases restart <;> cases choice <;>
        simp [recover, recoverBook, keep, History, HeadChange, PublishRule, RecoveryRule, hp]
    case publish fault =>
      have no : ¬ installAllowed s := by simp [install_iff_guard, hp]
      simp [keep, History, HeadChange, PublishRule, RecoveryRule, hp, no]
    all_goals simp [keep, History, HeadChange, PublishRule, RecoveryRule, hp]

private theorem visible_empty (s : State) (a : Input) (st : Status) (h : s.visible = []) :
    Visible s a st := by
  simp [Visible, h]

private theorem hits_eligible {w : World} {h : Head} {scope : Key} {id : Int}
    (mem : id ∈ hits w h scope) : ∃ k, keyId k = id ∧ eligible w k = true := by
  obtain ⟨k, hk, eq⟩ := List.mem_map.mp mem
  have matchKey := (List.mem_filter.mp hk).2
  simp only [queryMatch, Bool.and_eq_true, and_assoc] at matchKey
  exact ⟨k, eq, matchKey.2.2.2⟩

private theorem query_visible (s : Snapshot) (pinned : Bool) (scope : Key) :
    Visible (doQuery s pinned scope).state (.query pinned scope) (doQuery s pinned scope).status := by
  by_cases blocked : (pinned && decide (s.book.pin = 0)) = true
  · simp only [doQuery, blocked, ite_true]
    exact visible_empty _ _ _ rfl
  · cases pinned <;>
      simp only [query_unblocked s _ scope blocked, Bool.false_eq_true, ite_false, eq_self, ite_true]
    all_goals
      split
      · exact visible_empty _ _ _ rfl
      · exact ⟨fun h => False.elim (h rfl), fun _ => trivial, fun _ h => hits_eligible h,
          fun _ h => by rcases h with h | h <;> cases h⟩

theorem visible_advance (s : Snapshot) (a : Input) :
    Visible (advance s a).state a (advance s a).status := by
  cases hp : s.book.pending
  · rw [advance_ready s a hp]
    cases a
    case query pinned scope => exact query_visible s pinned scope
    case capture =>
      simp only [readyAdvance, doCapture]
      split
      · exact visible_empty _ _ _ rfl
      · split
        · exact visible_empty _ _ _ rfl
        · split <;> exact visible_empty _ _ _ rfl
    case publish =>
      simp only [readyAdvance, doPublish]
      split
      · exact visible_empty _ _ _ rfl
      · split <;> exact visible_empty _ _ _ rfl
    all_goals
      simp only [readyAdvance]
      first | exact visible_empty _ _ _ rfl | split <;> exact visible_empty _ _ _ rfl
  · cases a <;> (unfold advance; rw [hp])
    all_goals exact visible_empty _ _ _ rfl

private theorem safe_of (r : Row) {strong : Bool} (f : Frame strong r.cur.snap.book)
    (history : History r.prev.snap r.cur.snap.book r.inp r.status)
    (visible : Visible r.cur r.inp r.status) : Safe r := by
  obtain ⟨_, _, head, pinned, _, shadow⟩ := f
  exact ⟨head, fun nz => (pinned nz).1, fun on => (shadow on).2.2.1, history, visible⟩

theorem strong_step (s : State) (a : Input) (f : Frame true s.snap.book) :
    Inductive true (act s a) := by
  have frame := frame_advance s.snap a f
  exact ⟨safe_of (act s a) frame (history_advance s.snap a) (visible_advance s.snap a), frame⟩

theorem initial_inductive {s : State} {strong : Bool} (f : Frame strong s.snap.book)
    (empty : s.visible = []) : Inductive strong (initial s) := by
  refine ⟨safe_of (initial s) f ?_ (visible_empty s .init .ok empty), f⟩
  simp [initial, History, PublishRule, RecoveryRule]

-- This is the predecessor-only bound. An allocation may append any larger
-- generation and may grow the output list beyond the nine constructor IDs.
def universeIds : List Int := [1, 2, 3, 4, 5, 6, 7, 8, 9]

structure Kept where
  one : Bool
  two : Bool
  three : Bool
  four : Bool
  five : Bool
  six : Bool
  seven : Bool
  eight : Bool
  nine : Bool

def Kept.bit (p : Kept) (g : Int) : Bool :=
  if g = 1 then p.one else if g = 2 then p.two else if g = 3 then p.three
  else if g = 4 then p.four else if g = 5 then p.five else if g = 6 then p.six
  else if g = 7 then p.seven else if g = 8 then p.eight else if g = 9 then p.nine
  else false

def Kept.selected (p : Kept) : List Int := universeIds.filter p.bit

def Kept.ofPredicate (p : Int → Bool) : Kept :=
  ⟨p 1, p 2, p 3, p 4, p 5, p 6, p 7, p 8, p 9⟩

theorem universe_membership (g : Int) : g ∈ universeIds ↔ 1 ≤ g ∧ g ≤ 9 := by
  simp only [universeIds, List.mem_cons, List.not_mem_nil, or_false]
  omega

theorem kept_membership (p : Kept) (g : Int) :
    g ∈ p.selected ↔ 1 ≤ g ∧ g ≤ 9 ∧ p.bit g = true := by
  rw [Kept.selected, List.mem_filter, universe_membership]
  exact and_assoc

theorem kept_bit_ofPredicate (p : Int → Bool) {g : Int}
    (lo : 1 ≤ g) (hi : g ≤ 9) : (Kept.ofPredicate p).bit g = p g := by
  have h : g = 1 ∨ g = 2 ∨ g = 3 ∨ g = 4 ∨ g = 5 ∨ g = 6 ∨ g = 7 ∨ g = 8 ∨ g = 9 := by
    omega
  rcases h with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;> rfl

theorem kept_inverse (p : Kept) : Kept.ofPredicate p.bit = p := by
  cases p
  rfl

theorem kept_sorted (p : Kept) : p.selected.Pairwise (fun a b => a < b) := by
  apply List.Pairwise.filter
  first | decide | simp [universeIds, List.pairwise_cons, or_imp, forall_and]

-- Coordinates are kept in the original tuple order. Fixed-size records are
-- used only for shape, so every signed coordinate remains independent.
structure HeadBools where
  hasHead : Bool
  keys : Three Bool
  avail : Two Bool

structure HeadInts where
  gen : Int
  sourceNumbers : Two (Two Int)
  epoch : Int
  content : Three Int
  principal : Int

def headOf (hb : HeadBools) (hn : HeadInts) : Head :=
  ⟨hb.hasHead, hn.gen,
    ⟨⟨hn.sourceNumbers.first.first, hn.sourceNumbers.first.second, hb.avail.first⟩,
     ⟨hn.sourceNumbers.second.first, hn.sourceNumbers.second.second, hb.avail.second⟩⟩,
    hn.principal, hn.epoch, hb.keys, hn.content⟩

def headBools (h : Head) : HeadBools :=
  ⟨h.hasHead, h.keys, ⟨h.sources.first.available, h.sources.second.available⟩⟩

def headInts (h : Head) : HeadInts :=
  ⟨h.gen, ⟨⟨h.sources.first.ver, h.sources.first.img⟩,
            ⟨h.sources.second.ver, h.sources.second.img⟩⟩, h.epoch, h.content, h.principal⟩

theorem head_round_trip (h : Head) : headOf (headBools h) (headInts h) = h := by rfl

theorem head_choices_round_trip (hb : HeadBools) (hn : HeadInts) :
    headBools (headOf hb hn) = hb ∧ headInts (headOf hb hn) = hn := by
  exact ⟨rfl, rfl⟩

structure Here where
  present : Three Bool
  active : Bool
  available : Two Bool

structure WorldInts where
  content : Three Int
  perm : Two Int
  epoch : Int
  principal : Int

structure Flags where
  on : Bool
  litdone : Bool
  worddone : Bool
  pending : Bool

structure Numbers where
  pin : Int
  gen : Int
  base : Int
  mode : Int
  nextgen : Int

structure Tuples where
  sv : Two (Two Int)
  here : Here
  wn : WorldInts
  hb : HeadBools
  hn : HeadInts
  pb : HeadBools
  pn : HeadInts
  tb : HeadBools
  tn : HeadInts
  rb : HeadBools
  rn : HeadInts
  built : Two (Three Bool)
  flags : Flags
  nums : Numbers
  kept : Kept

def assemble (t : Tuples) : State :=
  let w : World :=
    ⟨⟨⟨t.sv.first.first, t.sv.first.second, t.here.available.first⟩,
       ⟨t.sv.second.first, t.sv.second.second, t.here.available.second⟩⟩,
     t.here.present, t.wn.content, t.wn.perm, t.wn.principal, t.wn.epoch, t.here.active⟩
  let sh : Shadow :=
    ⟨t.flags.on, t.nums.gen, t.nums.base, t.nums.mode, headOf t.tb t.tn,
     t.built.first, t.built.second, t.flags.litdone, t.flags.worddone⟩
  let b : Book :=
    ⟨headOf t.hb t.hn, sh, t.kept.selected, t.nums.nextgen,
     t.nums.pin, headOf t.pb t.pn, t.flags.pending, headOf t.rb t.rn⟩
  ⟨⟨w, b⟩, []⟩

def decompose (s : Snapshot) : Tuples :=
  let w := s.w
  let b := s.book
  let sh := b.sh
  ⟨⟨⟨w.sources.first.ver, w.sources.first.img⟩, ⟨w.sources.second.ver, w.sources.second.img⟩⟩,
   ⟨w.present, w.active, ⟨w.sources.first.available, w.sources.second.available⟩⟩,
   ⟨w.content, w.perm, w.epoch, w.principal⟩,
   headBools b.head, headInts b.head, headBools b.pinv, headInts b.pinv,
   headBools sh.target, headInts sh.target, headBools b.prior, headInts b.prior,
   ⟨sh.lit, sh.word⟩, ⟨sh.on, sh.litdone, sh.worddone, b.pending⟩,
   ⟨b.pin, sh.gen, sh.base, sh.mode, b.nextgen⟩, Kept.ofPredicate (fun g => decide (g ∈ b.gens))⟩

private theorem sorted_same_members (xs ys : List Int)
    (hx : xs.Pairwise (fun a b => a < b)) (hy : ys.Pairwise (fun a b => a < b))
    (same : ∀ g, g ∈ xs ↔ g ∈ ys) : xs = ys := by
  induction xs generalizing ys with
  | nil =>
    cases ys with
    | nil => rfl
    | cons y ys => exact False.elim (List.not_mem_nil ((same y).2 (by simp)))
  | cons x xs ih =>
    cases ys with
    | nil => exact False.elim (List.not_mem_nil ((same x).1 (by simp)))
    | cons y ys =>
      have hxt := List.pairwise_cons.mp hx
      have hyt := List.pairwise_cons.mp hy
      have eq : x = y := by
        by_cases neq : x = y
        · exact neq
        exfalso
        have xm := List.mem_cons.mp ((same x).1 (by simp))
        have ym := List.mem_cons.mp ((same y).2 (by simp))
        have xTail := xm.resolve_left neq
        have yTail := ym.resolve_left (Ne.symm neq)
        have xy := hxt.1 y yTail
        have yx := hyt.1 x xTail
        omega
      subst y
      have tail : ∀ g, g ∈ xs ↔ g ∈ ys := by
        intro g
        constructor
        · intro m
          have ng : g ≠ x := by have := hxt.1 g m; omega
          exact (List.mem_cons.mp ((same g).1 (List.mem_cons.mpr (.inr m)))).resolve_left ng
        · intro m
          have ng : g ≠ x := by have := hyt.1 g m; omega
          exact (List.mem_cons.mp ((same g).2 (List.mem_cons.mpr (.inr m)))).resolve_left ng
      exact congrArg (List.cons x) (ih ys hxt.2 hyt.2 tail)

theorem kept_reconstruct (gs : List Int) (sorted : gs.Pairwise (fun a b => a < b))
    (inside : ∀ g ∈ gs, 1 ≤ g ∧ g ≤ 9) :
    (Kept.ofPredicate (fun g => decide (g ∈ gs))).selected = gs := by
  apply sorted_same_members _ _ (kept_sorted _) sorted
  intro g
  rw [kept_membership]
  constructor
  · rintro ⟨lo, hi, bitEq⟩
    simpa [kept_bit_ofPredicate _ lo hi] using bitEq
  · intro mem
    obtain ⟨lo, hi⟩ := inside g mem
    exact ⟨lo, hi, by simp [kept_bit_ofPredicate _ lo hi, mem]⟩

theorem decompose_assemble (t : Tuples) : decompose (assemble t).snap = t := by
  have mem (g : Int) (lo : 1 ≤ g) (hi : g ≤ 9) :
      decide (g ∈ t.kept.selected) = t.kept.bit g := by
    cases h : t.kept.bit g <;> simp [kept_membership, lo, hi, h]
  have eq : Kept.ofPredicate (fun g => decide (g ∈ t.kept.selected)) = t.kept := by
    calc
      _ = Kept.ofPredicate t.kept.bit := by
        dsimp only [Kept.ofPredicate]
        rw [mem 1 (by decide) (by decide), mem 2 (by decide) (by decide),
          mem 3 (by decide) (by decide), mem 4 (by decide) (by decide),
          mem 5 (by decide) (by decide), mem 6 (by decide) (by decide),
          mem 7 (by decide) (by decide), mem 8 (by decide) (by decide),
          mem 9 (by decide) (by decide)]
      _ = t.kept := kept_inverse _
  change { t with kept := Kept.ofPredicate (fun g => decide (g ∈ t.kept.selected)) } = t
  rw [eq]

theorem assemble_decompose (s : Snapshot)
    (sorted : s.book.gens.Pairwise (fun a b => a < b))
    (inside : ∀ g ∈ s.book.gens, 1 ≤ g ∧ g ≤ 9) :
    assemble (decompose s) = ⟨s, []⟩ := by
  change (⟨{ s with book := { s.book with gens :=
    (Kept.ofPredicate (fun g => decide (g ∈ s.book.gens))).selected } }, []⟩ : State) = ⟨s, []⟩
  rw [kept_reconstruct _ sorted inside]

-- The indices-based predicates use membership only after discharging the
-- exact bounds. This works for all generation and visibility list lengths.
theorem membership_at_index (xs : List Int) (g : Int) :
    g ∈ xs ↔ ∃ i : Nat, ∃ hi : i < xs.length, xs[i]'hi = g := by
  constructor
  · intro mem
    induction xs with
    | nil => exact False.elim (List.not_mem_nil mem)
    | cons x xs ih =>
      rcases List.mem_cons.mp mem with eq | tail
      · exact ⟨0, by simp, eq.symm⟩
      · obtain ⟨i, hi, eq⟩ := ih tail
        exact ⟨i + 1, by simp; omega, eq⟩
  · rintro ⟨i, hi, eq⟩
    rw [← eq]
    exact List.getElem_mem hi

theorem all_indices (xs : List Int) (p : Int → Prop) :
    (∀ i : Nat, ∀ h : i < xs.length, p (xs[i]'h)) ↔ ∀ g ∈ xs, p g := by
  constructor
  · intro atIndex g mem
    obtain ⟨i, hi, eq⟩ := (membership_at_index xs g).1 mem
    exact eq ▸ atIndex i hi
  · intro atMember i hi
    exact atMember _ (List.getElem_mem hi)

-- The entries follow the use sites of the reviewed walk. Quantifying over
-- every typed operand also covers guards outside the selected branch.
structure AdvanceIndices (s : Snapshot) : Prop where
  advanceRead : (∀ i : Source, i.index < s.w.sources.list.length) ∧
    (∀ k : Key, k.index < s.w.present.list.length)
  advanceReplace : (∀ i : Source, i.index < s.w.sources.list.length) ∧
    (∀ i : Source, i.index < s.w.perm.list.length)
  bumpRead : ∀ k : Key, k.source.index < s.w.sources.list.length ∧
    k.index < s.w.content.list.length
  bumpReplace : ∀ k : Key, k.source.index < s.w.sources.list.length ∧
    k.index < s.w.present.list.length ∧ k.index < s.w.content.list.length
  syncRead : ∀ (base target : Head) (i : Source),
    i.index < base.sources.list.length ∧ i.index < target.sources.list.length
  eligibleRead : ∀ k : Key, k.index < s.w.present.list.length ∧
    k.source.index < s.w.sources.list.length ∧ k.source.index < s.w.perm.list.length
  verdictRead : ∀ (h : Head) (scope : Key) (i : Source),
    i.index < (wantOf scope).list.length ∧ i.index < h.sources.list.length ∧
    i.index < s.w.sources.list.length
  queryRead : ∀ (h : Head) (k : Key),
    k.index < h.keys.list.length ∧ k.index < h.content.list.length ∧
    k.index < s.w.content.list.length

theorem advance_indices (s : Snapshot) : AdvanceIndices s :=
  ⟨⟨source_index _, key_index _⟩, ⟨source_index _, source_index _⟩,
    fun k => ⟨source_index _ k.source, key_index _ k⟩,
    fun k => ⟨source_index _ k.source, key_index _ k, key_index _ k⟩,
    fun h t i => ⟨source_index h.sources i, source_index t.sources i⟩,
    fun k => ⟨key_index _ k, source_index _ k.source, source_index _ k.source⟩,
    fun h scope i => ⟨source_index (wantOf scope) i, source_index h.sources i, source_index _ i⟩,
    fun h k => ⟨key_index h.keys k, key_index h.content k, key_index _ k⟩⟩

theorem fold_append_map (f : α → β) (xs : List α) (acc : List β) :
    xs.foldl (fun out x => out ++ [f x]) acc = acc ++ xs.map f := by
  induction xs generalizing acc with
  | nil => simp
  | cons x xs ih => simp [List.foldl, ih, List.append_assoc]

theorem keys_fold (w : World) :
    [Key.task, .first, .second].foldl (fun out k => out ++ [eligible w k]) [] =
    (keysNow w).list := rfl

theorem hits_fold (w : World) (h : Head) (scope : Key) :
    ([Key.task, .first, .second].filter (queryMatch w h scope)).foldl
      (fun out k => out ++ [keyId k]) [] = hits w h scope := by
  exact fold_append_map keyId _ []

-- These are Lean bounds for the hand interpretation of the three other use
-- sites. A source correspondence check must still compare the actual guards.
structure RowIndices (r : Row) : Prop where
  frameRead : ∀ i (hi : i < r.cur.snap.book.gens.length),
    r.cur.snap.book.gens[i]'hi ∈ r.cur.snap.book.gens
  hasRead : ∀ (xs : List Int) i (hi : i < xs.length), xs[i]'hi ∈ xs
  safeRead : ∀ i (hi : i < r.cur.visible.length), ∃ k : Key,
    (k.index : Int) = r.cur.visible[i]'hi - 1 ∧
    k.index < r.cur.snap.w.present.list.length ∧
    k.source.index < r.cur.snap.w.sources.list.length ∧
    k.source.index < r.cur.snap.w.perm.list.length
  stepReads : AdvanceIndices r.cur.snap

theorem row_indices (r : Row) (visible : Visible r.cur r.inp r.status) : RowIndices r := by
  refine ⟨fun _ hi => List.getElem_mem hi, fun _ _ hi => List.getElem_mem hi, ?_, advance_indices _⟩
  intro i hi
  obtain ⟨k, eq, _⟩ := visible.2.2.1 _ (List.getElem_mem hi)
  exact ⟨k, by unfold keyId at eq; omega, (advance_indices r.cur.snap).eligibleRead k⟩

structure Observed where
  cur : State
  prev : State
  inp : InputFields
  status : String
  deriving DecidableEq

def Bounded.observe (b : Bounded) : Observed × Nat :=
  (⟨b.row.cur, b.row.prev, b.row.inp.fields, b.row.status.text⟩, b.used)

def AnywhereInit (strong : Bool) (r : Bounded) : Prop :=
  ∃ t : Tuples, Frame strong (assemble t).snap.book ∧ r = ⟨initial (assemble t), 0⟩

def BoundedStep (r t : Bounded) : Prop :=
  r.used < 1 ∧ ∃ raw : Raw, t = ⟨act r.row.cur (choose raw), r.used + 1⟩

def LegalTrace (strong : Bool) : List Bounded → Prop
  | [r] => AnywhereInit strong r
  | [r, t] => AnywhereInit strong r ∧ BoundedStep r t
  | _ => False

theorem bounded_depth_zero (strong : Bool) (r : Bounded) :
    LegalTrace strong [r] ↔
      ∃ t : Tuples, Frame strong (assemble t).snap.book ∧ r = ⟨initial (assemble t), 0⟩ :=
  Iff.rfl

theorem bounded_depth_one (strong : Bool) (r u : Bounded) :
    LegalTrace strong [r, u] ↔
      ∃ (t : Tuples) (raw : Raw), Frame strong (assemble t).snap.book ∧
        r = ⟨initial (assemble t), 0⟩ ∧ u = ⟨act (assemble t) (choose raw), 1⟩ := by
  constructor
  · rintro ⟨⟨t, f, rfl⟩, _, raw, eq⟩
    exact ⟨t, raw, f, rfl, eq⟩
  · rintro ⟨t, raw, f, rfl, rfl⟩
    exact ⟨⟨t, f, rfl⟩, by change 0 < 1; decide, raw, rfl⟩

theorem no_step_at_bound {r t : Bounded} (h : 1 ≤ r.used) : ¬ BoundedStep r t :=
  fun step => Nat.not_lt_of_ge h step.1

-- A relational prefix can append a row only via the actual counter guard.
inductive HarnessTrace (strong : Bool) : List Bounded → Bounded → Prop where
  | init {r : Bounded} : AnywhereInit strong r → HarnessTrace strong [r] r
  | step {rs : List Bounded} {r t : Bounded} :
      HarnessTrace strong rs r → BoundedStep r t → HarnessTrace strong (rs ++ [t]) t

theorem harness_shapes {strong : Bool} {rs : List Bounded} {last : Bounded}
    (h : HarnessTrace strong rs last) :
    (rs = [last] ∧ AnywhereInit strong last ∧ last.used = 0) ∨
    (∃ first, rs = [first, last] ∧ AnywhereInit strong first ∧
      BoundedStep first last ∧ last.used = 1) := by
  induction h with
  | init init =>
    obtain ⟨t, f, eq⟩ := init
    exact .inl ⟨rfl, ⟨t, f, eq⟩, congrArg Bounded.used eq⟩
  | @step rs r t earlier step ih =>
    rcases ih with ⟨rfl, init, used⟩ | ⟨first, _, _, _, used⟩
    · have nextUsed : t.used = 1 := by
        obtain ⟨_, raw, eq⟩ := step
        have ctr := congrArg Bounded.used eq
        change t.used = r.used + 1 at ctr
        simpa [used] using ctr
      exact .inr ⟨r, rfl, init, step, nextUsed⟩
    · exact False.elim (no_step_at_bound (by omega) step)

theorem legal_harness_equiv (strong : Bool) (rs : List Bounded) :
    LegalTrace strong rs ↔ ∃ last, HarnessTrace strong rs last := by
  constructor
  · intro h
    cases rs with
    | nil => exact False.elim h
    | cons r tail =>
      cases tail with
      | nil => exact ⟨r, .init h⟩
      | cons t tail =>
        cases tail with
        | nil => exact ⟨t, .step (.init h.1) h.2⟩
        | cons _ _ => exact False.elim h
  · rintro ⟨last, trace⟩
    rcases harness_shapes trace with ⟨rfl, init, _⟩ | ⟨first, rfl, init, step, _⟩
    · exact init
    · exact ⟨init, step⟩

theorem anywhere_total (t : Tuples) : RowIndices (initial (assemble t)) :=
  row_indices _ (visible_empty _ _ _ rfl)

theorem anywhere_rule (strong : Bool) (t : Tuples) (raw : Raw)
    (f : Frame strong (assemble t).snap.book) :
    let r := initial (assemble t)
    let u := act (assemble t) (choose raw)
    Inductive strong r ∧ RowIndices r ∧ RowIndices u ∧
      (strong = true → Inductive true u) := by
  exact ⟨initial_inductive f rfl, anywhere_total t,
    row_indices _ (visible_advance _ _), fun yes => strong_step _ _ (yes ▸ f)⟩

-- The weak counterexample is a proof object with both complete rows.
def zeroHeadBools : HeadBools := ⟨false, none3, ⟨false, false⟩⟩
def zeroHeadInts : HeadInts := ⟨0, ⟨⟨0, 0⟩, ⟨0, 0⟩⟩, 0, ⟨0, 0, 0⟩, 0⟩

def weakTuple : Tuples :=
  ⟨⟨⟨0, 0⟩, ⟨0, 0⟩⟩, ⟨none3, false, ⟨false, false⟩⟩, ⟨⟨0, 0, 0⟩, ⟨0, 0⟩, 0, 0⟩,
   { zeroHeadBools with hasHead := true }, { zeroHeadInts with gen := 1 },
   zeroHeadBools, zeroHeadInts,
   { zeroHeadBools with hasHead := true }, { zeroHeadInts with gen := 1 },
   zeroHeadBools, zeroHeadInts, ⟨none3, none3⟩,
   ⟨true, false, false, false⟩, ⟨0, 1, 0, 0, 2⟩,
   ⟨true, false, false, false, false, false, false, false, false⟩⟩

def weakRaw : Raw := ⟨12, 0, 0⟩
def weakStart : Bounded := ⟨initial (assemble weakTuple), 0⟩
def weakEnd : Bounded := ⟨act (assemble weakTuple) (choose weakRaw), 1⟩

theorem weak_frame : Frame false (assemble weakTuple).snap.book := by
  change (1 ≤ (2 : Int) ∧ ∀ g ∈ ([1] : List Int), 1 ≤ g ∧ g < 2) ∧
    0 ≤ (0 : Int) ∧ (true = true → (1 : Int) ∈ [1]) ∧
    ((0 : Int) ≠ 0 → (0 : Int) ∈ [1] ∧ false = true ∧ (0 : Int) = 0) ∧
    (false = true → true = true ∧ true = false ∧ (false = true → (0 : Int) ∈ [1])) ∧
    (true = true → true = true ∧ (1 : Int) = 1 ∧ (1 : Int) ∈ [1] ∧ (1 : Int) ≠ 0 ∧
      (false = true → true = true → (1 : Int) ≠ 1))
  simp

theorem weak_excluded : ¬ Frame true (assemble weakTuple).snap.book := by
  intro f
  exact (f.2.2.2.2.2 rfl).2.2.2.2 rfl rfl rfl

theorem weak_end_exact :
    weakEnd =
      ⟨⟨⟨{ (assemble weakTuple).snap with book :=
               { (assemble weakTuple).snap.book with sh := noshadow, gens := [] } }, []⟩,
         assemble weakTuple, .publish false, .incomplete⟩, 1⟩ := rfl

theorem weak_observations :
    weakStart.observe =
      (⟨assemble weakTuple, assemble weakTuple, ⟨"init", 0, 0⟩, "Ok"⟩, 0) ∧
    weakEnd.observe =
      (⟨⟨{ (assemble weakTuple).snap with book :=
              { (assemble weakTuple).snap.book with sh := noshadow, gens := [] } }, []⟩,
        assemble weakTuple, ⟨"publish", 0, 0⟩, "Incomplete"⟩, 1) := ⟨rfl, rfl⟩

theorem weak_witness :
    LegalTrace false [weakStart, weakEnd] ∧
    Inductive false weakStart.row ∧ RowIndices weakStart.row ∧ RowIndices weakEnd.row ∧
    ¬ Safe weakEnd.row ∧ ¬ Frame false weakEnd.row.cur.snap.book ∧
    ¬ AnywhereInit true weakStart := by
  have rules := anywhere_rule false weakTuple weakRaw weak_frame
  have noHead : ¬ HeadKept weakEnd.row.cur.snap.book := by
    rw [weak_end_exact]
    exact fun h => List.not_mem_nil (h rfl)
  refine ⟨⟨⟨weakTuple, weak_frame, rfl⟩, by decide, weakRaw, rfl⟩,
    rules.1, rules.2.1, rules.2.2.1, fun h => noHead h.1, fun h => noHead h.2.2.1, ?_⟩
  rintro ⟨t, f, eq⟩
  have same := congrArg (fun r : Bounded => r.row.cur.snap.book) eq
  exact weak_excluded (same.symm ▸ f)

-- Filtering retains an ordered subsequence; allocation extends the numbered
-- prefix by exactly one. Build and restart never restore an earlier list.
inductive GenerationDelta (old : Book) : Int → List Int → Prop where
  | same : GenerationDelta old old.nextgen old.gens
  | filtered (p : Int → Bool) : GenerationDelta old old.nextgen (old.gens.filter p)
  | append : GenerationDelta old (old.nextgen + 1) (old.gens ++ [old.nextgen])

theorem generation_delta (s : Snapshot) (a : Input) :
    let b := (advance s a).state.snap.book
    GenerationDelta s.book b.nextgen b.gens := by
  cases hp : s.book.pending
  · rw [advance_ready s a hp]
    cases a
    case capture =>
      simp only [readyAdvance, doCapture]
      split
      · exact .same
      · split
        · exact .same
        · split
          · exact .same
          · exact .append
    case publish fault =>
      simp only [readyAdvance, doPublish]
      split
      · exact .same
      · split
        · exact .filtered _
        · cases fault <;> exact .same
    case rival => exact .append
    case query pinned scope =>
      change GenerationDelta s.book (doQuery s pinned scope).state.snap.book.nextgen
        (doQuery s pinned scope).state.snap.book.gens
      rw [query_book]
      exact .same
    case cleanup =>
      simp only [readyAdvance]
      split
      · exact .same
      · exact .filtered _
    all_goals
      simp only [readyAdvance]
      first | exact .same | split <;> exact .same
  · cases a <;> (unfold advance; rw [hp])
    case recover restart choice =>
      cases restart <;> cases choice <;> exact .same
    all_goals exact .same

private theorem ordered_append {gs : List Int} {next : Int}
    (sorted : gs.Pairwise (fun a b => a < b)) (less : ∀ g ∈ gs, g < next) :
    (gs ++ [next]).Pairwise (fun a b => a < b) := by
  induction gs with
  | nil => simp
  | cons x gs ih =>
    obtain ⟨before, tail⟩ := List.pairwise_cons.mp sorted
    have xlt := less x (by simp)
    refine List.Pairwise.cons ?_ (ih tail (fun g m => less g (by simp [m])))
    intro g mem
    rcases List.mem_append.mp mem with m | m
    · exact before g m
    · have eq : g = next := by simpa using m
      simpa [eq] using xlt

theorem next_generation_facts {b : Book} {n : Int} {gs : List Int}
    (d : GenerationDelta b n gs) (f : Ledger b)
    (sorted : b.gens.Pairwise (fun a b => a < b)) :
    (n = b.nextgen ∨ n = b.nextgen + 1) ∧ gs.Pairwise (fun a b => a < b) := by
  cases d with
  | same => exact ⟨.inl rfl, sorted⟩
  | filtered p => exact ⟨.inl rfl, List.Pairwise.filter p sorted⟩
  | append => exact ⟨.inr rfl, ordered_append sorted (fun g m => (f.2 g m).2)⟩

theorem blank_frame : Frame true blank.snap.book := by
  simp [blank, nohead, noshadow, Frame, Ledger, HeadKept, PinKept, Pending, ShadowKept]

theorem blank_base : Inductive true (initial blank) :=
  initial_inductive blank_frame rfl

-- An allocation label is determined by the actual before and after counters.
-- The transition lemma above ties a counter increase to an append.
def Allocated (old after : Book) (count : Nat) : Prop :=
  (after.nextgen = old.nextgen ∧ count = 0) ∨
  (after.nextgen = old.nextgen + 1 ∧ count = 1)

inductive FromBlank : Nat → Nat → Row → Prop where
  | base : FromBlank 0 0 (initial blank)
  | next {depth count : Nat} {r : Row} (h : FromBlank depth count r) (raw : Raw)
      (increment : Nat)
      (allocated : Allocated r.cur.snap.book (act r.cur (choose raw)).cur.snap.book increment) :
      FromBlank (depth + 1) (count + increment) (act r.cur (choose raw))

theorem allocation_label (r : Row) (raw : Raw) :
    ∃ n, Allocated r.cur.snap.book (act r.cur (choose raw)).cur.snap.book n := by
  have label {old : Book} {n : Int} {gs : List Int} (d : GenerationDelta old n gs) :
      ∃ c : Nat, (n = old.nextgen ∧ c = 0) ∨ (n = old.nextgen + 1 ∧ c = 1) := by
    cases d with
    | same => exact ⟨0, .inl ⟨rfl, rfl⟩⟩
    | filtered => exact ⟨0, .inl ⟨rfl, rfl⟩⟩
    | append => exact ⟨1, .inr ⟨rfl, rfl⟩⟩
  exact label (generation_delta r.cur.snap (choose raw))

def GenerationFacts (r : Row) (depth count : Nat) : Prop :=
  count ≤ depth ∧ r.cur.snap.book.nextgen = (count : Int) + 1 ∧
    r.cur.snap.book.gens.Pairwise (fun a b => a < b)

theorem generation_facts_step {r : Row} {depth count increment : Nat} (raw : Raw)
    (facts : GenerationFacts r depth count) (frame : Frame true r.cur.snap.book)
    (alloc : Allocated r.cur.snap.book (act r.cur (choose raw)).cur.snap.book increment) :
    GenerationFacts (act r.cur (choose raw)) (depth + 1) (count + increment) := by
  have delta := generation_delta r.cur.snap (choose raw)
  have sorted := (next_generation_facts delta frame.1 facts.2.2).2
  obtain ⟨countBound, nextEq, _⟩ := facts
  change Allocated r.cur.snap.book (advance r.cur.snap (choose raw)).state.snap.book increment at alloc
  change count + increment ≤ depth + 1 ∧
    (advance r.cur.snap (choose raw)).state.snap.book.nextgen = ((count + increment : Nat) : Int) + 1 ∧
    (advance r.cur.snap (choose raw)).state.snap.book.gens.Pairwise (fun a b => a < b)
  rcases alloc with ⟨eq, rfl⟩ | ⟨eq, rfl⟩ <;> exact ⟨by omega, by omega, sorted⟩

theorem generation_subsequence {r : Row} {depth count : Nat}
    (facts : GenerationFacts r depth count) (ledger : Ledger r.cur.snap.book) :
    r.cur.snap.book.gens =
      ((List.range count).map (fun n : Nat => (n : Int) + 1)).filter
        (fun g => decide (g ∈ r.cur.snap.book.gens)) := by
  have prefix_ordered : ∀ n : Nat,
      ((List.range n).map (fun j : Nat => (j : Int) + 1)).Pairwise (fun a b => a < b) := by
    intro n
    induction n with
    | zero => simp
    | succ n ih =>
      rw [List.range_succ, List.map_append]
      apply ordered_append ih
      intro g hg
      obtain ⟨j, hj, eq⟩ := List.mem_map.mp hg
      have := List.mem_range.mp hj
      change (j : Int) + 1 = g at eq
      change g < (n : Int) + 1
      omega
  apply sorted_same_members _ _ facts.2.2 (List.Pairwise.filter _ (prefix_ordered count))
  intro g
  rw [List.mem_filter]
  constructor
  · intro mem
    have bounds := ledger.2 g mem
    have eq := facts.2.1
    refine ⟨List.mem_map.mpr ⟨(g - 1).toNat, List.mem_range.mpr (by omega), by omega⟩, by simp [mem]⟩
  · intro h
    simpa using h.2

theorem projection {r : Row} {depth count : Nat} (short : depth ≤ 7)
    (facts : GenerationFacts r depth count) (frame : Frame true r.cur.snap.book) :
    (assemble (decompose r.cur.snap)).snap = r.cur.snap ∧
    AnywhereInit true ⟨initial (assemble (decompose r.cur.snap)), 0⟩ := by
  have eq := assemble_decompose r.cur.snap facts.2.2 (fun g mem => by
    obtain ⟨lo, hi⟩ := frame.1.2 g mem
    have hcount := facts.1
    have hn := facts.2.1
    exact ⟨lo, by omega⟩)
  have same := congrArg State.snap eq
  exact ⟨same, ⟨decompose r.cur.snap, by rw [same]; exact frame, rfl⟩⟩

-- All successor observations, including installAllowed, see the same
-- snapshot. The complete current states, inputs and statuses agree.
theorem projection_observations {s t : State} (same : s.snap = t.snap) (a : Input) :
    (act s a).cur = (act t a).cur ∧ (act s a).prev.snap = (act t a).prev.snap ∧
    (act s a).inp = (act t a).inp ∧ (act s a).status = (act t a).status ∧
    (installAllowed (act s a).prev.snap ↔ installAllowed (act t a).prev.snap) ∧
    (Inductive true (act s a) ↔ Inductive true (act t a)) := by
  have cur : (act s a).cur = (act t a).cur := by simp only [act, same]
  have status : (act s a).status = (act t a).status := by simp only [act, same]
  have transfer : Inductive true (act s a) ↔ Inductive true (act t a) := by
    simp only [act, Inductive, Safe, same]
  have allowed : installAllowed s.snap ↔ installAllowed t.snap := by rw [same]
  exact ⟨cur, same, rfl, status, allowed, transfer⟩

theorem blank_through_eight {depth count : Nat} {r : Row}
    (trace : FromBlank depth count r) (bound : depth ≤ 8) :
    Inductive true r ∧ GenerationFacts r depth count := by
  induction trace with
  | base =>
    exact ⟨blank_base, by simp [GenerationFacts, blank, initial]⟩
  | @next depth count r trace raw increment allocated ih =>
    have short : depth ≤ 7 := by omega
    obtain ⟨inv, facts⟩ := ih (by omega)
    obtain ⟨same, enabled⟩ := projection short facts inv.2
    have f : Frame true (assemble (decompose r.cur.snap)).snap.book := by
      rw [same]
      exact inv.2
    have step := (anywhere_rule true (decompose r.cur.snap) raw f).2.2.2 rfl
    have lifted := (projection_observations same (choose raw)).2.2.2.2.2.mp step
    exact ⟨lifted, generation_facts_step raw facts inv.2 allocated⟩

end Searchindex.Anywhere
