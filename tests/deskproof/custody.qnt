// One distinguished node and an independently pinned sibling. Metadata
// stamps are equality classes, not digests calculated by this model.
module custody {
  type Stamp = { tag: int, digest: int }
  type Pin = { inode: int, stamp: Stamp }
  type Read = { aclAbsent: bool, names: str, probe: str, length: int, digest: int }
  type Seal = { workspace: int, bundle: int, store: int, node: Pin, sibling: Pin }
  type Record = { version: int, node: Pin, sibling: Pin, ready: Set[int],
                  removed: Set[int], pending: int, complete: bool }
  type Event = { op: str, arg: str, first: Read, second: Read, index: int, result: str }
  pure val unused: Stamp = { tag: 0, digest: 0 }
  pure val absent: Stamp = { tag: 1, digest: 0 }
  pure def digest(n: int): Stamp = { tag: 2, digest: n }
  pure val nil: Pin = { inode: 0, stamp: unused }
  pure val node: Pin = { inode: 1, stamp: digest(1) }
  pure val sibling: Pin = { inode: 2, stamp: absent }
  pure val noRead: Read = { aclAbsent: true, names: "none", probe: "ENOATTR", length: 0, digest: 0 }
  pure val present: Read = { aclAbsent: true, names: "provenance", probe: "value", length: 1, digest: 1 }
  pure val sealed: Seal = { workspace: 1, bundle: 1, store: 2, node: node, sibling: sibling }
  pure val missing: Seal = { workspace: 0, bundle: 0, store: 0, node: nil, sibling: nil }
  pure val members = 1.to(8)
  pure val blank: Record = { version: 0, node: nil, sibling: nil, ready: Set(), removed: Set(), pending: 0, complete: false }

  pure def read(a: Read, b: Read): Stamp =
    if (a != b or not(a.aclAbsent)) unused
    else if (a.names == "none" and a.probe == "ENOATTR" and a.length == 0 and a.digest == 0) absent
    else if (a.names == "provenance" and a.probe == "value" and a.length >= 1 and a.length <= 4096 and a.digest != 0)
      digest(a.digest)
    else unused
  pure def valid(p: Pin): bool =
    if (p.inode == 0) p.stamp == unused
    else p.stamp == absent or (p.stamp.tag == 2 and p.stamp.digest != 0)
  pure def event(op: str, arg: str, index: int, result: str): Event =
    { op: op, arg: arg, first: noRead, second: noRead, index: index, result: result }

  var s: { domain: str, seal: Seal, source: Pin, sourceSibling: Pin, destination: Pin, installedSibling: Pin,
           slot: str, stagePublished: bool, placement: List[Pin], stored: Record, staged: Record, save: str, exists: Set[int],
           opened: bool, synced: bool, sawResume: bool, substituted: bool, blocked: bool }
  var last: Event

  action init = all {
    s' = { domain: "None", seal: missing, source: nil, sourceSibling: nil, destination: nil, installedSibling: nil,
           placement: [nil, nil], slot: "None", stagePublished: false, stored: blank, staged: blank, save: "None", exists: Set(),
           opened: false, synced: false, sawResume: false, substituted: false, blocked: false },
    last' = event("init", "", 0, "None"),
  }

  action observe(kind: str, a: Read, b: Read): bool = {
    val stamp = read(a, b)
    all {
      s.domain == "None",
      s' = s,
      last' = event("observe", kind, stamp.tag, if (stamp == unused) "Identity" else "Observed")
        .with("first", a).with("second", b),
    }
  }

  action stage(kind: str, evidence: str): bool = {
    val se = if (evidence == "none" or evidence == "absent") missing
      else if (evidence == "staleStore") sealed.with("store", 3)
      else if (evidence == "workspace") sealed.with("workspace", 3)
      else if (evidence == "bundle") sealed.with("bundle", 3)
      else sealed
    val src = if (evidence == "absent" or evidence == "presentToAbsent") node.with("stamp", absent)
      else if (evidence == "digest") node.with("stamp", digest(2)) else node
    val sib = if (evidence == "sibling") sibling.with("inode", 7)
      else if (evidence == "absentToPresent") sibling.with("stamp", digest(1)) else sibling
    val ok = if (se == missing) src.stamp == absent and sib.stamp == absent
      else se.workspace == 1 and se.bundle == 1 and se.store == 2 and se.node == src and se.sibling == sib
    all {
      s.domain == "None",
      s' = if (ok) s.with("domain", kind).with("seal", se).with("source", src).with("sourceSibling", sib)
        .with("slot", "Stage") else s,
      last' = event("sealRead", evidence, if (kind == "StageRoot") 0 else 1, if (ok) "Pinned" else "Identity"),
    }
  }

  action publishStage(store: int): bool = {
    val ok = store == 2 and s.seal == sealed
    all {
      s.slot == "Stage", not(s.stagePublished),
      s' = s.with("stagePublished", ok),
      last' = event("stagePublish", "", store, if (ok) "Published" else "Identity"),
    }
  }

  action create(kind: str, a: Read, b: Read): bool = {
    val stamp = read(a, b)
    val p = { inode: 3, stamp: stamp }
    all {
      s.slot == "Stage", s.destination == nil, s.stagePublished or s.seal == missing,
      s' = if (stamp != unused) s.with("destination", p).with("slot", kind) else s,
      last' = event("create", kind, p.inode, if (stamp != unused) "Created" else "Identity")
        .with("first", a).with("second", b),
    }
  }

  action inventory(version: int): bool = {
    val observed = if (version == 3) node else node.with("stamp", absent)
    val pins = if (s.destination == nil) observed else s.destination
    val domain = if (s.slot != "None") s.domain else "Installed"
    all {
      s.stored == blank, (s.slot == "None" or s.slot == "Candidate"),
      s' = s.with("domain", domain).with("slot", "Installed").with("opened", true)
        .with("destination", pins).with("installedSibling", sibling).with("placement", [pins, nil])
        .with("exists", members.union(Set(9)))
        .with("stored", blank.with("version", version).with("node", pins).with("sibling", sibling)
          .with("ready", members)),
      last' = event("inventory", "", version, "Ready"),
    }
  }

  action swap: bool = all {
    s.slot == "Installed", s.opened, s.save == "None",
    s' = s.with("slot", "Retired").with("placement", [s.placement[1], s.placement[0]]),
    last' = event("swap", "", 0, "Retired"),
  }

  pure def nextRemoval(r: Record): int = members.fold(0, (n, i) =>
    if (r.ready.contains(i) and not(r.removed.contains(i)) and i > n) i else n)
  pure def observedExact(r: Record, root: Pin, peer: Pin, seen: Set[int], place: str): bool =
    peer == r.sibling and
      (if (seen.contains(9)) root == r.node else place == "Retired" and (r.pending == 9 or r.complete))
  val exact = observedExact(s.stored, s.destination, s.installedSibling, s.exists, s.slot)

  action save(kind: str, authority: bool): bool = {
    val member = nextRemoval(s.stored)
    val nextIndex = if (member == 0) 9 else member
    val update = if (kind == "pending") s.stored.with("pending", nextIndex)
      else if (kind == "complete" and s.stored.pending == 9) s.stored.with("pending", 0).with("complete", true)
      else if (kind == "complete") s.stored.with("pending", 0).with("removed", s.stored.removed.union(Set(s.stored.pending)))
      else s.stored
    val ok = authority and exact
    all {
      s.opened, s.save == "None", not(s.blocked), not(s.stored.complete),
      if (kind == "pending") (s.slot == "Retired" and s.stored.pending == 0)
      else if (kind == "complete") (s.stored.pending != 0 and s.synced and not(s.exists.contains(s.stored.pending)))
      else s.stored.version < 3,
      s' = if (ok) s.with("save", "PendingFile").with("staged", update.with("version", 3)) else s,
      last' = event("save", kind, if (authority) update.pending else -1,
        if (ok) "PendingFile" else if (not(authority)) "Unauthorized" else "Identity"),
    }
  }

  action publish: bool = {
    val phase = s.save
    val nextPhase = if (phase == "PendingFile") "FileSynced" else if (phase == "FileSynced") "Renamed" else "None"
    val wasExact = observedExact(s.stored, s.destination, s.installedSibling, s.exists, s.slot)
    all {
      s.opened, not(s.blocked), phase != "None",
      s' = if (not(wasExact)) s.with("blocked", true)
        else if (phase == "Renamed") s.with("stored", s.staged).with("staged", blank)
          .with("save", "None").with("synced", false)
        else s.with("save", nextPhase),
      last' = event(if (phase == "PendingFile") "fileSync" else if (phase == "FileSynced") "rename" else "directorySync",
        "", s.staged.pending, if (wasExact) "Published" else "Identity"),
    }
  }

  action crash: bool = all {
    s.opened, s.stored.version != 0,
    s' = s.with("opened", false).with("synced", false),
    last' = event("crash", s.save, s.stored.pending, "Closed"),
  }

  action reopen(codec: str): bool = {
    val disk = if (s.save == "Renamed") s.staged else s.stored
    val pendingFile = s.save == "PendingFile" or s.save == "FileSynced"
    val ok = not(pendingFile) and codec == "exact"
      and observedExact(disk, s.destination, s.installedSibling, s.exists, s.slot)
    val result = if (pendingFile) "Recovery_Required" else if (codec != "exact") "Record"
      else if (not(ok)) "Identity"
      else if (disk.pending != 0 and not(s.exists.contains(disk.pending))) "Partial" else "Reopened"
    all {
      not(s.opened), s.stored.version != 0,
      s' = if (ok) s.with("opened", true).with("stored", disk).with("save", "None").with("staged", blank)
        else s.with("blocked", true),
      last' = event("reopen", codec, disk.pending, result),
    }
  }

  action legacyDrift: bool = {
    val changed = s.destination.with("stamp", digest(1))
    all {
      not(s.opened), s.slot == "Installed", s.stored.version > 0, s.stored.version < 3, s.save == "None",
      s.destination.stamp == absent,
      s' = s.with("destination", changed).with("placement", [changed, nil]),
      last' = event("legacyDrift", "absentToPresent", 0, "Changed"),
    }
  }

  action substitute(kind: str): bool = {
    val p = s.destination
    val changed = if (kind == "inode") p.with("inode", 11)
      else if (kind == "absent") p.with("stamp", absent)
      else if (kind == "present") p.with("stamp", digest(1))
      else if (kind == "digest") p.with("stamp", digest(2)) else p
    all {
      s.stored.pending != 0, not(s.substituted), not(s.synced), s.exists.contains(s.stored.pending),
      s' = s.with("substituted", true)
        .with("installedSibling", if (kind == "sibling") s.installedSibling.with("inode", 12) else s.installedSibling)
        .with("destination", changed).with("placement", [nil, changed]),
      last' = event("substitute", kind, s.stored.pending, "Changed"),
    }
  }

  action unlink: bool = {
    val index = s.stored.pending
    val wasExact = observedExact(s.stored, s.destination, s.installedSibling, s.exists, s.slot)
    val resumed = s.sawResume or not(s.exists.contains(index)) or last.op == "reopen"
    all {
      s.opened, s.save == "None", s.slot == "Retired", index != 0, not(s.blocked), not(s.synced),
      s' = if (not(wasExact)) s.with("blocked", true)
        else s.with("exists", s.exists.exclude(Set(index)))
          .with("placement", if (index == 9) [nil, nil] else s.placement)
          .with("sawResume", resumed),
      last' = event("unlink", if (s.exists.contains(index)) "present" else "absent", index,
        if (not(wasExact)) "Identity" else if (s.exists.contains(index)) "Unlinked" else "AlreadyAbsent"),
    }
  }

  action parentSync: bool = all {
    s.opened, not(s.blocked), s.save == "None", exact, s.stored.pending != 0, not(s.exists.contains(s.stored.pending)),
    s' = s.with("synced", true),
    last' = event("parentSync", "", s.stored.pending, "Synced"),
  }

  pure val classes = [noRead, present, present.with("length", 4096), present.with("length", 4097),
    present.with("length", 0), present.with("aclAbsent", false), present.with("names", "foreign"),
    present.with("names", "extra"), noRead.with("probe", "value"), present.with("digest", 0),
    present.with("digest", 2)]

  action step = any {
    {
      nondet i = 0.to(10).oneOf()
      any { observe("Control", classes[i], classes[i]), observe("State", classes[i], present) }
    },
    {
      nondet kind = Set("StageRoot", "StageMember").oneOf()
      nondet ev = Set("exact", "none", "absent", "staleStore", "workspace", "bundle", "sibling",
        "presentToAbsent", "absentToPresent", "digest").oneOf()
      stage(kind, ev)
    },
    publishStage(2), publishStage(3),
    create("Candidate", noRead, noRead), create("Candidate", present, present), create("Candidate", noRead, present),
    all { s.slot == "None", any { inventory(1), inventory(2), inventory(3) } },
    all { s.slot == "Candidate", inventory(3) },
    swap, save("upgrade", true), save("upgrade", false), save("pending", true), save("complete", true),
    publish, crash, legacyDrift, reopen("exact"), reopen("truncated"), reopen("trailing"), reopen("oversized"),
    {
      nondet kind = Set("inode", "absent", "present", "digest", "sibling").oneOf()
      all {
        kind != "absent" or s.destination.stamp != absent,
        kind != "present" or s.destination.stamp == absent,
        substitute(kind),
      }
    },
    unlink, parentSync,
    all { s.stored.complete or s.blocked, s' = s, last' = last },
  }

  val safe = and {
    valid(s.stored.node), valid(s.stored.sibling), valid(s.destination),
    s.stored.removed.subseteq(s.stored.ready),
    s.stored.removed.intersect(s.exists) == Set(),
    s.stored.pending == 0 or (s.slot == "Retired" and s.stored.version == 3
      and (s.stored.pending == 9 or s.stored.ready.contains(s.stored.pending))),
    s.stored.complete implies (s.stored.pending == 0 and s.exists == Set()),
    not(s.exists.contains(9)) and s.stored.version != 0 implies (s.stored.pending == 9 or s.stored.complete),
    s.staged != blank implies s.staged.version == 3,
    s.stagePublished implies s.seal == sealed,
    s.slot == "Installed" implies s.placement == [s.destination, nil],
    s.slot == "Retired" implies s.placement == [nil, if (s.exists.contains(9)) s.destination else nil],
    s.seal == sealed implies s.source == s.seal.node and s.sourceSibling == s.seal.sibling,
    s.stored.version == 1 or s.stored.version == 2 implies s.stored.node.stamp == absent,
    last.op == "create" and last.result == "Created" implies s.destination.inode != s.source.inode,
    last.op == "unlink" and last.result != "Identity" implies
      (exact and s.stored.pending == last.index and not(s.exists.contains(last.index))),
    last.op == "sealRead" and last.result == "Pinned" implies
      (if (s.seal == missing) s.source.stamp == absent and s.sourceSibling.stamp == absent
       else s.seal.workspace == 1 and s.seal.bundle == 1 and s.seal.store == 2
         and s.seal.node == s.source and s.seal.sibling == s.sourceSibling),
  }

  val noResumeUnlink = not(s.sawResume and last.op == "unlink" and last.result != "Identity")
  val noSubstitution = not(s.substituted and last.op == "unlink" and last.result == "Identity")

  action savePending = save("pending", true).then(publish).then(publish).then(publish)
  action saveComplete = save("complete", true).then(publish).then(publish).then(publish)
  action retired = init.then(inventory(3)).then(swap)
  action marked = retired.then(savePending)
  action removeNext = savePending.then(unlink).then(parentSync).then(saveComplete)

  run resume_unlink_run = marked.then(crash).then(reopen("exact")).then(unlink)
    .expect(safe and not(noResumeUnlink)).then(crash).then(reopen("exact")).expect(last.result == "Partial")
    .then(unlink).then(parentSync).then(saveComplete).expect(safe and s.stored.removed == Set(8))
  run missing_top_run = retired.then(removeNext).then(removeNext).then(removeNext).then(removeNext)
    .then(removeNext).then(removeNext).then(removeNext).then(removeNext).then(savePending)
    .expect(s.stored.pending == 9).then(unlink).then(crash).then(reopen("exact")).expect(last.result == "Partial")
    .then(unlink).then(parentSync).then(saveComplete).expect(safe and s.stored.complete)
  run substituted_inode_run = marked.then(substitute("inode")).then(unlink)
    .expect(safe and not(noSubstitution) and s.exists.contains(8))
  run substituted_stamp_run = marked.then(substitute("digest")).then(unlink)
    .expect(safe and not(noSubstitution) and s.exists.contains(8))
  run wrong_sibling_run = marked.then(substitute("sibling")).then(unlink).expect(safe and not(noSubstitution))
  run absent_to_present_run = init.then(inventory(2)).then(swap).then(savePending)
    .then(substitute("present")).then(unlink).expect(safe and not(noSubstitution))
  run present_to_absent_run = marked.then(substitute("absent")).then(unlink).expect(safe and not(noSubstitution))
  run pending_file_run = retired.then(save("pending", true)).then(crash).then(reopen("exact"))
    .expect(safe and last.result == "Recovery_Required" and s.stored.pending == 0)
  run file_sync_run = retired.then(save("pending", true)).then(publish).then(crash).then(reopen("exact"))
    .expect(safe and last.result == "Recovery_Required")
  run rename_run = retired.then(save("pending", true)).then(publish).then(publish).then(crash)
    .then(reopen("exact")).expect(safe and s.stored.pending == 8 and s.exists.contains(8))
  run legacy_run = init.then(inventory(1)).then(crash).then(reopen("exact"))
    .then(save("upgrade", false)).expect(last.result == "Unauthorized" and s.stored.version == 1)
    .then(save("upgrade", true)).then(publish).then(publish).then(publish)
    .expect(safe and s.stored.version == 3 and s.stored.node.stamp == absent)
  run legacy_drift_run = init.then(inventory(2)).then(crash).then(legacyDrift).then(reopen("exact"))
    .expect(safe and last.result == "Identity" and s.stored.node.stamp == absent)
  run codec_run = init.then(inventory(2)).then(crash).then(reopen("truncated")).expect(last.result == "Record")
    .then(reopen("trailing")).expect(last.result == "Record").then(reopen("oversized")).expect(safe and last.result == "Record")
  run copy_run = init.then(stage("StageRoot", "exact")).then(publishStage(3))
    .expect(last.result == "Identity" and not(s.stagePublished)).then(publishStage(2))
    .then(create("Candidate", noRead, noRead))
    .then(inventory(3)).then(swap).then(crash).then(reopen("exact"))
    .expect(safe and s.source == node and s.stored.node == s.destination and s.destination.stamp == absent)
  run stage_seal_run = init.then(stage("StageMember", "none")).expect(last.result == "Identity")
    .then(stage("StageMember", "staleStore")).expect(last.result == "Identity")
    .then(stage("StageMember", "workspace")).expect(last.result == "Identity")
    .then(stage("StageMember", "bundle")).expect(last.result == "Identity")
    .then(stage("StageMember", "sibling")).expect(last.result == "Identity")
    .then(stage("StageMember", "presentToAbsent")).expect(last.result == "Identity")
    .then(stage("StageMember", "absentToPresent")).expect(last.result == "Identity")
    .then(stage("StageMember", "digest")).expect(last.result == "Identity")
    .then(stage("StageMember", "absent")).expect(safe and last.result == "Pinned")
  run metadata_run = init.then(observe("State", classes[0], classes[0])).expect(last.index == 1)
    .then(observe("Control", classes[1], classes[1])).expect(last.index == 2)
    .then(observe("Control", classes[2], classes[2])).expect(last.index == 2)
    .then(observe("Control", classes[3], classes[3])).expect(last.result == "Identity")
    .then(observe("Control", classes[4], classes[4])).expect(last.result == "Identity")
    .then(observe("Control", classes[5], classes[5])).expect(last.result == "Identity")
    .then(observe("Control", classes[6], classes[6])).expect(last.result == "Identity")
    .then(observe("Control", classes[7], classes[7])).expect(last.result == "Identity")
    .then(observe("Control", classes[8], classes[8])).expect(last.result == "Identity")
    .then(observe("Control", classes[9], classes[9])).expect(last.result == "Identity")
    .then(observe("Control", classes[1], classes[10])).expect(safe and last.result == "Identity")
}
