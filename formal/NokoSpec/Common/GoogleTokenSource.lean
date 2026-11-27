/-! Go-idiomatic credential selection and refresh decisions. -/
namespace NokoSpec.Common.GoogleTokenSource

inductive Source where
  | explicit | stored | legacy | none
  deriving Repr, DecidableEq

/-- An explicit credential takes precedence, then stored credentials, then a
    legacy token that has not been revoked. -/
def select (explicit stored legacy revoked : Bool) : Source :=
  if explicit then .explicit
  else if stored then .stored
  else if legacy && !revoked then .legacy
  else .none

/-- Refresh an expiring token, including one already expired. -/
def refreshDue (now expiresAt margin : Nat) : Bool :=
  expiresAt ≤ now + margin

theorem explicit_precedence (stored legacy revoked : Bool) :
    select true stored legacy revoked = .explicit := by
  rfl

theorem stored_precedence (legacy revoked : Bool) :
    select false true legacy revoked = .stored := by
  rfl

theorem revoked_excluded (explicit stored legacy : Bool) :
    select explicit stored legacy true ≠ .legacy := by
  cases explicit <;> cases stored <;> cases legacy <;> decide

theorem refresh_at_expiry (now margin : Nat) : refreshDue now now margin = true := by
  simp [refreshDue]

end NokoSpec.Common.GoogleTokenSource
