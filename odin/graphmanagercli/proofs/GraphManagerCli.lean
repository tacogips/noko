-- The dispatch decision of the historical manager commands
-- (docs/migration/noko-cli-graphql-session-manager-client.md).
--
-- Scope: `decide` of odin/graphmanagercli over every typed request and the
-- consumed flag. Parsing, store resolution, borrowed evidence and the journal
-- are native test obligations and are not modelled. No `sorry`, no admits, no
-- added axioms.

namespace GraphManagerCli

inductive Action where
  | session
  | send
  | replay
  | retry
  deriving DecidableEq

structure Request where
  valid : Bool
  asked : Action
  issued : Action
  bound : Bool
  runId : Nat
  fence : Nat
  confirmedRun : Nat
  confirmedFence : Nat

inductive Verdict where
  | dispatch
  | spent
  | invalid
  | unbound
  | wrongExecution
  | staleFence
  deriving DecidableEq

def writes : Action → Bool
  | .session => false
  | _ => true

def verdict (used : Bool) (r : Request) : Verdict :=
  if used = true then .spent
  else if r.valid = false ∨ r.asked ≠ r.issued then .invalid
  else if r.bound = false then .unbound
  else if writes r.issued = true ∧ (r.confirmedRun = 0 ∨ r.runId ≠ r.confirmedRun) then .wrongExecution
  else if writes r.issued = true ∧ (r.confirmedFence = 0 ∨ r.fence ≠ r.confirmedFence) then .staleFence
  else .dispatch

theorem dispatch_sound (used : Bool) (r : Request) (h : verdict used r = .dispatch) :
    used = false ∧ r.valid = true ∧ r.asked = r.issued ∧ r.bound = true ∧
    (writes r.issued = true →
      r.confirmedRun ≠ 0 ∧ r.runId = r.confirmedRun ∧ r.confirmedFence ≠ 0 ∧ r.fence = r.confirmedFence) := by
  unfold verdict at h
  split at h
  · cases h
  split at h
  · cases h
  split at h
  · cases h
  split at h
  · cases h
  split at h
  · cases h
  rename_i h1 h2 h3 h4 h5
  refine ⟨?_, ?_, ?_, ?_, ?_⟩
  · cases used
    · rfl
    · exact absurd rfl h1
  · cases hv : r.valid
    · exact absurd (Or.inl hv) h2
    · rfl
  · exact Decidable.byContradiction (fun ne => h2 (Or.inr ne))
  · cases hb : r.bound
    · exact absurd hb h3
    · rfl
  · intro w
    refine ⟨fun z => h4 ⟨w, Or.inl z⟩, ?_, fun z => h5 ⟨w, Or.inl z⟩, ?_⟩
    · exact Decidable.byContradiction (fun ne => h4 ⟨w, Or.inr ne⟩)
    · exact Decidable.byContradiction (fun ne => h5 ⟨w, Or.inr ne⟩)

/-- Owner calls issued by one invocation over any sequence of attempts. -/
def dispatches (used : Bool) : List Request → Nat
  | [] => 0
  | r :: rest =>
    match verdict used r with
    | .dispatch => 1 + dispatches true rest
    | _ => dispatches used rest

theorem spent_never_dispatches (r : Request) : verdict true r = .spent := by
  rfl

theorem spent_dispatches_nothing : ∀ rs : List Request, dispatches true rs = 0
  | [] => rfl
  | _ :: rest => spent_dispatches_nothing rest

theorem at_most_one : ∀ (used : Bool) (rs : List Request), dispatches used rs ≤ 1
  | _, [] => Nat.zero_le 1
  | used, r :: rest => by
    unfold dispatches
    split
    · have h := spent_dispatches_nothing rest
      omega
    · exact at_most_one used rest

end GraphManagerCli

#print axioms GraphManagerCli.dispatch_sound
#print axioms GraphManagerCli.spent_never_dispatches
#print axioms GraphManagerCli.spent_dispatches_nothing
#print axioms GraphManagerCli.at_most_one
