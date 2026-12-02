import Oracle.Entry
import NokoSpec.Core.RunnerCore

namespace Oracle.Groups.Core.RunnerCore.Codecs
open Lean Oracle NokoSpec.Core.RunnerCore

def raceOutcome : RaceOutcome → Json
  | .parentCancel => toJson "parentCancel"
  | .supervisorDeadline => toJson "supervisorDeadline"
  | .normalComplete => toJson "normalComplete"
  | .watchdogRecovery => toJson "watchdogRecovery"
  | .pending => toJson "pending"

def natPair (p : Nat × Nat) : Json := .arr #[Codec.encodeU64 p.1, Codec.encodeU64 p.2]

def candidates (j : Json) : Except String (List Nat) := Codec.list Codec.u64 j
def optionalNat (n : Option Nat) : Json := Codec.encodeOptional Codec.encodeU64 n
end Oracle.Groups.Core.RunnerCore.Codecs
