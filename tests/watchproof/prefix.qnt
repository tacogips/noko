// Common selected-prefix vocabulary. Slots are reusable; keys are not.
module prefix {
  type Key = { serial: int, item: int, attempt: int }
  type Row = { kind: str, key: Key, issuedCount: int, epoch: int, engineId: int,
    route: int, sample: int, session: int, teardown: bool, usageId: int,
    cost: str, units: int }
  type Head = { rev: int, i: int, n: int, r: int, rows: List[Row] }

  pure val noKey: Key = { serial: 0, item: -1, attempt: 0 }
  pure val sourceKey: Key = { serial: 1, item: -1, attempt: 1 }
  pure def workerKey(ordinal: int, attempt: int): Key =
    { serial: ordinal + 2, item: ordinal, attempt: attempt }
  pure def row(kind: str, key: Key, sample: int): Row =
    { kind: kind, key: key, issuedCount: 0, epoch: 0, engineId: 0,
      route: 0, sample: sample, session: 0, teardown: false, usageId: 0,
      cost: "none", units: 0 }
  pure def reserveRow(key: Key, sample: int): Row =
    { ...row("Reserve", key, sample), issuedCount: 1 }
  pure def dispatchRow(key: Key, sample: int, epoch: int): Row =
    { ...row("Dispatch", key, sample), epoch: epoch }
  pure def startRow(key: Key, sample: int, epoch: int): Row =
    { ...row("Start", key, sample), epoch: epoch, engineId: 3 }

  pure val emptyHead: Head = { rev: 0, i: 0, n: 0, r: 0, rows: [] }

  // Equality classes of the digest read at the proposed revision. An
  // acknowledged append also requires the candidate and the cursor owner.
  pure def selected(digest: str, owner: bool): bool = digest == "candidate" and owner

  pure def selectRow(h: Head, e: Row): Head =
    { rev: h.rev + 1, i: h.i + e.issuedCount, rows: h.rows.append(e),
      n: h.n + (if (e.kind == "Nudge") 1 else 0),
      r: h.r + (if (e.kind == "Replace_Reserve") 1 else 0) }

  pure def selectCandidate(h: Head, e: Row, digest: str, owner: bool): Head =
    if (selected(digest, owner)) selectRow(h, e) else h

  pure def used(h: Head): int = h.i + h.n + h.r
  pure def room(h: Head, limit: int): int = limit - used(h)
  pure def debit(h: Head, limit: int, cap: int, kind: str, count: int): str =
    if (kind == "Replace_Reserve" and h.r == cap) "Restart_Cap"
    else if (count > room(h, limit)) "Root_Limit"
    else "Applied"

  pure def countKind(h: Head, kind: str): int =
    h.rows.foldl(0, (a, e) => a + (if (e.kind == kind) 1 else 0))
  pure def countKey(h: Head, kind: str, key: Key): int =
    h.rows.foldl(0, (a, e) => a + (if (e.kind == kind and e.key == key) 1 else 0))
  pure def countEpoch(h: Head, kind: str, key: Key, epoch: int): int =
    h.rows.foldl(0, (a, e) => a + (if (e.kind == kind and e.key == key and e.epoch == epoch) 1 else 0))

  pure def priorHeartbeat(h: Head, claim: Row): bool =
    h.rows.foldl(false, (found, e) => found or
      (e.kind == "Heartbeat" and e.key == claim.key and e.epoch == claim.epoch and
        e.engineId < claim.engineId))

  // The fold counts issued keys by row kind. Compare it to the live scalar
  // ledger and also to the independently recorded Reserve.issued_count sum.
  pure def account(h: Head, limit: int, cap: int): bool = and {
    h.rev == h.rows.length(),
    h.i == countKind(h, "Reserve"),
    h.i == h.rows.foldl(0, (a, e) => a + e.issuedCount),
    h.n == countKind(h, "Nudge"),
    h.r == countKind(h, "Replace_Reserve"),
    used(h) <= limit, 0 < limit, limit <= 256,
    h.r <= cap, cap <= 32,
  }
}
