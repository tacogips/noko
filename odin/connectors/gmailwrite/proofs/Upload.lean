-- The decisions of one resumable upload, odin/connectors/gmailwrite/upload.odin
-- (docs/migration/noko-gmail-write.md, sections 6.5 and 10).
--
-- Scope: `upload_next` only. The theorems say that a doubt about delivery is
-- never forgotten, that "refused" is only reported when nothing can have been
-- sent, that the offset only grows and stays inside the message, and that the
-- number of requests is bounded. `main` prints the table that
-- tests/gmail_write/vectors prints from the Odin code; the gate compares the
-- two byte for byte. Nothing here speaks for sockets, TLS, HTTP or Gmail.

namespace GmailUpload

structure State where
  total : Nat
  offset : Nat
  requests : Nat
  asking : Bool
  unsure : Bool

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

def stop (s : State) : Step := if s.unsure then .unknown else .refused

def next (s : State) : Event → State × Step
  | .done => (s, .accepted)
  | .refused => (s, stop s)
  | .incomplete held =>
    if held < s.offset ∨ s.total ≤ held then (s, .unknown)
    else if s.requests < maxRequests then
      ({ s with offset := held, asking := false, requests := s.requests + 1 }, .send)
    else ({ s with offset := held, asking := false }, stop s)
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
      · rw [if_pos hc]
        simp only [List.mem_cons, not_or]
        exact ⟨not_lost hn, hm⟩
    · rename_i hc
      obtain ⟨hs, hn⟩ := refused_is_certain s e h
      refine ⟨hs, ?_⟩
      rw [if_neg hc]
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

def rows : List String :=
  [0, 1, 2].flatMap fun offset =>
  [false, true].flatMap fun asking =>
  [false, true].flatMap fun unsure =>
  [1, 15, 16].flatMap fun requests =>
  events.map fun (name, held, e) =>
    let s : State := { total := 3, offset, requests, asking, unsure }
    let (t, step) := next s e
    s!"{offset} {bit asking} {bit unsure} {requests} {name} {held} -> {t.offset} {bit t.asking} {bit t.unsure} {t.requests} {stepName step}"

end GmailUpload

def main : IO Unit := do
  for line in GmailUpload.rows do
    IO.println line
