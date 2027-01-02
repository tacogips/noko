-- The decisions of one resumable upload, odin/connectors/gmailwrite/upload.odin
-- (docs/migration/noko-gmail-write.md, sections 6.5 and 10).
--
-- Scope: `upload_next` and `budget_admit`. The theorems say that a doubt about
-- delivery is never forgotten, that "refused" is only reported when nothing can
-- have been sent, that the offset only grows and stays inside the message, that
-- the steps and the answers without progress are bounded, and that an admitted
-- dispatch stays within 16 requests and three copies of the message. That every
-- dispatch asks for admission is in the code, not proved here. `main` prints the
-- table that
-- tests/gmail_write/vectors prints from the Odin code; the gate compares the
-- two byte for byte. Nothing here speaks for sockets, TLS, HTTP or Gmail.

namespace GmailUpload

structure State where
  total : Nat
  offset : Nat
  requests : Nat
  asking : Bool
  unsure : Bool
  stalls : Nat := 0

inductive Event where
  | done
  | incomplete (held : Nat)
  | refused
  | lost
  | unsent

inductive Step where
  | send | ask | accepted | refused | unknown
  deriving DecidableEq

def maxRequests : Nat := 16
def maxStalls : Nat := 3
def maxCopies : Nat := 3
/-- The longest message whose copies fit a signed 64-bit integer. -/
def maxTotal : Nat := 3074457345618258602

def stallsAfter (s : State) (held : Nat) : Nat := if held = s.offset then s.stalls + 1 else 0

def stop (s : State) : Step := if s.unsure then .unknown else .refused

def next (s : State) : Event → State × Step
  | .done => (s, .accepted)
  | .refused => (s, stop s)
  | .incomplete held =>
    if held < s.offset ∨ s.total ≤ held then (s, .unknown)
    else if s.requests < maxRequests ∧ stallsAfter s held < maxStalls then
      ({ s with offset := held, asking := false, stalls := stallsAfter s held, requests := s.requests + 1 }, .send)
    else ({ s with offset := held, asking := false, stalls := stallsAfter s held }, stop s)
  | .lost =>
    if s.requests < maxRequests then
      ({ s with asking := true, unsure := true, requests := s.requests + 1 }, .ask)
    else ({ s with asking := true, unsure := true }, .unknown)
  | .unsent =>
    if s.requests < maxRequests then
      ({ s with requests := s.requests + 1 }, if s.asking then .ask else .send)
    else (s, stop s)

theorem unsure_latched (s : State) (e : Event) (h : s.unsure = true) :
    (next s e).1.unsure = true := by
  cases e <;> simp only [next] <;> (repeat' split) <;> simp [h]

theorem lost_is_unsure (s : State) : (next s .lost).1.unsure = true := by
  simp only [next]
  split <;> rfl

theorem refused_is_certain (s : State) (e : Event) (h : (next s e).2 = .refused) :
    s.unsure = false ∧ (next s e).1.unsure = false := by
  have hu : s.unsure = false := by
    cases hb : s.unsure
    · rfl
    · exfalso
      cases e <;> simp only [next, stop, hb] at h <;> (repeat' split at h) <;> (try simp_all)
  refine ⟨hu, ?_⟩
  cases e <;> simp only [next, stop, hu] at h ⊢ <;> (repeat' split at h) <;> (repeat' split) <;>
    (try simp_all) <;> (try omega)

theorem total_fixed (s : State) (e : Event) : (next s e).1.total = s.total := by
  cases e <;> simp only [next] <;> (repeat' split) <;> rfl

theorem offset_grows (s : State) (e : Event) : s.offset ≤ (next s e).1.offset := by
  cases e <;> simp only [next] <;> (repeat' split) <;> (try simp) <;> (try omega)

theorem offset_inside (s : State) (e : Event) (h : s.offset < s.total) :
    (next s e).1.offset < s.total := by
  cases e <;> simp only [next] <;> (repeat' split) <;> (try simp) <;> (try omega)

theorem requests_bounded (s : State) (e : Event)
    (h : (next s e).2 = .send ∨ (next s e).2 = .ask) :
    (next s e).1.requests = s.requests + 1 ∧ (next s e).1.requests ≤ 16 := by
  cases e <;> simp only [next, stop] at h ⊢ <;> (repeat' split at h) <;> (repeat' split) <;>
    (try simp_all [maxRequests]) <;> (try omega)

theorem stalls_bounded (s : State) (e : Event) (h : s.stalls < maxStalls)
    (hc : (next s e).2 = .send ∨ (next s e).2 = .ask) : (next s e).1.stalls < maxStalls := by
  cases e <;> simp only [next, stop] at hc ⊢ <;> (repeat' split at hc) <;> (repeat' split) <;>
    (try simp_all) <;> (try omega)

structure Budget where
  requests : Nat
  bytes : Nat
  total : Nat

def admitDispatch (b : Budget) (piece : Nat) : Option Budget :=
  if b.requests < maxRequests ∧ b.total ≤ maxTotal ∧ b.bytes + piece ≤ maxCopies * b.total then
    some { b with requests := b.requests + 1, bytes := b.bytes + piece }
  else none

theorem admit_bounded (b c : Budget) (piece : Nat) (h : admitDispatch b piece = some c) :
    c.requests = b.requests + 1 ∧ c.requests ≤ 16 ∧ c.bytes = b.bytes + piece ∧
      c.bytes ≤ 3 * c.total ∧ c.total = b.total := by
  unfold admitDispatch at h
  split at h
  · rename_i hc
    cases h
    simp only [maxRequests, maxCopies] at hc
    obtain ⟨hr, _, hb⟩ := hc
    exact ⟨rfl, Nat.succ_le_of_lt hr, rfl, hb, rfl⟩
  · cases h

/-- The last step of a whole upload: the events are taken while it goes on. -/
def run (s : State) : List Event → Step
  | [] => .send
  | e :: es =>
    if (next s e).2 = .send ∨ (next s e).2 = .ask then run (next s e).1 es else (next s e).2

/-- The events that such a run takes. -/
def used (s : State) : List Event → List Event
  | [] => []
  | e :: es =>
    if (next s e).2 = .send ∨ (next s e).2 = .ask then e :: used (next s e).1 es else [e]

theorem run_refused_certain (es : List Event) :
    ∀ s : State, run s es = .refused → s.unsure = false ∧ Event.lost ∉ used s es := by
  induction es with
  | nil =>
    intro s h
    simp [run] at h
  | cons e es ih =>
    intro s h
    have not_lost : (next s e).1.unsure = false → Event.lost ≠ e := by
      intro hf he
      rw [← he, lost_is_unsure] at hf
      exact Bool.noConfusion hf
    simp only [run] at h
    simp only [used]
    split at h
    · rename_i hc
      obtain ⟨hn, hm⟩ := ih (next s e).1 h
      refine ⟨?_, ?_⟩
      · cases hb : s.unsure
        · rfl
        · rw [unsure_latched s e hb] at hn
          exact Bool.noConfusion hn
      · rw [ite_eq_left hc]
        simp only [List.mem_cons, not_or]
        exact ⟨not_lost hn, hm⟩
    · rename_i hc
      obtain ⟨hs, hn⟩ := refused_is_certain s e h
      refine ⟨hs, ?_⟩
      rw [ite_eq_right hc]
      simp only [List.mem_singleton]
      exact not_lost hn

def bit (b : Bool) : Nat := if b then 1 else 0

def stepName : Step → String
  | .send => "send"
  | .ask => "ask"
  | .accepted => "accepted"
  | .refused => "refused"
  | .unknown => "unknown"

/-- Name, the printed count and the event. -/
def events : List (String × Nat × Event) :=
  [("done", 0, .done), ("incomplete", 0, .incomplete 0), ("incomplete", 1, .incomplete 1),
   ("incomplete", 2, .incomplete 2), ("incomplete", 3, .incomplete 3), ("incomplete", 4, .incomplete 4),
   ("refused", 0, .refused), ("lost", 0, .lost), ("unsent", 0, .unsent)]

def stepRows : List String :=
  [0, 1, 2].flatMap fun offset =>
  [false, true].flatMap fun asking =>
  [false, true].flatMap fun unsure =>
  [1, 15, 16].flatMap fun requests =>
  events.map fun (name, held, e) =>
    let s : State := { total := 3, offset, requests, asking, unsure }
    let (t, step) := next s e
    s!"{offset} {bit asking} {bit unsure} {requests} {name} {held} -> {t.offset} {bit t.asking} {bit t.unsure} {t.requests} {stepName step}"

def stallRows : List String :=
  [1, 2].flatMap fun stalls =>
  [0, 1].flatMap fun offset =>
  [false, true].flatMap fun unsure =>
  [offset, offset + 1].map fun held =>
    let s : State := { total := 3, offset, requests := 1, asking := false, unsure, stalls }
    let (t, step) := next s (.incomplete held)
    s!"stall {offset} {bit unsure} {stalls} {held} -> {t.offset} {t.stalls} {t.requests} {stepName step}"

def admitRows : List String :=
  [(0, 0, 3, 0), (15, 0, 3, 3), (16, 0, 3, 0), (0, 6, 3, 3), (0, 7, 3, 3), (0, 9, 3, 0), (0, 9, 3, 1), (1, 0, 0, 0),
   (0, 0, maxTotal, 1), (0, 0, maxTotal + 1, 0), (0, 3 * maxTotal, maxTotal, 1), (0, 3 * maxTotal, maxTotal, 0)].map
    fun (requests, bytes, total, piece) =>
      let head := s!"budget {requests} {bytes} {total} {piece} -> "
      match admitDispatch { requests, bytes, total } piece with
      | some b => head ++ s!"{b.requests} {b.bytes}"
      | none => head ++ "no"

def rows : List String := stepRows ++ stallRows ++ admitRows

end GmailUpload

def main : IO Unit := do
  for line in GmailUpload.rows do
    IO.println line
