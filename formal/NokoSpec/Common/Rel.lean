import NokoSpec.Common.AssocMap

/-! Pure relational transaction primitives. A failed transaction exposes no
intermediate state; callers retain their original state on error. -/
namespace NokoSpec.Common.Rel

abbrev Table (K V : Type) := AssocMap.Map K V

namespace Table
variable {K V : Type} [DecidableEq K]

def lookup (key : K) (table : Table K V) : Option V := AssocMap.lookup key table

def upsert (key : K) (value : V) (table : Table K V) : Table K V :=
  AssocMap.insert key value table

def erase (key : K) (table : Table K V) : Table K V := AssocMap.erase key table

abbrev Unique (table : Table K V) : Prop := AssocMap.Unique table

theorem upsert_unique (key : K) (value : V) (table : Table K V) (h : Unique table) :
    Unique (upsert key value table) := AssocMap.insert_unique key value table h

theorem erase_unique (key : K) (table : Table K V) (h : Unique table) :
    Unique (erase key table) := AssocMap.erase_unique key table h

theorem upsert_frame (key other : K) (value : V) (table : Table K V) (h : other ≠ key) :
    lookup other (upsert key value table) = lookup other table :=
  AssocMap.lookup_insert_other key other value table h

theorem erase_frame (key other : K) (table : Table K V) (h : other ≠ key) :
    lookup other (erase key table) = lookup other table :=
  AssocMap.lookup_erase_other key other table h

end Table

abbrev Txn (S E R : Type) := S → Except E (S × R)

def Txn.bind (first : Txn S E A) (next : A → Txn S E B) : Txn S E B :=
  fun state => match first state with
    | .error err => .error err
    | .ok (state', value) => next value state'

def run (txn : Txn S E R) (state : S) : S :=
  match txn state with
  | .error _ => state
  | .ok (state', _) => state'

theorem error_rollback (txn : Txn S E R) (state : S) (err : E)
    (h : txn state = .error err) : run txn state = state := by
  simp [run, h]

theorem bind_second_error_rollback (first : Txn S E A) (next : A → Txn S E B)
    (state state' : S) (value : A) (err : E)
    (hfirst : first state = .ok (state', value))
    (hnext : next value state' = .error err) :
    run (Txn.bind first next) state = state := by
  simp [run, Txn.bind, hfirst, hnext]

end NokoSpec.Common.Rel
