// Two callers and two IDs over one catalog. observe is the only read and it
// changes no entry. lastInput is replayed against the production decisions.
module WorkflowDescription {
  type Entry = {
    staged: bool, published: bool, live: bool, active: bool,
    seq: int, digest: int, damaged: bool
  }
  // caller 0 holds read and source. caller 1 lacks source.
  // caller 2 is bound to another catalog authority.
  type Request = {
    caller: int, id: str, verb: str, scope: str, patch: str, structure: bool
  }
  type Input = {
    kind: str, request: Request, found: bool, active: bool,
    seq: int, digest: int, damaged: bool
  }
  type Outcome = {
    refusal: str, shape: str, active: bool, revision: int, digest: int
  }

  var entries: str -> Entry
  var lastInput: Input
  var lastOutcome: Outcome
  var stable: bool

  pure val IDS = Set("a", "b")
  pure val EMPTY: Entry = {
    staged: false, published: false, live: false, active: false,
    seq: 0, digest: 0, damaged: false
  }
  pure val QUIET: Request = {
    caller: 0, id: "a", verb: "usage", scope: "auto", patch: "none", structure: false
  }
  pure val NOTHING: Outcome = {
    refusal: "none", shape: "none", active: false, revision: 0, digest: 0
  }

  pure def inputOf(kind: str, request: Request, entry: Entry): Input = {
    kind: kind, request: request, found: entry.published and entry.live,
    active: entry.active, seq: entry.seq, digest: entry.digest, damaged: entry.damaged
  }

  pure def refused(word: str): Outcome = {
    refusal: word, shape: "none", active: false, revision: 0, digest: 0
  }

  pure def shapeOf(request: Request): str =
    if (request.verb == "status") "status"
    else if (request.structure) "structure"
    else if (request.patch != "none") "patched"
    else "workflow"

  pure def outcomeOf(input: Input): Outcome = {
    val request = input.request
    if (request.caller == 1) refused("Unauthorized")
    else if (request.scope != "auto") refused("Hidden")
    else if (not(input.found) or request.caller == 2) refused("Hidden")
    else if (request.verb != "status" and not(input.active)) refused("Inactive")
    else if (input.damaged) refused("Invalid")
    else if (request.verb != "status" and request.patch == "unknown") refused("Unknown_Node")
    else {
      refusal: "None", shape: shapeOf(request), active: input.active,
      revision: input.seq, digest: input.digest
    }
  }

  action init = all {
    entries' = IDS.mapBy(_ => EMPTY),
    lastInput' = inputOf("init", QUIET, EMPTY),
    lastOutcome' = NOTHING,
    stable' = true,
  }

  action mutate(kind: str, id: str, entry: Entry): bool = all {
    entries' = entries.set(id, entry),
    lastInput' = inputOf(kind, QUIET.with("id", id), entry),
    lastOutcome' = NOTHING,
    stable' = true,
  }

  action prepare(id: str): bool = all {
    not(entries.get(id).published),
    mutate("prepare", id, entries.get(id).with("staged", true)),
  }
  action publish(id: str): bool = all {
    entries.get(id).staged,
    not(entries.get(id).published),
    mutate("publish", id, { staged: false, published: true, live: true, active: true,
      seq: 1, digest: 1, damaged: false }),
  }
  action revise(id: str): bool = {
    val entry = entries.get(id)
    all {
      entry.live,
      entry.seq < 4,
      mutate("revise", id, entry.with("seq", entry.seq + 1).with("digest", entry.digest + 1)),
    }
  }
  action toggle(id: str): bool = {
    val entry = entries.get(id)
    all {
      entry.live,
      mutate("toggle", id, entry.with("active", not(entry.active))),
    }
  }
  action tombstone(id: str): bool = {
    val entry = entries.get(id)
    all {
      entry.live,
      entry.seq < 4,
      mutate("tombstone", id, entry.with("live", false).with("seq", entry.seq + 1)),
    }
  }
  action revive(id: str): bool = {
    val entry = entries.get(id)
    all {
      entry.published,
      not(entry.live),
      entry.seq < 5,
      mutate("revive", id, entry.with("live", true).with("seq", entry.seq + 1)),
    }
  }
  action corrupt(id: str): bool = all {
    entries.get(id).live,
    mutate("corrupt", id, entries.get(id).with("damaged", true)),
  }
  action mend(id: str): bool = all {
    entries.get(id).damaged,
    mutate("mend", id, entries.get(id).with("damaged", false)),
  }

  action observe(request: Request): bool = {
    val input = inputOf("observe", request, entries.get(request.id))
    all {
      entries' = entries,
      lastInput' = input,
      lastOutcome' = outcomeOf(input),
      stable' = true,
    }
  }

  action step = {
    nondet id = IDS.oneOf()
    nondet caller = Set(0, 1, 2).oneOf()
    nondet verb = Set("inspect", "usage", "status").oneOf()
    nondet scope = Set("auto", "user", "project").oneOf()
    nondet patch = Set("none", "good", "unknown").oneOf()
    nondet structure = Set(false, true).oneOf()
    any {
      prepare(id),
      publish(id),
      revise(id),
      toggle(id),
      tombstone(id),
      revive(id),
      corrupt(id),
      mend(id),
      observe({ caller: caller, id: id, verb: verb, scope: scope,
        patch: if (verb == "status") "none" else patch,
        structure: if (verb == "status") false else structure }),
    }
  }

  val safe = lastInput.kind == "observe" and lastOutcome.refusal == "None" implies and {
    lastInput.request.caller == 0,
    lastInput.request.scope == "auto",
    lastInput.found,
    not(lastInput.damaged),
    lastInput.request.verb == "status" or lastInput.active,
    lastOutcome.active == lastInput.active,
    lastOutcome.revision == lastInput.seq,
    lastOutcome.digest == lastInput.digest,
  }

  pure def ask(verb: str): Request = QUIET.with("verb", verb)

  run aliases_run =
    init
      .then(prepare("a"))
      .then(publish("a"))
      .then(observe(ask("inspect")))
      .expect(lastOutcome.shape == "workflow")
      .then(observe(ask("usage")))
      .expect(lastOutcome.shape == "workflow")
      .then(observe(ask("usage").with("structure", true).with("patch", "good")))
      .expect(lastOutcome.shape == "structure")
      .then(observe(ask("usage").with("patch", "good")))
      .expect(lastOutcome.shape == "patched")

  run inactive_run =
    init
      .then(prepare("a"))
      .then(publish("a"))
      .then(revise("a"))
      .then(toggle("a"))
      .then(observe(ask("status")))
      .expect(lastOutcome.refusal == "None" and not(lastOutcome.active))
      .then(observe(ask("usage")))
      .expect(lastOutcome.refusal == "Inactive")
      .then(toggle("a"))
      .then(observe(ask("usage")))
      .expect(lastOutcome.refusal == "None" and lastOutcome.digest == 2)

  run masked_run =
    init
      .then(observe(ask("usage")))
      .expect(lastOutcome.refusal == "Hidden")
      .then(prepare("a"))
      .then(publish("a"))
      .then(observe(ask("usage").with("caller", 1)))
      .expect(lastOutcome.refusal == "Unauthorized")
      .then(observe(ask("usage").with("caller", 2)))
      .expect(lastOutcome.refusal == "Hidden")
      .then(observe(ask("status").with("scope", "user")))
      .expect(lastOutcome.refusal == "Hidden")
      .then(observe(ask("usage").with("scope", "project")))
      .expect(lastOutcome.refusal == "Hidden")

  run recovery_run =
    init
      .then(prepare("b"))
      .then(publish("b"))
      .then(observe(ask("usage").with("id", "b").with("patch", "unknown")))
      .expect(lastOutcome.refusal == "Unknown_Node")
      .then(corrupt("b"))
      .then(observe(ask("status").with("id", "b")))
      .expect(lastOutcome.refusal == "Invalid")
      .then(mend("b"))
      .then(observe(ask("status").with("id", "b")))
      .expect(lastOutcome.refusal == "None")
      .then(tombstone("b"))
      .then(observe(ask("status").with("id", "b")))
      .expect(lastOutcome.refusal == "Hidden")
      .then(revive("b"))
      .then(observe(ask("status").with("id", "b")))
      .expect(lastOutcome.revision == 3)
}
