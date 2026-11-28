import Std

namespace NokoSpec.Foundation.Cron

def maximumCatchUpSeconds : Nat := 3600
def searchHorizonYears : Nat := 9

def normalizeDow (d : Nat) : Nat := d % 7

theorem normalizeDow_seven : normalizeDow 7 = 0 := by decide

theorem normalizeDow_lt_seven (d : Nat) : normalizeDow d < 7 := by
  exact Nat.mod_lt _ (by decide)

inductive EveryUnit where
  | seconds | minutes | hours
  deriving DecidableEq, Repr

def everyModulus : EveryUnit → Nat
  | .seconds | .minutes => 60
  | .hours => 24

def validateEvery (unit : EveryUnit) (n : Nat) : Bool :=
  decide (n > 0 ∧ everyModulus unit % n = 0)

theorem validateEvery_iff (unit : EveryUnit) (n : Nat) :
    validateEvery unit n = true ↔ n > 0 ∧ everyModulus unit % n = 0 := by
  simp [validateEvery]

structure LocalDateTime where
  second : Nat
  minute : Nat
  hour : Nat
  dayOfMonth : Nat
  month : Nat
  dayOfWeek : Nat
  deriving DecidableEq, Repr

structure Schedule where
  seconds : List Nat
  minutes : List Nat
  hours : List Nat
  daysOfMonth : List Nat
  months : List Nat
  daysOfWeek : List Nat
  domRestricted : Bool
  dowRestricted : Bool
  deriving DecidableEq, Repr

def «matches» (sched : Schedule) (dt : LocalDateTime) : Bool :=
  sched.seconds.contains dt.second && sched.minutes.contains dt.minute &&
  sched.hours.contains dt.hour && sched.months.contains dt.month &&
  (if sched.domRestricted then
    if sched.dowRestricted then
      sched.daysOfMonth.contains dt.dayOfMonth || sched.daysOfWeek.any (fun d => normalizeDow d == normalizeDow dt.dayOfWeek)
    else sched.daysOfMonth.contains dt.dayOfMonth
   else if sched.dowRestricted then sched.daysOfWeek.any (fun d => normalizeDow d == normalizeDow dt.dayOfWeek)
   else true)

theorem matches_both_restricted_iff (sched : Schedule) (dt : LocalDateTime)
    (hdom : sched.domRestricted = true) (hdow : sched.dowRestricted = true) :
    «matches» sched dt = true ↔
      sched.seconds.contains dt.second = true ∧ sched.minutes.contains dt.minute = true ∧
      sched.hours.contains dt.hour = true ∧ sched.months.contains dt.month = true ∧
      (sched.daysOfMonth.contains dt.dayOfMonth = true ∨
        sched.daysOfWeek.any (fun d => normalizeDow d == normalizeDow dt.dayOfWeek) = true) := by
  simp [«matches», hdom, hdow, and_assoc]

theorem matches_single_restricted (sched : Schedule) (dt : LocalDateTime)
    (hdom : sched.domRestricted = true) (hdow : sched.dowRestricted = false) :
    «matches» sched dt = true ↔
      sched.seconds.contains dt.second = true ∧ sched.minutes.contains dt.minute = true ∧
      sched.hours.contains dt.hour = true ∧ sched.months.contains dt.month = true ∧
      sched.daysOfMonth.contains dt.dayOfMonth = true := by
  simp [«matches», hdom, hdow, and_assoc]

theorem matches_dow_restricted (sched : Schedule) (dt : LocalDateTime)
    (hdom : sched.domRestricted = false) (hdow : sched.dowRestricted = true) :
    «matches» sched dt = true ↔
      sched.seconds.contains dt.second = true ∧ sched.minutes.contains dt.minute = true ∧
      sched.hours.contains dt.hour = true ∧ sched.months.contains dt.month = true ∧
      sched.daysOfWeek.any (fun d => normalizeDow d == normalizeDow dt.dayOfWeek) = true := by
  simp [«matches», hdom, hdow, and_assoc]

abbrev ZoneProjection := Int → LocalDateTime

structure Cutoff where
  epochSec : Int
  subsecNanos : Nat
  deriving DecidableEq, Repr

def maxCandidateSec (before : Cutoff) : Int :=
  if before.subsecNanos > 0 then before.epochSec else before.epochSec - 1

def minCandidateSec (horizonLower : Cutoff) : Int :=
  if horizonLower.subsecNanos == 0 then horizonLower.epochSec else horizonLower.epochSec + 1

def searchDown (pred : Int → Bool) (cur : Int) : Nat → Option Int
  | 0 => none
  | n + 1 => if pred cur then some cur else searchDown pred (cur - 1) n

def previousOccurrence (sched : Schedule) (toLocal : ZoneProjection)
    (before horizonLower : Cutoff) : Option Int :=
  let hi := maxCandidateSec before
  let lo := minCandidateSec horizonLower
  searchDown (fun t => «matches» sched (toLocal t)) hi (hi - lo + 1).toNat

theorem searchDown_some (pred : Int → Bool) (cur : Int) (n : Nat) (t : Int)
    (h : searchDown pred cur n = some t) :
    cur - (n : Int) < t ∧ t ≤ cur ∧ pred t = true ∧
      ∀ t', t < t' → t' ≤ cur → pred t' = false := by
  induction n generalizing cur with
  | zero => simp [searchDown] at h
  | succ n ih =>
    simp only [searchDown] at h
    split at h
    · rename_i hp
      cases h
      constructor
      · omega
      constructor
      · omega
      constructor
      · exact hp
      · intro t' hgt hle
        omega
    · rename_i hp
      have hi := ih (cur - 1) h
      have hf : pred cur = false := by cases hpred : pred cur <;> simp_all
      rcases hi with ⟨hlow, hhigh, hmatch, hmax⟩
      refine ⟨?_, ?_, hmatch, ?_⟩
      · omega
      · omega
      · intro t' hgt hle
        by_cases heq : t' = cur
        · simpa [heq] using hf
        · exact hmax t' hgt (by omega)

theorem searchDown_none (pred : Int → Bool) (cur : Int) (n : Nat) :
    searchDown pred cur n = none ↔ ∀ t, cur - (n : Int) < t → t ≤ cur → pred t = false := by
  induction n generalizing cur with
  | zero => simp [searchDown]; omega
  | succ n ih =>
    simp only [searchDown]
    split
    · rename_i hp
      simp only [Option.some_ne_none, false_iff]
      intro h
      have hf := h cur (by omega) (by omega)
      simp_all
    · rename_i hp
      rw [ih]
      constructor
      · intro h t hlow hhigh
        by_cases heq : t = cur
        · subst t
          cases hpred : pred cur <;> simp_all
        · exact h t (by omega) (by omega)
      · intro h t hlow hhigh
        exact h t (by omega) (by omega)

theorem previousOccurrence_some_bounds (sched : Schedule) (toLocal : ZoneProjection)
    (before horizonLower : Cutoff) (t : Int)
    (h : previousOccurrence sched toLocal before horizonLower = some t) :
    minCandidateSec horizonLower ≤ t ∧ t ≤ maxCandidateSec before := by
  have hs := searchDown_some _ _ _ _ h
  omega

theorem previousOccurrence_some_matches (sched : Schedule) (toLocal : ZoneProjection)
    (before horizonLower : Cutoff) (t : Int)
    (h : previousOccurrence sched toLocal before horizonLower = some t) :
    «matches» sched (toLocal t) = true := by
  exact (searchDown_some _ _ _ _ h).2.2.1

theorem previousOccurrence_some_maximal (sched : Schedule) (toLocal : ZoneProjection)
    (before horizonLower : Cutoff) (t : Int)
    (h : previousOccurrence sched toLocal before horizonLower = some t) :
    ∀ t', t < t' → t' ≤ maxCandidateSec before → «matches» sched (toLocal t') = false := by
  exact (searchDown_some _ _ _ _ h).2.2.2

theorem previousOccurrence_none_iff (sched : Schedule) (toLocal : ZoneProjection)
    (before horizonLower : Cutoff) :
    previousOccurrence sched toLocal before horizonLower = none ↔
      ∀ t, minCandidateSec horizonLower ≤ t → t ≤ maxCandidateSec before →
        «matches» sched (toLocal t) = false := by
  simp only [previousOccurrence, searchDown_none]
  constructor
  · intro h t hlo hhi
    apply h t _ hhi
    omega
  · intro h t hlo hhi
    apply h t _ hhi
    omega

theorem previousOccurrence_integral_strict (sched : Schedule) (toLocal : ZoneProjection)
    (before horizonLower : Cutoff) (t : Int) (hz : before.subsecNanos = 0)
    (h : previousOccurrence sched toLocal before horizonLower = some t) :
    t < before.epochSec := by
  have hb := (previousOccurrence_some_bounds sched toLocal before horizonLower t h).2
  simp [maxCandidateSec, hz] at hb
  omega

theorem previousOccurrence_always_integral (sched : Schedule) (toLocal : ZoneProjection)
    (before horizonLower : Cutoff) (hz : before.subsecNanos = 0)
    (hne : minCandidateSec horizonLower ≤ maxCandidateSec before)
    (hall : ∀ t, «matches» sched (toLocal t) = true) :
    previousOccurrence sched toLocal before horizonLower = some (before.epochSec - 1) := by
  have hspan : 0 < (maxCandidateSec before - minCandidateSec horizonLower + 1).toNat := by omega
  cases he : (maxCandidateSec before - minCandidateSec horizonLower + 1).toNat with
  | zero => omega
  | succ n =>
    unfold previousOccurrence
    dsimp only
    rw [he]
    simp [searchDown, hall, maxCandidateSec, hz]

theorem previousOccurrence_always_fractional (sched : Schedule) (toLocal : ZoneProjection)
    (before horizonLower : Cutoff) (hz : before.subsecNanos > 0)
    (hne : minCandidateSec horizonLower ≤ maxCandidateSec before)
    (hall : ∀ t, «matches» sched (toLocal t) = true) :
    previousOccurrence sched toLocal before horizonLower = some before.epochSec := by
  have hspan : 0 < (maxCandidateSec before - minCandidateSec horizonLower + 1).toNat := by omega
  cases he : (maxCandidateSec before - minCandidateSec horizonLower + 1).toNat with
  | zero => omega
  | succ n =>
    unfold previousOccurrence
    dsimp only
    rw [he]
    simp [searchDown, hall, maxCandidateSec, hz]

theorem previousOccurrence_of_witness (sched : Schedule) (toLocal : ZoneProjection)
    (before horizonLower : Cutoff) (t : Int)
    (hlo : minCandidateSec horizonLower ≤ t) (hhi : t ≤ maxCandidateSec before)
    (hm : «matches» sched (toLocal t) = true)
    (hmax : ∀ t', t < t' → t' ≤ maxCandidateSec before →
      «matches» sched (toLocal t') = false) :
    previousOccurrence sched toLocal before horizonLower = some t := by
  cases he : previousOccurrence sched toLocal before horizonLower with
  | none =>
    have hn := (previousOccurrence_none_iff sched toLocal before horizonLower).1 he t hlo hhi
    simp_all
  | some t' =>
    have hb := previousOccurrence_some_bounds sched toLocal before horizonLower t' he
    have ht := previousOccurrence_some_matches sched toLocal before horizonLower t' he
    have hp := previousOccurrence_some_maximal sched toLocal before horizonLower t' he
    have ht' : t' = t := by
      by_cases hlt : t' < t
      · have hc := hp t hlt hhi
        simp_all
      · by_cases hgt : t < t'
        · have hc := hmax t' hgt hb.2
          simp_all
        · omega
    simp [ht']

/-- Gregorian civil fields computed by the civil-from-days algorithm. -/
def utcProjection (epoch : Int) : LocalDateTime := Id.run do
  let days := epoch / 86400
  let tod := epoch % 86400
  let z := days + 719468
  let era := z / 146097
  let doe := z - era * 146097
  let yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
  let y := yoe + era * 400
  let doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
  let mp := (5 * doy + 2) / 153
  let day := doy - (153 * mp + 2) / 5 + 1
  let month := mp + (if mp < 10 then 3 else -9)
  let _year := y + (if month ≤ 2 then 1 else 0)
  return ⟨(tod % 60).toNat, (tod / 60 % 60).toNat, (tod / 3600).toNat,
    day.toNat, month.toNat, ((days + 4) % 7).toNat⟩

def fixedOffsetProjection (offsetSec : Int) : ZoneProjection :=
  fun t => utcProjection (t + offsetSec)

def nineAM : Schedule := ⟨[0], [0], [9], List.range 32, List.range 13,
  List.range 7, false, false⟩

theorem nineAM_hour (dt : LocalDateTime) (h : «matches» nineAM dt = true) : dt.hour = 9 := by
  simp [«matches», nineAM] at h
  exact h.1.2

theorem nineAM_fields (dt : LocalDateTime) (h : «matches» nineAM dt = true) :
    dt.second = 0 ∧ dt.minute = 0 ∧ dt.hour = 9 := by
  simp [«matches», nineAM] at h
  exact ⟨h.1.1.1, h.1.1.2, h.1.2⟩

theorem nineAM_no_later_utc (t : Int) (hlo : 1793091600 < t)
    (hhi : t ≤ 1793102399) : «matches» nineAM (utcProjection t) = false := by
  cases he : «matches» nineAM (utcProjection t) with
  | false => rfl
  | true =>
    have h := nineAM_fields _ he
    simp only [utcProjection, Id.run, pure] at h
    omega

theorem nineAM_no_later_tokyo (t : Int) (hlo : 1793059200 < t)
    (hhi : t ≤ 1793102399) : «matches» nineAM (fixedOffsetProjection 32400 t) = false := by
  cases he : «matches» nineAM (fixedOffsetProjection 32400 t) with
  | false => rfl
  | true =>
    have h := nineAM_fields _ he
    simp only [fixedOffsetProjection, utcProjection, Id.run, pure] at h
    omega

theorem previousOccurrence_utc_vs_tokyo :
    previousOccurrence nineAM utcProjection ⟨1793102400, 0⟩ ⟨1793016000, 0⟩ = some 1793091600 ∧
    previousOccurrence nineAM (fixedOffsetProjection 32400) ⟨1793102400, 0⟩ ⟨1793016000, 0⟩ = some 1793059200 := by
  constructor
  · apply previousOccurrence_of_witness
    · decide
    · decide
    · decide
    · exact nineAM_no_later_utc
  · apply previousOccurrence_of_witness
    · decide
    · decide
    · decide
    · exact nineAM_no_later_tokyo

#guard searchDown (fun t => t == 3) 5 5 == some 3
#guard searchDown (fun t => t == 0) 5 5 == none
#guard «matches» ⟨[0], [0], [9], [1], [10], [2], true, true⟩ ⟨0, 0, 9, 27, 10, 2⟩
#guard «matches» ⟨[0], [0], [9], [], [10], [7], false, true⟩ ⟨0, 0, 9, 1, 10, 0⟩
#guard normalizeDow 7 == 0
#guard validateEvery .minutes 15
#guard !validateEvery .hours 5
#guard utcProjection 1793102400 == ⟨0, 0, 12, 27, 10, 2⟩
#guard utcProjection 1793091600 == ⟨0, 0, 9, 27, 10, 2⟩
#guard utcProjection 1793059200 == ⟨0, 0, 0, 27, 10, 2⟩

end NokoSpec.Foundation.Cron
