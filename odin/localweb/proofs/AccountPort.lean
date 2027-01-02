-- Browser account session, slice A (docs/migration/browser-account-session.md).
-- The input is the complete port field as raw bytes.

namespace LocalWebAccountPort

abbrev Allowed (port : Nat) : Prop :=
  1 ≤ port ∧ port ≤ 65535 ∧ port ≠ 80

/-- Check the ASCII range before subtraction and the remaining room before
    multiplying or adding. The accumulator denotes the unsigned value. -/
def checkedStep (acc : Nat) (byte : UInt8) : Option Nat :=
  if 48 ≤ byte.toNat ∧ byte.toNat ≤ 57 then
    let digit := byte.toNat - 48
    if acc ≤ (65535 - digit) / 10 then some (acc * 10 + digit) else none
  else none

def scan : Nat → List UInt8 → Option Nat
  | acc, [] => some acc
  | acc, byte :: rest =>
      match checkedStep acc byte with
      | none => none
      | some next => scan next rest

def parsePort : List UInt8 → Option Nat
  | [] => none
  | byte :: rest =>
      if byte.toNat = 48 then none
      else
        match scan 0 (byte :: rest) with
        | none => none
        | some port => if Allowed port then some port else none

private def digitByte (digit : Nat) : UInt8 := UInt8.ofNat (48 + digit)

/-- Ordinary base-ten rendering, including the single ASCII digit for zero. -/
def renderPort (port : Nat) : List UInt8 :=
  if _small : port < 10 then [digitByte port]
  else renderPort (port / 10) ++ [digitByte (port % 10)]
termination_by port
decreasing_by omega

private theorem render_short {port : Nat} (small : port < 10) :
    renderPort port = [digitByte port] := by
  rw [renderPort]
  split <;> first | rfl | contradiction

private theorem render_long {port : Nat} (long : ¬ port < 10) :
    renderPort port = renderPort (port / 10) ++ [digitByte (port % 10)] := by
  rw [renderPort]
  split <;> first | rfl | contradiction

theorem checked_step_some_iff (acc : Nat) (byte : UInt8) (next : Nat) :
    checkedStep acc byte = some next ↔
      48 ≤ byte.toNat ∧ byte.toNat ≤ 57 ∧
      acc * 10 + (byte.toNat - 48) ≤ 65535 ∧
      next = acc * 10 + (byte.toNat - 48) := by
  by_cases ascii : 48 ≤ byte.toNat ∧ byte.toNat ≤ 57
  · have room : acc ≤ (65535 - (byte.toNat - 48)) / 10 ↔
        acc * 10 + (byte.toNat - 48) ≤ 65535 := by omega
    simp only [checkedStep, ite_eq_left ascii, room]
    by_cases fits : acc * 10 + (byte.toNat - 48) ≤ 65535
    · rw [ite_eq_left fits]
      exact ⟨fun accepted => ⟨ascii.1, ascii.2, fits, (Option.some.inj accepted).symm⟩,
        fun accepted => congrArg some accepted.2.2.2.symm⟩
    · simp [fits]
  · constructor
    · simp [checkedStep, ascii]
    · rintro ⟨lo, hi, _, _⟩
      exact (ascii ⟨lo, hi⟩).elim

/-- Both unsigned operations fit in 16 bits on every successful step,
    including the intermediate product before the digit is added. -/
theorem checked_step_safe {acc : Nat} {byte : UInt8} {next : Nat}
    (accepted : checkedStep acc byte = some next) :
    byte.toNat - 48 ≤ 9 ∧ acc * 10 ≤ 65535 ∧
      acc * 10 + (byte.toNat - 48) ≤ 65535 := by
  obtain ⟨lo, hi, fits, _⟩ := (checked_step_some_iff acc byte next).mp accepted
  exact ⟨by omega, by omega, fits⟩

private theorem digit_byte_value {digit : Nat} (small : digit < 10) :
    (digitByte digit).toNat = 48 + digit := by
  have size : UInt8.size = 256 := by decide
  have fits : 48 + digit < UInt8.size := by rw [size]; omega
  simp [digitByte, UInt8.toNat_ofNat, Nat.mod_eq_of_lt fits]

private theorem checked_digit (acc digit : Nat) (small : digit < 10)
    (fits : acc * 10 + digit ≤ 65535) :
    checkedStep acc (digitByte digit) = some (acc * 10 + digit) := by
  apply (checked_step_some_iff _ _ _).mpr
  rw [digit_byte_value small]
  exact ⟨by omega, by omega, by omega, by omega⟩

private theorem render_extend (acc digit : Nat) (positive : 0 < acc) (small : digit < 10) :
    renderPort (acc * 10 + digit) = renderPort acc ++ [digitByte digit] := by
  have long : ¬ acc * 10 + digit < 10 := by omega
  have quotient : (acc * 10 + digit) / 10 = acc := by omega
  have remainder : (acc * 10 + digit) % 10 = digit := by omega
  rw [render_long long, quotient, remainder]

private theorem scan_append (acc : Nat) (left right : List UInt8) :
    scan acc (left ++ right) = (scan acc left).bind (fun next => scan next right) := by
  induction left generalizing acc with
  | nil => rfl
  | cons byte rest ih =>
      cases step : checkedStep acc byte <;> simp [scan, step, ih]

private theorem scan_render_sound (bytes : List UInt8) (acc port : Nat)
    (positive : 0 < acc) (accepted : scan acc bytes = some port) :
    renderPort port = renderPort acc ++ bytes := by
  induction bytes generalizing acc with
  | nil =>
      have equal : acc = port := by simpa only [scan, Option.some.injEq] using accepted
      simp [equal]
  | cons byte rest ih =>
      cases step : checkedStep acc byte with
      | none => simp [scan, step] at accepted
      | some next =>
          have tail : scan next rest = some port := by simpa only [scan, step] using accepted
          obtain ⟨lo, hi, _, value⟩ := (checked_step_some_iff acc byte next).mp step
          have nextPositive : 0 < next := by omega
          have small : byte.toNat - 48 < 10 := by omega
          have sameByte : digitByte (byte.toNat - 48) = byte := by
            apply UInt8.toNat_inj.mp
            rw [digit_byte_value small]
            omega
          have extended : renderPort next = renderPort acc ++ [byte] := by
            rw [value, render_extend acc _ positive small, sameByte]
          calc
            renderPort port = renderPort next ++ rest := ih next nextPositive tail
            _ = renderPort acc ++ (byte :: rest) := by
              simp only [extended, List.append_assoc, List.cons_append, List.nil_append]

private theorem scan_render (port : Nat) (within : port ≤ 65535) :
    scan 0 (renderPort port) = some port := by
  by_cases small : port < 10
  · rw [render_short small]
    simp [scan, checked_digit 0 port small (by omega)]
  · have prefixParsed := scan_render (port / 10) (by omega)
    have decimal : port / 10 * 10 + port % 10 = port := by omega
    have last := checked_digit (port / 10) (port % 10) (by omega) (by omega)
    rw [render_long small, scan_append, prefixParsed]
    change scan (port / 10) [digitByte (port % 10)] = some port
    simp [scan, last, decimal]
termination_by port
decreasing_by omega

private theorem render_head (port : Nat) (positive : 0 < port) :
    ∃ byte rest, renderPort port = byte :: rest ∧ byte.toNat ≠ 48 := by
  by_cases small : port < 10
  · refine ⟨digitByte port, [], ?_, ?_⟩
    · exact render_short small
    · rw [digit_byte_value small]
      omega
  · obtain ⟨byte, rest, head, nonzero⟩ := render_head (port / 10) (by omega)
    refine ⟨byte, rest ++ [digitByte (port % 10)], ?_, nonzero⟩
    rw [render_long small, head, List.cons_append]
termination_by port
decreasing_by omega

private theorem parse_cons_iff (byte : UInt8) (rest : List UInt8) (port : Nat) :
    parsePort (byte :: rest) = some port ↔
      byte.toNat ≠ 48 ∧ scan 0 (byte :: rest) = some port ∧ Allowed port := by
  by_cases zero : byte.toNat = 48
  · simp [parsePort, zero]
  · simp only [parsePort, ite_eq_right zero]
    cases scanned : scan 0 (byte :: rest) with
    | none => simp
    | some value =>
        change (if Allowed value then some value else none) = some port ↔
          byte.toNat ≠ 48 ∧ some value = some port ∧ Allowed port
        by_cases valid : Allowed value
        · rw [ite_eq_left valid]
          constructor
          · intro same
            have equal := Option.some.inj same
            exact ⟨zero, same, equal ▸ valid⟩
          · exact fun accepted => accepted.2.1
        · rw [ite_eq_right valid]
          constructor
          · intro impossible
            cases impossible
          · rintro ⟨_, same, allowed⟩
            have equal := Option.some.inj same
            exact (valid (equal.symm ▸ allowed)).elim

/-- A successful parse consumes exactly the canonical rendering of an allowed
    port. Conversely, every such rendering parses to that port. -/
theorem parse_port_some_iff (bytes : List UInt8) (port : Nat) :
    parsePort bytes = some port ↔ Allowed port ∧ renderPort port = bytes := by
  constructor
  · intro accepted
    cases bytes with
    | nil => cases accepted
    | cons byte rest =>
        obtain ⟨nonzero, scanned, allowed⟩ := (parse_cons_iff byte rest port).mp accepted
        cases step : checkedStep 0 byte with
        | none => simp [scan, step] at scanned
        | some first =>
            have tail : scan first rest = some port := by simpa only [scan, step] using scanned
            obtain ⟨lo, hi, _, value⟩ := (checked_step_some_iff 0 byte first).mp step
            have positive : 0 < first := by omega
            have small : first < 10 := by omega
            have sameByte : digitByte first = byte := by
              apply UInt8.toNat_inj.mp
              rw [digit_byte_value small]
              omega
            refine ⟨allowed, ?_⟩
            rw [scan_render_sound rest first port positive tail, render_short small, sameByte,
              List.cons_append, List.nil_append]
  · rintro ⟨allowed, rfl⟩
    obtain ⟨byte, rest, head, nonzero⟩ := render_head port (by exact allowed.1)
    rw [head]
    refine (parse_cons_iff byte rest port).mpr ⟨nonzero, ?_, allowed⟩
    rw [← head]
    exact scan_render port allowed.2.1

theorem parse_render_port {port : Nat} (allowed : Allowed port) :
    parsePort (renderPort port) = some port :=
  (parse_port_some_iff _ _).mpr ⟨allowed, rfl⟩

/-- Rejection is the exact complement over all byte lists. -/
theorem parse_port_none_iff (bytes : List UInt8) :
    parsePort bytes = none ↔ ∀ port, Allowed port → renderPort port ≠ bytes := by
  constructor
  · intro rejected port allowed same
    have accepted := (parse_port_some_iff bytes port).mpr ⟨allowed, same⟩
    rw [rejected] at accepted
    cases accepted
  · intro excludes
    cases parsed : parsePort bytes with
    | none => rfl
    | some port =>
        obtain ⟨allowed, same⟩ := (parse_port_some_iff bytes port).mp parsed
        exact (excludes port allowed same).elim

-- Decimal byte vectors for the native correspondence.
#guard parsePort [] == none
#guard parsePort [48] == none
#guard parsePort [48, 48] == none
#guard parsePort [48, 49] == none
#guard parsePort [48, 56, 48] == none
#guard parsePort [49] == some 1
#guard parsePort [49, 48] == some 10
#guard parsePort [55, 57] == some 79
#guard parsePort [56, 48] == none
#guard parsePort [56, 49] == some 81
#guard parsePort [54, 53, 53, 51, 48] == some 65530
#guard parsePort [54, 53, 53, 51, 53] == some 65535
#guard parsePort [54, 53, 53, 51, 54] == none
#guard parsePort [54, 53, 53, 52, 48] == none
#guard parsePort [57, 57, 57, 57, 57, 57, 57, 57, 57, 57, 57, 57] == none
#guard parsePort [43, 49] == none
#guard parsePort [32, 49] == none
#guard parsePort [49, 32] == none
#guard parsePort [49, 0, 50] == none
#guard parsePort [49, 47] == none
#guard parsePort [49, 58] == none
#guard parsePort [49, 128] == none
#guard parsePort [239, 188, 145] == none
#guard renderPort 1 == [49]
#guard renderPort 4100 == [52, 49, 48, 48]
#guard renderPort 65535 == [54, 53, 53, 51, 53]

end LocalWebAccountPort
