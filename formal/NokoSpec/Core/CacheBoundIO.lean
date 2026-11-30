import Std

namespace NokoSpec.Core.CacheBoundIO

structure Identity where
  device : Nat
  inode : Nat
  deriving DecidableEq

inductive LeaseState where
  | reserved
  | connected
  | closed
  | released
  deriving DecidableEq

def release : LeaseState → Option LeaseState
  | .reserved => some .released
  | .closed => some .released
  | _ => none

theorem release_rejects_live_connection : release .connected = none := rfl

theorem failed_open_releases_reservation : release .reserved = some .released := rfl

theorem close_releases_registration_slot : release .closed = some .released := rfl

-- Opening a SQLite file role requires the live entry to match its admitted descriptor.
def openRole (lease : LeaseState) (admitted : Identity) (entry : Option Identity) :
    Option Identity :=
  if (lease = .reserved ∨ lease = .connected) ∧ entry = some admitted then some admitted else none

theorem replaced_entry_cannot_open (admitted replacement : Identity)
    (different : replacement ≠ admitted) :
    openRole .connected admitted (some replacement) = none := by
  simp [openRole, different]

theorem released_lease_cannot_open (admitted : Identity) (entry : Option Identity) :
    openRole .released admitted entry = none := by
  simp [openRole]

-- Once opened, logical deletion acts on the held inode even if its name changes.
def logicalDelete (contents : Identity → Nat) (held : Identity) : Identity → Nat :=
  fun current => if current = held then 0 else contents current

theorem held_journal_is_emptied (contents : Identity → Nat) (held : Identity) :
    logicalDelete contents held held = 0 := by
  simp [logicalDelete]

theorem replacement_bytes_are_preserved (contents : Identity → Nat)
    (held replacement : Identity) (different : replacement ≠ held) :
    logicalDelete contents held replacement = contents replacement := by
  simp [logicalDelete, different]

inductive JournalDurability where
  | journalPresent
  | truncationUnsynced
  | truncationSynced

def mayRecover (durability : JournalDurability) (before after recovered : Nat) : Prop :=
  match durability with
  | .journalPresent => recovered = before
  | .truncationUnsynced => recovered = before ∨ recovered = after
  | .truncationSynced => recovered = after

theorem recovery_before_truncation_restores_previous_state
    (before after recovered : Nat) (valid : mayRecover .journalPresent before after recovered) :
    recovered = before := valid

theorem recovery_after_synced_truncation_keeps_commit
    (before after recovered : Nat) (valid : mayRecover .truncationSynced before after recovered) :
    recovered = after := valid

-- A seed is visible at the final name only after its identity commit is durable.
inductive SeedStage where
  | absent
  | uncommitted
  | committed
  deriving DecidableEq

inductive SeedDestination where
  | absent
  | foreign
  | published
  deriving DecidableEq

structure SeedPublication where
  stage : SeedStage
  destination : SeedDestination

def publishSeed (state : SeedPublication) : SeedPublication :=
  match state.stage, state.destination with
  | .committed, .absent => ⟨.absent, .published⟩
  | _, _ => state

def rollbackSeed (state : SeedPublication) : SeedPublication :=
  { state with stage := .absent }

theorem uncommitted_seed_not_published (destination : SeedDestination) :
    (publishSeed ⟨.uncommitted, destination⟩).destination = destination := by
  cases destination <;> rfl

theorem committed_seed_before_publication (destination : SeedDestination) :
    (rollbackSeed ⟨.committed, destination⟩).destination = destination := rfl

theorem exclusive_publication_preserves_foreign (stage : SeedStage) :
    (publishSeed ⟨stage, .foreign⟩).destination = .foreign := by
  cases stage <;> rfl

theorem publication_requires_committed_seed (stage : SeedStage)
    (published : (publishSeed ⟨stage, .absent⟩).destination = .published) :
    stage = .committed := by
  cases stage <;> simp_all [publishSeed]

theorem rollback_preserves_destination (state : SeedPublication) :
    (rollbackSeed state).destination = state.destination := rfl

theorem rollback_after_publication_preserves_seed :
    (rollbackSeed (publishSeed ⟨.committed, .absent⟩)).destination = .published := rfl

end NokoSpec.Core.CacheBoundIO
