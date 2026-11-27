/-! Conservative retry decisions for writes whose outcome may be unknown. -/
namespace NokoSpec.Common.WriteRetry

inductive Stage where
  | beforeSend | sending | response
  deriving Repr, DecidableEq

inductive Decision where
  | retry | stop | unknown
  deriving Repr, DecidableEq

/-- A possibly sent write is never repeated. Before transmission only methods
    explicitly listed as retry-safe may be retried. -/
def decide (stage : Stage) (bytesWritten safeMethod : Bool) : Decision :=
  if bytesWritten then .unknown
  else if stage == .response then .stop
  else if safeMethod then .retry else .stop

theorem written_never_retries (stage : Stage) (safeMethod : Bool) :
    decide stage true safeMethod ≠ .retry := by
  simp [decide]

theorem unsafe_never_retries (stage : Stage) (bytesWritten : Bool) :
    decide stage bytesWritten false ≠ .retry := by
  cases bytesWritten <;> cases stage <;> decide

theorem unknown_never_retries (stage : Stage) (bytesWritten safeMethod : Bool)
    (h : decide stage bytesWritten safeMethod = .unknown) :
    decide stage bytesWritten safeMethod ≠ .retry := by
  rw [h]
  decide

end NokoSpec.Common.WriteRetry
