module apple_custody {
  var phase: str
  var prepared: bool
  var stopEvidence: bool
  var reaped: bool
  var cleaned: bool
  var authorized: bool
  var published: bool

  action init = all {
    phase' = "absent", prepared' = false, stopEvidence' = false,
    reaped' = false, cleaned' = false, authorized' = false, published' = false,
  }
  action reserve = all {
    phase == "absent", phase' = "reserved", prepared' = prepared, stopEvidence' = stopEvidence,
    reaped' = reaped, cleaned' = cleaned, authorized' = authorized, published' = published,
  }
  action prepare = all {
    phase == "reserved", phase' = "possible", prepared' = true, stopEvidence' = stopEvidence,
    reaped' = reaped, cleaned' = cleaned, authorized' = authorized, published' = published,
  }
  action allow = all {
    phase == "possible", prepared, not(authorized),
    phase' = phase, prepared' = prepared, stopEvidence' = stopEvidence,
    reaped' = reaped, cleaned' = cleaned, authorized' = true, published' = published,
  }
  action terminal(matching: bool): bool = all {
    phase == "possible", authorized, not(reaped),
    phase' = phase, prepared' = prepared, stopEvidence' = matching,
    reaped' = true, cleaned' = cleaned, authorized' = authorized, published' = published,
  }
  action finish = all {
    phase == "possible", stopEvidence, reaped,
    phase' = "stopped", prepared' = prepared, stopEvidence' = stopEvidence,
    reaped' = reaped, cleaned' = cleaned, authorized' = authorized, published' = published,
  }
  action clean = all {
    phase == "stopped", phase' = "cleaned", prepared' = prepared, stopEvidence' = stopEvidence,
    reaped' = reaped, cleaned' = true, authorized' = authorized, published' = published,
  }
  action publish = all {
    phase == "cleaned", phase' = "published", prepared' = prepared, stopEvidence' = stopEvidence,
    reaped' = reaped, cleaned' = cleaned, authorized' = authorized, published' = true,
  }
  action recover = all {
    phase == "possible", phase' = "quarantined", prepared' = prepared,
    stopEvidence' = stopEvidence, reaped' = reaped, cleaned' = cleaned,
    authorized' = authorized, published' = false,
  }
  action idle = all {
    phase' = phase, prepared' = prepared, stopEvidence' = stopEvidence, reaped' = reaped,
    cleaned' = cleaned, authorized' = authorized, published' = published,
  }
  action step = any {
    reserve, prepare, allow, terminal(true), terminal(false), finish, clean, publish, recover, idle,
  }

  val safe = and {
    authorized implies prepared,
    cleaned implies (stopEvidence and reaped),
    published implies (authorized and stopEvidence and reaped and cleaned),
    phase == "quarantined" implies not(published),
  }
  run successful_run = init.then(reserve).then(prepare).then(allow).then(terminal(true))
    .then(finish).then(clean).then(publish).expect(safe and published)
  run lost_run = init.then(reserve).then(prepare).then(allow).then(terminal(false))
    .then(recover).expect(safe and reaped and phase == "quarantined")
}
