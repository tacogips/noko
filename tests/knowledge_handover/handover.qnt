module knowledge_handover {
  // grant identifies the whole current selection and independent consent.
  // pending pins the first admitted grant. Only a volatile armed call may
  // cross the call boundary, even after the durable "sending" phase.
  var op: str
  var grant: int
  var captured: int
  var pending: int
  var locked: bool
  var phase: str
  var armedCall: bool
  var image: str
  var sends: int
  var hooks: int
  var receipt: bool

  action init = all {
    op' = "init", grant' = 1, captured' = 0, pending' = 0, locked' = false,
    phase' = "missing", armedCall' = false, image' = "absent",
    sends' = 0, hooks' = 0, receipt' = false,
  }

  action act(name: str): bool = {
    val authorized = locked and grant > 0 and captured == grant and (pending == 0 or pending == grant)
    val enter = name == "enter" and not(locked) and grant > 0 and captured == grant
    val claim = name == "claim" and authorized and phase == "missing"
    val arm = name == "arm" and authorized and phase == "claimed" and image == "absent"
    val send = (name == "send" or name == "unknown") and authorized and armedCall and phase == "sending"
    val record = name == "record" and authorized and phase == "sending" and image == "exact"
    val show = name == "observe" and authorized and phase == "done" and image == "exact"
    val release = name == "cut" or send
    all {
      op' = name,
      grant' = if (not(locked) and name == "replace" and grant == 1) 2
        else if (not(locked) and name == "revoke") 0 else grant,
      captured' = if (name == "capture" and not(locked)) grant else captured,
      pending' = if (claim) grant else pending,
      locked' = ((locked or enter) and not(release)),
      phase' = if (claim) "claimed" else if (arm) "sending" else if (record) "done" else phase,
      armedCall' = ((armedCall or arm) and not(release)),
      image' = if (send and name == "send") "exact"
        else if (name == "collide" and not(locked) and image == "absent") "foreign" else image,
      sends' = sends + (if (send) 1 else 0),
      hooks' = hooks + (if (record) 1 else 0),
      receipt' = show,
    }
  }

  action step = {
    nondet name = Set("capture", "enter", "claim", "arm", "send", "unknown", "record",
      "observe", "cut", "replace", "revoke", "collide").oneOf()
    act(name)
  }

  val safe = all {
    sends <= 1,
    hooks <= sends,
    phase != "done" or (hooks == 1 and image == "exact"),
    not(armedCall) or (locked and phase == "sending" and sends == 0),
    not(receipt) or (phase == "done" and locked and grant == pending and grant == captured and grant != 0),
  }

  run lostAckRun = init.then(act("capture")).then(act("enter")).then(act("claim")).then(act("arm"))
    .then(act("send")).then(act("enter")).then(act("record")).then(act("observe"))
    .expect(receipt and sends == 1 and hooks == 1)
    .then(act("cut")).then(act("revoke")).then(act("enter")).then(act("observe"))
    .expect(not(receipt) and sends == 1 and hooks == 1)

  run unknownRun = init.then(act("capture")).then(act("enter")).then(act("claim")).then(act("arm"))
    .then(act("unknown")).then(act("enter")).then(act("arm")).then(act("send")).then(act("record"))
    .expect(not(receipt) and sends == 1 and hooks == 0 and phase == "sending")

  run replacementRun = init.then(act("capture")).then(act("replace")).then(act("enter")).then(act("claim"))
    .expect(not(locked) and phase == "missing" and sends == 0)

  run fencedRun = init.then(act("capture")).then(act("enter")).then(act("claim")).then(act("revoke"))
    .then(act("arm")).then(act("send")).expect(grant == 1 and sends == 1)
}
