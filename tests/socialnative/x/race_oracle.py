"""Independent evidence reader for the native X race journey.

Harness API: audit_pair(*, event_files, bindings, fixture, peer) takes two
sealed file byte strings and two Binding objects in submission order. It
takes no stdout, stderr or returned driver categories. Fixture expectations
must be reconstructed from fixture inputs and the independent authenticated
inspector, never from the event streams. Peer is the bounded accept and
request/reply observation from the same execution. AuditError messages
contain only oracle-owned diagnostics.

The caller must persist the returned prediction before passing any raw
process returns to verify_pair(*, prediction, terminals, settlement,
forbidden). Capture settlement even if one terminal failed. Independent
control tests can call decode_events and historical_predicates directly.
"""

from dataclasses import dataclass


class AuditError(ValueError):
    """The supplied evidence cannot establish the claimed execution."""


@dataclass(frozen=True)
class Binding:
    role: int
    nonce: bytes
    invocation: bytes
    binary_sha256: bytes
    device: int
    inode: int
