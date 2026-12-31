// Each trace starts with one partial slot and one foreign slot. Its sole
// cleanup must preserve the foreign slot and record the literal old input
// "partial" while clearing the selected slot. Later steps stutter.
module projection {
  type Slot = { id: int, scratch: str }
  type Event = { op: str, who: int, input: str, eventFirst: bool, helper: str }

  var first: Slot
  var second: Slot
  var event: Event

  pure def note(op: str, who: int, input: str, eventFirst: bool, helper: str): Event =
    { op: op, who: who, input: input, eventFirst: eventFirst, helper: helper }

  action initAs(selected: int): bool = all {
    first' = { id: 1, scratch: if (selected == 1) "partial" else "foreign" },
    second' = { id: 2, scratch: if (selected == 2) "partial" else "foreign" },
    event' = note("init", 0, "absent", false, "none"),
  }

  action init = {
    nondet selected = Set(1, 2).oneOf()
    initAs(selected)
  }

  action record(target: int, nextSlot: Slot, nextEvent: Event, writeEventFirst: bool): bool = any {
    all {
      not(writeEventFirst),
      first' = if (target == 1) nextSlot else first,
      second' = if (target == 2) nextSlot else second,
      event' = nextEvent,
    },
    all {
      writeEventFirst,
      event' = nextEvent,
      second' = if (target == 2) nextSlot else second,
      first' = if (target == 1) nextSlot else first,
    },
  }

  // Keep the nested call and the name collision with the caller's local a.
  action advance(slot: int, a: Slot, e: Event, eventBeforeSlots: bool): bool =
    record(slot, a, e, eventBeforeSlots)

  action advanceHygienic(slot: int, updatedSlot: Slot, e: Event, eventBeforeSlots: bool): bool =
    record(slot, updatedSlot, e, eventBeforeSlots)

  def attempt(who: int): Slot = if (who == 1) first else second

  action cleanup(who: int, reversed: bool): bool = {
    val a = attempt(who)
    all {
      event.op == "init",
      a.scratch == "partial",
      advance(who, { ...a, scratch: "absent" }, note("cleanup", who, a.scratch, reversed, "collision"), reversed),
    }
  }

  action cleanupHygienic(who: int, reversed: bool): bool = {
    val a = attempt(who)
    all {
      event.op == "init",
      a.scratch == "partial",
      advanceHygienic(who, { ...a, scratch: "absent" }, note("cleanup", who, a.scratch, reversed, "hygienic"), reversed),
    }
  }

  action cleanupBadAbsent(who: int): bool = {
    val a = attempt(who)
    all {
      event.op == "init",
      a.scratch == "partial",
      advanceHygienic(who, { ...a, scratch: "absent" }, note("cleanup", who, "absent", false, "mutation"), false),
    }
  }

  action stutter: bool = all {
    event.op == "cleanup",
    first' = first,
    second' = second,
    event' = event,
  }

  action stepHygienic: bool = any {
    cleanupHygienic(1, false),
    cleanupHygienic(1, true),
    cleanupHygienic(2, false),
    cleanupHygienic(2, true),
    stutter,
  }

  action step: bool = any {
    cleanup(1, false),
    cleanup(1, true),
    cleanup(2, false),
    cleanup(2, true),
    stepHygienic,
  }

  action stepBadAbsent: bool = any {
    cleanupBadAbsent(1),
    cleanupBadAbsent(2),
    stutter,
  }

  val firstInit: bool = event == { op: "init", who: 0, input: "absent", eventFirst: false, helper: "none" }
    and first == { id: 1, scratch: "partial" } and second == { id: 2, scratch: "foreign" }
  val secondInit: bool = event == { op: "init", who: 0, input: "absent", eventFirst: false, helper: "none" }
    and first == { id: 1, scratch: "foreign" } and second == { id: 2, scratch: "partial" }

  // Use literal expectations independent of selection, spreads and note.
  val firstPost: bool = event.op == "cleanup" and event.who == 1
    and first == { id: 1, scratch: "absent" } and second == { id: 2, scratch: "foreign" }
    and event.input == "partial"
  val secondPost: bool = event.op == "cleanup" and event.who == 2
    and first == { id: 1, scratch: "foreign" } and second == { id: 2, scratch: "absent" }
    and event.input == "partial"

  val projectionPreserved: bool = firstInit or secondInit or firstPost or secondPost

  run first_forward_run = initAs(1).expect(firstInit)
    .then(cleanup(1, false))
    .expect(firstPost and not(event.eventFirst) and event.helper == "collision")

  run first_reverse_run = initAs(1).expect(firstInit)
    .then(cleanup(1, true))
    .expect(firstPost and event.eventFirst and event.helper == "collision")

  run second_forward_run = initAs(2).expect(secondInit)
    .then(cleanup(2, false))
    .expect(secondPost and not(event.eventFirst) and event.helper == "collision")

  run second_reverse_run = initAs(2).expect(secondInit)
    .then(cleanup(2, true))
    .expect(secondPost and event.eventFirst and event.helper == "collision")

  run first_hygienic_forward_run = initAs(1).expect(firstInit)
    .then(cleanupHygienic(1, false))
    .expect(firstPost and not(event.eventFirst) and event.helper == "hygienic")

  run first_hygienic_reverse_run = initAs(1).expect(firstInit)
    .then(cleanupHygienic(1, true))
    .expect(firstPost and event.eventFirst and event.helper == "hygienic")

  run second_hygienic_forward_run = initAs(2).expect(secondInit)
    .then(cleanupHygienic(2, false))
    .expect(secondPost and not(event.eventFirst) and event.helper == "hygienic")

  run second_hygienic_reverse_run = initAs(2).expect(secondInit)
    .then(cleanupHygienic(2, true))
    .expect(secondPost and event.eventFirst and event.helper == "hygienic")

  run first_bad_absent_run = initAs(1).expect(firstInit)
    .then(cleanupBadAbsent(1))
    .expect(not(projectionPreserved) and event.op == "cleanup" and event.who == 1
      and first == { id: 1, scratch: "absent" } and second == { id: 2, scratch: "foreign" }
      and event.input == "absent"
      and not(event.eventFirst) and event.helper == "mutation")

  run second_bad_absent_run = initAs(2).expect(secondInit)
    .then(cleanupBadAbsent(2))
    .expect(not(projectionPreserved) and event.op == "cleanup" and event.who == 2
      and first == { id: 1, scratch: "foreign" } and second == { id: 2, scratch: "absent" }
      and event.input == "absent"
      and not(event.eventFirst) and event.helper == "mutation")
}
