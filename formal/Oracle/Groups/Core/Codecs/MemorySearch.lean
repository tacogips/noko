import Oracle.Entry
import NokoSpec.Core.MemorySearch

namespace Oracle.Groups.Core.MemorySearch.Codecs
open Lean Oracle

def pair (p : Nat × Nat) : Json := .arr #[Codec.encodeU64 p.1, Codec.encodeU64 p.2]
def optionalPair (p : Option (Nat × Nat)) : Json := Codec.encodeOptional pair p
end Oracle.Groups.Core.MemorySearch.Codecs
