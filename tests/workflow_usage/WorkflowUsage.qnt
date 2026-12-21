module WorkflowUsage {
  // Accepted attempts are keyed by ticket serial. One field of usage is modeled,
  // which is enough for the count, known and sum relations. Publication needs a
  // run that reached success with no failure, cancellation or defect.
  // The in_* variables record the operation inputs so that an ITF trace can be
  // replayed step by step against the production decisions.
  var op: str
  var phase: str
  var accepted: Set[int]
  var attempts: int
  var known: int
  var sum: int
  var published: bool
  var in_serial: int
  var in_present: bool
  var in_value: int
  var in_kind: str

  action init = all {
    op' = "init", phase' = "run", accepted' = Set(), attempts' = 0, known' = 0, sum' = 0, published' = false,
    in_serial' = 0, in_present' = false, in_value' = 0, in_kind' = ""
  }

  action accept(serial: int, present: bool, value: int): bool = all {
    phase == "run", serial >= 1, serial <= 256, not(accepted.contains(serial)),
    op' = "accept", phase' = phase, accepted' = accepted.union(Set(serial)),
    attempts' = attempts + 1,
    known' = known + (if (present) 1 else 0),
    sum' = sum + (if (present) value else 0),
    published' = published,
    in_serial' = serial, in_present' = present, in_value' = value, in_kind' = ""
  }

  // Redelivery of an accepted serial changes nothing.
  action duplicate(serial: int): bool = all {
    accepted.contains(serial),
    op' = "duplicate", phase' = phase, accepted' = accepted, attempts' = attempts,
    known' = known, sum' = sum, published' = published,
    in_serial' = serial, in_present' = false, in_value' = 0, in_kind' = ""
  }

  // Failure, cancellation, an accounting defect or a drain end the run.
  action stop(kind: str): bool = all {
    phase == "run",
    op' = "stop", phase' = kind, accepted' = accepted, attempts' = attempts,
    known' = known, sum' = sum, published' = published,
    in_serial' = 0, in_present' = false, in_value' = 0, in_kind' = kind
  }

  action publish: bool = all {
    phase == "run",
    op' = "publish", phase' = "success", accepted' = accepted, attempts' = attempts,
    known' = known, sum' = sum, published' = true,
    in_serial' = 0, in_present' = false, in_value' = 0, in_kind' = ""
  }

  action step = {
    nondet serial = Set(1, 2, 3, 256).oneOf()
    nondet present = Set(true, false).oneOf()
    nondet value = Set(0, 7, 9).oneOf()
    nondet kind = Set("failed", "cancelled", "defect", "drained").oneOf()
    any { accept(serial, present, value), duplicate(serial), stop(kind), publish }
  }

  val invariant = attempts == accepted.size() and known <= attempts and (known == 0 implies sum == 0) and (published implies phase == "success") and ((phase == "failed" or phase == "cancelled" or phase == "defect" or phase == "drained") implies not(published))

  run ordered_run = init.then(accept(1, true, 7)).then(accept(2, true, 9)).then(publish).expect(attempts == 2 and known == 2 and sum == 16 and published)
  run reverse_run = init.then(accept(2, true, 9)).then(accept(1, true, 7)).then(publish).expect(attempts == 2 and known == 2 and sum == 16 and published)
  run retry_run = init.then(accept(1, true, 7)).then(accept(2, true, 7)).then(publish).expect(attempts == 2 and sum == 14)
  run duplicate_run = init.then(accept(1, true, 7)).then(duplicate(1)).then(duplicate(1)).then(publish).expect(attempts == 1 and sum == 7 and published)
  run missing_run = init.then(accept(1, false, 0)).then(publish).expect(attempts == 1 and known == 0 and sum == 0 and published)
  run zero_run = init.then(accept(1, true, 0)).then(publish).expect(attempts == 1 and known == 1 and sum == 0 and published)
  run partial_run = init.then(accept(1, true, 7)).then(accept(2, false, 0)).then(publish).expect(attempts == 2 and known == 1 and sum == 7)
  run maximum_serial_run = init.then(accept(256, true, 9)).then(publish).expect(attempts == 1 and sum == 9 and published)
  run cancel_run = init.then(accept(1, true, 7)).then(stop("cancelled")).expect(phase == "cancelled" and not(published))
  run failed_run = init.then(accept(1, true, 7)).then(stop("failed")).expect(attempts == 1 and not(published)).then(accept(2, true, 9).fail())
  run drain_run = init.then(accept(1, true, 7)).then(stop("drained")).expect(phase == "drained" and not(published))
  run defect_run = init.then(accept(1, true, 7)).then(stop("defect")).expect(not(published))
  run no_publish_after_stop_run = init.then(stop("failed")).expect(not(published)).then(publish.fail())
}
