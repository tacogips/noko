import NokoSpec.Services.ServerAuthSandbox

namespace NokoSpec.Services.ApiKeyAdmission

open ServerAuthSandbox (ApiScope)

inductive Purpose where
  | client | worker
  deriving DecidableEq, Repr

inductive Activation where
  | provisional | active | revoked
  deriving DecidableEq, Repr

structure KeyRecord where
  purpose : Purpose
  workerId : Option String
  activation : Option Activation
  explicitlyRevoked : Bool
  expiresAt : Option Nat
  persistedScope : Option ApiScope
  deriving Repr

structure Request where
  purpose : Purpose
  workerId : Option String
  now : Nat
  digestMatches : Bool
  deriving Repr

def KeyRecord.effectiveActivation (key : KeyRecord) : Activation :=
  if key.explicitlyRevoked then .revoked else key.activation.getD .active

def KeyRecord.scope (key : KeyRecord) : ApiScope :=
  key.persistedScope.getD .read

-- Digest equality is supplied by the store. This model covers record admission.
def admitKey (key : KeyRecord) (request : Request) : Bool :=
  decide (request.workerId = none ∨ request.purpose = .worker) &&
  decide (key.purpose = request.purpose) &&
  request.digestMatches &&
  decide (key.effectiveActivation = .active) &&
  key.expiresAt.all (fun expiry => decide (request.now < expiry)) &&
  request.workerId.all (fun id => decide (key.workerId = some id))

theorem provisional_is_denied (key : KeyRecord) (request : Request)
    (provisional : key.activation = some .provisional) :
    admitKey key request = false := by
  cases revoked : key.explicitlyRevoked <;>
    simp [admitKey, KeyRecord.effectiveActivation, provisional, revoked]

theorem explicit_revocation_is_denied (key : KeyRecord) (request : Request)
    (revoked : key.explicitlyRevoked = true) :
    admitKey key request = false := by
  simp [admitKey, KeyRecord.effectiveActivation, revoked]

theorem expiry_includes_boundary (key : KeyRecord) (request : Request) (expiry : Nat)
    (recorded : key.expiresAt = some expiry) (expired : expiry ≤ request.now) :
    admitKey key request = false := by
  simp [admitKey, recorded, Nat.not_lt_of_ge expired]

theorem wrong_purpose_is_denied (key : KeyRecord) (request : Request)
    (wrong : key.purpose ≠ request.purpose) :
    admitKey key request = false := by
  simp [admitKey, wrong]

theorem wrong_worker_is_denied (key : KeyRecord) (request : Request) (worker : String)
    (requested : request.workerId = some worker) (wrong : key.workerId ≠ some worker) :
    admitKey key request = false := by
  simp [admitKey, requested, wrong]

theorem omitted_scope_grants_read_only (key : KeyRecord) (legacy : key.persistedScope = none) :
    key.scope = .read ∧ ServerAuthSandbox.scopeAllows key.scope .operate = false ∧
      ServerAuthSandbox.scopeAllows key.scope .admin = false := by
  simp [KeyRecord.scope, legacy, ServerAuthSandbox.scopeAllows, ServerAuthSandbox.scopeRank]

end NokoSpec.Services.ApiKeyAdmission
