import Std

set_option maxRecDepth 4096
set_option maxHeartbeats 1000000

namespace XAcquisition

structure Result where
  category : String
  phase : Int
  durable : Bool
  selected : Bool
  deriving DecidableEq, Inhabited

structure Caller where
  stage : String
  dir : Int
  fd : Int
  hold : String
  cause : String
  result : Result
  again : Bool
  deriving DecidableEq, Inhabited

structure State where
  callers : List Caller
  leaf : String
  creator : Int
  nestedParent : Int
  records : List String
  consumer : Int
  sender : Int
  attempts : Int
  reply : String
  peer : String
  host : Bool
  hostPublished : Bool
  deriving DecidableEq, Inhabited

structure Input where
  op : String
  actor : Int
  value : String
  slot : Int
  wall : Int
  tick : Int
  ok : Bool
  deriving DecidableEq, Inhabited

structure World where
  state : State
  input : Input
  deriving DecidableEq

inductive Ty where
  | int | str | bool | result | caller | state | input | action
  | list (elem : Ty)
  | set (elem : Ty)

abbrev Ty.Val : Ty → Type
  | .int => Int
  | .str => String
  | .bool => Bool
  | .result => Result
  | .caller => Caller
  | .state => State
  | .input => Input
  | .action => World → Bool
  | .list t | .set t => List t.Val

def Ty.fallback : (t : Ty) → t.Val
  | .int => 0
  | .str => ""
  | .bool => false
  | .result => default
  | .caller => default
  | .state => default
  | .input => default
  | .action => fun _ => false
  | .list _ | .set _ => []

def Ty.tokens : Ty → List String
  | .int => ["int"]
  | .str => ["str"]
  | .bool | .action => ["bool"]
  | .result => ["Result"]
  | .caller => ["Caller"]
  | .state => ["State"]
  | .input => ["Input"]
  | .list t => ["List", "["] ++ t.tokens ++ ["]"]
  | .set t => ["Set", "["] ++ t.tokens ++ ["]"]

-- Names are part of a reference's index. A reference renders the name of
-- the very slot it reads. The generator never supplies lookup semantics.
abbrev Ctx := List (String × Ty)

inductive Ref : Ctx → (String × Ty) → Type where
  | here : Ref (b :: Γ) b
  | there : Ref Γ b → Ref (other :: Γ) b

def Ref.slot : (before : Ctx) → (name : String) → (t : Ty) → (after : Ctx) →
    Ref (before ++ (name, t) :: after) (name, t)
  | [], _, _, _ => .here
  | _ :: rest, name, t, after => .there (slot rest name t after)

structure Eval (t : Ty) where
  value : t.Val
  defined : Bool := true

def Eval.select (test : Eval .bool) (yes no : Eval t) : Eval t :=
  ⟨if test.value then yes.value else no.value,
    test.defined && (if test.value then yes.defined else no.defined)⟩

inductive Env : Ctx → Type where
  | nil : Env []
  | cons (value : Eval b.2) (rest : Env Γ) : Env (b :: Γ)

def Ref.read : Ref Γ b → Env Γ → Eval b.2
  | .here, .cons x _ => x
  | .there r, .cons _ rest => r.read rest

inductive Refs : Ctx → Ctx → Type where
  | nil : Refs Γ []
  | cons : Ref Γ b → Refs Γ Δ → Refs Γ (b :: Δ)

def Refs.select : Refs Γ Δ → Env Γ → Env Δ
  | .nil, _ => .nil
  | .cons r rs, env => .cons (r.read env) (rs.select env)

structure Code where
  tokens : List String
  power : Nat := 100
  valid : Bool := true

def Code.admits (c : Code) (p : Nat) : Bool :=
  c.valid && decide (p ≤ c.power)

structure Expr (Γ : Ctx) (t : Ty) where
  code : Code
  eval : Env Γ → Eval t

def Expr.var {b : String × Ty} (r : Ref Γ b) : Expr Γ b.2 :=
  ⟨⟨[b.1], 100, true⟩, r.read⟩

-- Fix the source name before elaborating the result type. The destination
-- of an argument can have the same type but a different parameter name.
def Expr.slot (before : Ctx) (name : String) (t : Ty) (after : Ctx) :
    Expr (before ++ (name, t) :: after) t :=
  Expr.var (b := (name, t)) (Ref.slot before name t after)

def Expr.str (x : String) : Expr Γ .str :=
  ⟨⟨["\"" ++ x ++ "\""], 100, !(x.toList.any fun c => c == '"' || c == '\\' || c == '\n')⟩,
    fun _ => ⟨x, true⟩⟩

def Expr.int (x : Int) : Expr Γ .int :=
  ⟨⟨if x < 0 then ["-", toString x.natAbs] else [toString x.natAbs], 100, true⟩,
    fun _ => ⟨x, true⟩⟩

def Expr.bool (x : Bool) : Expr Γ .bool :=
  ⟨⟨[if x then "true" else "false"], 100, true⟩, fun _ => ⟨x, true⟩⟩

def Expr.group (x : Expr Γ t) : Expr Γ t :=
  ⟨⟨["("] ++ x.code.tokens ++ [")"], 100, x.code.valid⟩, x.eval⟩

def Expr.ite (c : Expr Γ .bool) (x y : Expr Γ t) : Expr Γ t :=
  ⟨⟨["if", "("] ++ c.code.tokens ++ [")"] ++ x.code.tokens ++ ["else"] ++ y.code.tokens,
    0, c.code.valid && x.code.valid && y.code.valid⟩,
    fun env => Eval.select (c.eval env) (x.eval env) (y.eval env)⟩

inductive Bin : Ty → Ty → Ty → Type where
  | strEq : Bin .str .str .bool
  | strNe : Bin .str .str .bool
  | intEq : Bin .int .int .bool
  | intNe : Bin .int .int .bool
  | boolEq : Bin .bool .bool .bool
  | le : Bin .int .int .bool
  | lt : Bin .int .int .bool
  | ge : Bin .int .int .bool
  | gt : Bin .int .int .bool
  | sub : Bin .int .int .int
  | conj : Bin .bool .bool .bool
  | disj : Bin .bool .bool .bool
  | implies : Bin .bool .bool .bool

def Bin.syntax : Bin l r t → String × Nat
  | .strEq | .intEq | .boolEq => ("==", 40)
  | .strNe | .intNe => ("!=", 40)
  | .le => ("<=", 50)
  | .lt => ("<", 50)
  | .ge => (">=", 50)
  | .gt => (">", 50)
  | .sub => ("-", 60)
  | .conj => ("and", 30)
  | .disj => ("or", 20)
  | .implies => ("implies", 10)

def Bin.apply : Bin l r t → l.Val → r.Val → t.Val
  | .strEq, a, b => a == b
  | .strNe, a, b => a != b
  | .intEq, a, b => a == b
  | .intNe, a, b => a != b
  | .boolEq, a, b => a == b
  | .le, a, b => decide (a ≤ b)
  | .lt, a, b => decide (a < b)
  | .ge, a, b => decide (a ≥ b)
  | .gt, a, b => decide (a > b)
  | .sub, a, b => a - b
  | .conj, a, b => a && b
  | .disj, a, b => a || b
  | .implies, a, b => !a || b

def Expr.bin (op : Bin l r t) (x : Expr Γ l) (y : Expr Γ r) : Expr Γ t :=
  let (token, p) := op.syntax
  ⟨⟨x.code.tokens ++ [token] ++ y.code.tokens, p,
      x.code.admits p && y.code.admits (p + 1)⟩,
    fun env => ⟨op.apply (x.eval env).value (y.eval env).value,
      (x.eval env).defined && (y.eval env).defined⟩⟩

def Expr.not (x : Expr Γ .bool) : Expr Γ .bool :=
  ⟨⟨["not", "("] ++ x.code.tokens ++ [")"], 100, x.code.valid⟩,
    fun env => ⟨!(x.eval env).value, (x.eval env).defined⟩⟩

def comma (parts : List (List String)) (trailing : Bool) : List String :=
  List.flatten (List.intersperse [","] parts) ++ if trailing then [","] else []

def Expr.list (xs : List (Expr Γ t)) : Expr Γ (.list t) :=
  ⟨⟨["["] ++ comma (xs.map fun x => x.code.tokens) false ++ ["]"], 100,
    xs.all fun x => x.code.valid⟩,
    fun env => ⟨xs.map fun x => (x.eval env).value, xs.all fun x => (x.eval env).defined⟩⟩

def Expr.set (xs : List (Expr Γ t)) : Expr Γ (.set t) :=
  ⟨⟨["Set", "("] ++ comma (xs.map fun x => x.code.tokens) false ++ [")"], 100,
    xs.all fun x => x.code.valid⟩,
    fun env => ⟨xs.map fun x => (x.eval env).value, xs.all fun x => (x.eval env).defined⟩⟩

inductive SetElem : Ty → Type where
  | int : SetElem .int
  | str : SetElem .str

def SetElem.eq : SetElem t → t.Val → t.Val → Bool
  | .int, x, y => x == y
  | .str, x, y => x == y

def Expr.contains (kind : SetElem t) (xs : Expr Γ (.set t)) (x : Expr Γ t) : Expr Γ .bool :=
  ⟨⟨xs.code.tokens ++ [".", "contains", "("] ++ x.code.tokens ++ [")"], 90,
    xs.code.admits 90 && x.code.valid⟩,
    fun env => ⟨(xs.eval env).value.any fun y => kind.eq (x.eval env).value y,
      (xs.eval env).defined && (x.eval env).defined⟩⟩

def Expr.quant (universal : Bool) (name : String) (xs : Expr Γ (.set t))
    (body : Expr ((name, t) :: Γ) .bool) : Expr Γ .bool :=
  ⟨⟨xs.code.tokens ++ [".", if universal then "forall" else "exists", "(", name, "=>"] ++
      body.code.tokens ++ [")"], 90,
    xs.code.admits 90 && !(Γ.any fun b => b.1 == name) && body.code.valid⟩,
    fun env =>
      let values := (xs.eval env).value.map fun x => body.eval (.cons ⟨x, true⟩ env)
      ⟨if universal then values.all (fun x => x.value) else values.any (fun x => x.value),
        (xs.eval env).defined && values.all Eval.defined⟩⟩

def Expr.length (xs : Expr Γ (.list t)) : Expr Γ .int :=
  ⟨⟨xs.code.tokens ++ [".", "length", "(", ")"], 90, xs.code.admits 90⟩,
    fun env => ⟨Int.ofNat (xs.eval env).value.length, (xs.eval env).defined⟩⟩

def getAt (fallback : α) : List α → Nat → α
  | [], _ => fallback
  | x :: _, 0 => x
  | _ :: xs, n + 1 => getAt fallback xs n

def putAt (value : α) : List α → Nat → List α
  | [], _ => []
  | _ :: xs, 0 => value :: xs
  | x :: xs, n + 1 => x :: putAt value xs n

def inBounds (i : Int) (length : Nat) : Bool :=
  decide (0 ≤ i) && decide (i < Int.ofNat length)

def Expr.nth (xs : Expr Γ (.list t)) (index : Expr Γ .int) : Expr Γ t :=
  ⟨⟨xs.code.tokens ++ [".", "nth", "("] ++ index.code.tokens ++ [")"], 90,
    xs.code.admits 90 && index.code.valid⟩,
    fun env =>
      let seq := xs.eval env
      let i := index.eval env
      ⟨getAt t.fallback seq.value i.value.toNat,
        seq.defined && i.defined && inBounds i.value seq.value.length⟩⟩

def Expr.replaceAt (xs : Expr Γ (.list t)) (index : Expr Γ .int)
    (x : Expr Γ t) : Expr Γ (.list t) :=
  ⟨⟨xs.code.tokens ++ [".", "replaceAt", "("] ++ index.code.tokens ++ [","] ++
    x.code.tokens ++ [")"], 90, xs.code.admits 90 && index.code.valid && x.code.valid⟩,
    fun env =>
      let seq := xs.eval env
      let i := index.eval env
      ⟨putAt (x.eval env).value seq.value i.value.toNat,
        seq.defined && i.defined && (x.eval env).defined && inBounds i.value seq.value.length⟩⟩

structure Field (r t : Ty) where
  name : String
  get : r.Val → t.Val
  put : r.Val → t.Val → r.Val

def Field.signature (f : Field r t) : String × Ty := (f.name, t)

def Expr.field (f : Field r t) (x : Expr Γ r) : Expr Γ t :=
  ⟨⟨x.code.tokens ++ [".", f.name], 90, x.code.admits 90⟩,
    fun env => ⟨f.get (x.eval env).value, (x.eval env).defined⟩⟩

structure Entry (Γ : Ctx) (r : Ty) where
  name : String
  code : Code
  applyEntry : Env Γ → Eval r → Eval r

def Entry.make (f : Field r t) (x : Expr Γ t) : Entry Γ r :=
  ⟨f.name, ⟨[f.name, ":"] ++ x.code.tokens, 0, x.code.valid⟩,
    fun env base => ⟨f.put base.value (x.eval env).value, base.defined && (x.eval env).defined⟩⟩

def Expr.record (fields : List String) (base : Option (Expr Γ r))
    (entries : List (Entry Γ r)) (trailing : Bool) : Expr Γ r :=
  let names := entries.map Entry.name
  let parts := (match base with
    | none => []
    | some b => [["..."] ++ b.code.tokens]) ++ entries.map fun e => e.code.tokens
  ⟨⟨["{"] ++ comma parts trailing ++ ["}"], 100,
    names.all (fun n => fields.contains n) && !names.any
        (fun n => (names.filter (· == n)).length != 1) &&
      (match base with
       | none => fields.all (fun n => names.contains n)
       | some b => b.code.valid) && entries.all (fun e => e.code.valid)⟩,
    fun env =>
      let start : Eval r := match base with
        | none => ⟨r.fallback, true⟩
        | some b => b.eval env
      entries.foldl (fun acc e => e.applyEntry env acc) start⟩

-- Compose under a typed environment extension. The extended context is an
-- argument to bind, so it need not occur in a recursive datatype parameter.
structure Block (Γ : Ctx) (out : Ty) where
  code : Code
  eval : Env Γ → Eval out

def Block.body (x : Expr Γ out) : Block Γ out :=
  ⟨x.code, x.eval⟩

def Block.bind (name : String) (rhs : Expr Γ t) (rest : Block ((name, t) :: Γ) out) :
    Block Γ out :=
  ⟨⟨["val", name, "="] ++ rhs.code.tokens ++ rest.code.tokens, 0,
      !(Γ.any fun b => b.1 == name) && rhs.code.valid && rest.code.valid⟩,
    fun env =>
      let x := rhs.eval env
      let y := rest.eval (.cons x env)
      ⟨y.value, x.defined && y.defined⟩⟩

def Expr.block (b : Block Γ t) : Expr Γ t :=
  ⟨⟨["{"] ++ b.code.tokens ++ ["}"], 100, b.code.valid⟩, b.eval⟩

def Expr.andBlock (xs : List (Expr Γ .bool)) (trailing : Bool) : Expr Γ .bool :=
  ⟨⟨["and", "{"] ++ comma (xs.map fun x => x.code.tokens) trailing ++ ["}"], 100,
    xs.all fun x => x.code.valid⟩,
    fun env => ⟨xs.all fun x => (x.eval env).value, xs.all fun x => (x.eval env).defined⟩⟩

def Expr.guard (x : Expr Γ .bool) : Expr Γ .action :=
  ⟨x.code, fun env => ⟨fun _ => (x.eval env).value, (x.eval env).defined⟩⟩

def Expr.assignState (x : Expr Γ .state) : Expr Γ .action :=
  ⟨⟨["state", "'", "="] ++ x.code.tokens, 0, x.code.valid⟩,
    fun env => ⟨fun post => decide (post.state = (x.eval env).value), (x.eval env).defined⟩⟩

def Expr.assignInput (x : Expr Γ .input) : Expr Γ .action :=
  ⟨⟨["input", "'", "="] ++ x.code.tokens, 0, x.code.valid⟩,
    fun env => ⟨fun post => decide (post.input = (x.eval env).value), (x.eval env).defined⟩⟩

def Expr.allBlock (xs : List (Expr Γ .action)) (trailing : Bool) : Expr Γ .action :=
  ⟨⟨["all", "{"] ++ comma (xs.map fun x => x.code.tokens) trailing ++ ["}"], 100,
    xs.all fun x => x.code.valid⟩,
    fun env => ⟨fun post => xs.all fun x => (x.eval env).value post,
      xs.all fun x => (x.eval env).defined⟩⟩

inductive Args (Γ : Ctx) : Ctx → Type where
  | nil : Args Γ []
  | cons : Expr Γ b.2 → Args Γ bs → Args Γ (b :: bs)

def Args.codes : Args Γ params → List Code
  | .nil => []
  | .cons x xs => x.code :: xs.codes

def Args.eval : Args Γ params → Env Γ → Env ambient → Env (params ++ ambient)
  | .nil, _, ambient => ambient
  | .cons x xs, env, ambient => .cons (x.eval env) (xs.eval env ambient)

def Args.defined : Args Γ params → Env Γ → Bool
  | .nil, _ => true
  | .cons x xs, env => (x.eval env).defined && xs.defined env

inductive Kind where
  | pureDef | pureVal | stateDef | stateVal | action

def Kind.prefix : Kind → List String
  | .pureDef => ["pure", "def"]
  | .pureVal => ["pure", "val"]
  | .stateDef => ["def"]
  | .stateVal => ["val"]
  | .action => ["action"]

abbrev globals : Ctx := [("state", .state), ("input", .input)]

abbrev Kind.ambient : Kind → Ctx
  | .pureDef | .pureVal => []
  | _ => globals

structure Decl (k : Kind) (params : Ctx) (t : Ty) where
  name : String
  body : Expr (params ++ k.ambient) t

def Decl.code (d : Decl k params t) (parameters annotation : Bool) : Code :=
  ⟨k.prefix ++ [d.name] ++
    (if parameters then ["("] ++ comma (params.map fun p => [p.1, ":"] ++ p.2.tokens) false ++ [")"] else []) ++
    (if annotation then [":"] ++ t.tokens else []) ++ ["="] ++ d.body.code.tokens,
    0, d.body.code.valid && (parameters || params.isEmpty) &&
      (params ++ k.ambient).all (fun b => ((params ++ k.ambient).filter (fun p => p.1 == b.1)).length == 1)⟩

def Expr.call (d : Decl k params t) (ambient : Refs Γ k.ambient) (args : Args Γ params)
    (parens : Bool) : Expr Γ t :=
  ⟨⟨[d.name] ++ (if parens then ["("] ++ comma (args.codes.map Code.tokens) false ++ [")"] else []),
    100, (parens || params.isEmpty) && args.codes.all Code.valid⟩,
    fun env =>
      let x := d.body.eval (args.eval env (ambient.select env))
      ⟨x.value, args.defined env && x.defined⟩⟩

def worldEnv (w : World) : Env globals :=
  .cons ⟨w.state, true⟩ (.cons ⟨w.input, true⟩ .nil)

def Decl.run (d : Decl .action params .action) (args : Args [] params) (pre : World) :
    Eval .action :=
  let x := d.body.eval (args.eval .nil (worldEnv pre))
  ⟨x.value, args.defined .nil && x.defined⟩

def stepHolds (d : Decl .action params .action) (args : Args [] params)
    (pre post : World) : Bool :=
  let x := d.run args pre
  x.defined && x.value post

def Step (d : Decl .action params .action) (args : Args [] params)
    (pre post : World) : Prop :=
  stepHolds d args pre post = true

namespace Fields

def result_category : Field .result .str :=
  ⟨"category", fun x => x.category, fun x y => { x with category := y }⟩

def result_phase : Field .result .int :=
  ⟨"phase", fun x => x.phase, fun x y => { x with phase := y }⟩

def result_durable : Field .result .bool :=
  ⟨"durable", fun x => x.durable, fun x y => { x with durable := y }⟩

def result_selected : Field .result .bool :=
  ⟨"selected", fun x => x.selected, fun x y => { x with selected := y }⟩

def result_names : List String := [result_category.name, result_phase.name, result_durable.name, result_selected.name]

def result_types : List (String × Ty) := [result_category.signature, result_phase.signature, result_durable.signature, result_selected.signature]

def caller_stage : Field .caller .str :=
  ⟨"stage", fun x => x.stage, fun x y => { x with stage := y }⟩

def caller_dir : Field .caller .int :=
  ⟨"dir", fun x => x.dir, fun x y => { x with dir := y }⟩

def caller_fd : Field .caller .int :=
  ⟨"fd", fun x => x.fd, fun x y => { x with fd := y }⟩

def caller_hold : Field .caller .str :=
  ⟨"hold", fun x => x.hold, fun x y => { x with hold := y }⟩

def caller_cause : Field .caller .str :=
  ⟨"cause", fun x => x.cause, fun x y => { x with cause := y }⟩

def caller_result : Field .caller .result :=
  ⟨"result", fun x => x.result, fun x y => { x with result := y }⟩

def caller_again : Field .caller .bool :=
  ⟨"again", fun x => x.again, fun x y => { x with again := y }⟩

def caller_names : List String := [caller_stage.name, caller_dir.name, caller_fd.name, caller_hold.name, caller_cause.name, caller_result.name, caller_again.name]

def caller_types : List (String × Ty) := [caller_stage.signature, caller_dir.signature, caller_fd.signature, caller_hold.signature, caller_cause.signature, caller_result.signature, caller_again.signature]

def state_callers : Field .state (.list .caller) :=
  ⟨"callers", fun x => x.callers, fun x y => { x with callers := y }⟩

def state_leaf : Field .state .str :=
  ⟨"leaf", fun x => x.leaf, fun x y => { x with leaf := y }⟩

def state_creator : Field .state .int :=
  ⟨"creator", fun x => x.creator, fun x y => { x with creator := y }⟩

def state_nestedParent : Field .state .int :=
  ⟨"nestedParent", fun x => x.nestedParent, fun x y => { x with nestedParent := y }⟩

def state_records : Field .state (.list .str) :=
  ⟨"records", fun x => x.records, fun x y => { x with records := y }⟩

def state_consumer : Field .state .int :=
  ⟨"consumer", fun x => x.consumer, fun x y => { x with consumer := y }⟩

def state_sender : Field .state .int :=
  ⟨"sender", fun x => x.sender, fun x y => { x with sender := y }⟩

def state_attempts : Field .state .int :=
  ⟨"attempts", fun x => x.attempts, fun x y => { x with attempts := y }⟩

def state_reply : Field .state .str :=
  ⟨"reply", fun x => x.reply, fun x y => { x with reply := y }⟩

def state_peer : Field .state .str :=
  ⟨"peer", fun x => x.peer, fun x y => { x with peer := y }⟩

def state_host : Field .state .bool :=
  ⟨"host", fun x => x.host, fun x y => { x with host := y }⟩

def state_hostPublished : Field .state .bool :=
  ⟨"hostPublished", fun x => x.hostPublished, fun x y => { x with hostPublished := y }⟩

def state_names : List String := [state_callers.name, state_leaf.name, state_creator.name, state_nestedParent.name, state_records.name, state_consumer.name, state_sender.name, state_attempts.name, state_reply.name, state_peer.name, state_host.name, state_hostPublished.name]

def state_types : List (String × Ty) := [state_callers.signature, state_leaf.signature, state_creator.signature, state_nestedParent.signature, state_records.signature, state_consumer.signature, state_sender.signature, state_attempts.signature, state_reply.signature, state_peer.signature, state_host.signature, state_hostPublished.signature]

def input_op : Field .input .str :=
  ⟨"op", fun x => x.op, fun x y => { x with op := y }⟩

def input_actor : Field .input .int :=
  ⟨"actor", fun x => x.actor, fun x y => { x with actor := y }⟩

def input_value : Field .input .str :=
  ⟨"value", fun x => x.value, fun x y => { x with value := y }⟩

def input_slot : Field .input .int :=
  ⟨"slot", fun x => x.slot, fun x y => { x with slot := y }⟩

def input_wall : Field .input .int :=
  ⟨"wall", fun x => x.wall, fun x y => { x with wall := y }⟩

def input_tick : Field .input .int :=
  ⟨"tick", fun x => x.tick, fun x y => { x with tick := y }⟩

def input_ok : Field .input .bool :=
  ⟨"ok", fun x => x.ok, fun x y => { x with ok := y }⟩

def input_names : List String := [input_op.name, input_actor.name, input_value.name, input_slot.name, input_wall.name, input_tick.name, input_ok.name]

def input_types : List (String × Ty) := [input_op.signature, input_actor.signature, input_value.signature, input_slot.signature, input_wall.signature, input_tick.signature, input_ok.signature]

end Fields

end XAcquisition


namespace XAcquisition

-- The selected chunks begin at a physical line boundary and end in LF.
-- The local lexer accepts only the ASCII productions used by these spans.
inductive ByteTree where
  | leaf (bytes : String)
  | join (left right : ByteTree)

def ByteTree.payload : ByteTree → String
  | .leaf bytes => bytes
  | .join left right => left.payload ++ right.payload

def asciiDigit (c : Char) : Bool :=
  decide ('0' ≤ c ∧ c ≤ '9')

def asciiName (c : Char) : Bool :=
  c == '_' || decide ('a' ≤ c ∧ c ≤ 'z') || decide ('A' ≤ c ∧ c ≤ 'Z')

def whitespace (c : Char) : Bool :=
  c == ' ' || c == '\t' || c == '\r' || c == '\n'

def scanString (chars : List Char) : Option (List Char × List Char) :=
  match chars with
  | [] => none
  | '"' :: rest => some (['"'], rest)
  | c :: rest =>
    if c == '\n' || c == '\r' || c == '\\' then none
    else (scanString rest).map fun (body, next) => (c :: body, next)

def lex (fuel : Nat) (chars : List Char) : Option (List String) :=
  match fuel, chars with
  | _, [] => some []
  | 0, _ :: _ => none
  | n + 1, c :: rest =>
    let emit := fun (token : List Char) next => (lex n next).map (String.ofList token :: ·)
    if whitespace c then lex n rest
    else if asciiName c then
      let ident := fun x => asciiName x || asciiDigit x
      emit (c :: rest.takeWhile ident) (rest.dropWhile ident)
    else if asciiDigit c then
      emit (c :: rest.takeWhile asciiDigit) (rest.dropWhile asciiDigit)
    else if c == '"' then
      (scanString rest).bind fun (quoted, next) => emit (c :: quoted) next
    else
      match c, rest with
      | '/', '/' :: tail => lex n (tail.dropWhile (· != '\n'))
      | '.', '.' :: '.' :: tail => emit ['.', '.', '.'] tail
      | '=', '>' :: tail => emit ['=', '>'] tail
      | '=', '=' :: tail => emit ['=', '='] tail
      | '!', '=' :: tail => emit ['!', '='] tail
      | '<', '=' :: tail => emit ['<', '='] tail
      | '>', '=' :: tail => emit ['>', '='] tail
      | _, _ =>
        if "{}()[]:,.=+-<>'".toList.contains c then emit [c] rest else none

def localChunk (bytes : String) (tokens : List String) : Bool :=
  decide (0 < bytes.length ∧ bytes.length ≤ 256) &&
    bytes.toList.all (fun c => decide (c.toNat < 128)) &&
    ((bytes.toList.reverse.head?) == some '\n') &&
    (lex bytes.length bytes.toList == some tokens)

def LocalLex (bytes : String) (tokens : List String) : Prop :=
  localChunk bytes tokens = true

instance (bytes : String) (tokens : List String) : Decidable (LocalLex bytes tokens) :=
  inferInstanceAs (Decidable (localChunk bytes tokens = true))

-- Every new chunk starts just after LF. LF terminates comments, and an
-- unterminated string or unknown character fails the local lexer.
inductive LexSpan : Nat → Nat → String → List String → Prop where
  | one {start length : Nat} {bytes : String} {tokens : List String} :
      LocalLex bytes tokens → bytes.length = length →
      LexSpan start (start + length) bytes tokens
  | join : LexSpan lo mid left lt → LexSpan mid hi right rt →
      LexSpan lo hi (left ++ right) (lt ++ rt)

structure Checked (code : Code) (lo hi : Nat) (raw : String) : Prop where
  witnessed : ∃ tokens, LexSpan lo hi raw tokens ∧ code.tokens = tokens
  wellFormed : code.valid = true

theorem Checked.ofSpan {code : Code} {lo hi : Nat} {raw : String} (tokens : List String) (span : LexSpan lo hi raw tokens)
    (parsed : code.tokens = tokens) (valid : code.valid = true) :
    Checked code lo hi raw :=
  ⟨⟨tokens, span, parsed⟩, valid⟩

def recordHeader (name : String) (fields : List (String × Ty)) (trail : Bool) : Code :=
  ⟨["type", name, "=", "{"] ++ comma (fields.map fun (n, t) => [n, ":"] ++ t.tokens) trail ++ ["}"],
    0, true⟩

def varHeader (name : String) (t : Ty) : Code :=
  ⟨["var", name, ":"] ++ t.tokens, 0, true⟩

def distinctNames (names : List String) : Bool :=
  names.all fun n => (names.filter (· == n)).length == 1


-- BEGIN GENERATED DERIVATIONS

def bytes_0 : String := "// One sealed standalone X create_post approval, phase 1. Under a pinned private\n// directory and a persistent lock name, at most one executor owns submission;\n// only a fresh authorized executor with a durable claim may attempt transport.\n"

def bytes_1 : String := "// A returned Complete needs a matching durable receipt. Host commit is separate.\n"

def bytes_2 : String := "module x_submission {\n"

def bytes_3 : String := "  type Result = {category: str, phase: int, durable: bool, selected: bool}\n"

def bytes_4 : String := "  type Caller = {\n    stage: str, dir: int, fd: int, hold: str, cause: str, result: Result, again: bool,\n  }\n"

def bytes_5 : String := "  type State = {\n    callers: List[Caller], leaf: str, creator: int, nestedParent: int,\n    records: List[str], consumer: int, sender: int, attempts: int,\n    reply: str, peer: str, host: bool, hostPublished: bool,\n  }\n"

def bytes_6 : String := "  type Input = {op: str, actor: int, value: str, slot: int, wall: int, tick: int, ok: bool}\n"

def bytes_7 : String := "\n"

def bytes_8 : String := "  pure def outcome(category: str, phase: int, durable: bool, selected: bool): Result =\n    {category: category, phase: phase, durable: durable, selected: selected}\n"

def bytes_9 : String := "  pure val u0 = outcome(\"Unknown\", 0, false, false)\n"

def bytes_10 : String := "  pure val u1 = outcome(\"Unknown\", 1, false, false)\n"

def bytes_11 : String := "  pure val d0 = outcome(\"Denied\", 0, false, false)\n"

def bytes_12 : String := "  pure val unsent0 = outcome(\"Unsent\", 0, false, false)\n"

def bytes_13 : String := "  pure val unsent1 = outcome(\"Unsent\", 1, false, false)\n"

def bytes_14 : String := "  pure val idle: Caller = {\n    stage: \"idle\", dir: 0, fd: 0, hold: \"none\", cause: \"\", again: false, result: u0,\n  }\n"

def bytes_15 : String := "  pure val initial: State = {\n    callers: [idle, idle, idle], leaf: \"unconfigured\", creator: 0, nestedParent: 0,\n    records: [\"missing\", \"missing\", \"missing\", \"missing\"], consumer: 0,\n"

def bytes_16 : String := "    sender: 0, attempts: 0, reply: \"\", peer: \"\", host: false, hostPublished: false,\n  }\n"

def bytes_17 : String := "  pure val roles = Set(1, 2)\n"

def bytes_18 : String := "  pure val callers = Set(1, 2, 3)\n"

def bytes_19 : String := "  pure val files = Set(0, 1, 2, 3) // Consumed, Action, Claim 1, Receipt 1\n\n"

def bytes_20 : String := "  var state: State\n"

def bytes_21 : String := "  var input: Input\n"

def bytes_22 : String := "\n"

def bytes_23 : String := "  pure def event(op: str, actor: int, value: str, slot: int): Input =\n    {op: op, actor: actor, value: value, slot: slot, wall: 0, tick: 0, ok: false}\n"

def bytes_24 : String := "  action record(s: State, e: Input): bool = {\n    val after = s\n    val observed = e\n    all { state' = after, input' = observed }\n  }\n"

def bytes_25 : String := "  action init = record(initial, event(\"init\", 0, \"\", -1))\n"

def bytes_26 : String := "\n"

def bytes_27 : String := "  pure def caller(s: State, a: int): Caller =\n    if (1 <= a and a <= s.callers.length()) s.callers.nth(a - 1) else idle\n"

def bytes_28 : String := "  pure def update(s: State, a: int, c: Caller): State =\n    { ...s, callers: s.callers.replaceAt(a - 1, c) }\n"

def bytes_29 : String := "  pure def journal(s: State, i: int, value: str): State =\n    { ...s, records: s.records.replaceAt(i, value) }\n"

def bytes_30 : String := "  pure def row(s: State, i: int): str =\n    if (0 <= i and i < s.records.length()) s.records.nth(i) else \"missing\"\n"

def bytes_31 : String := "  def at(a: int, name: str): bool = caller(state, a).stage == name\n"

def bytes_32 : String := "  pure def active(s: State, a: int): bool =\n    caller(s, a).stage != \"idle\" and caller(s, a).stage != \"done\" and caller(s, a).stage != \"crashed\"\n  pure def scheduled(s: State, a: int): bool =\n    s.nestedParent != a or not(active(s, 3))\n"

def bytes_33 : String := "  pure def advance(s: State, a: int, nextStage: str): State =\n    update(s, a, { ...caller(s, a), stage: nextStage, cause: \"\" })\n"

def bytes_34 : String := "  pure def finish(s: State, a: int, why: str, result: Result): State =\n    update(s, a, { ...caller(s, a), stage: \"done\", dir: 0, fd: 0, hold: \"none\", cause: why, result: result })\n"

def bytes_35 : String := "  pure def returning(s: State, a: int, why: str, result: Result): State =\n    update(s, a, { ...caller(s, a), stage: \"release\", cause: why, result: result })\n"

def bytes_36 : String := "  pure def openFd(s: State, a: int, inode: int): State =\n    update(s, a, { ...caller(s, a), stage: \"validate\", fd: inode, cause: \"\" })\n"

def bytes_37 : String := "  pure def inode(leaf: str): int =\n    if (leaf == \"safe\" or leaf == \"unsafe\" or leaf == \"disposable\") 1 else if (leaf == \"replacement\") 2 else 0\n"

def bytes_38 : String := "  pure def protectedStage(stage: str): bool =\n    Set(\"files\", \"fresh\", \"beforeConsume\", \"consume\", \"syncConsumed\", \"afterConsume\",\n        \"actionAuth\", \"resource\", \"writeAction\", \"syncAction\", \"resourceClose\", \"afterAction\",\n"

def bytes_39 : String := "        \"phaseAuth\", \"wireAuth\", \"writeClaim\", \"syncClaim\", \"afterClaim\", \"beforeWire\",\n        \"send\", \"awaitReply\", \"afterWire\", \"publishAuth\", \"beforeReceipt\", \"writeReceipt\", \"syncReceipt\", \"afterReceipt\",\n"

def bytes_40 : String := "        \"returnAuth\", \"release\").contains(stage)\n  pure def held(s: State, a: int): bool = caller(s, a).hold == \"live\"\n\n"

def bytes_41 : String := "  action fixture(leaf: str): bool = all {\n    state.leaf == \"unconfigured\",\n    record({ ...state, leaf: leaf }, event(\"fixture\", 0, leaf, -1)),\n  }\n"

def bytes_42 : String := "  // One initial invocation and one fresh invocation for each independent role.\n  // Status and reapply start in the same public admission path after restart.\n"

def bytes_43 : String := "  action enterAt(a: int, kind: str, age: int): bool = {\n    val who = caller(state, a)\n    val nextStage = if (kind == \"apply\") \"applyPreview\" else \"statusPreview\"\n    all {\n      roles.contains(a), state.leaf != \"unconfigured\", who.hold == \"none\",\n"

def bytes_44 : String := "      kind != \"apply\" or state.leaf != \"vanished\",\n      who.stage == \"idle\" or (not(who.again) and Set(\"done\", \"crashed\").contains(who.stage)),\n      record(update(state, a, { ...idle, stage: nextStage, again: who.stage != \"idle\" }),\n"

def bytes_45 : String := "        { ...event(\"enter\", a, kind, -1), wall: age, tick: age }),\n    }\n  }\n"

def bytes_46 : String := "  action enter(a: int, kind: str): bool = enterAt(a, kind, 299)\n"

def bytes_47 : String := "\n  // The parent is blocked synchronously at Before_Consume until role 3 returns.\n  action nest(a: int): bool = all {\n    roles.contains(a), at(a, \"beforeConsume\"), state.nestedParent == 0,\n"

def bytes_48 : String := "    record(advance({ ...state, nestedParent: a }, 3, \"applyPreview\"),\n      { ...event(\"nest\", a, \"apply\", -1), wall: 299, tick: 299 }),\n  }\n"

def bytes_49 : String := "  action preview(a: int, kind: str, admitted: bool): bool = all {\n    at(a, if (kind == \"apply\") \"applyPreview\" else \"statusPreview\"),\n    record(if (not(admitted)) finish(state, a, if (kind == \"apply\") \"applyPreview\" else \"statusPreview\", d0)\n"

def bytes_50 : String := "      else advance(state, a, if (kind == \"apply\") \"readApply\" else \"readStatus\"),\n      { ...event(\"preview\", a, kind, -1), ok: admitted }),\n  }\n"

def bytes_51 : String := "\n  action wrongConfirmation(a: int): bool = all {\n    at(a, \"applyPreview\"),\n    record(finish(state, a, \"wrongConfirmation\", d0), event(\"preview\", a, \"wrongConfirmation\", -1)),\n  }\n"

def bytes_52 : String := "  // A raw read fault (open/validation/sync/close) is independent of availability.\n  // Full bytes may become durable through a successful authenticated read,\n  // which includes payload full sync, checked close and directory sync.\n"

def bytes_53 : String := "  pure def seen(s: State, i: int, probe: str): str =\n    if (probe != \"ok\") probe\n    else if (row(s, i) == \"missing\") \"missing\"\n    else if (row(s, i) == \"partial\") \"invalid\"\n    else \"verified\"\n"

def bytes_54 : String := "  pure def readSynced(s: State, i: int, observed: str): State =\n    if (observed == \"verified\") journal(s, i, \"durable\") else s\n"

def bytes_55 : String := "  action read(a: int, site: str, probe: str): bool = {\n    val i = if (site == \"readReceipt\") 3 else if (site == \"readClaim\") 2\n      else if (site == \"readAction\" or site == \"readUnusedAction\") 1 else 0\n    val seenNow = seen(state, i, probe)\n"

def bytes_56 : String := "    val s = readSynced(state, i, seenNow)\n    val nextStage =\n      if (site == \"readApply\" and seenNow == \"missing\") advance(s, a, \"directory\")\n      else if (site == \"readApply\" and seenNow == \"verified\") advance(s, a, \"statusPreview\")\n"

def bytes_57 : String := "      else if (site == \"readStatus\" and seenNow == \"missing\") advance(s, a, \"readUnusedAction\")\n      else if (site == \"readStatus\" and seenNow == \"verified\") advance(s, a, \"readAction\")\n"

def bytes_58 : String := "      else if (site == \"readAction\" and seenNow == \"verified\") advance(s, a, \"scanLive\")\n      else if (site == \"readClaim\" and seenNow == \"verified\") advance(s, a, \"readReceipt\")\n"

def bytes_59 : String := "      else if (site == \"readApply\") finish(s, a, if (seenNow == \"invalid\") \"consumed:invalid\" else \"consumed:uncertain\", u0)\n      else {\n        val result = if (site == \"readReceipt\" and seenNow == \"verified\")\n          outcome(s.reply, 1, true, false)\n"

def bytes_60 : String := "          else if (site == \"readUnusedAction\" and seenNow == \"missing\") unsent0\n          else if (i >= 2) u1 else u0\n        val cause = if (site == \"readReceipt\" and seenNow == \"verified\") \"readReceipt:verified\"\n"

def bytes_61 : String := "          else if (site == \"readReceipt\" and seenNow == \"unrelated\") \"readReceipt:unrelated\"\n          else if (site == \"readClaim\" and seenNow == \"unrelated\") \"readClaim:unrelated\" else seenNow\n"

def bytes_62 : String := "        update(s, a, { ...caller(s, a), stage: \"readReturn\", cause: cause, result: result })\n      }\n    all {\n      at(a, site),\n      probe != \"unrelated\" or row(state, i) == \"full\" or row(state, i) == \"durable\",\n"

def bytes_63 : String := "      record(nextStage, event(site, a, seenNow, i)),\n    }\n  }\n"

def bytes_64 : String := "  action scanLive(a: int, live: bool): bool = all {\n    at(a, \"scanLive\"),\n    record(if (live) advance(state, a, \"readClaim\") else update(state, a,\n      { ...caller(state, a), stage: \"readReturn\", cause: \"statusLiveness\", result: u0 }),\n"

def bytes_65 : String := "      { ...event(\"scanLive\", a, \"\", -1), ok: live }),\n  }\n  action statusReturn(a: int, allowed: bool): bool = {\n    val who = caller(state, a)\n    all {\n      at(a, \"readReturn\"),\n      record(finish(state, a, if (allowed) who.cause else \"statusRight\",\n"

def bytes_66 : String := "        if (allowed) who.result else d0), event(\"statusReturn\", a, if (allowed) \"allowed\" else \"denied\", -1)),\n    }\n  }\n\n  // The borrowed directory token identifies the pinned store. The fd token\n"

def bytes_67 : String := "  // identifies the inode within that store. Numeric descriptors are\n  // process-local; an EEXIST result owns no descriptor.\n"

def bytes_68 : String := "  action directory(a: int, trusted: bool): bool = all {\n    at(a, \"directory\"),\n    record(if (trusted) update(state, a, { ...caller(state, a), stage: \"exclusive\", dir: 1 })\n      else finish(state, a, \"directoryUnsafe\", u0),\n"

def bytes_69 : String := "      event(\"directory\", a, if (trusted) \"pinned\" else \"unsafe\", -1)),\n  }\n"

def bytes_70 : String := "  action exclusive(a: int, error: str, badFallback: bool): bool = {\n    val created = { ...state, leaf: \"safe\", creator: a }\n    val after = if (error == \"created\") openFd(created, a, 1)\n"

def bytes_71 : String := "      else if (error == \"EEXIST\" or badFallback) advance(state, a, \"lookup\")\n      else finish(state, a, if (error == \"ENOENT\") \"exclusive:ENOENT\" else \"exclusive:EIO\", u0)\n    all {\n      at(a, \"exclusive\"),\n"

def bytes_72 : String := "      error != \"created\" or state.leaf == \"absent\",\n      error != \"EEXIST\" or (state.leaf != \"absent\" and state.leaf != \"vanished\"),\n      record(after, event(\"exclusive\", a, error, -1)),\n    }\n  }\n"

def bytes_73 : String := "  // The only unlink schedule is the isolated unheld preexisting fixture.\n  // \"vanished\" deliberately stays absent and cannot create a new lock.\n  action disappear(a: int): bool = all {\n    at(a, \"lookup\"), state.creator == 0, state.leaf == \"disposable\",\n"

def bytes_74 : String := "    row(state, 0) == \"missing\",\n    callers.forall(b => caller(state, b).fd == 0 and (b == a or not(active(state, b)))),\n    record({ ...state, leaf: \"vanished\" }, event(\"disappear\", a, \"fixture\", -1)),\n  }\n"

def bytes_75 : String := "  action lookup(a: int, io: bool): bool = {\n    val id = inode(state.leaf)\n    val cause = if (io) \"EIO\" else if (state.leaf == \"symlink\") \"ELOOP\" else \"ENOENT\"\n    all {\n      at(a, \"lookup\"),\n      record(if (not(io) and id > 0) openFd(state, a, id)\n"

def bytes_76 : String := "        else finish(state, a, if (io) \"lookup:EIO\" else if (cause == \"ELOOP\") \"lookup:ELOOP\" else \"lookup:ENOENT\", u0),\n        event(\"lookup\", a, if (not(io) and id > 0) \"opened\" else cause, -1)),\n    }\n  }\n"

def bytes_77 : String := "  pure def cleanup(s: State, a: int, why: str): State =\n    update(s, a, { ...caller(s, a), stage: \"cleanup\", cause: why })\n"

def bytes_78 : String := "  action validate(a: int, io: bool): bool = {\n    val value = if (io) \"metadataIO\" else if (state.leaf == \"unsafe\") \"unsafe\" else \"verified\"\n    all {\n      at(a, \"validate\"),\n"

def bytes_79 : String := "      record(if (value == \"verified\") advance(state, a, \"flock\") else cleanup(state, a, value),\n        event(\"validate\", a, value, -1)),\n    }\n  }\n"

def bytes_80 : String := "  pure def opposing(s: State, a: int, via: str): bool =\n    callers.exists(b => a != b and caller(s, b).hold == via and caller(s, a).fd == caller(s, b).fd)\n"

def bytes_81 : String := "  action flock(a: int, io: bool): bool = {\n    val who = caller(state, a)\n    val value = if (io) \"EIO\" else if (opposing(state, a, \"live\")) \"EWOULDBLOCK\"\n      else if (opposing(state, a, \"uncertain\")) \"unprovedConflict\" else \"held\"\n    all {\n"

def bytes_82 : String := "      at(a, \"flock\"),\n      record(if (value == \"held\") update(state, a, { ...who, stage: \"files\", hold: \"live\" })\n        else cleanup(state, a, value), event(\"flock\", a, value, -1)),\n    }\n  }\n"

def bytes_83 : String := "  action closeRejected(a: int, ok: bool, forceBusy: bool): bool = {\n    val why = caller(state, a).cause\n    val value = if (forceBusy or (ok and why == \"EWOULDBLOCK\")) \"Busy\"\n      else if (ok) why else \"cleanupCloseIO\"\n    all {\n      at(a, \"cleanup\"),\n"

def bytes_84 : String := "      record(finish(state, a, value, u0), { ...event(\"closeRejected\", a, why, -1), ok: ok }),\n    }\n  }\n"

def bytes_85 : String := "\n  action filesReady(a: int, ready: bool): bool = all {\n    at(a, \"files\"),\n    record(if (ready) advance(state, a, \"fresh\") else returning(state, a, \"files\", unsent0),\n      event(\"files\", a, if (ready) \"ready\" else \"unready\", -1)),\n  }\n"

def bytes_86 : String := "  pure def fresh(wall: int, tick: int): bool = 0 <= wall and wall < 300 and 0 <= tick and tick < 300\n  // The two clocks are independently sampled at every production freshness\n  // gate. The chosen offsets partition each gate, including both rollbacks.\n"

def bytes_87 : String := "  action clock(a: int, site: str, wall: int, tick: int, allowed: bool, bypass: bool): bool = {\n    val admitted = allowed and fresh(wall, tick)\n    val nextStage = if (site == \"fresh\") \"beforeConsume\" else if (site == \"phaseAuth\") \"wireAuth\"\n"

def bytes_88 : String := "      else if (site == \"wireAuth\") \"writeClaim\" else \"awaitReply\"\n    val stopped = returning(state, a, site, if (site == \"fresh\") d0\n      else if (site == \"wireAuth\") unsent1 else unsent0)\n"

def bytes_89 : String := "    val tried = { ...state, sender: a, attempts: state.attempts + 1 }\n    all {\n      at(a, site), scheduled(state, a),\n      record(if (admitted or bypass) advance(if (site == \"send\") tried else state, a, nextStage)\n"

def bytes_90 : String := "        else if (site == \"send\") advance({ ...state, reply: \"Unsent\", peer: \"noEntry\" }, a, \"afterWire\")\n        else stopped,\n        { ...event(site, a, if (allowed) \"allowed\" else \"denied\", -1), wall: wall, tick: tick }),\n    }\n  }\n"

def bytes_91 : String := "  action sample(a: int, site: str): bool = any {\n    clock(a, site, 299, 299, true, false),\n    clock(a, site, 300, 299, true, false),\n    clock(a, site, 301, 301, true, false),\n    clock(a, site, -1, 299, true, false),\n"

def bytes_92 : String := "    clock(a, site, 299, -1, true, false),\n    clock(a, site, 299, 300, true, false),\n    all { site != \"fresh\", clock(a, site, 299, 299, false, false) },\n  }\n\n  // A request may remain outstanding while the other process returns.\n"

def bytes_93 : String := "  // \"lost\" represents peer acceptance with no usable reply; \"ambiguous\"\n  // also covers rejected or malformed responses, with no follow-up send.\n  action observe(a: int, peer: str): bool = all {\n    at(a, \"awaitReply\"),\n"

def bytes_94 : String := "    record(advance({ ...state, peer: peer, reply: if (peer == \"matched\") \"Complete\" else \"Unknown\" },\n      a, \"afterWire\"), event(\"observe\", a, peer, -1)),\n  }\n  action cut(a: int, site: str, proceed: bool): bool = {\n"

def bytes_95 : String := "    val nextStage = if (site == \"beforeConsume\") \"consume\" else if (site == \"afterConsume\") \"actionAuth\"\n      else if (site == \"afterAction\") \"phaseAuth\" else if (site == \"afterClaim\") \"beforeWire\"\n"

def bytes_96 : String := "      else if (site == \"beforeWire\") \"send\" else if (site == \"afterWire\") \"publishAuth\"\n      else if (site == \"beforeReceipt\") \"writeReceipt\" else \"returnAuth\"\n    all {\n      at(a, site), scheduled(state, a),\n"

def bytes_97 : String := "      record(if (proceed) advance(state, a, nextStage) else returning(state, a, site,\n        if (site == \"beforeConsume\") unsent0 else if (site == \"afterConsume\" or site == \"afterAction\") u0 else u1),\n"

def bytes_98 : String := "        event(site, a, if (proceed) \"continue\" else \"stop\", -1)),\n    }\n  }\n  action authorize(a: int, site: str, allowed: bool): bool = {\n    val s = state\n    val result = if (s.reply == \"Complete\") outcome(\"Complete\", 1, true, true)\n"

def bytes_99 : String := "      else outcome(s.reply, 1, true, false)\n    all {\n      at(a, site),\n      record(if (site == \"returnAuth\")\n          returning(s, a, site, if (allowed) result else outcome(\"Denied\", 1, false, false))\n"

def bytes_100 : String := "        else if (not(allowed)) returning(s, a, site, if (site == \"actionAuth\") unsent0 else u1)\n        else advance(s, a, if (site == \"actionAuth\") \"resource\" else \"beforeReceipt\"),\n        event(site, a, if (allowed) \"allowed\" else \"denied\", -1)),\n    }\n"

def bytes_101 : String := "  }\n  action resource(a: int, site: str, ok: bool): bool = all {\n    at(a, site),\n    record(if (ok) advance(state, a, if (site == \"resource\") \"writeAction\" else \"afterAction\")\n"

def bytes_102 : String := "      else returning(state, a, site, u0), event(site, a, if (ok) \"ok\" else \"io\", 1)),\n  }\n\n  pure def writeStage(i: int): str =\n    if (i == 0) \"consume\" else if (i == 1) \"writeAction\" else if (i == 2) \"writeClaim\" else \"writeReceipt\"\n"

def bytes_103 : String := "  pure def syncStage(i: int): str =\n    if (i == 0) \"syncConsumed\" else if (i == 1) \"syncAction\" else if (i == 2) \"syncClaim\" else \"syncReceipt\"\n  pure def writeFailure(i: int): Result = if (i < 2) u0 else u1\n"

def bytes_104 : String := "  action write(a: int, i: int, mode: str): bool = {\n    val observed = if (row(state, i) != \"missing\") \"exists\" else mode\n    val written = if (observed == \"full\" or observed == \"partial\") journal(state, i, observed) else state\n"

def bytes_105 : String := "    val s = if (i == 0 and (observed == \"full\" or observed == \"partial\"))\n      { ...written, consumer: a } else written\n    all {\n      at(a, writeStage(i)),\n      mode == \"full\" or row(state, i) == \"missing\",\n"

def bytes_106 : String := "      record(if (observed == \"full\") advance(s, a, syncStage(i))\n        else returning(s, a, if (i == 0 and observed == \"exists\") \"staleMissing\" else observed, writeFailure(i)),\n        event(\"write\", a, observed, i)),\n    }\n  }\n"

def bytes_107 : String := "  action sync(a: int, i: int, mode: str): bool = {\n    val nextStage = if (i == 0) \"afterConsume\" else if (i == 1) \"resourceClose\"\n      else if (i == 2) \"afterClaim\" else \"afterReceipt\"\n    all {\n      at(a, syncStage(i)),\n"

def bytes_108 : String := "      record(if (mode == \"durable\") advance(journal(state, i, \"durable\"), a, nextStage)\n        else returning(state, a, mode, writeFailure(i)), event(\"sync\", a, mode, i)),\n    }\n  }\n\n  action release(a: int, mode: str): bool = {\n"

def bytes_109 : String := "    val who = caller(state, a)\n    val after = if (mode == \"ok\") finish(state, a, who.cause, who.result)\n      else if (mode == \"ioClosed\") finish(state, a, \"releaseIO\", u0)\n"

def bytes_110 : String := "      else update(state, a, { ...who, stage: \"done\", hold: \"uncertain\", cause: \"releaseIO\", result: u0 })\n    all {\n      at(a, \"release\"),\n      record(after, event(\"release\", a, mode, -1)),\n    }\n  }\n"

def bytes_111 : String := "  // Process death drops fds, never removes the lock leaf, and retains any\n  // partial or fully written journal row. Death is not a simulated power loss.\n  action crash(a: int): bool = {\n    val who = caller(state, a)\n    all {\n"

def bytes_112 : String := "      roles.contains(a), scheduled(state, a), who.fd != 0,\n      record(update(state, a, { ...idle, stage: \"crashed\", again: who.again }),\n        event(\"crash\", a, who.stage, -1)),\n    }\n  }\n  action hostCommit(a: int, published: bool): bool = all {\n"

def bytes_113 : String := "    at(a, \"done\"), caller(state, a).result.selected, not(state.host),\n    record({ ...state, host: true, hostPublished: published },\n      event(\"hostCommit\", a, if (published) \"published\" else \"familyOnly\", -1)),\n  }\n\n  action reads(a: int): bool = {\n"

def bytes_114 : String := "    nondet probe = Set(\"ok\", \"io\", \"unrelated\").oneOf()\n    val site = caller(state, a).stage\n    all {\n      Set(\"readApply\", \"readStatus\", \"readUnusedAction\", \"readAction\", \"readClaim\", \"readReceipt\").contains(site),\n      read(a, site, probe),\n    }\n"

def bytes_115 : String := "  }\n  action publications(a: int): bool = {\n    nondet mode = Set(\"durable\", \"payloadSyncIO\", \"recordCloseIO\", \"directorySyncIO\").oneOf()\n    val site = caller(state, a).stage\n    val i = if (site == \"consume\" or site == \"syncConsumed\") 0\n"

def bytes_116 : String := "      else if (site == \"writeAction\" or site == \"syncAction\") 1\n      else if (site == \"writeClaim\" or site == \"syncClaim\") 2 else 3\n    any {\n      write(a, i, \"full\"), write(a, i, \"partial\"), write(a, i, \"openIO\"), sync(a, i, mode),\n    }\n  }\n"

def bytes_117 : String := "  action cuts(a: int): bool = {\n    val site = caller(state, a).stage\n    all {\n      Set(\"beforeConsume\", \"afterConsume\", \"afterAction\", \"afterClaim\",\n          \"beforeWire\", \"afterWire\", \"beforeReceipt\", \"afterReceipt\").contains(site),\n"

def bytes_118 : String := "      any { cut(a, site, true), cut(a, site, false) },\n    }\n  }\n  action callStep(a: int): bool = {\n    nondet ok = Set(true, false).oneOf()\n    any {\n      preview(a, \"apply\", ok), wrongConfirmation(a), preview(a, \"status\", ok),\n"

def bytes_119 : String := "      reads(a), scanLive(a, ok), statusReturn(a, ok),\n      directory(a, ok), exclusive(a, \"created\", false), exclusive(a, \"EEXIST\", false),\n      exclusive(a, \"ENOENT\", false), exclusive(a, \"EIO\", false), disappear(a),\n"

def bytes_120 : String := "      lookup(a, not(ok)), validate(a, not(ok)), flock(a, not(ok)), closeRejected(a, ok, false),\n      filesReady(a, ok), sample(a, \"fresh\"), cuts(a), authorize(a, \"actionAuth\", ok),\n"

def bytes_121 : String := "      resource(a, \"resource\", ok), resource(a, \"resourceClose\", ok), sample(a, \"phaseAuth\"),\n      sample(a, \"wireAuth\"), sample(a, \"send\"), observe(a, \"matched\"), observe(a, \"lost\"),\n      observe(a, \"ambiguous\"), authorize(a, \"publishAuth\", ok),\n"

def bytes_122 : String := "      authorize(a, \"returnAuth\", ok), publications(a),\n      release(a, \"ok\"), release(a, \"ioClosed\"), release(a, \"ioUncertain\"),\n    }\n  }\n  action step = {\n    nondet a = callers.oneOf()\n"

def bytes_123 : String := "    nondet leaf = Set(\"absent\", \"safe\", \"unsafe\", \"symlink\", \"disposable\").oneOf()\n    any {\n      fixture(leaf), enter(a, \"apply\"), enterAt(a, \"apply\", 301),\n      enter(a, \"status\"), enterAt(a, \"status\", 301), nest(a),\n"

def bytes_124 : String := "      callStep(a), crash(a), hostCommit(a, true),\n    }\n  }\n\n  // Check the custody and evidence rules independently of the action that\n  // updated the state. Current-step obligations use the raw observation.\n"

def bytes_125 : String := "  pure def terminalEvidence(s: State, a: int): bool = {\n    val who = caller(s, a)\n    val r = who.result\n    if (who.stage != \"done\") true\n    else and {\n      who.cause == \"readReceipt:verified\" implies r == outcome(s.reply, 1, true, false),\n"

def bytes_126 : String := "      (who.cause == \"readReceipt:unrelated\" or who.cause == \"readClaim:unrelated\") implies r == u1,\n      Set(\"Busy\", \"directoryUnsafe\", \"metadataIO\", \"unsafe\", \"EIO\", \"exclusive:ENOENT\",\n"

def bytes_127 : String := "          \"exclusive:EIO\", \"lookup:ENOENT\", \"lookup:EIO\", \"lookup:ELOOP\", \"unprovedConflict\")\n        .contains(who.cause) implies r == u0,\n      r.durable implies (row(s, 3) == \"durable\" and r.phase == 1 and r.category == s.reply),\n"

def bytes_128 : String := "      r.category == \"Complete\" implies (r.durable and s.reply == \"Complete\" and s.attempts == 1),\n      r.selected implies (a == s.sender and r.category == \"Complete\" and who.cause == \"returnAuth\"),\n"

def bytes_129 : String := "      Set(\"releaseIO\", \"cleanupCloseIO\").contains(who.cause) implies r == u0,\n      who.cause == \"staleMissing\" implies (row(s, 0) != \"missing\" and r == u0),\n    }\n  }\n  val exclusiveOwners = callers.filter(a => held(state, a)).size() <= 1\n"

def bytes_130 : String := "  val custody = and {\n    exclusiveOwners,\n    callers.forall(a => {\n      val who = caller(state, a)\n      and {\n        protectedStage(who.stage) implies held(state, a),\n"

def bytes_131 : String := "        (who.fd != 0 or Set(\"exclusive\", \"lookup\").contains(who.stage)) implies who.dir == 1,\n        who.fd != 0 implies (inode(state.leaf) == who.fd and who.stage != \"crashed\"),\n        held(state, a) implies\n"

def bytes_132 : String := "          (who.fd == 1 and Set(\"safe\", \"disposable\").contains(state.leaf) and roles.contains(a)),\n        who.hold == \"uncertain\" implies\n          (who.stage == \"done\" and who.fd == 1 and who.cause == \"releaseIO\"),\n      }\n    }),\n"

def bytes_133 : String := "    active(state, 3) implies\n      (roles.contains(state.nestedParent) and at(if (state.nestedParent == 2) 2 else 1, \"beforeConsume\")),\n    state.creator != 3,\n  }\n"

def bytes_134 : String := "  val acquisition = and {\n    callers.forall(a => {\n      val actor = input.actor == a\n      val who = caller(state, a)\n      and {\n        (actor and input.op == \"exclusive\" and at(a, \"lookup\")) implies\n"

def bytes_135 : String := "          (input.value == \"EEXIST\" and who.fd == 0),\n        (actor and input.op == \"closeRejected\") implies\n          (who.fd == 0 and (who.cause == \"Busy\") == (input.value == \"EWOULDBLOCK\" and input.ok)),\n"

def bytes_136 : String := "        (actor and input.op == \"flock\" and who.cause == \"EWOULDBLOCK\") implies\n          opposing(state, a, \"live\"),\n      }\n    }),\n  }\n"

def bytes_137 : String := "  val authority = and {\n    state.attempts >= 0 and state.attempts <= 1,\n    state.attempts == 0 implies state.sender == 0,\n    state.attempts > 0 implies\n"

def bytes_138 : String := "      (roles.contains(state.sender) and state.sender == state.consumer and row(state, 2) == \"durable\"),\n    callers.forall(a =>\n      (input.actor == a and Set(\"fresh\", \"phaseAuth\", \"wireAuth\", \"send\").contains(input.op) and\n"

def bytes_139 : String := "        caller(state, a).stage != \"release\" and\n        (input.op != \"send\" or state.sender == a)) implies\n        (input.value == \"allowed\" and fresh(input.wall, input.tick) and held(state, a) and roles.contains(a))),\n  }\n  val evidence = and {\n"

def bytes_140 : String := "    (state.consumer == 0) == (row(state, 0) == \"missing\"),\n    row(state, 1) != \"missing\" implies row(state, 0) == \"durable\",\n    row(state, 2) != \"missing\" implies row(state, 1) == \"durable\",\n    (state.reply == \"Complete\") == (state.peer == \"matched\"),\n"

def bytes_141 : String := "    state.peer == \"matched\" implies state.attempts == 1,\n    row(state, 3) != \"missing\" implies\n      (row(state, 2) == \"durable\" and (state.attempts == 1 or state.reply == \"Unsent\")),\n"

def bytes_142 : String := "    state.host implies (state.hostPublished and row(state, 3) == \"durable\" and state.reply == \"Complete\"),\n    callers.forall(a => terminalEvidence(state, a)),\n  }\n  val defined = and {\n    state.callers.length() == 3 and state.records.length() == 4,\n"

def bytes_143 : String := "    Set(0, 1, 2).contains(state.creator) and Set(0, 1, 2).contains(state.nestedParent),\n    Set(0, 1, 2).contains(state.consumer) and Set(0, 1, 2, 3).contains(state.sender),\n"

def bytes_144 : String := "    Set(0, 1, 2, 3).contains(input.actor) and Set(-1, 0, 1, 2, 3).contains(input.slot),\n    files.forall(i => Set(\"missing\", \"partial\", \"full\", \"durable\").contains(row(state, i))),\n  }\n"

def bytes_145 : String := "  val safe = defined and custody and acquisition and authority and evidence\n\n  // Negative controls use ordinary reachable prefixes. The single exceptional\n  // transition in each step entry point violates one reviewed rule.\n"

def bytes_146 : String := "  action happy(a: int): bool = any {\n    preview(a, \"apply\", true), preview(a, \"status\", true), read(a, \"readApply\", \"ok\"),\n    read(a, \"readStatus\", \"ok\"), read(a, \"readAction\", \"ok\"), scanLive(a, true), read(a, \"readClaim\", \"ok\"),\n"

def bytes_147 : String := "    read(a, \"readReceipt\", \"ok\"), statusReturn(a, true), directory(a, true),\n    exclusive(a, \"created\", false), exclusive(a, \"EEXIST\", false), lookup(a, false),\n    validate(a, false), flock(a, false), closeRejected(a, true, false), filesReady(a, true),\n"

def bytes_148 : String := "    clock(a, \"fresh\", 299, 299, true, false), cut(a, \"beforeConsume\", true),\n    write(a, 0, \"full\"), sync(a, 0, \"durable\"), cut(a, \"afterConsume\", true),\n    authorize(a, \"actionAuth\", true), resource(a, \"resource\", true), write(a, 1, \"full\"),\n"

def bytes_149 : String := "    sync(a, 1, \"durable\"), resource(a, \"resourceClose\", true), cut(a, \"afterAction\", true),\n    clock(a, \"phaseAuth\", 299, 299, true, false), clock(a, \"wireAuth\", 299, 299, true, false),\n"

def bytes_150 : String := "    write(a, 2, \"full\"), sync(a, 2, \"durable\"), cut(a, \"afterClaim\", true),\n    cut(a, \"beforeWire\", true), clock(a, \"send\", 299, 299, true, false),\n    observe(a, \"matched\"), cut(a, \"afterWire\", true), authorize(a, \"publishAuth\", true),\n"

def bytes_151 : String := "    cut(a, \"beforeReceipt\", true),\n    write(a, 3, \"full\"), sync(a, 3, \"durable\"), cut(a, \"afterReceipt\", true),\n    authorize(a, \"returnAuth\", true), release(a, \"ok\"),\n  }\n  action prefix = any { fixture(\"absent\"), enter(1, \"apply\"), happy(1) }\n"

def bytes_152 : String := "  action earlyRelease = all {\n    at(1, \"beforeConsume\"),\n    record(update(state, 1, { ...caller(state, 1), hold: \"none\", fd: 0 }),\n      event(\"earlyRelease\", 1, \"\", -1)),\n  }\n  action stepEarlyRelease = any { prefix, earlyRelease }\n"

def bytes_153 : String := "  action stepIOAsBusy = any {\n    prefix, flock(1, true), closeRejected(1, true, true),\n  }\n  action stepBusyCloseIO = any {\n    prefix, enter(2, \"apply\"), happy(2),\n    all { caller(state, 2).cause == \"EWOULDBLOCK\", closeRejected(2, false, true) },\n  }\n"

def bytes_154 : String := "  action stepArbitraryFallback = any { prefix, exclusive(1, \"ENOENT\", true) }\n  action useForeignDirectory = all {\n    at(2, \"lookup\"),\n    record(update(state, 2, { ...caller(state, 2), dir: 2 }), event(\"foreignDirectory\", 2, \"\", -1)),\n  }\n"

def bytes_155 : String := "  action stepForeignDirectory = any { prefix, enter(2, \"apply\"), happy(2), useForeignDirectory }\n  // A same-uid replacement can give the second opener a separate flock\n  // domain. This mutant crosses the custody premise with one namespace edit.\n"

def bytes_156 : String := "  action replaceLeaf = all {\n    at(1, \"beforeConsume\"), at(2, \"lookup\"),\n    record({ ...state, leaf: \"replacement\" }, event(\"replaceLeaf\", 2, \"sameUid\", -1)),\n  }\n  action stepSplitOwnership = any { prefix, enter(2, \"apply\"), happy(2), replaceLeaf }\n"

def bytes_157 : String := "  action repeatSend = all {\n    at(1, \"afterWire\"), state.attempts == 1,\n    record({ ...state, attempts: state.attempts + 1 }, event(\"repeatSend\", 1, \"\", -1)),\n  }\n  action stepDuplicateSend = any { prefix, repeatSend }\n"

def bytes_158 : String := "  action stepStaleConsume = any { prefix, clock(1, \"fresh\", 300, 299, true, true) }\n  action stepDeniedSend = any { prefix, clock(1, \"send\", 299, 299, false, true) }\n  action stepStaleSend = any { prefix, clock(1, \"send\", 299, -1, true, true) }\n"

def bytes_159 : String := "  action sendWithoutClaim = all {\n    at(1, \"writeClaim\"),\n    record({ ...state, sender: 1, attempts: 1 }, event(\"sendWithoutClaim\", 1, \"\", -1)),\n  }\n  action stepSkippedClaim = any { prefix, sendWithoutClaim }\n  action nestedSend = all {\n"

def bytes_160 : String := "    at(3, \"readApply\"),\n    record({ ...state, sender: 3, attempts: 1 }, event(\"nestedSend\", 3, \"\", -1)),\n  }\n  action stepNestedSend = any { prefix, nest(1), happy(3), nestedSend }\n  action falseCompletion = all {\n"

def bytes_161 : String := "    at(1, \"release\"), caller(state, 1).cause == \"beforeReceipt\", row(state, 3) == \"missing\",\n    record(finish(state, 1, \"returnAuth\", outcome(\"Complete\", 1, true, true)),\n      event(\"falseCompletion\", 1, \"\", -1)),\n  }\n"

def bytes_162 : String := "  action stepFalseCompletion = any { prefix, cut(1, \"beforeReceipt\", false), falseCompletion }\n  action stepFamilyHostSuccess = any { prefix, hostCommit(1, false) }\n\n  // Observer controls alter the result of precisely one read or return.\n"

def bytes_163 : String := "  action overrideObserver(value: str, result: Result): bool = all {\n    at(2, \"readReturn\"), caller(state, 2).cause == value,\n    record(finish(state, 2, value, result), event(\"overrideObserver\", 2, value, -1)),\n  }\n  action settledReader = any {\n"

def bytes_164 : String := "    prefix,\n    all { at(1, \"done\"), row(state, 3) == \"durable\", enterAt(2, \"apply\", 301) },\n    happy(2),\n  }\n  action stepForcedUnknown = any {\n    settledReader, overrideObserver(\"readReceipt:verified\", u1),\n  }\n  action stepFabricatedSelection = any {\n"

def bytes_165 : String := "    settledReader, overrideObserver(\"readReceipt:verified\", outcome(\"Complete\", 1, true, true)),\n  }\n  action wrongReceipt: bool = read(2, \"readReceipt\", \"unrelated\")\n  action stepUnrelatedReceipt = any {\n    settledReader, wrongReceipt,\n"

def bytes_166 : String := "    overrideObserver(\"readReceipt:unrelated\", outcome(\"Complete\", 1, true, false)),\n  }\n  action stepWrongPhase = any {\n    settledReader, wrongReceipt, overrideObserver(\"readReceipt:unrelated\", u0),\n  }\n  action denyIO = all {\n    at(1, \"exclusive\"),\n"

def bytes_167 : String := "    record(finish(state, 1, \"exclusive:ENOENT\", d0), event(\"exclusive\", 1, \"ENOENT\", -1)),\n  }\n  action stepFalseDenial = any { prefix, denyIO }\n\n  // A clean Busy pair is sufficient to refute the universal header shape.\n"

def bytes_168 : String := "  pure def literalHeader(r: Result): bool =\n    r == d0 or (r.category == \"Complete\" and r.phase == 1 and r.durable)\n  val universalDeniedOrComplete =\n    (roles.forall(a => at(a, \"done\")) and roles.exists(a => caller(state, a).result.selected) and\n"

def bytes_169 : String := "     roles.exists(a => caller(state, a).cause == \"Busy\")) implies\n    roles.forall(a => literalHeader(caller(state, a).result))\n  action stepCleanBusy = any {\n    prefix, enter(2, \"apply\"), happy(2),\n  }\n\n"

def bytes_170 : String := "  // Directed ITF prefixes use the same actions as the interleaved relation.\n  action enterApply(a: int): bool = enter(a, \"apply\").then(preview(a, \"apply\", true))\n  action readMissing(a: int): bool =\n"

def bytes_171 : String := "    enterApply(a).then(read(a, \"readApply\", \"ok\")).then(directory(a, true))\n  action openExisting(a: int): bool = exclusive(a, \"EEXIST\", false).then(lookup(a, false))\n  action tryLock(a: int): bool = validate(a, false).then(flock(a, false))\n"

def bytes_172 : String := "  action beforeConsume(a: int): bool =\n    filesReady(a, true).then(clock(a, \"fresh\", 299, 299, true, false))\n  action newLock(a: int): bool =\n    readMissing(a).then(exclusive(a, \"created\", false)).then(tryLock(a))\n"

def bytes_173 : String := "  action busy(a: int): bool = openExisting(a).then(tryLock(a)).then(closeRejected(a, true, false))\n  action consumeDurable(a: int): bool =\n    cut(a, \"beforeConsume\", true).then(write(a, 0, \"full\")).then(sync(a, 0, \"durable\"))\n"

def bytes_174 : String := "  action actionDurable(a: int): bool = cut(a, \"afterConsume\", true)\n    .then(authorize(a, \"actionAuth\", true)).then(resource(a, \"resource\", true))\n    .then(write(a, 1, \"full\")).then(sync(a, 1, \"durable\")).then(resource(a, \"resourceClose\", true))\n"

def bytes_175 : String := "  action claimDurable(a: int): bool = cut(a, \"afterAction\", true)\n    .then(clock(a, \"phaseAuth\", 299, 299, true, false)).then(clock(a, \"wireAuth\", 299, 299, true, false))\n    .then(write(a, 2, \"full\")).then(sync(a, 2, \"durable\"))\n"

def bytes_176 : String := "  action attempt(a: int): bool = cut(a, \"afterClaim\", true).then(cut(a, \"beforeWire\", true))\n    .then(clock(a, \"send\", 299, 299, true, false))\n  action receiptBytes(a: int, peer: str): bool = observe(a, peer).then(cut(a, \"afterWire\", true))\n"

def bytes_177 : String := "    .then(authorize(a, \"publishAuth\", true)).then(cut(a, \"beforeReceipt\", true)).then(write(a, 3, \"full\"))\n  action returnLive(a: int): bool =\n    cut(a, \"afterReceipt\", true).then(authorize(a, \"returnAuth\", true)).then(release(a, \"ok\"))\n"

def bytes_178 : String := "  action reopenApply(a: int, age: int): bool = enterAt(a, \"apply\", age).then(preview(a, \"apply\", true))\n    .then(read(a, \"readApply\", \"ok\")).then(preview(a, \"status\", true)).then(read(a, \"readStatus\", \"ok\"))\n"

def bytes_179 : String := "  action scanReceipt(a: int): bool = read(a, \"readAction\", \"ok\").then(scanLive(a, true)).then(read(a, \"readClaim\", \"ok\"))\n    .then(read(a, \"readReceipt\", \"ok\")).then(statusReturn(a, true))\n"

def bytes_180 : String := "  action almostSent(a: int): bool = init.then(fixture(\"absent\")).then(newLock(a))\n    .then(beforeConsume(a)).then(consumeDurable(a)).then(actionDurable(a)).then(claimDurable(a))\n  action committed(a: int): bool = almostSent(a).then(attempt(a))\n"

def bytes_181 : String := "    .then(receiptBytes(a, \"matched\")).then(sync(a, 3, \"durable\"))\n\n  run reversed_creator_holder_run = init.then(fixture(\"absent\")).then(readMissing(1)).then(readMissing(2))\n"

def bytes_182 : String := "    .then(exclusive(1, \"created\", false)).then(openExisting(2)).then(tryLock(2)).then(tryLock(1))\n    .then(closeRejected(1, true, false)).then(beforeConsume(2)).then(consumeDurable(2))\n"

def bytes_183 : String := "    .then(actionDurable(2)).then(claimDurable(2)).then(attempt(2)).then(receiptBytes(2, \"matched\"))\n    .then(sync(2, 3, \"durable\")).then(returnLive(2))\n    .expect(safe and state.creator == 1 and state.sender == 2 and caller(state, 1).cause == \"Busy\"\n"

def bytes_184 : String := "      and caller(state, 2).result.selected and state.attempts == 1)\n\n  run busy_run = init.then(fixture(\"absent\")).then(newLock(1)).then(beforeConsume(1))\n    .then(readMissing(2)).then(busy(2))\n"

def bytes_185 : String := "    .expect(safe and held(state, 1) and caller(state, 2).cause == \"Busy\" and state.attempts == 0)\n\n  run nested_unknown_run = init.then(fixture(\"absent\")).then(newLock(2)).then(beforeConsume(2))\n"

def bytes_186 : String := "    .then(nest(2)).then(preview(3, \"apply\", true)).then(read(3, \"readApply\", \"ok\"))\n    .then(directory(3, true)).then(busy(3)).then(consumeDurable(2))\n"

def bytes_187 : String := "    .expect(safe and state.nestedParent == 2 and caller(state, 3).cause == \"Busy\" and state.consumer == 2)\n\n  run disappearance_run = init.then(fixture(\"disposable\")).then(readMissing(2))\n"

def bytes_188 : String := "    .then(exclusive(2, \"EEXIST\", false)).then(disappear(2)).then(lookup(2, false))\n    .expect(safe and state.leaf == \"vanished\" and caller(state, 2).cause == \"lookup:ENOENT\")\n  run symlink_refusal_run = init.then(fixture(\"symlink\")).then(readMissing(1))\n"

def bytes_189 : String := "    .then(exclusive(1, \"EEXIST\", false)).then(lookup(1, false))\n    .expect(safe and caller(state, 1).cause == \"lookup:ELOOP\")\n  run unsafe_refusal_run = init.then(fixture(\"unsafe\")).then(readMissing(1)).then(openExisting(1))\n"

def bytes_190 : String := "    .then(validate(1, false)).then(closeRejected(1, true, false))\n    .expect(safe and caller(state, 1).cause == \"unsafe\" and state.attempts == 0)\n  run invalid_directory_run = init.then(fixture(\"safe\")).then(enterApply(1))\n"

def bytes_191 : String := "    .then(read(1, \"readApply\", \"ok\")).then(directory(1, false))\n    .expect(safe and caller(state, 1).cause == \"directoryUnsafe\")\n  run exclusive_enoent_run = init.then(fixture(\"absent\")).then(readMissing(2))\n    .then(exclusive(2, \"ENOENT\", false))\n"

def bytes_192 : String := "    .expect(safe and caller(state, 2).cause == \"exclusive:ENOENT\" and state.creator == 0)\n  run lookup_io_run = init.then(fixture(\"safe\")).then(readMissing(2))\n    .then(exclusive(2, \"EEXIST\", false)).then(lookup(2, true))\n"

def bytes_193 : String := "    .expect(safe and caller(state, 2).cause == \"lookup:EIO\")\n  run flock_io_run = init.then(fixture(\"safe\")).then(readMissing(2)).then(openExisting(2))\n    .then(validate(2, false)).then(flock(2, true)).then(closeRejected(2, true, false))\n"

def bytes_194 : String := "    .expect(safe and caller(state, 2).cause == \"EIO\")\n  run busy_close_io_run = init.then(fixture(\"absent\")).then(newLock(1)).then(readMissing(2))\n    .then(openExisting(2)).then(tryLock(2)).then(closeRejected(2, false, false))\n"

def bytes_195 : String := "    .expect(safe and held(state, 1) and caller(state, 2).cause == \"cleanupCloseIO\")\n\n  run stale_missing_run = init.then(fixture(\"absent\")).then(readMissing(1)).then(newLock(2))\n"

def bytes_196 : String := "    .then(beforeConsume(2)).then(consumeDurable(2)).then(actionDurable(2)).then(claimDurable(2))\n    .then(attempt(2)).then(receiptBytes(2, \"matched\")).then(sync(2, 3, \"durable\")).then(returnLive(2))\n"

def bytes_197 : String := "    .then(openExisting(1)).then(tryLock(1)).then(beforeConsume(1)).then(cut(1, \"beforeConsume\", true))\n    .then(write(1, 0, \"full\")).then(release(1, \"ok\"))\n    .expect(safe and caller(state, 1).cause == \"staleMissing\" and state.attempts == 1)\n"

def bytes_198 : String := "  run expiry_at_boundary_run = init.then(fixture(\"absent\")).then(newLock(1)).then(filesReady(1, true))\n    .then(clock(1, \"fresh\", 300, 299, true, false)).then(release(1, \"ok\"))\n    .expect(safe and caller(state, 1).result == d0 and state.consumer == 0)\n"

def bytes_199 : String := "  run wall_rollback_run = init.then(fixture(\"absent\")).then(newLock(2)).then(filesReady(2, true))\n    .then(clock(2, \"fresh\", -1, 299, true, false)).then(release(2, \"ok\"))\n    .expect(safe and caller(state, 2).result == d0 and state.consumer == 0)\n"

def bytes_200 : String := "  run tick_rollback_run = almostSent(1).then(cut(1, \"afterClaim\", true)).then(cut(1, \"beforeWire\", true))\n    .then(clock(1, \"send\", 299, -1, true, false)).then(cut(1, \"afterWire\", false)).then(release(1, \"ok\"))\n"

def bytes_201 : String := "    .expect(safe and caller(state, 1).result == u1 and state.attempts == 0)\n  run denied_run = init.then(fixture(\"absent\")).then(enter(2, \"apply\")).then(wrongConfirmation(2))\n"

def bytes_202 : String := "    .expect(safe and caller(state, 2).result == d0 and state.creator == 0 and state.attempts == 0)\n  run status_right_lost_run = committed(1).then(reopenApply(2, 301)).then(read(2, \"readAction\", \"ok\"))\n"

def bytes_203 : String := "    .then(scanLive(2, true)).then(read(2, \"readClaim\", \"ok\")).then(read(2, \"readReceipt\", \"ok\")).then(statusReturn(2, false))\n    .expect(safe and caller(state, 2).result == d0)\n\n"

def bytes_204 : String := "  run unused_status_run = init.then(fixture(\"absent\")).then(newLock(1)).then(beforeConsume(1))\n    .then(enter(2, \"status\")).then(preview(2, \"status\", true)).then(read(2, \"readStatus\", \"ok\"))\n"

def bytes_205 : String := "    .then(read(2, \"readUnusedAction\", \"ok\")).then(statusReturn(2, true))\n    .expect(safe and held(state, 1) and caller(state, 2).result == unsent0)\n  run consumed_overlap_run = init.then(fixture(\"absent\")).then(newLock(1)).then(beforeConsume(1))\n"

def bytes_206 : String := "    .then(consumeDurable(1)).then(reopenApply(2, 299)).then(read(2, \"readAction\", \"ok\"))\n    .then(statusReturn(2, true))\n    .expect(safe and held(state, 1) and caller(state, 2).result == u0)\n"

def bytes_207 : String := "  run action_overlap_run = init.then(fixture(\"absent\")).then(newLock(2)).then(beforeConsume(2))\n    .then(consumeDurable(2)).then(actionDurable(2)).then(reopenApply(1, 299))\n"

def bytes_208 : String := "    .then(read(1, \"readAction\", \"ok\")).then(scanLive(1, true)).then(read(1, \"readClaim\", \"ok\")).then(statusReturn(1, true))\n    .expect(safe and held(state, 2) and caller(state, 1).result == u1)\n"

def bytes_209 : String := "  run held_post_run = almostSent(1).then(attempt(1)).then(reopenApply(2, 299)).then(scanReceipt(2))\n    .expect(safe and held(state, 1) and at(1, \"awaitReply\") and caller(state, 2).result == u1)\n"

def bytes_210 : String := "  run receipt_while_held_run = committed(2).then(reopenApply(1, 299)).then(scanReceipt(1))\n    .expect(safe and held(state, 2) and caller(state, 1).result == outcome(\"Complete\", 1, true, false))\n"

def bytes_211 : String := "  run settled_complete_run = committed(1).then(returnLive(1)).then(reopenApply(2, 301)).then(scanReceipt(2))\n    .then(enterAt(2, \"status\", 301)).then(preview(2, \"status\", true)).then(read(2, \"readStatus\", \"ok\"))\n"

def bytes_212 : String := "    .then(scanReceipt(2)).then(hostCommit(1, true))\n    .expect(safe and caller(state, 1).result == outcome(\"Complete\", 1, true, true)\n      and caller(state, 2).result == outcome(\"Complete\", 1, true, false) and state.attempts == 1)\n\n"

def bytes_213 : String := "  run crash_empty_lock_run = init.then(fixture(\"absent\")).then(newLock(1)).then(crash(1))\n    .then(readMissing(1)).then(openExisting(1)).then(tryLock(1))\n    .expect(safe and caller(state, 1).again and held(state, 1) and state.creator == 1)\n"

def bytes_214 : String := "  run crash_claim_run = almostSent(2).then(crash(2)).then(reopenApply(2, 301)).then(scanReceipt(2))\n    .expect(safe and caller(state, 2).result == u1 and state.attempts == 0)\n  run crash_after_send_run = almostSent(1).then(attempt(1)).then(crash(1))\n"

def bytes_215 : String := "    .then(reopenApply(1, 301)).then(scanReceipt(1))\n    .expect(safe and caller(state, 1).result == u1 and state.attempts == 1)\n  run partial_consumed_run = init.then(fixture(\"absent\")).then(newLock(1)).then(beforeConsume(1))\n"

def bytes_216 : String := "    .then(cut(1, \"beforeConsume\", true)).then(write(1, 0, \"partial\")).then(crash(1)).then(enterApply(2))\n    .then(read(2, \"readApply\", \"ok\"))\n    .expect(safe and caller(state, 2).cause == \"consumed:invalid\" and state.attempts == 0)\n"

def bytes_217 : String := "  run claim_sync_io_run = init.then(fixture(\"absent\")).then(newLock(1)).then(beforeConsume(1))\n    .then(consumeDurable(1)).then(actionDurable(1)).then(cut(1, \"afterAction\", true))\n"

def bytes_218 : String := "    .then(clock(1, \"phaseAuth\", 299, 299, true, false)).then(clock(1, \"wireAuth\", 299, 299, true, false))\n    .then(write(1, 2, \"full\")).then(sync(1, 2, \"payloadSyncIO\")).then(release(1, \"ok\"))\n    .then(reopenApply(2, 301)).then(scanReceipt(2))\n"

def bytes_219 : String := "    .expect(safe and row(state, 2) == \"durable\" and caller(state, 2).result == u1 and state.attempts == 0)\n  run receipt_resync_run = almostSent(1).then(attempt(1)).then(receiptBytes(1, \"matched\"))\n"

def bytes_220 : String := "    .then(sync(1, 3, \"directorySyncIO\")).then(release(1, \"ok\")).then(reopenApply(2, 301)).then(scanReceipt(2))\n    .expect(safe and caller(state, 1).result == u1 and caller(state, 2).result == outcome(\"Complete\", 1, true, false))\n"

def bytes_221 : String := "  run release_io_run = committed(1).then(cut(1, \"afterReceipt\", true))\n    .then(authorize(1, \"returnAuth\", true)).then(release(1, \"ioUncertain\"))\n    .then(reopenApply(2, 301)).then(scanReceipt(2))\n"

def bytes_222 : String := "    .expect(safe and caller(state, 1).cause == \"releaseIO\" and caller(state, 1).result == u0\n      and caller(state, 2).result == outcome(\"Complete\", 1, true, false))\n  run lost_reply_run = almostSent(1).then(attempt(1)).then(receiptBytes(1, \"lost\"))\n"

def bytes_223 : String := "    .then(sync(1, 3, \"durable\")).then(returnLive(1))\n    .expect(safe and state.attempts == 1 and caller(state, 1).result == outcome(\"Unknown\", 1, true, false))\n  run before_receipt_cut_run = almostSent(2).then(attempt(2)).then(observe(2, \"matched\"))\n"

def bytes_224 : String := "    .then(cut(2, \"afterWire\", true)).then(authorize(2, \"publishAuth\", true))\n    .then(cut(2, \"beforeReceipt\", false)).then(release(2, \"ok\"))\n    .expect(safe and state.attempts == 1 and row(state, 3) == \"missing\" and caller(state, 2).result == u1)\n"

def bytes_225 : String := "  run after_receipt_cut_run = committed(2).then(cut(2, \"afterReceipt\", false)).then(release(2, \"ok\"))\n    .then(reopenApply(1, 301)).then(scanReceipt(1))\n"

def bytes_226 : String := "    .expect(safe and caller(state, 2).result == u1 and caller(state, 1).result == outcome(\"Complete\", 1, true, false))\n}\n"

def sourceBytes : ByteTree :=
  ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_0) (ByteTree.join (ByteTree.leaf bytes_1) (ByteTree.leaf bytes_2))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_3) (ByteTree.leaf bytes_4)) (ByteTree.join (ByteTree.leaf bytes_5) (ByteTree.leaf bytes_6)))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_7) (ByteTree.join (ByteTree.leaf bytes_8) (ByteTree.leaf bytes_9))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_10) (ByteTree.leaf bytes_11)) (ByteTree.join (ByteTree.leaf bytes_12) (ByteTree.leaf bytes_13))))) (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_14) (ByteTree.join (ByteTree.leaf bytes_15) (ByteTree.leaf bytes_16))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_17) (ByteTree.leaf bytes_18)) (ByteTree.join (ByteTree.leaf bytes_19) (ByteTree.leaf bytes_20)))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_21) (ByteTree.join (ByteTree.leaf bytes_22) (ByteTree.leaf bytes_23))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_24) (ByteTree.leaf bytes_25)) (ByteTree.join (ByteTree.leaf bytes_26) (ByteTree.leaf bytes_27)))))) (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_28) (ByteTree.join (ByteTree.leaf bytes_29) (ByteTree.leaf bytes_30))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_31) (ByteTree.leaf bytes_32)) (ByteTree.join (ByteTree.leaf bytes_33) (ByteTree.leaf bytes_34)))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_35) (ByteTree.join (ByteTree.leaf bytes_36) (ByteTree.leaf bytes_37))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_38) (ByteTree.leaf bytes_39)) (ByteTree.join (ByteTree.leaf bytes_40) (ByteTree.leaf bytes_41))))) (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_42) (ByteTree.join (ByteTree.leaf bytes_43) (ByteTree.leaf bytes_44))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_45) (ByteTree.leaf bytes_46)) (ByteTree.join (ByteTree.leaf bytes_47) (ByteTree.leaf bytes_48)))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_49) (ByteTree.join (ByteTree.leaf bytes_50) (ByteTree.leaf bytes_51))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_52) (ByteTree.leaf bytes_53)) (ByteTree.join (ByteTree.leaf bytes_54) (ByteTree.leaf bytes_55))))))) (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_56) (ByteTree.join (ByteTree.leaf bytes_57) (ByteTree.leaf bytes_58))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_59) (ByteTree.leaf bytes_60)) (ByteTree.join (ByteTree.leaf bytes_61) (ByteTree.leaf bytes_62)))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_63) (ByteTree.join (ByteTree.leaf bytes_64) (ByteTree.leaf bytes_65))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_66) (ByteTree.leaf bytes_67)) (ByteTree.join (ByteTree.leaf bytes_68) (ByteTree.leaf bytes_69))))) (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_70) (ByteTree.join (ByteTree.leaf bytes_71) (ByteTree.leaf bytes_72))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_73) (ByteTree.leaf bytes_74)) (ByteTree.join (ByteTree.leaf bytes_75) (ByteTree.leaf bytes_76)))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_77) (ByteTree.join (ByteTree.leaf bytes_78) (ByteTree.leaf bytes_79))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_80) (ByteTree.leaf bytes_81)) (ByteTree.join (ByteTree.leaf bytes_82) (ByteTree.leaf bytes_83)))))) (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_84) (ByteTree.join (ByteTree.leaf bytes_85) (ByteTree.leaf bytes_86))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_87) (ByteTree.leaf bytes_88)) (ByteTree.join (ByteTree.leaf bytes_89) (ByteTree.leaf bytes_90)))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_91) (ByteTree.join (ByteTree.leaf bytes_92) (ByteTree.leaf bytes_93))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_94) (ByteTree.leaf bytes_95)) (ByteTree.join (ByteTree.leaf bytes_96) (ByteTree.leaf bytes_97))))) (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_98) (ByteTree.join (ByteTree.leaf bytes_99) (ByteTree.leaf bytes_100))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_101) (ByteTree.leaf bytes_102)) (ByteTree.join (ByteTree.leaf bytes_103) (ByteTree.leaf bytes_104)))) (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_105) (ByteTree.leaf bytes_106)) (ByteTree.join (ByteTree.leaf bytes_107) (ByteTree.leaf bytes_108))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_109) (ByteTree.leaf bytes_110)) (ByteTree.join (ByteTree.leaf bytes_111) (ByteTree.leaf bytes_112)))))))) (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_113) (ByteTree.join (ByteTree.leaf bytes_114) (ByteTree.leaf bytes_115))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_116) (ByteTree.leaf bytes_117)) (ByteTree.join (ByteTree.leaf bytes_118) (ByteTree.leaf bytes_119)))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_120) (ByteTree.join (ByteTree.leaf bytes_121) (ByteTree.leaf bytes_122))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_123) (ByteTree.leaf bytes_124)) (ByteTree.join (ByteTree.leaf bytes_125) (ByteTree.leaf bytes_126))))) (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_127) (ByteTree.join (ByteTree.leaf bytes_128) (ByteTree.leaf bytes_129))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_130) (ByteTree.leaf bytes_131)) (ByteTree.join (ByteTree.leaf bytes_132) (ByteTree.leaf bytes_133)))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_134) (ByteTree.join (ByteTree.leaf bytes_135) (ByteTree.leaf bytes_136))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_137) (ByteTree.leaf bytes_138)) (ByteTree.join (ByteTree.leaf bytes_139) (ByteTree.leaf bytes_140)))))) (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_141) (ByteTree.join (ByteTree.leaf bytes_142) (ByteTree.leaf bytes_143))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_144) (ByteTree.leaf bytes_145)) (ByteTree.join (ByteTree.leaf bytes_146) (ByteTree.leaf bytes_147)))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_148) (ByteTree.join (ByteTree.leaf bytes_149) (ByteTree.leaf bytes_150))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_151) (ByteTree.leaf bytes_152)) (ByteTree.join (ByteTree.leaf bytes_153) (ByteTree.leaf bytes_154))))) (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_155) (ByteTree.join (ByteTree.leaf bytes_156) (ByteTree.leaf bytes_157))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_158) (ByteTree.leaf bytes_159)) (ByteTree.join (ByteTree.leaf bytes_160) (ByteTree.leaf bytes_161)))) (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_162) (ByteTree.leaf bytes_163)) (ByteTree.join (ByteTree.leaf bytes_164) (ByteTree.leaf bytes_165))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_166) (ByteTree.leaf bytes_167)) (ByteTree.join (ByteTree.leaf bytes_168) (ByteTree.leaf bytes_169))))))) (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_170) (ByteTree.join (ByteTree.leaf bytes_171) (ByteTree.leaf bytes_172))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_173) (ByteTree.leaf bytes_174)) (ByteTree.join (ByteTree.leaf bytes_175) (ByteTree.leaf bytes_176)))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_177) (ByteTree.join (ByteTree.leaf bytes_178) (ByteTree.leaf bytes_179))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_180) (ByteTree.leaf bytes_181)) (ByteTree.join (ByteTree.leaf bytes_182) (ByteTree.leaf bytes_183))))) (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_184) (ByteTree.join (ByteTree.leaf bytes_185) (ByteTree.leaf bytes_186))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_187) (ByteTree.leaf bytes_188)) (ByteTree.join (ByteTree.leaf bytes_189) (ByteTree.leaf bytes_190)))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_191) (ByteTree.join (ByteTree.leaf bytes_192) (ByteTree.leaf bytes_193))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_194) (ByteTree.leaf bytes_195)) (ByteTree.join (ByteTree.leaf bytes_196) (ByteTree.leaf bytes_197)))))) (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_198) (ByteTree.join (ByteTree.leaf bytes_199) (ByteTree.leaf bytes_200))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_201) (ByteTree.leaf bytes_202)) (ByteTree.join (ByteTree.leaf bytes_203) (ByteTree.leaf bytes_204)))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_205) (ByteTree.join (ByteTree.leaf bytes_206) (ByteTree.leaf bytes_207))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_208) (ByteTree.leaf bytes_209)) (ByteTree.join (ByteTree.leaf bytes_210) (ByteTree.leaf bytes_211))))) (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_212) (ByteTree.join (ByteTree.leaf bytes_213) (ByteTree.leaf bytes_214))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_215) (ByteTree.leaf bytes_216)) (ByteTree.join (ByteTree.leaf bytes_217) (ByteTree.leaf bytes_218)))) (ByteTree.join (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_219) (ByteTree.leaf bytes_220)) (ByteTree.join (ByteTree.leaf bytes_221) (ByteTree.leaf bytes_222))) (ByteTree.join (ByteTree.join (ByteTree.leaf bytes_223) (ByteTree.leaf bytes_224)) (ByteTree.join (ByteTree.leaf bytes_225) (ByteTree.leaf bytes_226))))))))

def tokens_2 : List String := ["module", "x_submission", "{"]
theorem lex_2 : LocalLex bytes_2 tokens_2 := by decide

theorem span_module : LexSpan 322 344 (bytes_2) (tokens_2) :=
  (LexSpan.one (start := 322) lex_2 (show bytes_2.length = 22 from rfl))

theorem checked_module : Checked ⟨["module", "x_submission", "{"], 0, true⟩ 322 344 (bytes_2) :=
  Checked.ofSpan _ span_module (by rfl) (by rfl)

def tokens_3 : List String := ["type", "Result", "=", "{", "category", ":", "str", ",", "phase", ":", "int", ",", "durable", ":", "bool", ",", "selected", ":", "bool", "}"]
theorem lex_3 : LocalLex bytes_3 tokens_3 := by decide

theorem span_Result : LexSpan 344 419 (bytes_3) (tokens_3) :=
  (LexSpan.one (start := 344) lex_3 (show bytes_3.length = 75 from rfl))

theorem checked_Result : Checked (recordHeader "Result" Fields.result_types false) 344 419 (bytes_3) :=
  Checked.ofSpan _ span_Result (by rfl) (by rfl)

def tokens_4 : List String := ["type", "Caller", "=", "{", "stage", ":", "str", ",", "dir", ":", "int", ",", "fd", ":", "int", ",", "hold", ":", "str", ",", "cause", ":", "str", ",", "result", ":", "Result", ",", "again", ":", "bool", ",", "}"]
theorem lex_4 : LocalLex bytes_4 tokens_4 := by decide

theorem span_Caller : LexSpan 419 528 (bytes_4) (tokens_4) :=
  (LexSpan.one (start := 419) lex_4 (show bytes_4.length = 109 from rfl))

theorem checked_Caller : Checked (recordHeader "Caller" Fields.caller_types true) 419 528 (bytes_4) :=
  Checked.ofSpan _ span_Caller (by rfl) (by rfl)

def tokens_5 : List String := ["type", "State", "=", "{", "callers", ":", "List", "[", "Caller", "]", ",", "leaf", ":", "str", ",", "creator", ":", "int", ",", "nestedParent", ":", "int", ",", "records", ":", "List", "[", "str", "]", ",", "consumer", ":", "int", ",", "sender", ":", "int", ",", "attempts", ":", "int", ",", "reply", ":", "str", ",", "peer", ":", "str", ",", "host", ":", "bool", ",", "hostPublished", ":", "bool", ",", "}"]
theorem lex_5 : LocalLex bytes_5 tokens_5 := by decide

theorem span_State : LexSpan 528 747 (bytes_5) (tokens_5) :=
  (LexSpan.one (start := 528) lex_5 (show bytes_5.length = 219 from rfl))

theorem checked_State : Checked (recordHeader "State" Fields.state_types true) 528 747 (bytes_5) :=
  Checked.ofSpan _ span_State (by rfl) (by rfl)

def tokens_6 : List String := ["type", "Input", "=", "{", "op", ":", "str", ",", "actor", ":", "int", ",", "value", ":", "str", ",", "slot", ":", "int", ",", "wall", ":", "int", ",", "tick", ":", "int", ",", "ok", ":", "bool", "}"]
theorem lex_6 : LocalLex bytes_6 tokens_6 := by decide

theorem span_Input : LexSpan 747 839 (bytes_6) (tokens_6) :=
  (LexSpan.one (start := 747) lex_6 (show bytes_6.length = 92 from rfl))

theorem checked_Input : Checked (recordHeader "Input" Fields.input_types false) 747 839 (bytes_6) :=
  Checked.ofSpan _ span_Input (by rfl) (by rfl)

def tokens_8 : List String := ["pure", "def", "outcome", "(", "category", ":", "str", ",", "phase", ":", "int", ",", "durable", ":", "bool", ",", "selected", ":", "bool", ")", ":", "Result", "=", "{", "category", ":", "category", ",", "phase", ":", "phase", ",", "durable", ":", "durable", ",", "selected", ":", "selected", "}"]
theorem lex_8 : LocalLex bytes_8 tokens_8 := by decide

theorem span_outcome : LexSpan 840 1004 (bytes_8) (tokens_8) :=
  (LexSpan.one (start := 840) lex_8 (show bytes_8.length = 164 from rfl))

def q_outcome : Decl .pureDef [("category", .str), ("phase", .int), ("durable", .bool), ("selected", .bool)] .result :=
  ⟨"outcome", (Expr.record Fields.result_names none [(Entry.make Fields.result_category (Expr.slot [] "category" .str [("phase", .int), ("durable", .bool), ("selected", .bool)])), (Entry.make Fields.result_phase (Expr.slot [("category", .str)] "phase" .int [("durable", .bool), ("selected", .bool)])), (Entry.make Fields.result_durable (Expr.slot [("category", .str), ("phase", .int)] "durable" .bool [("selected", .bool)])), (Entry.make Fields.result_selected (Expr.slot [("category", .str), ("phase", .int), ("durable", .bool)] "selected" .bool []))] false)⟩

theorem checked_outcome : Checked (q_outcome.code true true) 840 1004 (bytes_8) :=
  Checked.ofSpan _ span_outcome (by rfl) (by rfl)

def tokens_9 : List String := ["pure", "val", "u0", "=", "outcome", "(", "\"Unknown\"", ",", "0", ",", "false", ",", "false", ")"]
theorem lex_9 : LocalLex bytes_9 tokens_9 := by decide

theorem span_u0 : LexSpan 1004 1056 (bytes_9) (tokens_9) :=
  (LexSpan.one (start := 1004) lex_9 (show bytes_9.length = 52 from rfl))

def q_u0 : Decl .pureVal [] .result :=
  ⟨"u0", (Expr.call q_outcome .nil (.cons (Expr.str "Unknown") (.cons (Expr.int (0)) (.cons (Expr.bool (false)) (.cons (Expr.bool (false)) .nil)))) true)⟩

theorem checked_u0 : Checked (q_u0.code false false) 1004 1056 (bytes_9) :=
  Checked.ofSpan _ span_u0 (by rfl) (by rfl)

def tokens_10 : List String := ["pure", "val", "u1", "=", "outcome", "(", "\"Unknown\"", ",", "1", ",", "false", ",", "false", ")"]
theorem lex_10 : LocalLex bytes_10 tokens_10 := by decide

theorem span_u1 : LexSpan 1056 1108 (bytes_10) (tokens_10) :=
  (LexSpan.one (start := 1056) lex_10 (show bytes_10.length = 52 from rfl))

def q_u1 : Decl .pureVal [] .result :=
  ⟨"u1", (Expr.call q_outcome .nil (.cons (Expr.str "Unknown") (.cons (Expr.int (1)) (.cons (Expr.bool (false)) (.cons (Expr.bool (false)) .nil)))) true)⟩

theorem checked_u1 : Checked (q_u1.code false false) 1056 1108 (bytes_10) :=
  Checked.ofSpan _ span_u1 (by rfl) (by rfl)

def tokens_11 : List String := ["pure", "val", "d0", "=", "outcome", "(", "\"Denied\"", ",", "0", ",", "false", ",", "false", ")"]
theorem lex_11 : LocalLex bytes_11 tokens_11 := by decide

theorem span_d0 : LexSpan 1108 1159 (bytes_11) (tokens_11) :=
  (LexSpan.one (start := 1108) lex_11 (show bytes_11.length = 51 from rfl))

def q_d0 : Decl .pureVal [] .result :=
  ⟨"d0", (Expr.call q_outcome .nil (.cons (Expr.str "Denied") (.cons (Expr.int (0)) (.cons (Expr.bool (false)) (.cons (Expr.bool (false)) .nil)))) true)⟩

theorem checked_d0 : Checked (q_d0.code false false) 1108 1159 (bytes_11) :=
  Checked.ofSpan _ span_d0 (by rfl) (by rfl)

def tokens_12 : List String := ["pure", "val", "unsent0", "=", "outcome", "(", "\"Unsent\"", ",", "0", ",", "false", ",", "false", ")"]
theorem lex_12 : LocalLex bytes_12 tokens_12 := by decide

theorem span_unsent0 : LexSpan 1159 1215 (bytes_12) (tokens_12) :=
  (LexSpan.one (start := 1159) lex_12 (show bytes_12.length = 56 from rfl))

def q_unsent0 : Decl .pureVal [] .result :=
  ⟨"unsent0", (Expr.call q_outcome .nil (.cons (Expr.str "Unsent") (.cons (Expr.int (0)) (.cons (Expr.bool (false)) (.cons (Expr.bool (false)) .nil)))) true)⟩

theorem checked_unsent0 : Checked (q_unsent0.code false false) 1159 1215 (bytes_12) :=
  Checked.ofSpan _ span_unsent0 (by rfl) (by rfl)

def tokens_14 : List String := ["pure", "val", "idle", ":", "Caller", "=", "{", "stage", ":", "\"idle\"", ",", "dir", ":", "0", ",", "fd", ":", "0", ",", "hold", ":", "\"none\"", ",", "cause", ":", "\"\"", ",", "again", ":", "false", ",", "result", ":", "u0", ",", "}"]
theorem lex_14 : LocalLex bytes_14 tokens_14 := by decide

theorem span_idle : LexSpan 1271 1388 (bytes_14) (tokens_14) :=
  (LexSpan.one (start := 1271) lex_14 (show bytes_14.length = 117 from rfl))

def q_idle : Decl .pureVal [] .caller :=
  ⟨"idle", (Expr.record Fields.caller_names none [(Entry.make Fields.caller_stage (Expr.str "idle")), (Entry.make Fields.caller_dir (Expr.int (0))), (Entry.make Fields.caller_fd (Expr.int (0))), (Entry.make Fields.caller_hold (Expr.str "none")), (Entry.make Fields.caller_cause (Expr.str "")), (Entry.make Fields.caller_again (Expr.bool (false))), (Entry.make Fields.caller_result (Expr.call q_u0 .nil .nil false))] true)⟩

theorem checked_idle : Checked (q_idle.code false true) 1271 1388 (bytes_14) :=
  Checked.ofSpan _ span_idle (by rfl) (by rfl)

def tokens_15 : List String := ["pure", "val", "initial", ":", "State", "=", "{", "callers", ":", "[", "idle", ",", "idle", ",", "idle", "]", ",", "leaf", ":", "\"unconfigured\"", ",", "creator", ":", "0", ",", "nestedParent", ":", "0", ",", "records", ":", "[", "\"missing\"", ",", "\"missing\"", ",", "\"missing\"", ",", "\"missing\"", "]", ",", "consumer", ":", "0", ","]
theorem lex_15 : LocalLex bytes_15 tokens_15 := by decide

def tokens_16 : List String := ["sender", ":", "0", ",", "attempts", ":", "0", ",", "reply", ":", "\"\"", ",", "peer", ":", "\"\"", ",", "host", ":", "false", ",", "hostPublished", ":", "false", ",", "}"]
theorem lex_16 : LocalLex bytes_16 tokens_16 := by decide

theorem span_initial : LexSpan 1388 1662 ((bytes_15 ++ bytes_16)) ((tokens_15 ++ tokens_16)) :=
  (LexSpan.join (LexSpan.one (start := 1388) lex_15 (show bytes_15.length = 186 from rfl)) (LexSpan.one (start := 1574) lex_16 (show bytes_16.length = 88 from rfl)))

def q_initial : Decl .pureVal [] .state :=
  ⟨"initial", (Expr.record Fields.state_names none [(Entry.make Fields.state_callers (Expr.list [(Expr.call q_idle .nil .nil false), (Expr.call q_idle .nil .nil false), (Expr.call q_idle .nil .nil false)])), (Entry.make Fields.state_leaf (Expr.str "unconfigured")), (Entry.make Fields.state_creator (Expr.int (0))), (Entry.make Fields.state_nestedParent (Expr.int (0))), (Entry.make Fields.state_records (Expr.list [(Expr.str "missing"), (Expr.str "missing"), (Expr.str "missing"), (Expr.str "missing")])), (Entry.make Fields.state_consumer (Expr.int (0))), (Entry.make Fields.state_sender (Expr.int (0))), (Entry.make Fields.state_attempts (Expr.int (0))), (Entry.make Fields.state_reply (Expr.str "")), (Entry.make Fields.state_peer (Expr.str "")), (Entry.make Fields.state_host (Expr.bool (false))), (Entry.make Fields.state_hostPublished (Expr.bool (false)))] true)⟩

theorem checked_initial : Checked (q_initial.code false true) 1388 1662 ((bytes_15 ++ bytes_16)) :=
  Checked.ofSpan _ span_initial (by rfl) (by rfl)

def tokens_17 : List String := ["pure", "val", "roles", "=", "Set", "(", "1", ",", "2", ")"]
theorem lex_17 : LocalLex bytes_17 tokens_17 := by decide

theorem span_roles : LexSpan 1662 1691 (bytes_17) (tokens_17) :=
  (LexSpan.one (start := 1662) lex_17 (show bytes_17.length = 29 from rfl))

def q_roles : Decl .pureVal [] (.set .int) :=
  ⟨"roles", (Expr.set [(Expr.int (1)), (Expr.int (2))])⟩

theorem checked_roles : Checked (q_roles.code false false) 1662 1691 (bytes_17) :=
  Checked.ofSpan _ span_roles (by rfl) (by rfl)

def tokens_18 : List String := ["pure", "val", "callers", "=", "Set", "(", "1", ",", "2", ",", "3", ")"]
theorem lex_18 : LocalLex bytes_18 tokens_18 := by decide

theorem span_callers : LexSpan 1691 1725 (bytes_18) (tokens_18) :=
  (LexSpan.one (start := 1691) lex_18 (show bytes_18.length = 34 from rfl))

def q_callers : Decl .pureVal [] (.set .int) :=
  ⟨"callers", (Expr.set [(Expr.int (1)), (Expr.int (2)), (Expr.int (3))])⟩

theorem checked_callers : Checked (q_callers.code false false) 1691 1725 (bytes_18) :=
  Checked.ofSpan _ span_callers (by rfl) (by rfl)

def tokens_20 : List String := ["var", "state", ":", "State"]
theorem lex_20 : LocalLex bytes_20 tokens_20 := by decide

theorem span_state : LexSpan 1801 1820 (bytes_20) (tokens_20) :=
  (LexSpan.one (start := 1801) lex_20 (show bytes_20.length = 19 from rfl))

theorem checked_state : Checked (varHeader "state" .state) 1801 1820 (bytes_20) :=
  Checked.ofSpan _ span_state (by rfl) (by rfl)

def tokens_21 : List String := ["var", "input", ":", "Input"]
theorem lex_21 : LocalLex bytes_21 tokens_21 := by decide

theorem span_input : LexSpan 1820 1839 (bytes_21) (tokens_21) :=
  (LexSpan.one (start := 1820) lex_21 (show bytes_21.length = 19 from rfl))

theorem checked_input : Checked (varHeader "input" .input) 1820 1839 (bytes_21) :=
  Checked.ofSpan _ span_input (by rfl) (by rfl)

def tokens_23 : List String := ["pure", "def", "event", "(", "op", ":", "str", ",", "actor", ":", "int", ",", "value", ":", "str", ",", "slot", ":", "int", ")", ":", "Input", "=", "{", "op", ":", "op", ",", "actor", ":", "actor", ",", "value", ":", "value", ",", "slot", ":", "slot", ",", "wall", ":", "0", ",", "tick", ":", "0", ",", "ok", ":", "false", "}"]
theorem lex_23 : LocalLex bytes_23 tokens_23 := by decide

theorem span_event : LexSpan 1840 1992 (bytes_23) (tokens_23) :=
  (LexSpan.one (start := 1840) lex_23 (show bytes_23.length = 152 from rfl))

def q_event : Decl .pureDef [("op", .str), ("actor", .int), ("value", .str), ("slot", .int)] .input :=
  ⟨"event", (Expr.record Fields.input_names none [(Entry.make Fields.input_op (Expr.slot [] "op" .str [("actor", .int), ("value", .str), ("slot", .int)])), (Entry.make Fields.input_actor (Expr.slot [("op", .str)] "actor" .int [("value", .str), ("slot", .int)])), (Entry.make Fields.input_value (Expr.slot [("op", .str), ("actor", .int)] "value" .str [("slot", .int)])), (Entry.make Fields.input_slot (Expr.slot [("op", .str), ("actor", .int), ("value", .str)] "slot" .int [])), (Entry.make Fields.input_wall (Expr.int (0))), (Entry.make Fields.input_tick (Expr.int (0))), (Entry.make Fields.input_ok (Expr.bool (false)))] false)⟩

theorem checked_event : Checked (q_event.code true true) 1840 1992 (bytes_23) :=
  Checked.ofSpan _ span_event (by rfl) (by rfl)

def tokens_24 : List String := ["action", "record", "(", "s", ":", "State", ",", "e", ":", "Input", ")", ":", "bool", "=", "{", "val", "after", "=", "s", "val", "observed", "=", "e", "all", "{", "state", "'", "=", "after", ",", "input", "'", "=", "observed", "}", "}"]
theorem lex_24 : LocalLex bytes_24 tokens_24 := by decide

theorem span_record : LexSpan 1992 2127 (bytes_24) (tokens_24) :=
  (LexSpan.one (start := 1992) lex_24 (show bytes_24.length = 135 from rfl))

def q_record : Decl .action [("s", .state), ("e", .input)] .action :=
  ⟨"record", (Expr.block (Block.bind "after" (Expr.slot [] "s" .state [("e", .input), ("state", .state), ("input", .input)]) (Block.bind "observed" (Expr.slot [("after", .state), ("s", .state)] "e" .input [("state", .state), ("input", .input)]) (Block.body (Expr.allBlock [(Expr.assignState (Expr.slot [("observed", .input)] "after" .state [("s", .state), ("e", .input), ("state", .state), ("input", .input)])), (Expr.assignInput (Expr.slot [] "observed" .input [("after", .state), ("s", .state), ("e", .input), ("state", .state), ("input", .input)]))] false)))))⟩

theorem checked_record : Checked (q_record.code true true) 1992 2127 (bytes_24) :=
  Checked.ofSpan _ span_record (by rfl) (by rfl)

def tokens_25 : List String := ["action", "init", "=", "record", "(", "initial", ",", "event", "(", "\"init\"", ",", "0", ",", "\"\"", ",", "-", "1", ")", ")"]
theorem lex_25 : LocalLex bytes_25 tokens_25 := by decide

theorem span_init : LexSpan 2127 2185 (bytes_25) (tokens_25) :=
  (LexSpan.one (start := 2127) lex_25 (show bytes_25.length = 58 from rfl))

def q_init : Decl .action [] .action :=
  ⟨"init", (Expr.call q_record (.cons (Ref.slot [] "state" .state [("input", .input)]) (.cons (Ref.slot [("state", .state)] "input" .input []) .nil)) (.cons (Expr.call q_initial .nil .nil false) (.cons (Expr.call q_event .nil (.cons (Expr.str "init") (.cons (Expr.int (0)) (.cons (Expr.str "") (.cons (Expr.int (-1)) .nil)))) true) .nil)) true)⟩

theorem checked_init : Checked (q_init.code false false) 2127 2185 (bytes_25) :=
  Checked.ofSpan _ span_init (by rfl) (by rfl)

def tokens_27 : List String := ["pure", "def", "caller", "(", "s", ":", "State", ",", "a", ":", "int", ")", ":", "Caller", "=", "if", "(", "1", "<=", "a", "and", "a", "<=", "s", ".", "callers", ".", "length", "(", ")", ")", "s", ".", "callers", ".", "nth", "(", "a", "-", "1", ")", "else", "idle"]
theorem lex_27 : LocalLex bytes_27 tokens_27 := by decide

theorem span_caller : LexSpan 2186 2307 (bytes_27) (tokens_27) :=
  (LexSpan.one (start := 2186) lex_27 (show bytes_27.length = 121 from rfl))

def q_caller : Decl .pureDef [("s", .state), ("a", .int)] .caller :=
  ⟨"caller", (Expr.ite (Expr.bin .conj (Expr.bin .le (Expr.int (1)) (Expr.slot [("s", .state)] "a" .int [])) (Expr.bin .le (Expr.slot [("s", .state)] "a" .int []) (Expr.length (Expr.field Fields.state_callers (Expr.slot [] "s" .state [("a", .int)]))))) (Expr.nth (Expr.field Fields.state_callers (Expr.slot [] "s" .state [("a", .int)])) (Expr.bin .sub (Expr.slot [("s", .state)] "a" .int []) (Expr.int (1)))) (Expr.call q_idle .nil .nil false))⟩

theorem checked_caller : Checked (q_caller.code true true) 2186 2307 (bytes_27) :=
  Checked.ofSpan _ span_caller (by rfl) (by rfl)

def tokens_28 : List String := ["pure", "def", "update", "(", "s", ":", "State", ",", "a", ":", "int", ",", "c", ":", "Caller", ")", ":", "State", "=", "{", "...", "s", ",", "callers", ":", "s", ".", "callers", ".", "replaceAt", "(", "a", "-", "1", ",", "c", ")", "}"]
theorem lex_28 : LocalLex bytes_28 tokens_28 := by decide

theorem span_update : LexSpan 2307 2416 (bytes_28) (tokens_28) :=
  (LexSpan.one (start := 2307) lex_28 (show bytes_28.length = 109 from rfl))

def q_update : Decl .pureDef [("s", .state), ("a", .int), ("c", .caller)] .state :=
  ⟨"update", (Expr.record Fields.state_names (some (Expr.slot [] "s" .state [("a", .int), ("c", .caller)])) [(Entry.make Fields.state_callers (Expr.replaceAt (Expr.field Fields.state_callers (Expr.slot [] "s" .state [("a", .int), ("c", .caller)])) (Expr.bin .sub (Expr.slot [("s", .state)] "a" .int [("c", .caller)]) (Expr.int (1))) (Expr.slot [("s", .state), ("a", .int)] "c" .caller [])))] false)⟩

theorem checked_update : Checked (q_update.code true true) 2307 2416 (bytes_28) :=
  Checked.ofSpan _ span_update (by rfl) (by rfl)

def tokens_29 : List String := ["pure", "def", "journal", "(", "s", ":", "State", ",", "i", ":", "int", ",", "value", ":", "str", ")", ":", "State", "=", "{", "...", "s", ",", "records", ":", "s", ".", "records", ".", "replaceAt", "(", "i", ",", "value", ")", "}"]
theorem lex_29 : LocalLex bytes_29 tokens_29 := by decide

theorem span_journal : LexSpan 2416 2527 (bytes_29) (tokens_29) :=
  (LexSpan.one (start := 2416) lex_29 (show bytes_29.length = 111 from rfl))

def q_journal : Decl .pureDef [("s", .state), ("i", .int), ("value", .str)] .state :=
  ⟨"journal", (Expr.record Fields.state_names (some (Expr.slot [] "s" .state [("i", .int), ("value", .str)])) [(Entry.make Fields.state_records (Expr.replaceAt (Expr.field Fields.state_records (Expr.slot [] "s" .state [("i", .int), ("value", .str)])) (Expr.slot [("s", .state)] "i" .int [("value", .str)]) (Expr.slot [("s", .state), ("i", .int)] "value" .str [])))] false)⟩

theorem checked_journal : Checked (q_journal.code true true) 2416 2527 (bytes_29) :=
  Checked.ofSpan _ span_journal (by rfl) (by rfl)

def tokens_30 : List String := ["pure", "def", "row", "(", "s", ":", "State", ",", "i", ":", "int", ")", ":", "str", "=", "if", "(", "0", "<=", "i", "and", "i", "<", "s", ".", "records", ".", "length", "(", ")", ")", "s", ".", "records", ".", "nth", "(", "i", ")", "else", "\"missing\""]
theorem lex_30 : LocalLex bytes_30 tokens_30 := by decide

theorem span_row : LexSpan 2527 2642 (bytes_30) (tokens_30) :=
  (LexSpan.one (start := 2527) lex_30 (show bytes_30.length = 115 from rfl))

def q_row : Decl .pureDef [("s", .state), ("i", .int)] .str :=
  ⟨"row", (Expr.ite (Expr.bin .conj (Expr.bin .le (Expr.int (0)) (Expr.slot [("s", .state)] "i" .int [])) (Expr.bin .lt (Expr.slot [("s", .state)] "i" .int []) (Expr.length (Expr.field Fields.state_records (Expr.slot [] "s" .state [("i", .int)]))))) (Expr.nth (Expr.field Fields.state_records (Expr.slot [] "s" .state [("i", .int)])) (Expr.slot [("s", .state)] "i" .int [])) (Expr.str "missing"))⟩

theorem checked_row : Checked (q_row.code true true) 2527 2642 (bytes_30) :=
  Checked.ofSpan _ span_row (by rfl) (by rfl)

def tokens_31 : List String := ["def", "at", "(", "a", ":", "int", ",", "name", ":", "str", ")", ":", "bool", "=", "caller", "(", "state", ",", "a", ")", ".", "stage", "==", "name"]
theorem lex_31 : LocalLex bytes_31 tokens_31 := by decide

theorem span_at : LexSpan 2642 2709 (bytes_31) (tokens_31) :=
  (LexSpan.one (start := 2642) lex_31 (show bytes_31.length = 67 from rfl))

def q_at : Decl .stateDef [("a", .int), ("name", .str)] .bool :=
  ⟨"at", (Expr.bin .strEq (Expr.field Fields.caller_stage (Expr.call q_caller .nil (.cons (Expr.slot [("a", .int), ("name", .str)] "state" .state [("input", .input)]) (.cons (Expr.slot [] "a" .int [("name", .str), ("state", .state), ("input", .input)]) .nil)) true)) (Expr.slot [("a", .int)] "name" .str [("state", .state), ("input", .input)]))⟩

theorem checked_at : Checked (q_at.code true true) 2642 2709 (bytes_31) :=
  Checked.ofSpan _ span_at (by rfl) (by rfl)

def tokens_33 : List String := ["pure", "def", "advance", "(", "s", ":", "State", ",", "a", ":", "int", ",", "nextStage", ":", "str", ")", ":", "State", "=", "update", "(", "s", ",", "a", ",", "{", "...", "caller", "(", "s", ",", "a", ")", ",", "stage", ":", "nextStage", ",", "cause", ":", "\"\"", "}", ")"]
theorem lex_33 : LocalLex bytes_33 tokens_33 := by decide

theorem span_advance : LexSpan 2947 3076 (bytes_33) (tokens_33) :=
  (LexSpan.one (start := 2947) lex_33 (show bytes_33.length = 129 from rfl))

def q_advance : Decl .pureDef [("s", .state), ("a", .int), ("nextStage", .str)] .state :=
  ⟨"advance", (Expr.call q_update .nil (.cons (Expr.slot [] "s" .state [("a", .int), ("nextStage", .str)]) (.cons (Expr.slot [("s", .state)] "a" .int [("nextStage", .str)]) (.cons (Expr.record Fields.caller_names (some (Expr.call q_caller .nil (.cons (Expr.slot [] "s" .state [("a", .int), ("nextStage", .str)]) (.cons (Expr.slot [("s", .state)] "a" .int [("nextStage", .str)]) .nil)) true)) [(Entry.make Fields.caller_stage (Expr.slot [("s", .state), ("a", .int)] "nextStage" .str [])), (Entry.make Fields.caller_cause (Expr.str ""))] false) .nil))) true)⟩

theorem checked_advance : Checked (q_advance.code true true) 2947 3076 (bytes_33) :=
  Checked.ofSpan _ span_advance (by rfl) (by rfl)

def tokens_34 : List String := ["pure", "def", "finish", "(", "s", ":", "State", ",", "a", ":", "int", ",", "why", ":", "str", ",", "result", ":", "Result", ")", ":", "State", "=", "update", "(", "s", ",", "a", ",", "{", "...", "caller", "(", "s", ",", "a", ")", ",", "stage", ":", "\"done\"", ",", "dir", ":", "0", ",", "fd", ":", "0", ",", "hold", ":", "\"none\"", ",", "cause", ":", "why", ",", "result", ":", "result", "}", ")"]
theorem lex_34 : LocalLex bytes_34 tokens_34 := by decide

theorem span_finish : LexSpan 3076 3257 (bytes_34) (tokens_34) :=
  (LexSpan.one (start := 3076) lex_34 (show bytes_34.length = 181 from rfl))

def q_finish : Decl .pureDef [("s", .state), ("a", .int), ("why", .str), ("result", .result)] .state :=
  ⟨"finish", (Expr.call q_update .nil (.cons (Expr.slot [] "s" .state [("a", .int), ("why", .str), ("result", .result)]) (.cons (Expr.slot [("s", .state)] "a" .int [("why", .str), ("result", .result)]) (.cons (Expr.record Fields.caller_names (some (Expr.call q_caller .nil (.cons (Expr.slot [] "s" .state [("a", .int), ("why", .str), ("result", .result)]) (.cons (Expr.slot [("s", .state)] "a" .int [("why", .str), ("result", .result)]) .nil)) true)) [(Entry.make Fields.caller_stage (Expr.str "done")), (Entry.make Fields.caller_dir (Expr.int (0))), (Entry.make Fields.caller_fd (Expr.int (0))), (Entry.make Fields.caller_hold (Expr.str "none")), (Entry.make Fields.caller_cause (Expr.slot [("s", .state), ("a", .int)] "why" .str [("result", .result)])), (Entry.make Fields.caller_result (Expr.slot [("s", .state), ("a", .int), ("why", .str)] "result" .result []))] false) .nil))) true)⟩

theorem checked_finish : Checked (q_finish.code true true) 3076 3257 (bytes_34) :=
  Checked.ofSpan _ span_finish (by rfl) (by rfl)

def tokens_36 : List String := ["pure", "def", "openFd", "(", "s", ":", "State", ",", "a", ":", "int", ",", "inode", ":", "int", ")", ":", "State", "=", "update", "(", "s", ",", "a", ",", "{", "...", "caller", "(", "s", ",", "a", ")", ",", "stage", ":", "\"validate\"", ",", "fd", ":", "inode", ",", "cause", ":", "\"\"", "}", ")"]
theorem lex_36 : LocalLex bytes_36 tokens_36 := by decide

theorem span_openFd : LexSpan 3415 3551 (bytes_36) (tokens_36) :=
  (LexSpan.one (start := 3415) lex_36 (show bytes_36.length = 136 from rfl))

def q_openFd : Decl .pureDef [("s", .state), ("a", .int), ("inode", .int)] .state :=
  ⟨"openFd", (Expr.call q_update .nil (.cons (Expr.slot [] "s" .state [("a", .int), ("inode", .int)]) (.cons (Expr.slot [("s", .state)] "a" .int [("inode", .int)]) (.cons (Expr.record Fields.caller_names (some (Expr.call q_caller .nil (.cons (Expr.slot [] "s" .state [("a", .int), ("inode", .int)]) (.cons (Expr.slot [("s", .state)] "a" .int [("inode", .int)]) .nil)) true)) [(Entry.make Fields.caller_stage (Expr.str "validate")), (Entry.make Fields.caller_fd (Expr.slot [("s", .state), ("a", .int)] "inode" .int [])), (Entry.make Fields.caller_cause (Expr.str ""))] false) .nil))) true)⟩

theorem checked_openFd : Checked (q_openFd.code true true) 3415 3551 (bytes_36) :=
  Checked.ofSpan _ span_openFd (by rfl) (by rfl)

def tokens_37 : List String := ["pure", "def", "inode", "(", "leaf", ":", "str", ")", ":", "int", "=", "if", "(", "leaf", "==", "\"safe\"", "or", "leaf", "==", "\"unsafe\"", "or", "leaf", "==", "\"disposable\"", ")", "1", "else", "if", "(", "leaf", "==", "\"replacement\"", ")", "2", "else", "0"]
theorem lex_37 : LocalLex bytes_37 tokens_37 := by decide

theorem span_inode : LexSpan 3551 3697 (bytes_37) (tokens_37) :=
  (LexSpan.one (start := 3551) lex_37 (show bytes_37.length = 146 from rfl))

def q_inode : Decl .pureDef [("leaf", .str)] .int :=
  ⟨"inode", (Expr.ite (Expr.bin .disj (Expr.bin .disj (Expr.bin .strEq (Expr.slot [] "leaf" .str []) (Expr.str "safe")) (Expr.bin .strEq (Expr.slot [] "leaf" .str []) (Expr.str "unsafe"))) (Expr.bin .strEq (Expr.slot [] "leaf" .str []) (Expr.str "disposable"))) (Expr.int (1)) (Expr.ite (Expr.bin .strEq (Expr.slot [] "leaf" .str []) (Expr.str "replacement")) (Expr.int (2)) (Expr.int (0))))⟩

theorem checked_inode : Checked (q_inode.code true true) 3551 3697 (bytes_37) :=
  Checked.ofSpan _ span_inode (by rfl) (by rfl)

def tokens_41 : List String := ["action", "fixture", "(", "leaf", ":", "str", ")", ":", "bool", "=", "all", "{", "state", ".", "leaf", "==", "\"unconfigured\"", ",", "record", "(", "{", "...", "state", ",", "leaf", ":", "leaf", "}", ",", "event", "(", "\"fixture\"", ",", "0", ",", "leaf", ",", "-", "1", ")", ")", ",", "}"]
theorem lex_41 : LocalLex bytes_41 tokens_41 := by decide

theorem span_fixture : LexSpan 4254 4403 (bytes_41) (tokens_41) :=
  (LexSpan.one (start := 4254) lex_41 (show bytes_41.length = 149 from rfl))

def q_fixture : Decl .action [("leaf", .str)] .action :=
  ⟨"fixture", (Expr.allBlock [(Expr.guard (Expr.bin .strEq (Expr.field Fields.state_leaf (Expr.slot [("leaf", .str)] "state" .state [("input", .input)])) (Expr.str "unconfigured"))), (Expr.call q_record (.cons (Ref.slot [("leaf", .str)] "state" .state [("input", .input)]) (.cons (Ref.slot [("leaf", .str), ("state", .state)] "input" .input []) .nil)) (.cons (Expr.record Fields.state_names (some (Expr.slot [("leaf", .str)] "state" .state [("input", .input)])) [(Entry.make Fields.state_leaf (Expr.slot [] "leaf" .str [("state", .state), ("input", .input)]))] false) (.cons (Expr.call q_event .nil (.cons (Expr.str "fixture") (.cons (Expr.int (0)) (.cons (Expr.slot [] "leaf" .str [("state", .state), ("input", .input)]) (.cons (Expr.int (-1)) .nil)))) true) .nil)) true)] true)⟩

theorem checked_fixture : Checked (q_fixture.code true true) 4254 4403 (bytes_41) :=
  Checked.ofSpan _ span_fixture (by rfl) (by rfl)

def tokens_43 : List String := ["action", "enterAt", "(", "a", ":", "int", ",", "kind", ":", "str", ",", "age", ":", "int", ")", ":", "bool", "=", "{", "val", "who", "=", "caller", "(", "state", ",", "a", ")", "val", "nextStage", "=", "if", "(", "kind", "==", "\"apply\"", ")", "\"applyPreview\"", "else", "\"statusPreview\"", "all", "{", "roles", ".", "contains", "(", "a", ")", ",", "state", ".", "leaf", "!=", "\"unconfigured\"", ",", "who", ".", "hold", "==", "\"none\"", ","]
theorem lex_43 : LocalLex bytes_43 tokens_43 := by decide

def tokens_44 : List String := ["kind", "!=", "\"apply\"", "or", "state", ".", "leaf", "!=", "\"vanished\"", ",", "who", ".", "stage", "==", "\"idle\"", "or", "(", "not", "(", "who", ".", "again", ")", "and", "Set", "(", "\"done\"", ",", "\"crashed\"", ")", ".", "contains", "(", "who", ".", "stage", ")", ")", ",", "record", "(", "update", "(", "state", ",", "a", ",", "{", "...", "idle", ",", "stage", ":", "nextStage", ",", "again", ":", "who", ".", "stage", "!=", "\"idle\"", "}", ")", ","]
theorem lex_44 : LocalLex bytes_44 tokens_44 := by decide

def tokens_45 : List String := ["{", "...", "event", "(", "\"enter\"", ",", "a", ",", "kind", ",", "-", "1", ")", ",", "wall", ":", "age", ",", "tick", ":", "age", "}", ")", ",", "}", "}"]
theorem lex_45 : LocalLex bytes_45 tokens_45 := by decide

theorem span_enterAt : LexSpan 4562 5123 ((bytes_43 ++ (bytes_44 ++ bytes_45))) ((tokens_43 ++ (tokens_44 ++ tokens_45))) :=
  (LexSpan.join (LexSpan.one (start := 4562) lex_43 (show bytes_43.length = 249 from rfl)) (LexSpan.join (LexSpan.one (start := 4811) lex_44 (show bytes_44.length = 235 from rfl)) (LexSpan.one (start := 5046) lex_45 (show bytes_45.length = 77 from rfl))))

def q_enterAt : Decl .action [("a", .int), ("kind", .str), ("age", .int)] .action :=
  ⟨"enterAt", (Expr.block (Block.bind "who" (Expr.call q_caller .nil (.cons (Expr.slot [("a", .int), ("kind", .str), ("age", .int)] "state" .state [("input", .input)]) (.cons (Expr.slot [] "a" .int [("kind", .str), ("age", .int), ("state", .state), ("input", .input)]) .nil)) true) (Block.bind "nextStage" (Expr.ite (Expr.bin .strEq (Expr.slot [("who", .caller), ("a", .int)] "kind" .str [("age", .int), ("state", .state), ("input", .input)]) (Expr.str "apply")) (Expr.str "applyPreview") (Expr.str "statusPreview")) (Block.body (Expr.allBlock [(Expr.guard (Expr.contains .int (Expr.call q_roles .nil .nil false) (Expr.slot [("nextStage", .str), ("who", .caller)] "a" .int [("kind", .str), ("age", .int), ("state", .state), ("input", .input)]))), (Expr.guard (Expr.bin .strNe (Expr.field Fields.state_leaf (Expr.slot [("nextStage", .str), ("who", .caller), ("a", .int), ("kind", .str), ("age", .int)] "state" .state [("input", .input)])) (Expr.str "unconfigured"))), (Expr.guard (Expr.bin .strEq (Expr.field Fields.caller_hold (Expr.slot [("nextStage", .str)] "who" .caller [("a", .int), ("kind", .str), ("age", .int), ("state", .state), ("input", .input)])) (Expr.str "none"))), (Expr.guard (Expr.bin .disj (Expr.bin .strNe (Expr.slot [("nextStage", .str), ("who", .caller), ("a", .int)] "kind" .str [("age", .int), ("state", .state), ("input", .input)]) (Expr.str "apply")) (Expr.bin .strNe (Expr.field Fields.state_leaf (Expr.slot [("nextStage", .str), ("who", .caller), ("a", .int), ("kind", .str), ("age", .int)] "state" .state [("input", .input)])) (Expr.str "vanished")))), (Expr.guard (Expr.bin .disj (Expr.bin .strEq (Expr.field Fields.caller_stage (Expr.slot [("nextStage", .str)] "who" .caller [("a", .int), ("kind", .str), ("age", .int), ("state", .state), ("input", .input)])) (Expr.str "idle")) (Expr.group (Expr.bin .conj (Expr.not (Expr.field Fields.caller_again (Expr.slot [("nextStage", .str)] "who" .caller [("a", .int), ("kind", .str), ("age", .int), ("state", .state), ("input", .input)]))) (Expr.contains .str (Expr.set [(Expr.str "done"), (Expr.str "crashed")]) (Expr.field Fields.caller_stage (Expr.slot [("nextStage", .str)] "who" .caller [("a", .int), ("kind", .str), ("age", .int), ("state", .state), ("input", .input)]))))))), (Expr.call q_record (.cons (Ref.slot [("nextStage", .str), ("who", .caller), ("a", .int), ("kind", .str), ("age", .int)] "state" .state [("input", .input)]) (.cons (Ref.slot [("nextStage", .str), ("who", .caller), ("a", .int), ("kind", .str), ("age", .int), ("state", .state)] "input" .input []) .nil)) (.cons (Expr.call q_update .nil (.cons (Expr.slot [("nextStage", .str), ("who", .caller), ("a", .int), ("kind", .str), ("age", .int)] "state" .state [("input", .input)]) (.cons (Expr.slot [("nextStage", .str), ("who", .caller)] "a" .int [("kind", .str), ("age", .int), ("state", .state), ("input", .input)]) (.cons (Expr.record Fields.caller_names (some (Expr.call q_idle .nil .nil false)) [(Entry.make Fields.caller_stage (Expr.slot [] "nextStage" .str [("who", .caller), ("a", .int), ("kind", .str), ("age", .int), ("state", .state), ("input", .input)])), (Entry.make Fields.caller_again (Expr.bin .strNe (Expr.field Fields.caller_stage (Expr.slot [("nextStage", .str)] "who" .caller [("a", .int), ("kind", .str), ("age", .int), ("state", .state), ("input", .input)])) (Expr.str "idle")))] false) .nil))) true) (.cons (Expr.record Fields.input_names (some (Expr.call q_event .nil (.cons (Expr.str "enter") (.cons (Expr.slot [("nextStage", .str), ("who", .caller)] "a" .int [("kind", .str), ("age", .int), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("nextStage", .str), ("who", .caller), ("a", .int)] "kind" .str [("age", .int), ("state", .state), ("input", .input)]) (.cons (Expr.int (-1)) .nil)))) true)) [(Entry.make Fields.input_wall (Expr.slot [("nextStage", .str), ("who", .caller), ("a", .int), ("kind", .str)] "age" .int [("state", .state), ("input", .input)])), (Entry.make Fields.input_tick (Expr.slot [("nextStage", .str), ("who", .caller), ("a", .int), ("kind", .str)] "age" .int [("state", .state), ("input", .input)]))] false) .nil)) true)] true)))))⟩

theorem checked_enterAt : Checked (q_enterAt.code true true) 4562 5123 ((bytes_43 ++ (bytes_44 ++ bytes_45))) :=
  Checked.ofSpan _ span_enterAt (by rfl) (by rfl)

def tokens_46 : List String := ["action", "enter", "(", "a", ":", "int", ",", "kind", ":", "str", ")", ":", "bool", "=", "enterAt", "(", "a", ",", "kind", ",", "299", ")"]
theorem lex_46 : LocalLex bytes_46 tokens_46 := by decide

theorem span_enter : LexSpan 5123 5187 (bytes_46) (tokens_46) :=
  (LexSpan.one (start := 5123) lex_46 (show bytes_46.length = 64 from rfl))

def q_enter : Decl .action [("a", .int), ("kind", .str)] .action :=
  ⟨"enter", (Expr.call q_enterAt (.cons (Ref.slot [("a", .int), ("kind", .str)] "state" .state [("input", .input)]) (.cons (Ref.slot [("a", .int), ("kind", .str), ("state", .state)] "input" .input []) .nil)) (.cons (Expr.slot [] "a" .int [("kind", .str), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("a", .int)] "kind" .str [("state", .state), ("input", .input)]) (.cons (Expr.int (299)) .nil))) true)⟩

theorem checked_enter : Checked (q_enter.code true true) 5123 5187 (bytes_46) :=
  Checked.ofSpan _ span_enter (by rfl) (by rfl)

def tokens_49 : List String := ["action", "preview", "(", "a", ":", "int", ",", "kind", ":", "str", ",", "admitted", ":", "bool", ")", ":", "bool", "=", "all", "{", "at", "(", "a", ",", "if", "(", "kind", "==", "\"apply\"", ")", "\"applyPreview\"", "else", "\"statusPreview\"", ")", ",", "record", "(", "if", "(", "not", "(", "admitted", ")", ")", "finish", "(", "state", ",", "a", ",", "if", "(", "kind", "==", "\"apply\"", ")", "\"applyPreview\"", "else", "\"statusPreview\"", ",", "d0", ")"]
theorem lex_49 : LocalLex bytes_49 tokens_49 := by decide

def tokens_50 : List String := ["else", "advance", "(", "state", ",", "a", ",", "if", "(", "kind", "==", "\"apply\"", ")", "\"readApply\"", "else", "\"readStatus\"", ")", ",", "{", "...", "event", "(", "\"preview\"", ",", "a", ",", "kind", ",", "-", "1", ")", ",", "ok", ":", "admitted", "}", ")", ",", "}"]
theorem lex_50 : LocalLex bytes_50 tokens_50 := by decide

theorem span_preview : LexSpan 5518 5907 ((bytes_49 ++ bytes_50)) ((tokens_49 ++ tokens_50)) :=
  (LexSpan.join (LexSpan.one (start := 5518) lex_49 (show bytes_49.length = 244 from rfl)) (LexSpan.one (start := 5762) lex_50 (show bytes_50.length = 145 from rfl)))

def q_preview : Decl .action [("a", .int), ("kind", .str), ("admitted", .bool)] .action :=
  ⟨"preview", (Expr.allBlock [(Expr.guard (Expr.call q_at (.cons (Ref.slot [("a", .int), ("kind", .str), ("admitted", .bool)] "state" .state [("input", .input)]) (.cons (Ref.slot [("a", .int), ("kind", .str), ("admitted", .bool), ("state", .state)] "input" .input []) .nil)) (.cons (Expr.slot [] "a" .int [("kind", .str), ("admitted", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.ite (Expr.bin .strEq (Expr.slot [("a", .int)] "kind" .str [("admitted", .bool), ("state", .state), ("input", .input)]) (Expr.str "apply")) (Expr.str "applyPreview") (Expr.str "statusPreview")) .nil)) true)), (Expr.call q_record (.cons (Ref.slot [("a", .int), ("kind", .str), ("admitted", .bool)] "state" .state [("input", .input)]) (.cons (Ref.slot [("a", .int), ("kind", .str), ("admitted", .bool), ("state", .state)] "input" .input []) .nil)) (.cons (Expr.ite (Expr.not (Expr.slot [("a", .int), ("kind", .str)] "admitted" .bool [("state", .state), ("input", .input)])) (Expr.call q_finish .nil (.cons (Expr.slot [("a", .int), ("kind", .str), ("admitted", .bool)] "state" .state [("input", .input)]) (.cons (Expr.slot [] "a" .int [("kind", .str), ("admitted", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.ite (Expr.bin .strEq (Expr.slot [("a", .int)] "kind" .str [("admitted", .bool), ("state", .state), ("input", .input)]) (Expr.str "apply")) (Expr.str "applyPreview") (Expr.str "statusPreview")) (.cons (Expr.call q_d0 .nil .nil false) .nil)))) true) (Expr.call q_advance .nil (.cons (Expr.slot [("a", .int), ("kind", .str), ("admitted", .bool)] "state" .state [("input", .input)]) (.cons (Expr.slot [] "a" .int [("kind", .str), ("admitted", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.ite (Expr.bin .strEq (Expr.slot [("a", .int)] "kind" .str [("admitted", .bool), ("state", .state), ("input", .input)]) (Expr.str "apply")) (Expr.str "readApply") (Expr.str "readStatus")) .nil))) true)) (.cons (Expr.record Fields.input_names (some (Expr.call q_event .nil (.cons (Expr.str "preview") (.cons (Expr.slot [] "a" .int [("kind", .str), ("admitted", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("a", .int)] "kind" .str [("admitted", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.int (-1)) .nil)))) true)) [(Entry.make Fields.input_ok (Expr.slot [("a", .int), ("kind", .str)] "admitted" .bool [("state", .state), ("input", .input)]))] false) .nil)) true)] true)⟩

theorem checked_preview : Checked (q_preview.code true true) 5518 5907 ((bytes_49 ++ bytes_50)) :=
  Checked.ofSpan _ span_preview (by rfl) (by rfl)

def tokens_53 : List String := ["pure", "def", "seen", "(", "s", ":", "State", ",", "i", ":", "int", ",", "probe", ":", "str", ")", ":", "str", "=", "if", "(", "probe", "!=", "\"ok\"", ")", "probe", "else", "if", "(", "row", "(", "s", ",", "i", ")", "==", "\"missing\"", ")", "\"missing\"", "else", "if", "(", "row", "(", "s", ",", "i", ")", "==", "\"partial\"", ")", "\"invalid\"", "else", "\"verified\""]
theorem lex_53 : LocalLex bytes_53 tokens_53 := by decide

theorem span_seen : LexSpan 6321 6517 (bytes_53) (tokens_53) :=
  (LexSpan.one (start := 6321) lex_53 (show bytes_53.length = 196 from rfl))

def q_seen : Decl .pureDef [("s", .state), ("i", .int), ("probe", .str)] .str :=
  ⟨"seen", (Expr.ite (Expr.bin .strNe (Expr.slot [("s", .state), ("i", .int)] "probe" .str []) (Expr.str "ok")) (Expr.slot [("s", .state), ("i", .int)] "probe" .str []) (Expr.ite (Expr.bin .strEq (Expr.call q_row .nil (.cons (Expr.slot [] "s" .state [("i", .int), ("probe", .str)]) (.cons (Expr.slot [("s", .state)] "i" .int [("probe", .str)]) .nil)) true) (Expr.str "missing")) (Expr.str "missing") (Expr.ite (Expr.bin .strEq (Expr.call q_row .nil (.cons (Expr.slot [] "s" .state [("i", .int), ("probe", .str)]) (.cons (Expr.slot [("s", .state)] "i" .int [("probe", .str)]) .nil)) true) (Expr.str "partial")) (Expr.str "invalid") (Expr.str "verified"))))⟩

theorem checked_seen : Checked (q_seen.code true true) 6321 6517 (bytes_53) :=
  Checked.ofSpan _ span_seen (by rfl) (by rfl)

def tokens_54 : List String := ["pure", "def", "readSynced", "(", "s", ":", "State", ",", "i", ":", "int", ",", "observed", ":", "str", ")", ":", "State", "=", "if", "(", "observed", "==", "\"verified\"", ")", "journal", "(", "s", ",", "i", ",", "\"durable\"", ")", "else", "s"]
theorem lex_54 : LocalLex bytes_54 tokens_54 := by decide

theorem span_readSynced : LexSpan 6517 6645 (bytes_54) (tokens_54) :=
  (LexSpan.one (start := 6517) lex_54 (show bytes_54.length = 128 from rfl))

def q_readSynced : Decl .pureDef [("s", .state), ("i", .int), ("observed", .str)] .state :=
  ⟨"readSynced", (Expr.ite (Expr.bin .strEq (Expr.slot [("s", .state), ("i", .int)] "observed" .str []) (Expr.str "verified")) (Expr.call q_journal .nil (.cons (Expr.slot [] "s" .state [("i", .int), ("observed", .str)]) (.cons (Expr.slot [("s", .state)] "i" .int [("observed", .str)]) (.cons (Expr.str "durable") .nil))) true) (Expr.slot [] "s" .state [("i", .int), ("observed", .str)]))⟩

theorem checked_readSynced : Checked (q_readSynced.code true true) 6517 6645 (bytes_54) :=
  Checked.ofSpan _ span_readSynced (by rfl) (by rfl)

def tokens_55 : List String := ["action", "read", "(", "a", ":", "int", ",", "site", ":", "str", ",", "probe", ":", "str", ")", ":", "bool", "=", "{", "val", "i", "=", "if", "(", "site", "==", "\"readReceipt\"", ")", "3", "else", "if", "(", "site", "==", "\"readClaim\"", ")", "2", "else", "if", "(", "site", "==", "\"readAction\"", "or", "site", "==", "\"readUnusedAction\"", ")", "1", "else", "0", "val", "seenNow", "=", "seen", "(", "state", ",", "i", ",", "probe", ")"]
theorem lex_55 : LocalLex bytes_55 tokens_55 := by decide

def tokens_56 : List String := ["val", "s", "=", "readSynced", "(", "state", ",", "i", ",", "seenNow", ")", "val", "nextStage", "=", "if", "(", "site", "==", "\"readApply\"", "and", "seenNow", "==", "\"missing\"", ")", "advance", "(", "s", ",", "a", ",", "\"directory\"", ")", "else", "if", "(", "site", "==", "\"readApply\"", "and", "seenNow", "==", "\"verified\"", ")", "advance", "(", "s", ",", "a", ",", "\"statusPreview\"", ")"]
theorem lex_56 : LocalLex bytes_56 tokens_56 := by decide

def tokens_57 : List String := ["else", "if", "(", "site", "==", "\"readStatus\"", "and", "seenNow", "==", "\"missing\"", ")", "advance", "(", "s", ",", "a", ",", "\"readUnusedAction\"", ")", "else", "if", "(", "site", "==", "\"readStatus\"", "and", "seenNow", "==", "\"verified\"", ")", "advance", "(", "s", ",", "a", ",", "\"readAction\"", ")"]
theorem lex_57 : LocalLex bytes_57 tokens_57 := by decide

def tokens_58 : List String := ["else", "if", "(", "site", "==", "\"readAction\"", "and", "seenNow", "==", "\"verified\"", ")", "advance", "(", "s", ",", "a", ",", "\"scanLive\"", ")", "else", "if", "(", "site", "==", "\"readClaim\"", "and", "seenNow", "==", "\"verified\"", ")", "advance", "(", "s", ",", "a", ",", "\"readReceipt\"", ")"]
theorem lex_58 : LocalLex bytes_58 tokens_58 := by decide

def tokens_59 : List String := ["else", "if", "(", "site", "==", "\"readApply\"", ")", "finish", "(", "s", ",", "a", ",", "if", "(", "seenNow", "==", "\"invalid\"", ")", "\"consumed:invalid\"", "else", "\"consumed:uncertain\"", ",", "u0", ")", "else", "{", "val", "result", "=", "if", "(", "site", "==", "\"readReceipt\"", "and", "seenNow", "==", "\"verified\"", ")", "outcome", "(", "s", ".", "reply", ",", "1", ",", "true", ",", "false", ")"]
theorem lex_59 : LocalLex bytes_59 tokens_59 := by decide

def tokens_60 : List String := ["else", "if", "(", "site", "==", "\"readUnusedAction\"", "and", "seenNow", "==", "\"missing\"", ")", "unsent0", "else", "if", "(", "i", ">=", "2", ")", "u1", "else", "u0", "val", "cause", "=", "if", "(", "site", "==", "\"readReceipt\"", "and", "seenNow", "==", "\"verified\"", ")", "\"readReceipt:verified\""]
theorem lex_60 : LocalLex bytes_60 tokens_60 := by decide

def tokens_61 : List String := ["else", "if", "(", "site", "==", "\"readReceipt\"", "and", "seenNow", "==", "\"unrelated\"", ")", "\"readReceipt:unrelated\"", "else", "if", "(", "site", "==", "\"readClaim\"", "and", "seenNow", "==", "\"unrelated\"", ")", "\"readClaim:unrelated\"", "else", "seenNow"]
theorem lex_61 : LocalLex bytes_61 tokens_61 := by decide

def tokens_62 : List String := ["update", "(", "s", ",", "a", ",", "{", "...", "caller", "(", "s", ",", "a", ")", ",", "stage", ":", "\"readReturn\"", ",", "cause", ":", "cause", ",", "result", ":", "result", "}", ")", "}", "all", "{", "at", "(", "a", ",", "site", ")", ",", "probe", "!=", "\"unrelated\"", "or", "row", "(", "state", ",", "i", ")", "==", "\"full\"", "or", "row", "(", "state", ",", "i", ")", "==", "\"durable\"", ","]
theorem lex_62 : LocalLex bytes_62 tokens_62 := by decide

def tokens_63 : List String := ["record", "(", "nextStage", ",", "event", "(", "site", ",", "a", ",", "seenNow", ",", "i", ")", ")", ",", "}", "}"]
theorem lex_63 : LocalLex bytes_63 tokens_63 := by decide

theorem span_read : LexSpan 6645 8436 ((((bytes_55 ++ bytes_56) ++ (bytes_57 ++ bytes_58)) ++ ((bytes_59 ++ bytes_60) ++ (bytes_61 ++ (bytes_62 ++ bytes_63))))) ((((tokens_55 ++ tokens_56) ++ (tokens_57 ++ tokens_58)) ++ ((tokens_59 ++ tokens_60) ++ (tokens_61 ++ (tokens_62 ++ tokens_63))))) :=
  (LexSpan.join (LexSpan.join (LexSpan.join (LexSpan.one (start := 6645) lex_55 (show bytes_55.length = 244 from rfl)) (LexSpan.one (start := 6889) lex_56 (show bytes_56.length = 238 from rfl))) (LexSpan.join (LexSpan.one (start := 7127) lex_57 (show bytes_57.length = 187 from rfl)) (LexSpan.one (start := 7314) lex_58 (show bytes_58.length = 180 from rfl)))) (LexSpan.join (LexSpan.join (LexSpan.one (start := 7494) lex_59 (show bytes_59.length = 255 from rfl)) (LexSpan.one (start := 7749) lex_60 (show bytes_60.length = 214 from rfl))) (LexSpan.join (LexSpan.one (start := 7963) lex_61 (show bytes_61.length = 195 from rfl)) (LexSpan.join (LexSpan.one (start := 8158) lex_62 (show bytes_62.length = 215 from rfl)) (LexSpan.one (start := 8373) lex_63 (show bytes_63.length = 63 from rfl))))))

def q_read : Decl .action [("a", .int), ("site", .str), ("probe", .str)] .action :=
  ⟨"read", (Expr.block (Block.bind "i" (Expr.ite (Expr.bin .strEq (Expr.slot [("a", .int)] "site" .str [("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "readReceipt")) (Expr.int (3)) (Expr.ite (Expr.bin .strEq (Expr.slot [("a", .int)] "site" .str [("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "readClaim")) (Expr.int (2)) (Expr.ite (Expr.bin .disj (Expr.bin .strEq (Expr.slot [("a", .int)] "site" .str [("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "readAction")) (Expr.bin .strEq (Expr.slot [("a", .int)] "site" .str [("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "readUnusedAction"))) (Expr.int (1)) (Expr.int (0))))) (Block.bind "seenNow" (Expr.call q_seen .nil (.cons (Expr.slot [("i", .int), ("a", .int), ("site", .str), ("probe", .str)] "state" .state [("input", .input)]) (.cons (Expr.slot [] "i" .int [("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("i", .int), ("a", .int), ("site", .str)] "probe" .str [("state", .state), ("input", .input)]) .nil))) true) (Block.bind "s" (Expr.call q_readSynced .nil (.cons (Expr.slot [("seenNow", .str), ("i", .int), ("a", .int), ("site", .str), ("probe", .str)] "state" .state [("input", .input)]) (.cons (Expr.slot [("seenNow", .str)] "i" .int [("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.slot [] "seenNow" .str [("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) .nil))) true) (Block.bind "nextStage" (Expr.ite (Expr.bin .conj (Expr.bin .strEq (Expr.slot [("s", .state), ("seenNow", .str), ("i", .int), ("a", .int)] "site" .str [("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "readApply")) (Expr.bin .strEq (Expr.slot [("s", .state)] "seenNow" .str [("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "missing"))) (Expr.call q_advance .nil (.cons (Expr.slot [] "s" .state [("seenNow", .str), ("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("s", .state), ("seenNow", .str), ("i", .int)] "a" .int [("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.str "directory") .nil))) true) (Expr.ite (Expr.bin .conj (Expr.bin .strEq (Expr.slot [("s", .state), ("seenNow", .str), ("i", .int), ("a", .int)] "site" .str [("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "readApply")) (Expr.bin .strEq (Expr.slot [("s", .state)] "seenNow" .str [("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "verified"))) (Expr.call q_advance .nil (.cons (Expr.slot [] "s" .state [("seenNow", .str), ("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("s", .state), ("seenNow", .str), ("i", .int)] "a" .int [("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.str "statusPreview") .nil))) true) (Expr.ite (Expr.bin .conj (Expr.bin .strEq (Expr.slot [("s", .state), ("seenNow", .str), ("i", .int), ("a", .int)] "site" .str [("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "readStatus")) (Expr.bin .strEq (Expr.slot [("s", .state)] "seenNow" .str [("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "missing"))) (Expr.call q_advance .nil (.cons (Expr.slot [] "s" .state [("seenNow", .str), ("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("s", .state), ("seenNow", .str), ("i", .int)] "a" .int [("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.str "readUnusedAction") .nil))) true) (Expr.ite (Expr.bin .conj (Expr.bin .strEq (Expr.slot [("s", .state), ("seenNow", .str), ("i", .int), ("a", .int)] "site" .str [("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "readStatus")) (Expr.bin .strEq (Expr.slot [("s", .state)] "seenNow" .str [("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "verified"))) (Expr.call q_advance .nil (.cons (Expr.slot [] "s" .state [("seenNow", .str), ("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("s", .state), ("seenNow", .str), ("i", .int)] "a" .int [("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.str "readAction") .nil))) true) (Expr.ite (Expr.bin .conj (Expr.bin .strEq (Expr.slot [("s", .state), ("seenNow", .str), ("i", .int), ("a", .int)] "site" .str [("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "readAction")) (Expr.bin .strEq (Expr.slot [("s", .state)] "seenNow" .str [("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "verified"))) (Expr.call q_advance .nil (.cons (Expr.slot [] "s" .state [("seenNow", .str), ("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("s", .state), ("seenNow", .str), ("i", .int)] "a" .int [("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.str "scanLive") .nil))) true) (Expr.ite (Expr.bin .conj (Expr.bin .strEq (Expr.slot [("s", .state), ("seenNow", .str), ("i", .int), ("a", .int)] "site" .str [("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "readClaim")) (Expr.bin .strEq (Expr.slot [("s", .state)] "seenNow" .str [("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "verified"))) (Expr.call q_advance .nil (.cons (Expr.slot [] "s" .state [("seenNow", .str), ("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("s", .state), ("seenNow", .str), ("i", .int)] "a" .int [("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.str "readReceipt") .nil))) true) (Expr.ite (Expr.bin .strEq (Expr.slot [("s", .state), ("seenNow", .str), ("i", .int), ("a", .int)] "site" .str [("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "readApply")) (Expr.call q_finish .nil (.cons (Expr.slot [] "s" .state [("seenNow", .str), ("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("s", .state), ("seenNow", .str), ("i", .int)] "a" .int [("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.ite (Expr.bin .strEq (Expr.slot [("s", .state)] "seenNow" .str [("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "invalid")) (Expr.str "consumed:invalid") (Expr.str "consumed:uncertain")) (.cons (Expr.call q_u0 .nil .nil false) .nil)))) true) (Expr.block (Block.bind "result" (Expr.ite (Expr.bin .conj (Expr.bin .strEq (Expr.slot [("s", .state), ("seenNow", .str), ("i", .int), ("a", .int)] "site" .str [("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "readReceipt")) (Expr.bin .strEq (Expr.slot [("s", .state)] "seenNow" .str [("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "verified"))) (Expr.call q_outcome .nil (.cons (Expr.field Fields.state_reply (Expr.slot [] "s" .state [("seenNow", .str), ("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)])) (.cons (Expr.int (1)) (.cons (Expr.bool (true)) (.cons (Expr.bool (false)) .nil)))) true) (Expr.ite (Expr.bin .conj (Expr.bin .strEq (Expr.slot [("s", .state), ("seenNow", .str), ("i", .int), ("a", .int)] "site" .str [("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "readUnusedAction")) (Expr.bin .strEq (Expr.slot [("s", .state)] "seenNow" .str [("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "missing"))) (Expr.call q_unsent0 .nil .nil false) (Expr.ite (Expr.bin .ge (Expr.slot [("s", .state), ("seenNow", .str)] "i" .int [("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (Expr.int (2))) (Expr.call q_u1 .nil .nil false) (Expr.call q_u0 .nil .nil false)))) (Block.bind "cause" (Expr.ite (Expr.bin .conj (Expr.bin .strEq (Expr.slot [("result", .result), ("s", .state), ("seenNow", .str), ("i", .int), ("a", .int)] "site" .str [("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "readReceipt")) (Expr.bin .strEq (Expr.slot [("result", .result), ("s", .state)] "seenNow" .str [("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "verified"))) (Expr.str "readReceipt:verified") (Expr.ite (Expr.bin .conj (Expr.bin .strEq (Expr.slot [("result", .result), ("s", .state), ("seenNow", .str), ("i", .int), ("a", .int)] "site" .str [("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "readReceipt")) (Expr.bin .strEq (Expr.slot [("result", .result), ("s", .state)] "seenNow" .str [("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "unrelated"))) (Expr.str "readReceipt:unrelated") (Expr.ite (Expr.bin .conj (Expr.bin .strEq (Expr.slot [("result", .result), ("s", .state), ("seenNow", .str), ("i", .int), ("a", .int)] "site" .str [("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "readClaim")) (Expr.bin .strEq (Expr.slot [("result", .result), ("s", .state)] "seenNow" .str [("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (Expr.str "unrelated"))) (Expr.str "readClaim:unrelated") (Expr.slot [("result", .result), ("s", .state)] "seenNow" .str [("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)])))) (Block.body (Expr.call q_update .nil (.cons (Expr.slot [("cause", .str), ("result", .result)] "s" .state [("seenNow", .str), ("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("cause", .str), ("result", .result), ("s", .state), ("seenNow", .str), ("i", .int)] "a" .int [("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.record Fields.caller_names (some (Expr.call q_caller .nil (.cons (Expr.slot [("cause", .str), ("result", .result)] "s" .state [("seenNow", .str), ("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("cause", .str), ("result", .result), ("s", .state), ("seenNow", .str), ("i", .int)] "a" .int [("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) .nil)) true)) [(Entry.make Fields.caller_stage (Expr.str "readReturn")), (Entry.make Fields.caller_cause (Expr.slot [] "cause" .str [("result", .result), ("s", .state), ("seenNow", .str), ("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)])), (Entry.make Fields.caller_result (Expr.slot [("cause", .str)] "result" .result [("s", .state), ("seenNow", .str), ("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]))] false) .nil))) true)))))))))))) (Block.body (Expr.allBlock [(Expr.guard (Expr.call q_at (.cons (Ref.slot [("nextStage", .state), ("s", .state), ("seenNow", .str), ("i", .int), ("a", .int), ("site", .str), ("probe", .str)] "state" .state [("input", .input)]) (.cons (Ref.slot [("nextStage", .state), ("s", .state), ("seenNow", .str), ("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state)] "input" .input []) .nil)) (.cons (Expr.slot [("nextStage", .state), ("s", .state), ("seenNow", .str), ("i", .int)] "a" .int [("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("nextStage", .state), ("s", .state), ("seenNow", .str), ("i", .int), ("a", .int)] "site" .str [("probe", .str), ("state", .state), ("input", .input)]) .nil)) true)), (Expr.guard (Expr.bin .disj (Expr.bin .disj (Expr.bin .strNe (Expr.slot [("nextStage", .state), ("s", .state), ("seenNow", .str), ("i", .int), ("a", .int), ("site", .str)] "probe" .str [("state", .state), ("input", .input)]) (Expr.str "unrelated")) (Expr.bin .strEq (Expr.call q_row .nil (.cons (Expr.slot [("nextStage", .state), ("s", .state), ("seenNow", .str), ("i", .int), ("a", .int), ("site", .str), ("probe", .str)] "state" .state [("input", .input)]) (.cons (Expr.slot [("nextStage", .state), ("s", .state), ("seenNow", .str)] "i" .int [("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) .nil)) true) (Expr.str "full"))) (Expr.bin .strEq (Expr.call q_row .nil (.cons (Expr.slot [("nextStage", .state), ("s", .state), ("seenNow", .str), ("i", .int), ("a", .int), ("site", .str), ("probe", .str)] "state" .state [("input", .input)]) (.cons (Expr.slot [("nextStage", .state), ("s", .state), ("seenNow", .str)] "i" .int [("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) .nil)) true) (Expr.str "durable")))), (Expr.call q_record (.cons (Ref.slot [("nextStage", .state), ("s", .state), ("seenNow", .str), ("i", .int), ("a", .int), ("site", .str), ("probe", .str)] "state" .state [("input", .input)]) (.cons (Ref.slot [("nextStage", .state), ("s", .state), ("seenNow", .str), ("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state)] "input" .input []) .nil)) (.cons (Expr.slot [] "nextStage" .state [("s", .state), ("seenNow", .str), ("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.call q_event .nil (.cons (Expr.slot [("nextStage", .state), ("s", .state), ("seenNow", .str), ("i", .int), ("a", .int)] "site" .str [("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("nextStage", .state), ("s", .state), ("seenNow", .str), ("i", .int)] "a" .int [("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("nextStage", .state), ("s", .state)] "seenNow" .str [("i", .int), ("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("nextStage", .state), ("s", .state), ("seenNow", .str)] "i" .int [("a", .int), ("site", .str), ("probe", .str), ("state", .state), ("input", .input)]) .nil)))) true) .nil)) true)] true)))))))⟩

theorem checked_read : Checked (q_read.code true true) 6645 8436 ((((bytes_55 ++ bytes_56) ++ (bytes_57 ++ bytes_58)) ++ ((bytes_59 ++ bytes_60) ++ (bytes_61 ++ (bytes_62 ++ bytes_63))))) :=
  Checked.ofSpan _ span_read (by rfl) (by rfl)

def tokens_68 : List String := ["action", "directory", "(", "a", ":", "int", ",", "trusted", ":", "bool", ")", ":", "bool", "=", "all", "{", "at", "(", "a", ",", "\"directory\"", ")", ",", "record", "(", "if", "(", "trusted", ")", "update", "(", "state", ",", "a", ",", "{", "...", "caller", "(", "state", ",", "a", ")", ",", "stage", ":", "\"exclusive\"", ",", "dir", ":", "1", "}", ")", "else", "finish", "(", "state", ",", "a", ",", "\"directoryUnsafe\"", ",", "u0", ")", ","]
theorem lex_68 : LocalLex bytes_68 tokens_68 := by decide

def tokens_69 : List String := ["event", "(", "\"directory\"", ",", "a", ",", "if", "(", "trusted", ")", "\"pinned\"", "else", "\"unsafe\"", ",", "-", "1", ")", ")", ",", "}"]
theorem lex_69 : LocalLex bytes_69 tokens_69 := by decide

theorem span_directory : LexSpan 9253 9554 ((bytes_68 ++ bytes_69)) ((tokens_68 ++ tokens_69)) :=
  (LexSpan.join (LexSpan.one (start := 9253) lex_68 (show bytes_68.length = 226 from rfl)) (LexSpan.one (start := 9479) lex_69 (show bytes_69.length = 75 from rfl)))

def q_directory : Decl .action [("a", .int), ("trusted", .bool)] .action :=
  ⟨"directory", (Expr.allBlock [(Expr.guard (Expr.call q_at (.cons (Ref.slot [("a", .int), ("trusted", .bool)] "state" .state [("input", .input)]) (.cons (Ref.slot [("a", .int), ("trusted", .bool), ("state", .state)] "input" .input []) .nil)) (.cons (Expr.slot [] "a" .int [("trusted", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.str "directory") .nil)) true)), (Expr.call q_record (.cons (Ref.slot [("a", .int), ("trusted", .bool)] "state" .state [("input", .input)]) (.cons (Ref.slot [("a", .int), ("trusted", .bool), ("state", .state)] "input" .input []) .nil)) (.cons (Expr.ite (Expr.slot [("a", .int)] "trusted" .bool [("state", .state), ("input", .input)]) (Expr.call q_update .nil (.cons (Expr.slot [("a", .int), ("trusted", .bool)] "state" .state [("input", .input)]) (.cons (Expr.slot [] "a" .int [("trusted", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.record Fields.caller_names (some (Expr.call q_caller .nil (.cons (Expr.slot [("a", .int), ("trusted", .bool)] "state" .state [("input", .input)]) (.cons (Expr.slot [] "a" .int [("trusted", .bool), ("state", .state), ("input", .input)]) .nil)) true)) [(Entry.make Fields.caller_stage (Expr.str "exclusive")), (Entry.make Fields.caller_dir (Expr.int (1)))] false) .nil))) true) (Expr.call q_finish .nil (.cons (Expr.slot [("a", .int), ("trusted", .bool)] "state" .state [("input", .input)]) (.cons (Expr.slot [] "a" .int [("trusted", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.str "directoryUnsafe") (.cons (Expr.call q_u0 .nil .nil false) .nil)))) true)) (.cons (Expr.call q_event .nil (.cons (Expr.str "directory") (.cons (Expr.slot [] "a" .int [("trusted", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.ite (Expr.slot [("a", .int)] "trusted" .bool [("state", .state), ("input", .input)]) (Expr.str "pinned") (Expr.str "unsafe")) (.cons (Expr.int (-1)) .nil)))) true) .nil)) true)] true)⟩

theorem checked_directory : Checked (q_directory.code true true) 9253 9554 ((bytes_68 ++ bytes_69)) :=
  Checked.ofSpan _ span_directory (by rfl) (by rfl)

def tokens_70 : List String := ["action", "exclusive", "(", "a", ":", "int", ",", "error", ":", "str", ",", "badFallback", ":", "bool", ")", ":", "bool", "=", "{", "val", "created", "=", "{", "...", "state", ",", "leaf", ":", "\"safe\"", ",", "creator", ":", "a", "}", "val", "after", "=", "if", "(", "error", "==", "\"created\"", ")", "openFd", "(", "created", ",", "a", ",", "1", ")"]
theorem lex_70 : LocalLex bytes_70 tokens_70 := by decide

def tokens_71 : List String := ["else", "if", "(", "error", "==", "\"EEXIST\"", "or", "badFallback", ")", "advance", "(", "state", ",", "a", ",", "\"lookup\"", ")", "else", "finish", "(", "state", ",", "a", ",", "if", "(", "error", "==", "\"ENOENT\"", ")", "\"exclusive:ENOENT\"", "else", "\"exclusive:EIO\"", ",", "u0", ")", "all", "{", "at", "(", "a", ",", "\"exclusive\"", ")", ","]
theorem lex_71 : LocalLex bytes_71 tokens_71 := by decide

def tokens_72 : List String := ["error", "!=", "\"created\"", "or", "state", ".", "leaf", "==", "\"absent\"", ",", "error", "!=", "\"EEXIST\"", "or", "(", "state", ".", "leaf", "!=", "\"absent\"", "and", "state", ".", "leaf", "!=", "\"vanished\"", ")", ",", "record", "(", "after", ",", "event", "(", "\"exclusive\"", ",", "a", ",", "error", ",", "-", "1", ")", ")", ",", "}", "}"]
theorem lex_72 : LocalLex bytes_72 tokens_72 := by decide

theorem span_exclusive : LexSpan 9554 10149 ((bytes_70 ++ (bytes_71 ++ bytes_72))) ((tokens_70 ++ (tokens_71 ++ tokens_72))) :=
  (LexSpan.join (LexSpan.one (start := 9554) lex_70 (show bytes_70.length = 187 from rfl)) (LexSpan.join (LexSpan.one (start := 9741) lex_71 (show bytes_71.length = 209 from rfl)) (LexSpan.one (start := 9950) lex_72 (show bytes_72.length = 199 from rfl))))

def q_exclusive : Decl .action [("a", .int), ("error", .str), ("badFallback", .bool)] .action :=
  ⟨"exclusive", (Expr.block (Block.bind "created" (Expr.record Fields.state_names (some (Expr.slot [("a", .int), ("error", .str), ("badFallback", .bool)] "state" .state [("input", .input)])) [(Entry.make Fields.state_leaf (Expr.str "safe")), (Entry.make Fields.state_creator (Expr.slot [] "a" .int [("error", .str), ("badFallback", .bool), ("state", .state), ("input", .input)]))] false) (Block.bind "after" (Expr.ite (Expr.bin .strEq (Expr.slot [("created", .state), ("a", .int)] "error" .str [("badFallback", .bool), ("state", .state), ("input", .input)]) (Expr.str "created")) (Expr.call q_openFd .nil (.cons (Expr.slot [] "created" .state [("a", .int), ("error", .str), ("badFallback", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("created", .state)] "a" .int [("error", .str), ("badFallback", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.int (1)) .nil))) true) (Expr.ite (Expr.bin .disj (Expr.bin .strEq (Expr.slot [("created", .state), ("a", .int)] "error" .str [("badFallback", .bool), ("state", .state), ("input", .input)]) (Expr.str "EEXIST")) (Expr.slot [("created", .state), ("a", .int), ("error", .str)] "badFallback" .bool [("state", .state), ("input", .input)])) (Expr.call q_advance .nil (.cons (Expr.slot [("created", .state), ("a", .int), ("error", .str), ("badFallback", .bool)] "state" .state [("input", .input)]) (.cons (Expr.slot [("created", .state)] "a" .int [("error", .str), ("badFallback", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.str "lookup") .nil))) true) (Expr.call q_finish .nil (.cons (Expr.slot [("created", .state), ("a", .int), ("error", .str), ("badFallback", .bool)] "state" .state [("input", .input)]) (.cons (Expr.slot [("created", .state)] "a" .int [("error", .str), ("badFallback", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.ite (Expr.bin .strEq (Expr.slot [("created", .state), ("a", .int)] "error" .str [("badFallback", .bool), ("state", .state), ("input", .input)]) (Expr.str "ENOENT")) (Expr.str "exclusive:ENOENT") (Expr.str "exclusive:EIO")) (.cons (Expr.call q_u0 .nil .nil false) .nil)))) true))) (Block.body (Expr.allBlock [(Expr.guard (Expr.call q_at (.cons (Ref.slot [("after", .state), ("created", .state), ("a", .int), ("error", .str), ("badFallback", .bool)] "state" .state [("input", .input)]) (.cons (Ref.slot [("after", .state), ("created", .state), ("a", .int), ("error", .str), ("badFallback", .bool), ("state", .state)] "input" .input []) .nil)) (.cons (Expr.slot [("after", .state), ("created", .state)] "a" .int [("error", .str), ("badFallback", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.str "exclusive") .nil)) true)), (Expr.guard (Expr.bin .disj (Expr.bin .strNe (Expr.slot [("after", .state), ("created", .state), ("a", .int)] "error" .str [("badFallback", .bool), ("state", .state), ("input", .input)]) (Expr.str "created")) (Expr.bin .strEq (Expr.field Fields.state_leaf (Expr.slot [("after", .state), ("created", .state), ("a", .int), ("error", .str), ("badFallback", .bool)] "state" .state [("input", .input)])) (Expr.str "absent")))), (Expr.guard (Expr.bin .disj (Expr.bin .strNe (Expr.slot [("after", .state), ("created", .state), ("a", .int)] "error" .str [("badFallback", .bool), ("state", .state), ("input", .input)]) (Expr.str "EEXIST")) (Expr.group (Expr.bin .conj (Expr.bin .strNe (Expr.field Fields.state_leaf (Expr.slot [("after", .state), ("created", .state), ("a", .int), ("error", .str), ("badFallback", .bool)] "state" .state [("input", .input)])) (Expr.str "absent")) (Expr.bin .strNe (Expr.field Fields.state_leaf (Expr.slot [("after", .state), ("created", .state), ("a", .int), ("error", .str), ("badFallback", .bool)] "state" .state [("input", .input)])) (Expr.str "vanished")))))), (Expr.call q_record (.cons (Ref.slot [("after", .state), ("created", .state), ("a", .int), ("error", .str), ("badFallback", .bool)] "state" .state [("input", .input)]) (.cons (Ref.slot [("after", .state), ("created", .state), ("a", .int), ("error", .str), ("badFallback", .bool), ("state", .state)] "input" .input []) .nil)) (.cons (Expr.slot [] "after" .state [("created", .state), ("a", .int), ("error", .str), ("badFallback", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.call q_event .nil (.cons (Expr.str "exclusive") (.cons (Expr.slot [("after", .state), ("created", .state)] "a" .int [("error", .str), ("badFallback", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("after", .state), ("created", .state), ("a", .int)] "error" .str [("badFallback", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.int (-1)) .nil)))) true) .nil)) true)] true)))))⟩

theorem checked_exclusive : Checked (q_exclusive.code true true) 9554 10149 ((bytes_70 ++ (bytes_71 ++ bytes_72))) :=
  Checked.ofSpan _ span_exclusive (by rfl) (by rfl)

def tokens_75 : List String := ["action", "lookup", "(", "a", ":", "int", ",", "io", ":", "bool", ")", ":", "bool", "=", "{", "val", "id", "=", "inode", "(", "state", ".", "leaf", ")", "val", "cause", "=", "if", "(", "io", ")", "\"EIO\"", "else", "if", "(", "state", ".", "leaf", "==", "\"symlink\"", ")", "\"ELOOP\"", "else", "\"ENOENT\"", "all", "{", "at", "(", "a", ",", "\"lookup\"", ")", ",", "record", "(", "if", "(", "not", "(", "io", ")", "and", "id", ">", "0", ")", "openFd", "(", "state", ",", "a", ",", "id", ")"]
theorem lex_75 : LocalLex bytes_75 tokens_75 := by decide

def tokens_76 : List String := ["else", "finish", "(", "state", ",", "a", ",", "if", "(", "io", ")", "\"lookup:EIO\"", "else", "if", "(", "cause", "==", "\"ELOOP\"", ")", "\"lookup:ELOOP\"", "else", "\"lookup:ENOENT\"", ",", "u0", ")", ",", "event", "(", "\"lookup\"", ",", "a", ",", "if", "(", "not", "(", "io", ")", "and", "id", ">", "0", ")", "\"opened\"", "else", "cause", ",", "-", "1", ")", ")", ",", "}", "}"]
theorem lex_76 : LocalLex bytes_76 tokens_76 := by decide

theorem span_lookup : LexSpan 10612 11072 ((bytes_75 ++ bytes_76)) ((tokens_75 ++ tokens_76)) :=
  (LexSpan.join (LexSpan.one (start := 10612) lex_75 (show bytes_75.length = 252 from rfl)) (LexSpan.one (start := 10864) lex_76 (show bytes_76.length = 208 from rfl)))

def q_lookup : Decl .action [("a", .int), ("io", .bool)] .action :=
  ⟨"lookup", (Expr.block (Block.bind "id" (Expr.call q_inode .nil (.cons (Expr.field Fields.state_leaf (Expr.slot [("a", .int), ("io", .bool)] "state" .state [("input", .input)])) .nil) true) (Block.bind "cause" (Expr.ite (Expr.slot [("id", .int), ("a", .int)] "io" .bool [("state", .state), ("input", .input)]) (Expr.str "EIO") (Expr.ite (Expr.bin .strEq (Expr.field Fields.state_leaf (Expr.slot [("id", .int), ("a", .int), ("io", .bool)] "state" .state [("input", .input)])) (Expr.str "symlink")) (Expr.str "ELOOP") (Expr.str "ENOENT"))) (Block.body (Expr.allBlock [(Expr.guard (Expr.call q_at (.cons (Ref.slot [("cause", .str), ("id", .int), ("a", .int), ("io", .bool)] "state" .state [("input", .input)]) (.cons (Ref.slot [("cause", .str), ("id", .int), ("a", .int), ("io", .bool), ("state", .state)] "input" .input []) .nil)) (.cons (Expr.slot [("cause", .str), ("id", .int)] "a" .int [("io", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.str "lookup") .nil)) true)), (Expr.call q_record (.cons (Ref.slot [("cause", .str), ("id", .int), ("a", .int), ("io", .bool)] "state" .state [("input", .input)]) (.cons (Ref.slot [("cause", .str), ("id", .int), ("a", .int), ("io", .bool), ("state", .state)] "input" .input []) .nil)) (.cons (Expr.ite (Expr.bin .conj (Expr.not (Expr.slot [("cause", .str), ("id", .int), ("a", .int)] "io" .bool [("state", .state), ("input", .input)])) (Expr.bin .gt (Expr.slot [("cause", .str)] "id" .int [("a", .int), ("io", .bool), ("state", .state), ("input", .input)]) (Expr.int (0)))) (Expr.call q_openFd .nil (.cons (Expr.slot [("cause", .str), ("id", .int), ("a", .int), ("io", .bool)] "state" .state [("input", .input)]) (.cons (Expr.slot [("cause", .str), ("id", .int)] "a" .int [("io", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("cause", .str)] "id" .int [("a", .int), ("io", .bool), ("state", .state), ("input", .input)]) .nil))) true) (Expr.call q_finish .nil (.cons (Expr.slot [("cause", .str), ("id", .int), ("a", .int), ("io", .bool)] "state" .state [("input", .input)]) (.cons (Expr.slot [("cause", .str), ("id", .int)] "a" .int [("io", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.ite (Expr.slot [("cause", .str), ("id", .int), ("a", .int)] "io" .bool [("state", .state), ("input", .input)]) (Expr.str "lookup:EIO") (Expr.ite (Expr.bin .strEq (Expr.slot [] "cause" .str [("id", .int), ("a", .int), ("io", .bool), ("state", .state), ("input", .input)]) (Expr.str "ELOOP")) (Expr.str "lookup:ELOOP") (Expr.str "lookup:ENOENT"))) (.cons (Expr.call q_u0 .nil .nil false) .nil)))) true)) (.cons (Expr.call q_event .nil (.cons (Expr.str "lookup") (.cons (Expr.slot [("cause", .str), ("id", .int)] "a" .int [("io", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.ite (Expr.bin .conj (Expr.not (Expr.slot [("cause", .str), ("id", .int), ("a", .int)] "io" .bool [("state", .state), ("input", .input)])) (Expr.bin .gt (Expr.slot [("cause", .str)] "id" .int [("a", .int), ("io", .bool), ("state", .state), ("input", .input)]) (Expr.int (0)))) (Expr.str "opened") (Expr.slot [] "cause" .str [("id", .int), ("a", .int), ("io", .bool), ("state", .state), ("input", .input)])) (.cons (Expr.int (-1)) .nil)))) true) .nil)) true)] true)))))⟩

theorem checked_lookup : Checked (q_lookup.code true true) 10612 11072 ((bytes_75 ++ bytes_76)) :=
  Checked.ofSpan _ span_lookup (by rfl) (by rfl)

def tokens_77 : List String := ["pure", "def", "cleanup", "(", "s", ":", "State", ",", "a", ":", "int", ",", "why", ":", "str", ")", ":", "State", "=", "update", "(", "s", ",", "a", ",", "{", "...", "caller", "(", "s", ",", "a", ")", ",", "stage", ":", "\"cleanup\"", ",", "cause", ":", "why", "}", ")"]
theorem lex_77 : LocalLex bytes_77 tokens_77 := by decide

theorem span_cleanup : LexSpan 11072 11196 (bytes_77) (tokens_77) :=
  (LexSpan.one (start := 11072) lex_77 (show bytes_77.length = 124 from rfl))

def q_cleanup : Decl .pureDef [("s", .state), ("a", .int), ("why", .str)] .state :=
  ⟨"cleanup", (Expr.call q_update .nil (.cons (Expr.slot [] "s" .state [("a", .int), ("why", .str)]) (.cons (Expr.slot [("s", .state)] "a" .int [("why", .str)]) (.cons (Expr.record Fields.caller_names (some (Expr.call q_caller .nil (.cons (Expr.slot [] "s" .state [("a", .int), ("why", .str)]) (.cons (Expr.slot [("s", .state)] "a" .int [("why", .str)]) .nil)) true)) [(Entry.make Fields.caller_stage (Expr.str "cleanup")), (Entry.make Fields.caller_cause (Expr.slot [("s", .state), ("a", .int)] "why" .str []))] false) .nil))) true)⟩

theorem checked_cleanup : Checked (q_cleanup.code true true) 11072 11196 (bytes_77) :=
  Checked.ofSpan _ span_cleanup (by rfl) (by rfl)

def tokens_78 : List String := ["action", "validate", "(", "a", ":", "int", ",", "io", ":", "bool", ")", ":", "bool", "=", "{", "val", "value", "=", "if", "(", "io", ")", "\"metadataIO\"", "else", "if", "(", "state", ".", "leaf", "==", "\"unsafe\"", ")", "\"unsafe\"", "else", "\"verified\"", "all", "{", "at", "(", "a", ",", "\"validate\"", ")", ","]
theorem lex_78 : LocalLex bytes_78 tokens_78 := by decide

def tokens_79 : List String := ["record", "(", "if", "(", "value", "==", "\"verified\"", ")", "advance", "(", "state", ",", "a", ",", "\"flock\"", ")", "else", "cleanup", "(", "state", ",", "a", ",", "value", ")", ",", "event", "(", "\"validate\"", ",", "a", ",", "value", ",", "-", "1", ")", ")", ",", "}", "}"]
theorem lex_79 : LocalLex bytes_79 tokens_79 := by decide

theorem span_validate : LexSpan 11196 11520 ((bytes_78 ++ bytes_79)) ((tokens_78 ++ tokens_79)) :=
  (LexSpan.join (LexSpan.one (start := 11196) lex_78 (show bytes_78.length = 176 from rfl)) (LexSpan.one (start := 11372) lex_79 (show bytes_79.length = 148 from rfl)))

def part_validate_value : Expr [("a", .int), ("io", .bool), ("state", .state), ("input", .input)] .str :=
  (Expr.ite (Expr.slot [("a", .int)] "io" .bool [("state", .state), ("input", .input)]) (Expr.str "metadataIO") (Expr.ite (Expr.bin .strEq (Expr.field Fields.state_leaf (Expr.slot [("a", .int), ("io", .bool)] "state" .state [("input", .input)])) (Expr.str "unsafe")) (Expr.str "unsafe") (Expr.str "verified")))

def part_validate_rest : Block [("value", .str), ("a", .int), ("io", .bool), ("state", .state), ("input", .input)] .action :=
  (Block.body (Expr.allBlock [(Expr.guard (Expr.call q_at (.cons (Ref.slot [("value", .str), ("a", .int), ("io", .bool)] "state" .state [("input", .input)]) (.cons (Ref.slot [("value", .str), ("a", .int), ("io", .bool), ("state", .state)] "input" .input []) .nil)) (.cons (Expr.slot [("value", .str)] "a" .int [("io", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.str "validate") .nil)) true)), (Expr.call q_record (.cons (Ref.slot [("value", .str), ("a", .int), ("io", .bool)] "state" .state [("input", .input)]) (.cons (Ref.slot [("value", .str), ("a", .int), ("io", .bool), ("state", .state)] "input" .input []) .nil)) (.cons (Expr.ite (Expr.bin .strEq (Expr.slot [] "value" .str [("a", .int), ("io", .bool), ("state", .state), ("input", .input)]) (Expr.str "verified")) (Expr.call q_advance .nil (.cons (Expr.slot [("value", .str), ("a", .int), ("io", .bool)] "state" .state [("input", .input)]) (.cons (Expr.slot [("value", .str)] "a" .int [("io", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.str "flock") .nil))) true) (Expr.call q_cleanup .nil (.cons (Expr.slot [("value", .str), ("a", .int), ("io", .bool)] "state" .state [("input", .input)]) (.cons (Expr.slot [("value", .str)] "a" .int [("io", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.slot [] "value" .str [("a", .int), ("io", .bool), ("state", .state), ("input", .input)]) .nil))) true)) (.cons (Expr.call q_event .nil (.cons (Expr.str "validate") (.cons (Expr.slot [("value", .str)] "a" .int [("io", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.slot [] "value" .str [("a", .int), ("io", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.int (-1)) .nil)))) true) .nil)) true)] true))

def q_validate : Decl .action [("a", .int), ("io", .bool)] .action :=
  ⟨"validate", (Expr.block (Block.bind "value" part_validate_value part_validate_rest))⟩

theorem checked_validate : Checked (q_validate.code true true) 11196 11520 ((bytes_78 ++ bytes_79)) :=
  Checked.ofSpan _ span_validate (by rfl) (by rfl)

def tokens_80 : List String := ["pure", "def", "opposing", "(", "s", ":", "State", ",", "a", ":", "int", ",", "via", ":", "str", ")", ":", "bool", "=", "callers", ".", "exists", "(", "b", "=>", "a", "!=", "b", "and", "caller", "(", "s", ",", "b", ")", ".", "hold", "==", "via", "and", "caller", "(", "s", ",", "a", ")", ".", "fd", "==", "caller", "(", "s", ",", "b", ")", ".", "fd", ")"]
theorem lex_80 : LocalLex bytes_80 tokens_80 := by decide

theorem span_opposing : LexSpan 11520 11676 (bytes_80) (tokens_80) :=
  (LexSpan.one (start := 11520) lex_80 (show bytes_80.length = 156 from rfl))

def q_opposing : Decl .pureDef [("s", .state), ("a", .int), ("via", .str)] .bool :=
  ⟨"opposing", (Expr.quant false "b" (Expr.call q_callers .nil .nil false) (Expr.bin .conj (Expr.bin .conj (Expr.bin .intNe (Expr.slot [("b", .int), ("s", .state)] "a" .int [("via", .str)]) (Expr.slot [] "b" .int [("s", .state), ("a", .int), ("via", .str)])) (Expr.bin .strEq (Expr.field Fields.caller_hold (Expr.call q_caller .nil (.cons (Expr.slot [("b", .int)] "s" .state [("a", .int), ("via", .str)]) (.cons (Expr.slot [] "b" .int [("s", .state), ("a", .int), ("via", .str)]) .nil)) true)) (Expr.slot [("b", .int), ("s", .state), ("a", .int)] "via" .str []))) (Expr.bin .intEq (Expr.field Fields.caller_fd (Expr.call q_caller .nil (.cons (Expr.slot [("b", .int)] "s" .state [("a", .int), ("via", .str)]) (.cons (Expr.slot [("b", .int), ("s", .state)] "a" .int [("via", .str)]) .nil)) true)) (Expr.field Fields.caller_fd (Expr.call q_caller .nil (.cons (Expr.slot [("b", .int)] "s" .state [("a", .int), ("via", .str)]) (.cons (Expr.slot [] "b" .int [("s", .state), ("a", .int), ("via", .str)]) .nil)) true)))))⟩

theorem checked_opposing : Checked (q_opposing.code true true) 11520 11676 (bytes_80) :=
  Checked.ofSpan _ span_opposing (by rfl) (by rfl)

def tokens_81 : List String := ["action", "flock", "(", "a", ":", "int", ",", "io", ":", "bool", ")", ":", "bool", "=", "{", "val", "who", "=", "caller", "(", "state", ",", "a", ")", "val", "value", "=", "if", "(", "io", ")", "\"EIO\"", "else", "if", "(", "opposing", "(", "state", ",", "a", ",", "\"live\"", ")", ")", "\"EWOULDBLOCK\"", "else", "if", "(", "opposing", "(", "state", ",", "a", ",", "\"uncertain\"", ")", ")", "\"unprovedConflict\"", "else", "\"held\"", "all", "{"]
theorem lex_81 : LocalLex bytes_81 tokens_81 := by decide

def tokens_82 : List String := ["at", "(", "a", ",", "\"flock\"", ")", ",", "record", "(", "if", "(", "value", "==", "\"held\"", ")", "update", "(", "state", ",", "a", ",", "{", "...", "who", ",", "stage", ":", "\"files\"", ",", "hold", ":", "\"live\"", "}", ")", "else", "cleanup", "(", "state", ",", "a", ",", "value", ")", ",", "event", "(", "\"flock\"", ",", "a", ",", "value", ",", "-", "1", ")", ")", ",", "}", "}"]
theorem lex_82 : LocalLex bytes_82 tokens_82 := by decide

theorem span_flock : LexSpan 11676 12115 ((bytes_81 ++ bytes_82)) ((tokens_81 ++ tokens_82)) :=
  (LexSpan.join (LexSpan.one (start := 11676) lex_81 (show bytes_81.length = 244 from rfl)) (LexSpan.one (start := 11920) lex_82 (show bytes_82.length = 195 from rfl)))

def part_flock_value : Expr [("who", .caller), ("a", .int), ("io", .bool), ("state", .state), ("input", .input)] .str :=
  (Expr.ite (Expr.slot [("who", .caller), ("a", .int)] "io" .bool [("state", .state), ("input", .input)]) (Expr.str "EIO") (Expr.ite (Expr.call q_opposing .nil (.cons (Expr.slot [("who", .caller), ("a", .int), ("io", .bool)] "state" .state [("input", .input)]) (.cons (Expr.slot [("who", .caller)] "a" .int [("io", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.str "live") .nil))) true) (Expr.str "EWOULDBLOCK") (Expr.ite (Expr.call q_opposing .nil (.cons (Expr.slot [("who", .caller), ("a", .int), ("io", .bool)] "state" .state [("input", .input)]) (.cons (Expr.slot [("who", .caller)] "a" .int [("io", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.str "uncertain") .nil))) true) (Expr.str "unprovedConflict") (Expr.str "held"))))

def part_flock_rest : Block [("value", .str), ("who", .caller), ("a", .int), ("io", .bool), ("state", .state), ("input", .input)] .action :=
  (Block.body (Expr.allBlock [(Expr.guard (Expr.call q_at (.cons (Ref.slot [("value", .str), ("who", .caller), ("a", .int), ("io", .bool)] "state" .state [("input", .input)]) (.cons (Ref.slot [("value", .str), ("who", .caller), ("a", .int), ("io", .bool), ("state", .state)] "input" .input []) .nil)) (.cons (Expr.slot [("value", .str), ("who", .caller)] "a" .int [("io", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.str "flock") .nil)) true)), (Expr.call q_record (.cons (Ref.slot [("value", .str), ("who", .caller), ("a", .int), ("io", .bool)] "state" .state [("input", .input)]) (.cons (Ref.slot [("value", .str), ("who", .caller), ("a", .int), ("io", .bool), ("state", .state)] "input" .input []) .nil)) (.cons (Expr.ite (Expr.bin .strEq (Expr.slot [] "value" .str [("who", .caller), ("a", .int), ("io", .bool), ("state", .state), ("input", .input)]) (Expr.str "held")) (Expr.call q_update .nil (.cons (Expr.slot [("value", .str), ("who", .caller), ("a", .int), ("io", .bool)] "state" .state [("input", .input)]) (.cons (Expr.slot [("value", .str), ("who", .caller)] "a" .int [("io", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.record Fields.caller_names (some (Expr.slot [("value", .str)] "who" .caller [("a", .int), ("io", .bool), ("state", .state), ("input", .input)])) [(Entry.make Fields.caller_stage (Expr.str "files")), (Entry.make Fields.caller_hold (Expr.str "live"))] false) .nil))) true) (Expr.call q_cleanup .nil (.cons (Expr.slot [("value", .str), ("who", .caller), ("a", .int), ("io", .bool)] "state" .state [("input", .input)]) (.cons (Expr.slot [("value", .str), ("who", .caller)] "a" .int [("io", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.slot [] "value" .str [("who", .caller), ("a", .int), ("io", .bool), ("state", .state), ("input", .input)]) .nil))) true)) (.cons (Expr.call q_event .nil (.cons (Expr.str "flock") (.cons (Expr.slot [("value", .str), ("who", .caller)] "a" .int [("io", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.slot [] "value" .str [("who", .caller), ("a", .int), ("io", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.int (-1)) .nil)))) true) .nil)) true)] true))

def q_flock : Decl .action [("a", .int), ("io", .bool)] .action :=
  ⟨"flock", (Expr.block (Block.bind "who" (Expr.call q_caller .nil (.cons (Expr.slot [("a", .int), ("io", .bool)] "state" .state [("input", .input)]) (.cons (Expr.slot [] "a" .int [("io", .bool), ("state", .state), ("input", .input)]) .nil)) true) (Block.bind "value" part_flock_value part_flock_rest)))⟩

theorem checked_flock : Checked (q_flock.code true true) 11676 12115 ((bytes_81 ++ bytes_82)) :=
  Checked.ofSpan _ span_flock (by rfl) (by rfl)

def tokens_83 : List String := ["action", "closeRejected", "(", "a", ":", "int", ",", "ok", ":", "bool", ",", "forceBusy", ":", "bool", ")", ":", "bool", "=", "{", "val", "why", "=", "caller", "(", "state", ",", "a", ")", ".", "cause", "val", "value", "=", "if", "(", "forceBusy", "or", "(", "ok", "and", "why", "==", "\"EWOULDBLOCK\"", ")", ")", "\"Busy\"", "else", "if", "(", "ok", ")", "why", "else", "\"cleanupCloseIO\"", "all", "{", "at", "(", "a", ",", "\"cleanup\"", ")", ","]
theorem lex_83 : LocalLex bytes_83 tokens_83 := by decide

def tokens_84 : List String := ["record", "(", "finish", "(", "state", ",", "a", ",", "value", ",", "u0", ")", ",", "{", "...", "event", "(", "\"closeRejected\"", ",", "a", ",", "why", ",", "-", "1", ")", ",", "ok", ":", "ok", "}", ")", ",", "}", "}"]
theorem lex_84 : LocalLex bytes_84 tokens_84 := by decide

theorem span_closeRejected : LexSpan 12115 12474 ((bytes_83 ++ bytes_84)) ((tokens_83 ++ tokens_84)) :=
  (LexSpan.join (LexSpan.one (start := 12115) lex_83 (show bytes_83.length = 255 from rfl)) (LexSpan.one (start := 12370) lex_84 (show bytes_84.length = 104 from rfl)))

def q_closeRejected : Decl .action [("a", .int), ("ok", .bool), ("forceBusy", .bool)] .action :=
  ⟨"closeRejected", (Expr.block (Block.bind "why" (Expr.field Fields.caller_cause (Expr.call q_caller .nil (.cons (Expr.slot [("a", .int), ("ok", .bool), ("forceBusy", .bool)] "state" .state [("input", .input)]) (.cons (Expr.slot [] "a" .int [("ok", .bool), ("forceBusy", .bool), ("state", .state), ("input", .input)]) .nil)) true)) (Block.bind "value" (Expr.ite (Expr.bin .disj (Expr.slot [("why", .str), ("a", .int), ("ok", .bool)] "forceBusy" .bool [("state", .state), ("input", .input)]) (Expr.group (Expr.bin .conj (Expr.slot [("why", .str), ("a", .int)] "ok" .bool [("forceBusy", .bool), ("state", .state), ("input", .input)]) (Expr.bin .strEq (Expr.slot [] "why" .str [("a", .int), ("ok", .bool), ("forceBusy", .bool), ("state", .state), ("input", .input)]) (Expr.str "EWOULDBLOCK"))))) (Expr.str "Busy") (Expr.ite (Expr.slot [("why", .str), ("a", .int)] "ok" .bool [("forceBusy", .bool), ("state", .state), ("input", .input)]) (Expr.slot [] "why" .str [("a", .int), ("ok", .bool), ("forceBusy", .bool), ("state", .state), ("input", .input)]) (Expr.str "cleanupCloseIO"))) (Block.body (Expr.allBlock [(Expr.guard (Expr.call q_at (.cons (Ref.slot [("value", .str), ("why", .str), ("a", .int), ("ok", .bool), ("forceBusy", .bool)] "state" .state [("input", .input)]) (.cons (Ref.slot [("value", .str), ("why", .str), ("a", .int), ("ok", .bool), ("forceBusy", .bool), ("state", .state)] "input" .input []) .nil)) (.cons (Expr.slot [("value", .str), ("why", .str)] "a" .int [("ok", .bool), ("forceBusy", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.str "cleanup") .nil)) true)), (Expr.call q_record (.cons (Ref.slot [("value", .str), ("why", .str), ("a", .int), ("ok", .bool), ("forceBusy", .bool)] "state" .state [("input", .input)]) (.cons (Ref.slot [("value", .str), ("why", .str), ("a", .int), ("ok", .bool), ("forceBusy", .bool), ("state", .state)] "input" .input []) .nil)) (.cons (Expr.call q_finish .nil (.cons (Expr.slot [("value", .str), ("why", .str), ("a", .int), ("ok", .bool), ("forceBusy", .bool)] "state" .state [("input", .input)]) (.cons (Expr.slot [("value", .str), ("why", .str)] "a" .int [("ok", .bool), ("forceBusy", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.slot [] "value" .str [("why", .str), ("a", .int), ("ok", .bool), ("forceBusy", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.call q_u0 .nil .nil false) .nil)))) true) (.cons (Expr.record Fields.input_names (some (Expr.call q_event .nil (.cons (Expr.str "closeRejected") (.cons (Expr.slot [("value", .str), ("why", .str)] "a" .int [("ok", .bool), ("forceBusy", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.slot [("value", .str)] "why" .str [("a", .int), ("ok", .bool), ("forceBusy", .bool), ("state", .state), ("input", .input)]) (.cons (Expr.int (-1)) .nil)))) true)) [(Entry.make Fields.input_ok (Expr.slot [("value", .str), ("why", .str), ("a", .int)] "ok" .bool [("forceBusy", .bool), ("state", .state), ("input", .input)]))] false) .nil)) true)] true)))))⟩

theorem checked_closeRejected : Checked (q_closeRejected.code true true) 12115 12474 ((bytes_83 ++ bytes_84)) :=
  Checked.ofSpan _ span_closeRejected (by rfl) (by rfl)

def tokens_134 : List String := ["val", "acquisition", "=", "and", "{", "callers", ".", "forall", "(", "a", "=>", "{", "val", "actor", "=", "input", ".", "actor", "==", "a", "val", "who", "=", "caller", "(", "state", ",", "a", ")", "and", "{", "(", "actor", "and", "input", ".", "op", "==", "\"exclusive\"", "and", "at", "(", "a", ",", "\"lookup\"", ")", ")", "implies"]
theorem lex_134 : LocalLex bytes_134 tokens_134 := by decide

def tokens_135 : List String := ["(", "input", ".", "value", "==", "\"EEXIST\"", "and", "who", ".", "fd", "==", "0", ")", ",", "(", "actor", "and", "input", ".", "op", "==", "\"closeRejected\"", ")", "implies", "(", "who", ".", "fd", "==", "0", "and", "(", "who", ".", "cause", "==", "\"Busy\"", ")", "==", "(", "input", ".", "value", "==", "\"EWOULDBLOCK\"", "and", "input", ".", "ok", ")", ")", ","]
theorem lex_135 : LocalLex bytes_135 tokens_135 := by decide

def tokens_136 : List String := ["(", "actor", "and", "input", ".", "op", "==", "\"flock\"", "and", "who", ".", "cause", "==", "\"EWOULDBLOCK\"", ")", "implies", "opposing", "(", "state", ",", "a", ",", "\"live\"", ")", ",", "}", "}", ")", ",", "}"]
theorem lex_136 : LocalLex bytes_136 tokens_136 := by decide

theorem span_acquisition : LexSpan 23261 23809 ((bytes_134 ++ (bytes_135 ++ bytes_136))) ((tokens_134 ++ (tokens_135 ++ tokens_136))) :=
  (LexSpan.join (LexSpan.one (start := 23261) lex_134 (show bytes_134.length = 204 from rfl)) (LexSpan.join (LexSpan.one (start := 23465) lex_135 (show bytes_135.length = 207 from rfl)) (LexSpan.one (start := 23672) lex_136 (show bytes_136.length = 137 from rfl))))

def q_acquisition : Decl .stateVal [] .bool :=
  ⟨"acquisition", (Expr.andBlock [(Expr.quant true "a" (Expr.call q_callers .nil .nil false) (Expr.block (Block.bind "actor" (Expr.bin .intEq (Expr.field Fields.input_actor (Expr.slot [("a", .int), ("state", .state)] "input" .input [])) (Expr.slot [] "a" .int [("state", .state), ("input", .input)])) (Block.bind "who" (Expr.call q_caller .nil (.cons (Expr.slot [("actor", .bool), ("a", .int)] "state" .state [("input", .input)]) (.cons (Expr.slot [("actor", .bool)] "a" .int [("state", .state), ("input", .input)]) .nil)) true) (Block.body (Expr.andBlock [(Expr.bin .implies (Expr.group (Expr.bin .conj (Expr.bin .conj (Expr.slot [("who", .caller)] "actor" .bool [("a", .int), ("state", .state), ("input", .input)]) (Expr.bin .strEq (Expr.field Fields.input_op (Expr.slot [("who", .caller), ("actor", .bool), ("a", .int), ("state", .state)] "input" .input [])) (Expr.str "exclusive"))) (Expr.call q_at (.cons (Ref.slot [("who", .caller), ("actor", .bool), ("a", .int)] "state" .state [("input", .input)]) (.cons (Ref.slot [("who", .caller), ("actor", .bool), ("a", .int), ("state", .state)] "input" .input []) .nil)) (.cons (Expr.slot [("who", .caller), ("actor", .bool)] "a" .int [("state", .state), ("input", .input)]) (.cons (Expr.str "lookup") .nil)) true))) (Expr.group (Expr.bin .conj (Expr.bin .strEq (Expr.field Fields.input_value (Expr.slot [("who", .caller), ("actor", .bool), ("a", .int), ("state", .state)] "input" .input [])) (Expr.str "EEXIST")) (Expr.bin .intEq (Expr.field Fields.caller_fd (Expr.slot [] "who" .caller [("actor", .bool), ("a", .int), ("state", .state), ("input", .input)])) (Expr.int (0)))))), (Expr.bin .implies (Expr.group (Expr.bin .conj (Expr.slot [("who", .caller)] "actor" .bool [("a", .int), ("state", .state), ("input", .input)]) (Expr.bin .strEq (Expr.field Fields.input_op (Expr.slot [("who", .caller), ("actor", .bool), ("a", .int), ("state", .state)] "input" .input [])) (Expr.str "closeRejected")))) (Expr.group (Expr.bin .conj (Expr.bin .intEq (Expr.field Fields.caller_fd (Expr.slot [] "who" .caller [("actor", .bool), ("a", .int), ("state", .state), ("input", .input)])) (Expr.int (0))) (Expr.bin .boolEq (Expr.group (Expr.bin .strEq (Expr.field Fields.caller_cause (Expr.slot [] "who" .caller [("actor", .bool), ("a", .int), ("state", .state), ("input", .input)])) (Expr.str "Busy"))) (Expr.group (Expr.bin .conj (Expr.bin .strEq (Expr.field Fields.input_value (Expr.slot [("who", .caller), ("actor", .bool), ("a", .int), ("state", .state)] "input" .input [])) (Expr.str "EWOULDBLOCK")) (Expr.field Fields.input_ok (Expr.slot [("who", .caller), ("actor", .bool), ("a", .int), ("state", .state)] "input" .input [])))))))), (Expr.bin .implies (Expr.group (Expr.bin .conj (Expr.bin .conj (Expr.slot [("who", .caller)] "actor" .bool [("a", .int), ("state", .state), ("input", .input)]) (Expr.bin .strEq (Expr.field Fields.input_op (Expr.slot [("who", .caller), ("actor", .bool), ("a", .int), ("state", .state)] "input" .input [])) (Expr.str "flock"))) (Expr.bin .strEq (Expr.field Fields.caller_cause (Expr.slot [] "who" .caller [("actor", .bool), ("a", .int), ("state", .state), ("input", .input)])) (Expr.str "EWOULDBLOCK")))) (Expr.call q_opposing .nil (.cons (Expr.slot [("who", .caller), ("actor", .bool), ("a", .int)] "state" .state [("input", .input)]) (.cons (Expr.slot [("who", .caller), ("actor", .bool)] "a" .int [("state", .state), ("input", .input)]) (.cons (Expr.str "live") .nil))) true))] true))))))] true)⟩

theorem checked_acquisition : Checked (q_acquisition.code false false) 23261 23809 ((bytes_134 ++ (bytes_135 ++ bytes_136))) :=
  Checked.ofSpan _ span_acquisition (by rfl) (by rfl)

theorem uniqueSelectedNames : distinctNames ["Result", "Caller", "State", "Input", "outcome", "u0", "u1", "d0", "unsent0", "idle", "initial", "roles", "callers", "state", "input", "event", "record", "init", "caller", "update", "journal", "row", "at", "advance", "finish", "openFd", "inode", "fixture", "enterAt", "enter", "preview", "seen", "readSynced", "read", "directory", "exclusive", "lookup", "cleanup", "validate", "opposing", "flock", "closeRejected", "acquisition"] = true := by rfl

#print axioms checked_module

#print axioms checked_Result

#print axioms checked_Caller

#print axioms checked_State

#print axioms checked_Input

#print axioms checked_outcome

#print axioms checked_u0

#print axioms checked_u1

#print axioms checked_d0

#print axioms checked_unsent0

#print axioms checked_idle

#print axioms checked_initial

#print axioms checked_roles

#print axioms checked_callers

#print axioms checked_state

#print axioms checked_input

#print axioms checked_event

#print axioms checked_record

#print axioms checked_init

#print axioms checked_caller

#print axioms checked_update

#print axioms checked_journal

#print axioms checked_row

#print axioms checked_at

#print axioms checked_advance

#print axioms checked_finish

#print axioms checked_openFd

#print axioms checked_inode

#print axioms checked_fixture

#print axioms checked_enterAt

#print axioms checked_enter

#print axioms checked_preview

#print axioms checked_seen

#print axioms checked_readSynced

#print axioms checked_read

#print axioms checked_directory

#print axioms checked_exclusive

#print axioms checked_lookup

#print axioms checked_cleanup

#print axioms checked_validate

#print axioms checked_opposing

#print axioms checked_flock

#print axioms checked_closeRejected

#print axioms checked_acquisition

-- END GENERATED DERIVATIONS

end XAcquisition

namespace XAcquisition

-- These are normalization lemmas for the checked expressions above. A triple
-- supplies the exact list-length premise of the local fragment.
inductive Actor where
  | one | two | child

def Actor.id : Actor → Int
  | .one => 1
  | .two => 2
  | .child => 3

structure Triple where
  one : Caller
  two : Caller
  child : Caller

def Triple.pick (xs : Triple) : Actor → Caller
  | .one => xs.one
  | .two => xs.two
  | .child => xs.child

def Triple.asList (xs : Triple) : List Caller := [xs.one, xs.two, xs.child]

def Triple.put (xs : Triple) (a : Actor) (x : Caller) : Triple :=
  match a with
  | .one => { xs with one := x }
  | .two => { xs with two := x }
  | .child => { xs with child := x }

def shaped (s : State) (xs : Triple) : State := { s with callers := xs.asList }

def withCallers (w : World) (xs : Triple) : World := { w with state := shaped w.state xs }

def argInt (x : Int) : Expr Γ .int := Expr.int x

def actorBool (a : Actor) (b : Bool) : Args [] [("a", .int), ("io", .bool)] :=
  .cons (argInt a.id) (.cons (Expr.bool b) .nil)

def actorStr (a : Actor) (s : String) : Args [] [("a", .int), ("error", .str), ("badFallback", .bool)] :=
  .cons (argInt a.id) (.cons (Expr.str s) (.cons (Expr.bool false) .nil))

def closeArgs (a : Actor) (ok forceBusy : Bool) :
    Args [] [("a", .int), ("ok", .bool), ("forceBusy", .bool)] :=
  .cons (argInt a.id) (.cons (Expr.bool ok) (.cons (Expr.bool forceBusy) .nil))

instance (d : Decl .action params .action) (args : Args [] params) (pre post : World) :
    Decidable (Step d args pre post) :=
  inferInstanceAs (Decidable (stepHolds d args pre post = true))

def eventOf (op : String) (actor : Int) (value : String) (slot : Int := -1) : Input :=
  ⟨op, actor, value, slot, 0, 0, false⟩

def acquisitionHolds (w : World) : Bool :=
  let x := q_acquisition.body.eval (worldEnv w)
  x.defined && x.value

def HasAcquisition (w : World) : Prop :=
  acquisitionHolds w = true

instance (w : World) : Decidable (HasAcquisition w) :=
  inferInstanceAs (Decidable (acquisitionHolds w = true))

def callerValue (s : State) (a : Int) : Eval .caller :=
  q_caller.body.eval (.cons ⟨s, true⟩ (.cons ⟨a, true⟩ .nil))

theorem caller_slots (s : State) (xs : Triple) (a : Actor) :
    callerValue (shaped s xs) a.id = ⟨xs.pick a, true⟩ := by
  cases a <;> rfl

theorem update_slots (s : State) (xs : Triple) (a : Actor) (c : Caller) :
    q_update.body.eval (.cons ⟨shaped s xs, true⟩ (.cons ⟨a.id, true⟩ (.cons ⟨c, true⟩ .nil))) =
      ⟨shaped s (xs.put a c), true⟩ := by
  cases a <;> rfl

theorem advance_clears_cause (s : State) (xs : Triple) (a : Actor) (stage : String) :
    q_advance.body.eval
      (.cons ⟨shaped s xs, true⟩ (.cons ⟨a.id, true⟩ (.cons ⟨stage, true⟩ .nil))) =
      ⟨shaped s (xs.put a { xs.pick a with stage := stage, cause := "" }), true⟩ := by
  cases a <;> rfl

theorem cleanup_frame (s : State) (xs : Triple) (a : Actor) (why : String) :
    q_cleanup.body.eval
      (.cons ⟨shaped s xs, true⟩ (.cons ⟨a.id, true⟩ (.cons ⟨why, true⟩ .nil))) =
      ⟨shaped s (xs.put a { xs.pick a with stage := "cleanup", cause := why }), true⟩ := by
  cases a <;> rfl

def matchesOpponent (who other : Caller) (via : String) : Bool :=
  other.hold == via && who.fd == other.fd

def opposingView (xs : Triple) (a : Actor) (via : String) : Bool :=
  match a with
  | .one => matchesOpponent xs.one xs.two via || matchesOpponent xs.one xs.child via
  | .two => matchesOpponent xs.two xs.one via || matchesOpponent xs.two xs.child via
  | .child => matchesOpponent xs.child xs.one via || matchesOpponent xs.child xs.two via

-- Keep all three source indices in the expansion. Each case checks the
-- actor exclusion, both operand fields, and both other indices.
theorem opposing_slots (s : State) (xs : Triple) (a : Actor) (via : String) :
    q_opposing.body.eval
      (.cons ⟨shaped s xs, true⟩ (.cons ⟨a.id, true⟩ (.cons ⟨via, true⟩ .nil))) =
    ⟨opposingView xs a via, true⟩ := by
  cases a with
  | one =>
    change (⟨matchesOpponent xs.one xs.two via ||
      (matchesOpponent xs.one xs.child via || false), true⟩ : Eval .bool) = _
    simp only [opposingView, Bool.or_false]
  | two =>
    change (⟨matchesOpponent xs.two xs.one via ||
      (matchesOpponent xs.two xs.child via || false), true⟩ : Eval .bool) = _
    simp only [opposingView, Bool.or_false]
  | child =>
    change (⟨matchesOpponent xs.child xs.one via ||
      (matchesOpponent xs.child xs.two via || false), true⟩ : Eval .bool) = _
    simp only [opposingView, Bool.or_false]

def flockValue (xs : Triple) (a : Actor) (io : Bool) : String :=
  if io then "EIO"
  else if opposingView xs a "live" then "EWOULDBLOCK"
  else if opposingView xs a "uncertain" then "unprovedConflict" else "held"

def flockTriple (xs : Triple) (a : Actor) (value : String) : Triple :=
  if value == "held" then
    xs.put a { xs.pick a with stage := "files", hold := "live" }
  else
    xs.put a { xs.pick a with stage := "cleanup", cause := value }

def flockPost (s : State) (xs : Triple) (a : Actor) (io : Bool) : World :=
  let value := flockValue xs a io
  ⟨shaped s (flockTriple xs a value), eventOf "flock" a.id value⟩

theorem boolImp (p q : Bool) :
    (!p || q) = true ↔ (p = true → q = true) := by
  cases p <;> cases q <;> decide

private def actionEnv (pre : World) (a : Actor) (io : Bool) :
    Env ([("a", .int), ("io", .bool)] ++ globals) :=
  .cons ⟨a.id, true⟩ (.cons ⟨io, true⟩ (worldEnv pre))

private theorem select_defined {t : Ty} (test : Bool) (yes no : t.Val) :
    Eval.select ⟨test, true⟩ (⟨yes, true⟩ : Eval t) ⟨no, true⟩ =
      ⟨(if test then yes else no), true⟩ := by
  cases test <;> rfl

private def opposingEval (s : State) (a : Actor) (via : String) : Eval .bool :=
  q_opposing.body.eval (.cons ⟨s, true⟩ (.cons ⟨a.id, true⟩ (.cons ⟨via, true⟩ .nil)))

private theorem flock_value_eval (pre : World) (xs : Triple) (a : Actor) (io : Bool)
    (who : Eval .caller) :
    part_flock_value.eval (.cons who (actionEnv (withCallers pre xs) a io)) =
      ⟨flockValue xs a io, true⟩ := by
  change Eval.select ⟨io, true⟩ (⟨"EIO", true⟩ : Eval .str)
    (Eval.select (opposingEval (shaped pre.state xs) a "live") ⟨"EWOULDBLOCK", true⟩
      (Eval.select (opposingEval (shaped pre.state xs) a "uncertain")
        ⟨"unprovedConflict", true⟩ ⟨"held", true⟩)) = _
  unfold opposingEval
  rw [opposing_slots, opposing_slots]
  simp only [select_defined, flockValue]

private def validateValue (s : State) (io : Bool) : String :=
  if io then "metadataIO" else if s.leaf == "unsafe" then "unsafe" else "verified"

private theorem validate_value_eval (pre : World) (xs : Triple) (a : Actor) (io : Bool) :
    part_validate_value.eval (actionEnv (withCallers pre xs) a io) =
      ⟨validateValue pre.state io, true⟩ := by
  change Eval.select ⟨io, true⟩ (⟨"metadataIO", true⟩ : Eval .str)
    (Eval.select ⟨pre.state.leaf == "unsafe", true⟩ ⟨"unsafe", true⟩ ⟨"verified", true⟩) = _
  simp only [select_defined, validateValue]

-- The state argument is read by the call, the local binding, and the
-- assignment. Keep all definedness checks and the tails of both all blocks.
private def guardedRecord (guard : Bool) (s : Eval .state) (e : Input) (post : World) : Bool :=
  (((s.defined && true) && (s.defined && (s.defined && true))) && true) &&
    (guard && ((decide (post.state = s.value) && (decide (post.input = e) && true)) && true))

private theorem guardedRecord_iff (guard : Bool) (s : State) (e : Input) (post : World) :
    guardedRecord guard ⟨s, true⟩ e post = true ↔
      guard = true ∧ post.state = s ∧ post.input = e := by
  change (guard && ((decide (post.state = s) && (decide (post.input = e) && true)) && true)) =
    true ↔ _
  simp only [Bool.and_true, Bool.and_eq_true, decide_eq_true_eq]

private theorem flock_rest (pre post : World) (xs : Triple) (a : Actor) (io : Bool)
    (value : String) :
    let r := part_flock_rest.eval
      (.cons ⟨value, true⟩ (.cons ⟨xs.pick a, true⟩ (actionEnv (withCallers pre xs) a io)))
    (r.defined && r.value post) = true ↔
      (xs.pick a).stage = "flock" ∧
        post.state = shaped pre.state (flockTriple xs a value) ∧
        post.input = eventOf "flock" a.id value := by
  have reduced :
      (let r := part_flock_rest.eval
          (.cons ⟨value, true⟩ (.cons ⟨xs.pick a, true⟩ (actionEnv (withCallers pre xs) a io)))
       r.defined && r.value post) =
        guardedRecord ((xs.pick a).stage == "flock")
          (Eval.select ⟨value == "held", true⟩
            ⟨shaped pre.state (xs.put a { xs.pick a with stage := "files", hold := "live" }), true⟩
            ⟨shaped pre.state (xs.put a { xs.pick a with stage := "cleanup", cause := value }), true⟩)
          (eventOf "flock" a.id value) post := by
    cases a <;> rfl
  change (let r := part_flock_rest.eval
            (.cons ⟨value, true⟩ (.cons ⟨xs.pick a, true⟩ (actionEnv (withCallers pre xs) a io)))
          r.defined && r.value post) = true ↔ _
  rw [reduced, select_defined, guardedRecord_iff, beq_iff_eq]
  -- Both state branches keep the same outer record.
  by_cases h : (value == "held") = true
  · simp only [flockTriple, ite_eq_left h]
  · simp only [flockTriple, ite_eq_right h]

private theorem validate_rest (pre post : World) (xs : Triple) (a : Actor) (io : Bool)
    (value : String) :
    let r := part_validate_rest.eval (.cons ⟨value, true⟩ (actionEnv (withCallers pre xs) a io))
    (r.defined && r.value post) = true ↔
      (xs.pick a).stage = "validate" ∧
        post.state = shaped pre.state
          (xs.put a (if value == "verified" then { xs.pick a with stage := "flock", cause := "" }
            else { xs.pick a with stage := "cleanup", cause := value })) ∧
        post.input = eventOf "validate" a.id value := by
  have reduced :
      (let r := part_validate_rest.eval (.cons ⟨value, true⟩ (actionEnv (withCallers pre xs) a io))
       r.defined && r.value post) =
        guardedRecord ((xs.pick a).stage == "validate")
          (Eval.select ⟨value == "verified", true⟩
            ⟨shaped pre.state (xs.put a { xs.pick a with stage := "flock", cause := "" }), true⟩
            ⟨shaped pre.state (xs.put a { xs.pick a with stage := "cleanup", cause := value }), true⟩)
          (eventOf "validate" a.id value) post := by
    cases a <;> rfl
  change (let r := part_validate_rest.eval (.cons ⟨value, true⟩ (actionEnv (withCallers pre xs) a io))
          r.defined && r.value post) = true ↔ _
  rw [reduced, select_defined, guardedRecord_iff, beq_iff_eq]
  by_cases h : (value == "verified") = true
  · simp only [ite_eq_left h]
  · simp only [ite_eq_right h]

-- A source edge has both assignments, the original guard, and no additional
-- premise about the old event. This equivalence also witnesses enabledness.
theorem flock_edge (pre post : World) (xs : Triple) (a : Actor) (io : Bool) :
    Step q_flock (actorBool a io) (withCallers pre xs) post ↔
      (xs.pick a).stage = "flock" ∧
        post.state = (flockPost pre.state xs a io).state ∧
        post.input = (flockPost pre.state xs a io).input := by
  change (let env := actionEnv (withCallers pre xs) a io
          let who := callerValue (shaped pre.state xs) a.id
          let value := part_flock_value.eval (.cons who env)
          let r := part_flock_rest.eval (.cons value (.cons who env))
          (who.defined && (value.defined && r.defined)) && r.value post) = true ↔ _
  simp only [caller_slots, flock_value_eval]
  exact flock_rest pre post xs a io (flockValue xs a io)

theorem validate_edge (pre post : World) (xs : Triple) (a : Actor) (io : Bool) (value : String)
    (observed : value = (if io then "metadataIO" else if pre.state.leaf == "unsafe" then "unsafe" else "verified")) :
    Step q_validate (actorBool a io) (withCallers pre xs) post ↔
      (xs.pick a).stage = "validate" ∧
        post.state = shaped pre.state
          (xs.put a (if value == "verified" then { xs.pick a with stage := "flock", cause := "" }
            else { xs.pick a with stage := "cleanup", cause := value })) ∧
        post.input = eventOf "validate" a.id value := by
  change value = validateValue pre.state io at observed
  subst value
  change (let env := actionEnv (withCallers pre xs) a io
          let value := part_validate_value.eval env
          let r := part_validate_rest.eval (.cons value env)
          (value.defined && r.defined) && r.value post) = true ↔ _
  simp only [validate_value_eval]
  exact validate_rest pre post xs a io (validateValue pre.state io)

-- The per-caller conjunction, caller quantifier and outer conjunction
-- each end in true. Keep these tails at the reduction boundary.
private theorem flockClause (who left right : Caller) :
    ((((!(who.cause == "EWOULDBLOCK") ||
      (matchesOpponent who left "live" || (matchesOpponent who right "live" || false))) &&
      true) && true) && true) = true ↔
    (who.cause = "EWOULDBLOCK" →
      (matchesOpponent who left "live" || matchesOpponent who right "live") = true) := by
  have trim (p : Bool) : (p && true) = p := by cases p <;> rfl
  simp only [trim, Bool.or_false, boolImp, beq_iff_eq]

theorem flock_event_acquisition (s : State) (xs : Triple) (a : Actor) (value : String) :
    HasAcquisition ⟨shaped s xs, eventOf "flock" a.id value⟩ ↔
      ((xs.pick a).cause = "EWOULDBLOCK" → opposingView xs a "live" = true) := by
  cases a with
  | one => exact flockClause xs.one xs.two xs.child
  | two => exact flockClause xs.two xs.one xs.child
  | child => exact flockClause xs.child xs.one xs.two

theorem validate_clears_cause (pre post : World) (xs : Triple) (a : Actor)
    (safeMetadata : pre.state.leaf ≠ "unsafe")
    (edge : Step q_validate (actorBool a false) (withCallers pre xs) post) :
    callerValue post.state a.id =
      ⟨{ xs.pick a with stage := "flock", cause := "" }, true⟩ := by
  have observed : "verified" =
      (if false then "metadataIO" else if pre.state.leaf == "unsafe" then "unsafe" else "verified") := by
    have h : (pre.state.leaf == "unsafe") = false := by
      cases e : (pre.state.leaf == "unsafe")
      · rfl
      · exact False.elim (safeMetadata (beq_iff_eq.mp e))
    simp [h]
  have h := (validate_edge pre post xs a false "verified" observed).mp edge
  rw [h.2.1, caller_slots]
  cases a <;> rfl

theorem cleanup_preserves_opposing (xs : Triple) (a : Actor) (why via : String) :
    opposingView (xs.put a { xs.pick a with stage := "cleanup", cause := why }) a via =
      opposingView xs a via := by
  cases a <;> rfl

theorem flock_held_cause (xs : Triple) (a : Actor)
    (empty : (xs.pick a).cause = "") :
    ((flockTriple xs a "held").pick a).cause = "" := by
  cases a <;> exact empty

theorem flock_held_or_conflict (xs : Triple) (a : Actor) (io : Bool)
    (empty : (xs.pick a).cause = "") :
    (((flockTriple xs a (flockValue xs a io)).pick a).cause = "EWOULDBLOCK" →
      opposingView (flockTriple xs a (flockValue xs a io)) a "live" = true) ∧
    (flockValue xs a io = "held" →
      ((flockTriple xs a "held").pick a).stage = "files" ∧
        ((flockTriple xs a "held").pick a).hold = "live" ∧
        ((flockTriple xs a "held").pick a).cause = "") := by
  cases io
  · cases live : opposingView xs a "live"
    · cases uncertain : opposingView xs a "uncertain" <;>
        cases a <;> simp_all [flockValue, flockTriple, Triple.put, Triple.pick]
    · simp [flockValue, live, flockTriple, cleanup_preserves_opposing]
  · cases a <;> simp_all [flockValue, flockTriple, Triple.put, Triple.pick]

theorem flock_acquisition (pre post : World) (xs : Triple) (a : Actor) (io : Bool)
    (empty : (xs.pick a).cause = "")
    (edge : Step q_flock (actorBool a io) (withCallers pre xs) post) :
    HasAcquisition post := by
  have h := ((flock_edge pre post xs a io).mp edge).2
  cases post with
  | mk s e =>
    change s = (flockPost pre.state xs a io).state ∧
      e = (flockPost pre.state xs a io).input at h
    obtain ⟨hs, he⟩ := h
    subst s
    subst e
    exact (flock_event_acquisition pre.state (flockTriple xs a (flockValue xs a io))
      a (flockValue xs a io)).mpr (flock_held_or_conflict xs a io empty).1

theorem flock_event_conflict (xs : Triple) (a : Actor) (io : Bool) :
    flockValue xs a io = "EWOULDBLOCK" ↔ io = false ∧ opposingView xs a "live" = true := by
  cases io
  · cases hl : opposingView xs a "live" <;>
      cases hu : opposingView xs a "uncertain" <;> simp [flockValue, *]
  · simp [flockValue]

theorem initial_acquisition (pre : World) :
    Step q_init .nil pre
      ⟨(q_initial.body.eval .nil).value, eventOf "init" 0 ""⟩ ∧
    HasAcquisition ⟨(q_initial.body.eval .nil).value, eventOf "init" 0 ""⟩ := by
  constructor
  · rfl
  · decide

end XAcquisition

namespace XAcquisition
namespace Examples

-- Concrete worlds are explicit witnesses. The assertions below independently
-- check each world against the actual typed action, with both primed variables.
def idleCaller : Caller := ⟨"idle", 0, 0, "none", "", ⟨"Unknown", 0, false, false⟩, false⟩

def initialWorld : World :=
  ⟨⟨[idleCaller, idleCaller, idleCaller], "unconfigured", 0, 0,
    ["missing", "missing", "missing", "missing"], 0, 0, 0, "", "", false, false⟩,
    eventOf "init" 0 ""⟩

def configure (w : World) (leaf : String) : World :=
  ⟨{ w.state with leaf := leaf }, eventOf "fixture" 0 leaf⟩

def changeCaller (w : World) (a : Actor) (f : Caller → Caller) (event : Input) : World :=
  let index := (a.id - 1).toNat
  let caller := f (getAt idleCaller w.state.callers index)
  ⟨{ w.state with callers := putAt caller w.state.callers index }, event⟩

def entered (w : World) (a : Actor) : World :=
  changeCaller w a (fun x => { x with stage := "applyPreview" })
    { eventOf "enter" a.id "apply" with wall := 299, tick := 299 }

def previewed (w : World) (a : Actor) : World :=
  changeCaller w a (fun x => { x with stage := "readApply" })
    { eventOf "preview" a.id "apply" with ok := true }

def missing (w : World) (a : Actor) : World :=
  changeCaller w a (fun x => { x with stage := "directory" }) (eventOf "readApply" a.id "missing" 0)

def directoryPinned (w : World) (a : Actor) : World :=
  changeCaller w a (fun x => { x with stage := "exclusive", dir := 1 })
    (eventOf "directory" a.id "pinned")

def created (w : World) (a : Actor) : World :=
  let next := { w with state := { w.state with leaf := "safe", creator := a.id } }
  changeCaller next a (fun x => { x with stage := "validate", fd := 1 })
    (eventOf "exclusive" a.id "created")

def existsAlready (w : World) (a : Actor) : World :=
  changeCaller w a (fun x => { x with stage := "lookup" }) (eventOf "exclusive" a.id "EEXIST")

def opened (w : World) (a : Actor) : World :=
  changeCaller w a (fun x => { x with stage := "validate", fd := 1 }) (eventOf "lookup" a.id "opened")

def validated (w : World) (a : Actor) : World :=
  changeCaller w a (fun x => { x with stage := "flock", cause := "" })
    (eventOf "validate" a.id "verified")

def locked (w : World) (a : Actor) : World :=
  changeCaller w a (fun x => { x with stage := "files", hold := "live" })
    (eventOf "flock" a.id "held")

def rejected (w : World) (a : Actor) (cause : String) : World :=
  changeCaller w a (fun x => { x with stage := "cleanup", cause := cause })
    (eventOf "flock" a.id cause)

def closedBusy (w : World) (a : Actor) (oldCause : String) (ok : Bool) : World :=
  let finish (x : Caller) :=
    { x with
      stage := "done"
      cause := "Busy"
      dir := 0
      fd := 0
      hold := "none"
      result := idleCaller.result }
  changeCaller w a finish { eventOf "closeRejected" a.id oldCause with ok := ok }

abbrev start := configure initialWorld "absent"
abbrev oneEntry := entered start .one
abbrev onePreview := previewed oneEntry .one
abbrev oneMissing := missing onePreview .one
abbrev oneDirectory := directoryPinned oneMissing .one
abbrev oneCreate := created oneDirectory .one
abbrev oneValidate := validated oneCreate .one
abbrev oneHeld := locked oneValidate .one
abbrev twoEntry := entered oneHeld .two
abbrev twoPreview := previewed twoEntry .two
abbrev twoMissing := missing twoPreview .two
abbrev twoDirectory := directoryPinned twoMissing .two
abbrev twoExists := existsAlready twoDirectory .two
abbrev twoOpen := opened twoExists .two
abbrev twoValidate := validated twoOpen .two
abbrev twoConflict := rejected twoValidate .two "EWOULDBLOCK"

def enterArgs (a : Actor) : Args [] [("a", .int), ("kind", .str)] :=
  .cons (argInt a.id) (.cons (Expr.str "apply") .nil)

def previewArgs (a : Actor) :
    Args [] [("a", .int), ("kind", .str), ("admitted", .bool)] :=
  .cons (argInt a.id) (.cons (Expr.str "apply") (.cons (Expr.bool true) .nil))

def readArgs (a : Actor) : Args [] [("a", .int), ("site", .str), ("probe", .str)] :=
  .cons (argInt a.id) (.cons (Expr.str "readApply") (.cons (Expr.str "ok") .nil))

def directoryArgs (a : Actor) : Args [] [("a", .int), ("trusted", .bool)] :=
  .cons (argInt a.id) (.cons (Expr.bool true) .nil)

inductive Prefix : World → Prop where
  | init : Step q_init .nil initialWorld initialWorld → Prefix initialWorld
  | extend {params : Ctx} {d : Decl .action params .action} {pre post : World}
      (args : Args [] params) : Prefix pre → Step d args pre post → Prefix post

theorem initialized : Prefix initialWorld := .init (by decide)

-- The fixture copies its local `leaf` into the event callee's `value` slot.
-- Its edge checks the original guard as well as both complete assignments.
theorem fixture_enabled :
    Step q_fixture (.cons (Expr.str "absent") .nil) initialWorld start := by decide

theorem fixture_wrong_event_rejected :
    ¬ Step q_fixture (.cons (Expr.str "absent") .nil) initialWorld
      { start with input := eventOf "fixture" 0 "safe" } := by decide

theorem fixture_wrong_state_rejected :
    ¬ Step q_fixture (.cons (Expr.str "absent") .nil) initialWorld
      { start with state := initialWorld.state } := by decide

theorem configured : Prefix start :=
  .extend (d := q_fixture) (.cons (Expr.str "absent") .nil) initialized fixture_enabled
theorem one_entered : Prefix oneEntry :=
  .extend (d := q_enter) (enterArgs .one) configured rfl
theorem one_previewed : Prefix onePreview :=
  .extend (d := q_preview) (previewArgs .one) one_entered rfl
theorem one_read_missing : Prefix oneMissing :=
  .extend (d := q_read) (readArgs .one) one_previewed rfl
theorem one_directory_pinned : Prefix oneDirectory :=
  .extend (d := q_directory) (directoryArgs .one) one_read_missing rfl
theorem one_created : Prefix oneCreate :=
  .extend (d := q_exclusive) (actorStr .one "created") one_directory_pinned rfl
theorem one_validated : Prefix oneValidate :=
  .extend (d := q_validate) (actorBool .one false) one_created rfl
theorem one_held_enabled : Step q_flock (actorBool .one false) oneValidate oneHeld := rfl
theorem one_held : Prefix oneHeld :=
  .extend (d := q_flock) (actorBool .one false) one_validated one_held_enabled
theorem two_entered : Prefix twoEntry :=
  .extend (d := q_enter) (enterArgs .two) one_held rfl
theorem two_previewed : Prefix twoPreview :=
  .extend (d := q_preview) (previewArgs .two) two_entered rfl
theorem two_read_missing : Prefix twoMissing :=
  .extend (d := q_read) (readArgs .two) two_previewed rfl
theorem two_directory_pinned : Prefix twoDirectory :=
  .extend (d := q_directory) (directoryArgs .two) two_read_missing rfl
theorem two_exists : Prefix twoExists :=
  .extend (d := q_exclusive) (actorStr .two "EEXIST") two_directory_pinned rfl
theorem two_opened : Prefix twoOpen :=
  .extend (d := q_lookup) (actorBool .two false) two_exists rfl
theorem two_validated : Prefix twoValidate :=
  .extend (d := q_validate) (actorBool .two false) two_opened rfl
theorem two_conflict_enabled : Step q_flock (actorBool .two false) twoValidate twoConflict := rfl
theorem two_conflicted : Prefix twoConflict :=
  .extend (d := q_flock) (actorBool .two false) two_validated two_conflict_enabled

theorem held_satisfies_acquisition : HasAcquisition oneHeld := rfl
theorem conflict_satisfies_acquisition : HasAcquisition twoConflict := rfl
theorem normal_close_enabled :
    Step q_closeRejected (closeArgs .two true false) twoConflict
      (closedBusy twoConflict .two "EWOULDBLOCK" true) := rfl
theorem normal_close_satisfies_acquisition :
    HasAcquisition (closedBusy twoConflict .two "EWOULDBLOCK" true) := rfl

-- Additional enabled local examples in the opposite orientation and with the
-- child as the actor. Prefix proofs in this increment cover the ordinary
-- acquisition paths above. The nested scheduling prefix belongs to step 2.
def ready : Caller := { idleCaller with stage := "flock", dir := 1, fd := 1 }
def parent : Caller := { ready with stage := "beforeConsume", hold := "live" }
def localReady (xs : Triple) : World := withCallers (configure initialWorld "safe") xs
def twoReady := localReady ⟨idleCaller, ready, idleCaller⟩
def oneContended := localReady ⟨ready, parent, idleCaller⟩
def childContended :=
  let w := localReady ⟨parent, idleCaller, ready⟩
  { w with state := { w.state with nestedParent := 1 } }
def uncertainContended :=
  localReady ⟨{ parent with stage := "done", hold := "uncertain", cause := "releaseIO" },
    ready, idleCaller⟩

def unsafeMetadata :=
  let w := localReady ⟨{ ready with stage := "validate" }, idleCaller, idleCaller⟩
  { w with state := { w.state with leaf := "unsafe" } }

def metadataRejected :=
  changeCaller unsafeMetadata .one (fun x => { x with stage := "cleanup", cause := "metadataIO" })
    (eventOf "validate" 1 "metadataIO")

theorem metadata_io_wins :
    Step q_validate (actorBool .one true) unsafeMetadata metadataRejected := rfl

theorem metadata_wrong_event_rejected :
    ¬ Step q_validate (actorBool .one true) unsafeMetadata
      { metadataRejected with input := eventOf "validate" 1 "unsafe" } := by decide

theorem two_held_enabled : Step q_flock (actorBool .two false) twoReady (locked twoReady .two) := rfl
theorem one_conflict_enabled :
    Step q_flock (actorBool .one false) oneContended
      (rejected oneContended .one "EWOULDBLOCK") := rfl
theorem child_conflict_enabled :
    Step q_flock (actorBool .child false) childContended
      (rejected childContended .child "EWOULDBLOCK") := rfl
theorem uncertain_conflict_enabled :
    Step q_flock (actorBool .two false) uncertainContended
      (rejected uncertainContended .two "unprovedConflict") := rfl

-- The following controls use the original predicate on each exceptional
-- transition. Their predecessor proofs use only the ordinary fragment.
theorem stepArbitraryFallback_prefix : Prefix oneDirectory := one_directory_pinned

def fallbackPost : World :=
  changeCaller oneDirectory .one (fun x => { x with stage := "lookup" })
    (eventOf "exclusive" 1 "ENOENT")

theorem stepArbitraryFallback_edge :
    Step q_exclusive (.cons (argInt 1) (.cons (Expr.str "ENOENT") (.cons (Expr.bool true) .nil)))
      oneDirectory fallbackPost := rfl
theorem stepArbitraryFallback_rejected : ¬ HasAcquisition fallbackPost := by decide

abbrev ioRejected := rejected oneValidate .one "EIO"

theorem stepIOAsBusy_prefix : Prefix ioRejected :=
  .extend (d := q_flock) (actorBool .one true) one_validated rfl
theorem stepIOAsBusy_edge :
    Step q_closeRejected (closeArgs .one true true) ioRejected
      (closedBusy ioRejected .one "EIO" true) := rfl
theorem stepIOAsBusy_rejected :
    ¬ HasAcquisition (closedBusy ioRejected .one "EIO" true) := by decide

theorem stepBusyCloseIO_prefix : Prefix twoConflict := two_conflicted
theorem stepBusyCloseIO_guard : (callerValue twoConflict.state 2).value.cause = "EWOULDBLOCK" := rfl
theorem stepBusyCloseIO_edge :
    Step q_closeRejected (closeArgs .two false true) twoConflict
      (closedBusy twoConflict .two "EWOULDBLOCK" false) := rfl
theorem stepBusyCloseIO_rejected :
    ¬ HasAcquisition (closedBusy twoConflict .two "EWOULDBLOCK" false) := by decide

-- Review sensitivity control. This is an enabled local predecessor with the
-- empty-cause premise removed. It is not asserted to be reachable.
def staleCause := localReady ⟨{ ready with cause := "EWOULDBLOCK" },
  idleCaller, idleCaller⟩
theorem stale_cause_edge :
    Step q_flock (actorBool .one false) staleCause (locked staleCause .one) := rfl
theorem stale_cause_rejected : ¬ HasAcquisition (locked staleCause .one) := by decide

end Examples

#print axioms caller_slots
#print axioms update_slots
#print axioms advance_clears_cause
#print axioms cleanup_frame
#print axioms opposing_slots
#print axioms flock_edge
#print axioms validate_edge
#print axioms validate_clears_cause
#print axioms flock_acquisition
#print axioms flock_event_conflict
#print axioms initial_acquisition
#print axioms Examples.fixture_enabled
#print axioms Examples.fixture_wrong_event_rejected
#print axioms Examples.fixture_wrong_state_rejected
#print axioms Examples.metadata_io_wins
#print axioms Examples.metadata_wrong_event_rejected
#print axioms Examples.one_held_enabled
#print axioms Examples.two_conflict_enabled
#print axioms Examples.one_conflict_enabled
#print axioms Examples.two_held_enabled
#print axioms Examples.child_conflict_enabled
#print axioms Examples.uncertain_conflict_enabled
#print axioms Examples.stepArbitraryFallback_prefix
#print axioms Examples.stepArbitraryFallback_edge
#print axioms Examples.stepArbitraryFallback_rejected
#print axioms Examples.stepIOAsBusy_prefix
#print axioms Examples.stepIOAsBusy_edge
#print axioms Examples.stepIOAsBusy_rejected
#print axioms Examples.stepBusyCloseIO_prefix
#print axioms Examples.stepBusyCloseIO_edge
#print axioms Examples.stepBusyCloseIO_rejected
#print axioms Examples.stale_cause_edge
#print axioms Examples.stale_cause_rejected

end XAcquisition

