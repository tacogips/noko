import NokoRetry

open Aeneas Aeneas.Std

private theorem formalLimit :
    VerifiedRust.MAX_DURATION_MS = Result.ok 4611686018427387904#u64 := by
  unfold VerifiedRust.MAX_DURATION_MS
  change UScalar.shiftLeft_IScalar 1#u64 62#i32 = Result.ok 4611686018427387904#u64
  rw [UScalar.shiftLeft_IScalar, ite_eq_left (by decide)]
  rw [UScalar.shiftLeft, ite_eq_left (by decide)]
  rfl

theorem capDelayMatchesPolicy (configured : Option U64) (delay : U64) :
    ∃ result : U64,
      VerifiedRust.jitter.cap_delay_ms configured delay = Result.ok result ∧
      result.val = min (min delay.val (configured.map (·.val) |>.getD 4611686018427387904))
        4611686018427387904 := by
  let cap : U64 := 4611686018427387904#u64
  let lower := core.cmp.impls.OrdU64.min delay (configured.getD cap)
  refine ⟨core.cmp.impls.OrdU64.min lower cap, ?_, ?_⟩
  · cases configured <;>
      simp [VerifiedRust.jitter.cap_delay_ms, formalLimit, lift, lower, cap]
  · cases configured <;> simp [lower, cap]
