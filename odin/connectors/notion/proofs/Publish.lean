-- The arithmetic of cutting one block list into append requests
-- (docs/migration/noko-notion-write.md, sections 6 and 8): `append_fits` and
-- `take` of odin/connectors/notion/blocks.odin.
--
-- Scope: the greedy split by block count, nested count and bytes keeps every
-- block in order and every part within the limits. It does not speak for the
-- tree walk, the JSON text or the network. `main` prints the decision table
-- that tests/notion_write/vectors prints from the Odin code; the gate compares
-- the two byte for byte. Only Lean's standard axioms are used.

namespace NotionPublish

structure B where
  nested : Nat
  bytes : Nat

def fits (count nested bytes n b : Nat) : Bool :=
  decide (count < 100) && decide (nested + n ≤ 900) &&
    decide (bytes + (if count > 0 then 1 else 0) + b ≤ 399488)

theorem fits_iff (count nested bytes n b : Nat) :
    fits count nested bytes n b = true ↔
      count < 100 ∧ nested + n ≤ 900 ∧ bytes + (if count > 0 then 1 else 0) + b ≤ 399488 := by
  simp [fits, and_assoc]

def sumNested : List B → Nat
  | [] => 0
  | b :: rest => b.nested + sumNested rest

def sumBytes : List B → Nat
  | [] => 0
  | b :: rest => b.bytes + sumBytes rest

theorem sumNested_append (a b : List B) : sumNested (a ++ b) = sumNested a + sumNested b := by
  induction a with
  | nil => simp [sumNested]
  | cons x rest ih => simp [sumNested, ih, Nat.add_assoc]

theorem sumBytes_append (a b : List B) : sumBytes (a ++ b) = sumBytes a + sumBytes b := by
  induction a with
  | nil => simp [sumBytes]
  | cons x rest ih => simp [sumBytes, ih, Nat.add_assoc]

/-- The size of the block array of one request, brackets and commas included. -/
def bytesOf (current : List B) : Nat := 2 + sumBytes current + (current.length - 1)

def valid (c : List B) : Prop :=
  0 < c.length ∧ c.length ≤ 100 ∧ sumNested c ≤ 900 ∧ 2 + sumBytes c + (c.length - 1) ≤ 399488

def go : List B → List B → Option (List (List B))
  | [], current => if current.isEmpty then some [] else some [current]
  | b :: rest, current =>
    if fits current.length (sumNested current) (bytesOf current) b.nested b.bytes then
      go rest (current ++ [b])
    else if fits 0 0 2 b.nested b.bytes then
      (go rest [b]).map (current :: ·)
    else
      none

def chunks (input : List B) : Option (List (List B)) := go input []

theorem valid_extend (current : List B) (b : B)
    (h : fits current.length (sumNested current) (bytesOf current) b.nested b.bytes = true) :
    valid (current ++ [b]) := by
  rw [fits_iff] at h
  obtain ⟨h1, h2, h3⟩ := h
  have hn : sumNested (current ++ [b]) = sumNested current + b.nested := by
    simp [sumNested_append, sumNested]
  have hb : sumBytes (current ++ [b]) = sumBytes current + b.bytes := by
    simp [sumBytes_append, sumBytes]
  have hl : (current ++ [b]).length = current.length + 1 := by simp
  unfold valid
  refine ⟨by omega, by omega, by omega, ?_⟩
  rw [hb, hl]
  unfold bytesOf at h3
  cases current with
  | nil => simp [sumBytes] at h3 ⊢; omega
  | cons x rest => simp at h3 ⊢; omega

theorem valid_one (b : B) (h : fits 0 0 2 b.nested b.bytes = true) : valid [b] := by
  have h' : fits ([] : List B).length (sumNested []) (bytesOf []) b.nested b.bytes = true := by
    simpa [bytesOf, sumBytes, sumNested] using h
  simpa using valid_extend [] b h'

theorem go_sound : ∀ (input current : List B) (out : List (List B)),
    (current = [] ∨ valid current) → go input current = some out →
      out.flatten = current ++ input ∧ ∀ c ∈ out, valid c := by
  intro input
  induction input with
  | nil =>
    intro current out hcurrent h
    cases current with
    | nil =>
      simp [go] at h
      subst h
      simp
    | cons x rest =>
      simp [go] at h
      subst h
      refine ⟨by simp, ?_⟩
      intro c hc
      simp at hc
      subst hc
      cases hcurrent with
      | inl e => exact absurd e (by simp)
      | inr v => exact v
  | cons b rest ih =>
    intro current out hcurrent h
    simp only [go] at h
    split at h
    · rename_i hf
      have := ih (current ++ [b]) out (Or.inr (valid_extend current b hf)) h
      simpa using this
    · rename_i hf
      split at h
      · rename_i hb
        cases hg : go rest [b] with
        | none =>
          rw [hg] at h
          simp at h
        | some tail =>
          rw [hg] at h
          simp at h
          subst h
          have tailSound := ih [b] tail (Or.inr (valid_one b hb)) hg
          have currentValid : valid current := by
            cases hcurrent with
            | inl e =>
              subst e
              exact absurd (by simpa [bytesOf, sumBytes, sumNested] using hb) hf
            | inr v => exact v
          refine ⟨by simp [tailSound.1], ?_⟩
          intro c hc
          rcases List.mem_cons.mp hc with e | hc
          · exact e ▸ currentValid
          · exact tailSound.2 c hc
      · simp at h

theorem chunks_keep_everything (input : List B) (out : List (List B)) (h : chunks input = some out) :
    out.flatten = input := by
  simpa using (go_sound input [] out (Or.inl rfl) h).1

theorem chunks_within_limits (input : List B) (out : List (List B)) (h : chunks input = some out) :
    ∀ c ∈ out, c ≠ [] ∧ c.length ≤ 100 ∧ sumNested c ≤ 900 ∧ 2 + sumBytes c + (c.length - 1) ≤ 399488 := by
  intro c hc
  obtain ⟨v1, v2, v3, v4⟩ := (go_sound input [] out (Or.inl rfl) h).2 c hc
  refine ⟨?_, v2, v3, v4⟩
  intro e
  subst e
  simp at v1

/-- `part_fits`: the guard on the parts of one block, before a part is built.
`Nat` subtraction stops at zero, as the Odin guard needs it to never go below. -/
def guardFits (used comma more room : Nat) : Bool :=
  decide (used ≤ room) && decide (comma ≤ room - used) && decide (more ≤ room - used - comma)

theorem guardFits_iff (used comma more room : Nat) :
    guardFits used comma more room = true ↔ used + comma + more ≤ room := by
  simp [guardFits]
  omega

/-- The guard over the parts of one block: the bytes used, or a refusal. -/
def guardGo (room used comma : Nat) : List Nat → Option Nat
  | [] => some used
  | p :: rest =>
    if guardFits used comma p room then guardGo room (used + comma + p) 1 rest else none

def tailLen : List Nat → Nat
  | [] => 0
  | p :: rest => 1 + p + tailLen rest

/-- The serialized length of parts joined by commas. -/
def joinedLen : List Nat → Nat
  | [] => 0
  | p :: rest => p + tailLen rest

theorem guard_rest (room : Nat) (parts : List Nat) :
    ∀ used, used ≤ room → guardGo room used 1 parts =
      if used + tailLen parts ≤ room then some (used + tailLen parts) else none := by
  induction parts with
  | nil => intro used h; simp [guardGo, tailLen, h]
  | cons p rest ih =>
    intro used _
    have whole : tailLen (p :: rest) = 1 + p + tailLen rest := rfl
    rw [whole]
    simp only [guardGo]
    split
    · rename_i hf
      rw [guardFits_iff] at hf
      rw [ih _ hf]
      have e : used + 1 + p + tailLen rest = used + (1 + p + tailLen rest) := by omega
      rw [e]
    · rename_i hf
      rw [guardFits_iff] at hf
      rw [ite_eq_right (by omega)]

/-- With `fixed` bytes around the list, the guard admits the parts exactly when
the serialized block is within `room`, and then holds its length. -/
theorem guard_agrees (room fixed p : Nat) (rest : List Nat) :
    guardGo room fixed 0 (p :: rest) =
      if fixed + joinedLen (p :: rest) ≤ room then some (fixed + joinedLen (p :: rest)) else none := by
  have whole : joinedLen (p :: rest) = p + tailLen rest := rfl
  rw [whole]
  simp only [guardGo]
  split
  · rename_i hf
    rw [guardFits_iff] at hf
    rw [guard_rest room rest (fixed + 0 + p) hf]
    have e : fixed + 0 + p + tailLen rest = fixed + (p + tailLen rest) := by omega
    rw [e]
  · rename_i hf
    rw [guardFits_iff] at hf
    rw [ite_eq_right (by omega)]

/-- A list sent in two pieces, the first with its parent, keeps its order. -/
theorem cut_keeps_order {α : Type} (k : Nat) (l : List α) : l.take k ++ l.drop k = l :=
  List.take_append_drop k l

/-- The volatile permission is lost on crash even when an Issue survives. -/
inductive Fence where
  | ready | live | sent | fenced
  deriving DecidableEq

def Fence.extra : Fence → Nat
  | .ready => 0
  | _ => 1

abbrev Receipt := List B × List Nat

/-- Only persisted, matching acknowledgements extend the durable prefix. -/
inductive History (plan : List (List B)) (baseline : List Nat) :
    Nat → List Receipt → Fence → List Nat → Prop
  | start (distinct : baseline.Nodup) : History plan baseline 0 [] .ready []
  | issue {k receipts issued} (h : History plan baseline k receipts .ready issued)
      (next : k < plan.length) :
      History plan baseline k receipts .live (issued ++ [k])
  | send {k receipts issued} (h : History plan baseline k receipts .live issued) :
      History plan baseline k receipts .sent issued
  | crash {k receipts phase issued} (h : History plan baseline k receipts phase issued) :
      History plan baseline k receipts (if phase = .ready then .ready else .fenced) issued
  | rejection {k receipts phase issued} (h : History plan baseline k receipts phase issued) :
      History plan baseline k receipts phase issued
  | failedFlush {k receipts phase issued} (h : History plan baseline k receipts phase issued) :
      History plan baseline k receipts phase issued
  | ack {k receipts issued} (h : History plan baseline k receipts .sent issued)
      (next : k < plan.length) (ids : List Nat) (length : ids.length = plan[k].length)
      (distinct : (baseline ++ (receipts.map Prod.snd).flatten ++ ids).Nodup) :
      History plan baseline (k + 1) (receipts ++ [(plan[k], ids)]) .ready issued

theorem history_prefix {plan baseline k receipts phase issued}
    (h : History plan baseline k receipts phase issued) :
    receipts.map Prod.fst = plan.take k ∧
    (receipts.map (fun r => r.2.length)) = (plan.take k).map List.length ∧
    (baseline ++ (receipts.map Prod.snd).flatten).Nodup := by
  induction h with
  | start hd => simpa using hd
  | issue _ _ ih | send _ ih | crash _ ih | rejection _ ih | failedFlush _ ih => exact ih
  | ack _ next ids length distinct ih =>
    rcases ih with ⟨prefixEq, lengths, _⟩
    simp only [List.take_succ_eq_append_getElem next, List.map_append, List.map_cons, List.map_nil,
      List.flatten_append, List.flatten_cons, List.flatten_nil, List.append_nil]
    rw [prefixEq, lengths, length]
    exact ⟨rfl, rfl, by simpa [List.append_assoc] using distinct⟩

theorem history_reconstructs {input plan baseline k receipts phase issued}
    (planOk : chunks input = some plan) (h : History plan baseline k receipts phase issued) :
    (receipts.map Prod.fst).flatten ++ (plan.drop k).flatten = input ∧
    (receipts.map Prod.snd).flatten.length = (plan.take k).flatten.length := by
  obtain ⟨same, lengths, _⟩ := history_prefix h
  constructor
  · rw [same, ← List.flatten_append, List.take_append_drop]
    exact chunks_keep_everything input plan planOk
  · simp only [List.length_flatten, List.map_map]
    exact congrArg List.sum lengths

theorem issue_ordinals {plan baseline k receipts phase issued}
    (h : History plan baseline k receipts phase issued) :
    issued = List.range (k + phase.extra) ∧ issued.Pairwise (· < ·) := by
  have exactRange : issued = List.range (k + phase.extra) := by
    induction h with
    | start _ => rfl
    | issue _ _ ih =>
      rw [ih]
      simp [Fence.extra, List.range_succ]
    | send _ ih | rejection _ ih | failedFlush _ ih => exact ih
    | crash _ ih => split <;> rename_i test
                    · simp_all [Fence.extra]
                    · cases phase <;> simp_all [Fence.extra]
    | ack _ _ _ _ _ ih => exact ih
  exact ⟨exactRange, exactRange ▸ List.pairwise_lt_range⟩

/-- The only accepted send transition requires a live Issue at this ordinal. -/
inductive MaySend : Fence → Prop where
  | live : MaySend .live

theorem reopened_issue_refuses (phase : Fence) (outstanding : phase ≠ .ready) :
    ¬ MaySend (if phase = .ready then .ready else .fenced) := by
  rw [ite_eq_right (fun same => False.elim (outstanding same))]
  intro cannot
  cases cannot

structure CheckpointVector where
  phase : Nat
  openOwner : Nat
  caller : Nat
  ordinal : Nat
  live : Bool
  sent : Bool
  authorized : Bool
  remote : Bool
  durable : Bool
  cancelled : Bool

def checkpointVector (op : Nat) (v : CheckpointVector) : Bool :=
  let holder := v.openOwner == v.caller
  let allowed := v.authorized && !v.cancelled
  match op with
  | 0 => v.openOwner == 0 && allowed
  | 1 => holder
  | 2 => holder && v.phase == 1 && allowed && v.remote && v.durable
  | 3 => holder && v.phase == 2 && v.live && !v.sent && allowed
  | 4 => holder && v.phase == 2 && v.sent && allowed && v.remote && v.durable
  | _ => false

def checkpointVectors : IO Unit := do
  for op in [0, 1, 2, 3, 4] do
    for phase in [1, 2, 3] do
      for owner in [0, 1, 2] do
        for fact in [0, 1, 2, 3, 4, 5, 6] do
          let v : CheckpointVector := ⟨phase, owner, 1, 0, fact != 1, fact == 2,
            fact != 3, fact != 4, fact != 5, fact == 6⟩
          let result := if checkpointVector op v then 1 else 0
          IO.println s!"checkpoint {op} {phase} {owner} {fact} {result}"

end NotionPublish

open NotionPublish in
def main (args : List String) : IO Unit := do
  if args == ["checkpoint"] then return ← checkpointVectors
  for count in [0, 1, 99, 100] do
    for nested in [0, 899, 900] do
      for bytes in [2, 399486, 399487, 399488] do
        for n in [0, 1] do
          for b in [0, 1] do
            let result := if fits count nested bytes n b then 1 else 0
            IO.println s!"fits {count} {nested} {bytes} {n} {b} {result}"
