module source_policy {
  // Topic 1 is ops, 2 is general, and 3 is foreign. An inactive topic still
  // has a revision. Owner 7 and the directory are properties of the image.
  type Input = { op: str, id: int }
  type Image = { dir: int, owner: int, rev: int -> int, active: Set[int], present: Set[int], readable: bool }
  type Ask = {
    chosen: int, required: Set[int], phase: str, capture: Image,
    answers: int, drones: int, failed: bool, published: bool, lastAllowed: bool
  }

  pure val Topics = Set(1, 2, 3)
  pure val Blank: Image = { dir: 0, owner: 0, rev: Topics.mapBy(_ => 0),
                           active: Set(), present: Set(), readable: false }
  pure val Initial: Image = { dir: 1, owner: 7, rev: Topics.mapBy(_ => 1),
                             active: Topics, present: Topics, readable: true }
  pure val Empty: Ask = { chosen: 0, required: Set(), phase: "empty", capture: Blank,
                         answers: 0, drones: 0, failed: false, published: false, lastAllowed: false }
  var inp: Input
  var image: Image
  var ask: Ask

  action init = all { inp' = {op: "init", id: 0}, image' = Initial, ask' = Empty }

  pure def has(i: Image, id: int): bool =
    i.owner == 7 and i.present.contains(id) and i.active.contains(id) and i.rev.get(id) > 0

  pure def authority(a: Ask, i: Image, id: int): bool =
    a.phase == "gathered" and id == a.chosen and i.readable and
      a.capture.dir == i.dir and a.required.forall(t => has(i, t) and i.rev.get(t) == a.capture.rev.get(t))

  pure def denied(a: Ask): Ask = { ...a, phase: "refused", failed: true, lastAllowed: false }

  action intake(id: int): bool = all {
    ask.phase == "empty", inp' = {op: "intake", id: id}, image' = image,
    ask' = if (image.readable and has(image, id))
      { ...ask, chosen: id, required: Set(id), phase: "eligible", capture: image }
      else denied(ask),
  }

  action snippet(op: str, id: int): bool = all {
    ask.phase == "eligible", inp' = {op: op, id: id}, image' = image,
    ask' = if (op == "drop") ask
      else if (id == ask.chosen or (id == 2 and has(ask.capture, 2)))
        { ...ask, required: ask.required.union(Set(id)) }
      else denied(ask),
  }

  action seal = all {
    ask.phase == "eligible", inp' = {op: "seal", id: 0}, image' = image,
    ask' = { ...ask, phase: "gathered" },
  }

  action edit(op: str, id: int): bool = all {
    inp' = {op: op, id: id}, ask' = { ...ask, lastAllowed: false },
    image' = if (op == "pause")
      { ...image, active: image.active.exclude(Set(id)), rev: image.rev.setBy(id, n => n + 1) }
      else if (op == "resume") { ...image, active: image.active.union(Set(id)), rev: image.rev.setBy(id, n => n + 1) }
      else if (op == "replace") { ...image, dir: image.dir + 1 }
      else if (op == "wrongOwner") { ...image, owner: 8 }
      else if (op == "missing") { ...image, present: image.present.exclude(Set(id)) }
      else { ...image, readable: false },

  }

  action use(op: str, id: int): bool = all {
    not(ask.published),
    if (op == "answer") ask.answers == ask.drones and ask.answers < 3
    else ask.answers == ask.drones + 1 and (op != "drone" or ask.drones < 2),
    inp' = {op: op, id: id}, image' = image,
    ask' = if (authority(ask, image, id)) {
      ...ask, lastAllowed: true, answers: ask.answers + (if (op == "answer") 1 else 0),
      drones: ask.drones + (if (op == "drone") 1 else 0), published: op == "publish"
    } else denied(ask),
  }

  action cancel = all {
    not(ask.published), inp' = {op: "cancel", id: 0}, image' = image, ask' = denied(ask),
  }

  action step = any {
    { nondet id = Topics.oneOf() intake(id) },
    { nondet id = Topics.oneOf() nondet op = Set("keep", "drop").oneOf() snippet(op, id) },
    seal,
    { nondet id = Topics.oneOf()
      nondet op = Set("pause", "resume", "replace", "wrongOwner", "missing", "busy").oneOf()
      edit(op, id) },
    { nondet op = Set("answer", "drone", "publish").oneOf() use(op, ask.chosen) },
    cancel,
  }

  val safe = all {
    ask.answers <= 3, ask.drones <= 2,
    not(ask.failed and ask.published),
    ask.failed implies (ask.phase == "refused" and not(ask.lastAllowed)),
    ask.lastAllowed implies authority(ask, image, inp.id),
    ask.required.forall(id => id == ask.chosen or id == 2),
    (ask.phase == "eligible" or ask.phase == "gathered") implies ask.required.contains(ask.chosen),
  }

  action both = intake(1).then(snippet("keep", 2)).then(seal)
  action answer = use("answer", 1)
  action drone = use("drone", 1)
  action publish = use("publish", 1)

  run firstAnswerTest = init.then(both).then(edit("pause", 2)).then(answer)
    .expect(safe and ask.failed and ask.answers == 0)
  run droneAdmissionTest = init.then(both).then(answer).then(edit("pause", 1)).then(drone)
    .expect(safe and ask.failed and ask.answers == 1 and ask.drones == 0)
  run nextAnswerTest = init.then(both).then(answer).then(drone).then(edit("pause", 2)).then(answer)
    .expect(safe and ask.failed and ask.answers == 1 and ask.drones == 1)
  run uncitedTest = init.then(both).then(answer).then(edit("pause", 2)).then(publish)
    .expect(safe and ask.failed and not(ask.published))
  run followupTest = init.then(both).then(answer).then(drone).then(answer)
    .then(edit("pause", 2)).then(publish).expect(safe and ask.failed and not(ask.published))
  run abaTest = init.then(both).then(edit("pause", 2)).then(edit("resume", 2)).then(answer)
    .expect(safe and ask.failed and ask.answers == 0)
  run optionalAbsentTest = init.then(edit("missing", 2)).then(intake(1)).then(seal)
    .then(answer).then(publish).expect(safe and ask.published)
  run optionalPausedTest = init.then(edit("pause", 2)).then(intake(1)).then(seal)
    .then(edit("resume", 2)).then(answer).then(publish).expect(safe and ask.published)
  run droppedTest = init.then(intake(1)).then(snippet("drop", 2)).then(seal)
    .then(edit("pause", 2)).then(answer).then(publish).expect(safe and ask.published)
  run aliasTest = init.then(intake(2)).then(snippet("keep", 2)).then(seal)
    .then(use("answer", 2)).then(use("publish", 2)).expect(safe and ask.published)
  run threeAnswersTest = init.then(both).then(answer).then(drone).then(edit("pause", 3))
    .then(answer).then(drone).then(answer).then(publish)
    .expect(safe and ask.published and ask.answers == 3 and ask.drones == 2)
  run replacedTest = init.then(both).then(edit("replace", 0)).then(answer)
    .expect(safe and ask.failed and ask.answers == 0)
  run wrongOwnerTest = init.then(both).then(edit("wrongOwner", 0)).then(answer)
    .expect(safe and ask.failed and ask.answers == 0)
  run missingTest = init.then(both).then(edit("missing", 2)).then(answer)
    .expect(safe and ask.failed and ask.answers == 0)
  run busyTest = init.then(both).then(edit("busy", 0)).then(answer)
    .expect(safe and ask.failed and ask.answers == 0)
  run cancelledTest = init.then(both).then(answer).then(drone).then(edit("pause", 2))
    .then(cancel).then(answer).expect(safe and ask.failed and ask.answers == 1)
}
