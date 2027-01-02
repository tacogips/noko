-- Formal contract for `odin/runhost/profile_history_read.odin`.
-- See docs/migration/noko-read-terminal-legacy-profile.md.
-- The evidence predicates are inputs. Native tests establish them on real IO.

namespace ProfileHistory

inductive Op where
  | run
  | status
  | cancel
  | resume
  | modelInspect
  | modelSet
  | continue_
  deriving DecidableEq, Repr

inductive Kind where
  | invalid
  | ordinary
  | model
  | profile
  | monitored
  deriving DecidableEq, Repr

inductive Version where
  | invalid
  | legacy
  | plan1
  deriving DecidableEq, Repr

inductive Catalog where
  | invalid
  | current
  | historical
  deriving DecidableEq, Repr

inductive Decision where
  | ordinary
  | refused
  | finalView
  deriving DecidableEq, Repr

structure Facts where
  cli : Bool
  guarded : Bool
  op : Op
  kind : Kind
  version : Version
  catalog : Catalog
  integrity : Bool
  terminal : Bool
  receipt : Bool

def caller (cli guarded : Bool) (op : Op) : Bool :=
  cli && !guarded && (op == Op.status || op == Op.resume)

def binding (kind : Kind) (version : Version) : Bool :=
  kind == Kind.profile && version == Version.legacy

def eligible (f : Facts) : Bool :=
  caller f.cli f.guarded f.op && binding f.kind f.version

def evidence (f : Facts) : Bool :=
  f.integrity && f.terminal && f.receipt

def decide_ (f : Facts) : Decision :=
  match f.catalog with
  | Catalog.historical =>
    if eligible f && evidence f then Decision.finalView else Decision.refused
  | _ => Decision.ordinary

theorem view_iff (f : Facts) :
    decide_ f = Decision.finalView ↔
      f.catalog = Catalog.historical ∧ eligible f = true ∧ evidence f = true := by
  unfold decide_
  cases hc : f.catalog <;> cases he : eligible f <;> cases hv : evidence f <;> simp

-- Effects of one decision. `prior` is what the strict ordinary path would do.
structure Effects where
  launches : Bool
  mutates : Bool
  deriving DecidableEq, Repr

def effects (prior : Effects) (d : Decision) : Effects :=
  match d with
  | Decision.ordinary => prior
  | Decision.refused => ⟨false, false⟩
  | Decision.finalView => ⟨false, false⟩

theorem historical_never_acts (f : Facts) (prior : Effects)
    (h : f.catalog = Catalog.historical) :
    effects prior (decide_ f) = ⟨false, false⟩ := by
  unfold decide_
  rw [h]
  cases he : eligible f <;> cases hv : evidence f <;> simp [effects]

theorem outside_exception_unchanged (f : Facts) (prior : Effects)
    (h : f.catalog ≠ Catalog.historical) :
    effects prior (decide_ f) = prior := by
  unfold decide_
  cases hc : f.catalog
  · simp [effects]
  · simp [effects]
  · exact absurd hc h

-- Reachable witnesses: a historical view and an ordinary current launch.
def seen : Facts :=
  ⟨true, false, Op.status, Kind.profile, Version.legacy, Catalog.historical, true, true, true⟩

example : decide_ seen = Decision.finalView := by decide
example : decide_ { seen with op := Op.resume } = Decision.finalView := by decide
example : decide_ { seen with op := Op.cancel } = Decision.refused := by decide
example : decide_ { seen with version := Version.plan1 } = Decision.refused := by decide
example : decide_ { seen with terminal := false } = Decision.refused := by decide
example : decide_ { seen with receipt := false } = Decision.refused := by decide
example : effects ⟨true, true⟩ (decide_ { seen with catalog := Catalog.current }) = ⟨true, true⟩ := by
  decide

end ProfileHistory
