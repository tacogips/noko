// Quint model of exact lookup and indexed selection in odin/operator.
//
// The ID list is authored here, apart from the production table. A lookup by
// exact key and a selection by index record the whole observable answer in the
// post-state. An attribute "*" means the model pins nothing for that field. The
// replay in odin/operator/replay applies each recorded step to the public
// operator.lookup and operator.at procedures and compares every field, init
// included. `safe` is written over the recorded state and does not call the
// transitions. tests/quint_check.py builds replay mutants that perturb the
// production observation.
module discovery {
  pure val IDS: List[str] = [
    "noko.cli.version", "noko.workflow.inspect", "noko.workflow.validate", "noko.workflow.run",
    "noko.workflow.review-run", "noko.workflow.serve", "noko.workflow.run.durable", "noko.workflow.status",
    "noko.session.status", "noko.tui.status", "noko.workflow.cancel", "noko.workflow.resume",
    "noko.workflow.model.inspect", "noko.workflow.model.set", "noko.ai.run", "noko.pdf.info",
    "noko.pdf.pages", "noko.pdf.text", "noko.pdf.outline", "noko.config.path", "noko.config.init",
    "noko.config.show", "noko.config.validate", "noko.config.set", "noko.environment.status",
    "noko.environment.reload", "noko.environment.session", "noko.doctor", "noko.work.register",
    "noko.work.create", "noko.work.retitle", "noko.work.move", "noko.work.locate", "noko.work.unlocate",
    "noko.work.status", "noko.work.link", "noko.work.comment", "noko.work.promote", "noko.work.list",
    "noko.work.lanes", "noko.work.show", "noko.workflow.catalog.init", "noko.workflow.catalog.import",
    "noko.workflow.catalog.update", "noko.workflow.catalog.restore", "noko.workflow.catalog.delete",
    "noko.workflow.catalog.list", "noko.workflow.catalog.versions", "noko.workflow.catalog.show",
    "noko.workflow.catalog.export", "noko.workflow.catalog.compare", "noko.workflow.catalog.receipt",
    "noko.workflow.catalog.inspect", "noko.workflow.catalog.validate", "noko.workflow.catalog.run",
    "noko.workflow.serve.catalog", "noko.knowledge.create", "noko.knowledge.show", "noko.knowledge.export",
    "noko.knowledge.list", "noko.knowledge.find", "noko.knowledge.edit", "noko.knowledge.attach",
    "noko.knowledge.read-attachment", "noko.knowledge.link", "noko.knowledge.related",
    "noko.knowledge.delete", "noko.search", "noko.document.detect", "noko.document.convert",
    "noko.workflow.serve.runtime", "noko.work.serve", "noko.ai.quota", "noko.session.result",
    "noko.session.events", "noko.session.diff", "noko.workflow.git-finalize",
    "noko.workflow.git-finalize.status", "noko.memory", "noko.workflow.run-child",
    "noko.workflow.resume-child", "noko.workflow.cancel-child", "noko.session.family",
    "noko.work.assign", "noko.work.deliver", "noko.work.reject", "noko.work.retry",
    "noko.work.supersede", "noko.work.accept", "noko.work.reopen", "noko.work.handover-show",
    "noko.events.init", "noko.events.receive", "noko.events.replay", "noko.events.deliver",
    "noko.events.ack", "noko.workflow.rerun", "noko.session.lineage", "noko.topic",
    "noko.workflow.serve.generation", "noko.events.occurrence",
    "noko.workflow.serve.session-diff", "noko.workflow.serve.runtime.events",
    "noko.workflow.serve.runtime.models", "noko.workflow.serve.control.cancel",
    "noko.workflow.serve.control.resume", "noko.workflow.serve.control.continue", "noko.workflow.continue",
    // Appended rows. They count toward the table size and pin no observables here.
    "noko.service.key.issue", "noko.service.key.inspect", "noko.service.key.revoke",
    "noko.workflow.serve.managed.catalog", "noko.workflow.serve.managed.runtime",
    "noko.specialist", "noko.drone",
    // Worker placement, appended at 115 to 118 with every observable pinned.
    "noko.worker.classify", "noko.worker.resume", "noko.worker.cancel", "noko.worker.inspect"
  ]
  pure val COUNT = 119

  pure def idAt(i: int): str = nth(IDS, i)

  pure def find(k: str): int = 0.to(COUNT - 1).fold(-1, (acc, i) => if (idAt(i) == k) i else acc)

  // Pinned observables by ordinal. "*" pins nothing.
  pure def grantAt(i: int): str =
    if (i == 55 or i == 70 or i == 71 or i == 99 or i == 101 or i == 102 or i == 103) "Loopback"
    else if (i == 104) "Loopback_Write"
    else if (i == 105 or i == 106) "Loopback_Store_Launch"
    else if (i == 96 or i == 107) "Store_Launch"
    else if (i == 98 or i == 100) "Store_Write"
    else if (i == 75 or i == 97) "None"
    else if (i == 115 or i == 116) "Store_Launch"
    else if (i == 117) "Store_Write"
    else if (i == 118) "None"
    else "*"

  pure def effectsAt(i: int): str =
    if (i == 115) "Reads_Local,Writes_Store,Launches"
    else if (i == 116) "Reads_Store,Writes_Store,Launches"
    else if (i == 117) "Reads_Store,Writes_Store"
    else if (i == 118) "Reads_Store"
    else if (i == 70 or i == 71 or i == 99 or i == 101 or i == 102 or i == 103) "Reads_Store,Listens"
    else if (i == 104) "Reads_Store,Writes_Store,Listens"
    else if (i == 105 or i == 106) "Reads_Store,Writes_Store,Launches,Listens"
    else if (i == 96 or i == 107) "Reads_Store,Writes_Store,Launches"
    else if (i == 98 or i == 100) "Reads_Store,Writes_Store"
    else if (i == 75 or i == 97) "Reads_Store"
    else "*"

  pure def resultAt(i: int): str =
    if (i == 99 or (i >= 101 and i <= 106)) "Stream"
    else if (i == 107 or i == 96) "Report"
    else if (i == 97 or i == 98 or i == 100 or (i >= 115 and i <= 118)) "Json"
    else "*"

  // A substring that the visible limit or condition must contain.
  pure def boundAt(i: int): str =
    if (i == 98) "32 topics"
    else if (i == 99) "16 requests"
    else if (i == 100) "3600 seconds"
    else if (i == 101) "512 KiB"
    else if (i == 102) "after 0 to 4096"
    else if (i == 103) "64 KiB response"
    else if (i >= 104 and i <= 106) "R 1 to 4096"
    else if (i == 107) "72 tokens"
    else if (i == 115) "5 seconds per attempt"
    else if (i == 116) "two attempts per item"
    else if (i == 117) "repeats keep the first"
    else if (i == 118) "at most 16 items"
    else "*"

  // The scope tag: which host or command family the entry belongs to.
  pure def groupAt(i: int): str =
    if (i == 98) "Topic"
    else if (i == 99) "Generation"
    else if (i == 100) "Events"
    else if (i == 101) "Serve_Compare"
    else if (i == 102 or i == 103) "Serve_Read"
    else if (i >= 104 and i <= 106) "Serve_Control"
    else if (i == 107) "Continue"
    else if (i == 96) "Derive"
    else if (i == 97) "Lineage"
    else if (i == 70) "Runtime"
    else if (i == 71) "Work_Service"
    else if (i >= 115 and i <= 118) "Worker"
    else "*"

  var op: str
  var key: str
  var idx: int
  var hit: bool
  var id: str
  var ordinal: int
  var group: str
  var grant: str
  var effects: str
  var result: str
  var bound: str

  action commit(o: str, k: str, ix: int, h: bool, i: str, ord: int): bool = all {
    op' = o,
    key' = k,
    idx' = ix,
    hit' = h,
    id' = i,
    ordinal' = ord,
    group' = if (h) groupAt(ord) else "-",
    grant' = if (h) grantAt(ord) else "-",
    effects' = if (h) effectsAt(ord) else "-",
    result' = if (h) resultAt(ord) else "-",
    bound' = if (h) boundAt(ord) else "-",
  }

  action init: bool = commit("init", "", -1, false, "", -1)

  action lookupKey(k: str): bool = {
    val pos = find(k)
    commit("lookup", k, -1, pos >= 0, if (pos >= 0) idAt(pos) else "", pos)
  }

  action selectIdx(i: int): bool =
    if (i >= 0 and i < COUNT) commit("select", "", i, true, idAt(i), i)
    else commit("select", "", i, false, "", -1)

  // Random exploration for the invariant. Keys are every ID plus near misses.
  // Indices reach past both ends.
  pure val KEYS: Set[str] = 0.to(COUNT - 1).map(i => idAt(i)).union(Set(
    "", "noko.workflow.serve.session", "noko.workflow.serve.control", "noko.workflow.continue.local",
    "NOKO.WORKFLOW.CONTINUE", "noko.worker", "noko.worker.__child", "noko.worker.child", "noko.worker.inspect ",
    "NOKO.WORKER.INSPECT"
  ))

  action step: bool = any {
    { nondet k = oneOf(KEYS)
      lookupKey(k) },
    { nondet i = oneOf((-2).to(COUNT + 1))
      selectIdx(i) },
  }

  // ---------------------------------------------------------------------
  // Invariant, from the design text over the recorded state
  // ---------------------------------------------------------------------

  pure val distinct =0.to(COUNT - 1).forall(i => 0.to(COUNT - 1).forall(j => (idAt(i) == idAt(j)) == (i == j)))

  val safe = all {
    length(IDS) == COUNT,
    distinct,
    hit implies (ordinal >= 0 and ordinal < COUNT and id == idAt(ordinal)),
    not(hit) implies (ordinal == -1 and id == ""),
    (op == "lookup" and hit) implies (id == key and idx == -1),
    (op == "lookup" and not(hit)) implies (find(key) == -1),
    (op == "select" and hit) implies ordinal == idx,
    (op == "select" and not(hit)) implies (idx < 0 or idx >= COUNT),
    op == "init" implies (not(hit) and ordinal == -1),
    // The seven host and continue IDs sit at 101 to 107 and nothing older moved.
    find("noko.session.lineage") == 97,
    find("noko.topic") == 98,
    find("noko.workflow.serve.generation") == 99,
    find("noko.events.occurrence") == 100,
    find("noko.workflow.serve.session-diff") == 101,
    find("noko.workflow.continue") == 107,
    // Every entry of the modeled slice, 98 to 107, pins its effects and result.
    (ordinal >= 98 and ordinal <= 107) implies (effects != "*" and result != "*"),
    (hit and ordinal >= 104 and ordinal <= 106) implies (bound == "R 1 to 4096"),
    // Worker placement follows the 115 earlier rows and pins no wildcard.
    find("noko.drone") == 114,
    find("noko.worker.classify") == 115,
    find("noko.worker.resume") == 116,
    find("noko.worker.cancel") == 117,
    find("noko.worker.inspect") == 118,
    (hit and ordinal >= 115) implies and {
      group == "Worker", grant != "*", effects != "*", result == "Json", bound != "*",
    },
  }

  // ---------------------------------------------------------------------
  // Named traces. Each is a deterministic witness.
  // ---------------------------------------------------------------------

  // The whole recorded answer of one hit.
  def row(n: int, i: str, g: str, gr: str, ef: str, rs: str, bd: str): bool = all {
    hit, ordinal == n, id == i, group == g, grant == gr, effects == ef, result == rs, bound == bd, safe,
  }

  run topic_run = init
    .then(lookupKey("noko.topic"))
    .expect(row(98, "noko.topic", "Topic", "Store_Write", "Reads_Store,Writes_Store", "Json", "32 topics"))
    .then(selectIdx(98))
    .expect(row(98, "noko.topic", "Topic", "Store_Write", "Reads_Store,Writes_Store", "Json", "32 topics"))

  run generation_run = init
    .then(lookupKey("noko.workflow.serve.generation"))
    .expect(row(99, "noko.workflow.serve.generation", "Generation", "Loopback", "Reads_Store,Listens", "Stream", "16 requests"))
    .then(selectIdx(99))
    .expect(row(99, "noko.workflow.serve.generation", "Generation", "Loopback", "Reads_Store,Listens", "Stream", "16 requests"))

  run occurrence_run = init
    .then(lookupKey("noko.events.occurrence"))
    .expect(row(100, "noko.events.occurrence", "Events", "Store_Write", "Reads_Store,Writes_Store", "Json", "3600 seconds"))
    .then(selectIdx(100))
    .expect(row(100, "noko.events.occurrence", "Events", "Store_Write", "Reads_Store,Writes_Store", "Json", "3600 seconds"))

  run diff_run = init
    .then(lookupKey("noko.workflow.serve.session-diff"))
    .expect(row(101, "noko.workflow.serve.session-diff", "Serve_Compare", "Loopback", "Reads_Store,Listens", "Stream", "512 KiB"))
    .then(selectIdx(101))
    .expect(row(101, "noko.workflow.serve.session-diff", "Serve_Compare", "Loopback", "Reads_Store,Listens", "Stream", "512 KiB"))

  run events_run = init
    .then(lookupKey("noko.workflow.serve.runtime.events"))
    .expect(row(102, "noko.workflow.serve.runtime.events", "Serve_Read", "Loopback", "Reads_Store,Listens", "Stream", "after 0 to 4096"))
    .then(selectIdx(102))
    .expect(row(102, "noko.workflow.serve.runtime.events", "Serve_Read", "Loopback", "Reads_Store,Listens", "Stream", "after 0 to 4096"))

  run models_run = init
    .then(lookupKey("noko.workflow.serve.runtime.models"))
    .expect(row(103, "noko.workflow.serve.runtime.models", "Serve_Read", "Loopback", "Reads_Store,Listens", "Stream", "64 KiB response"))
    .then(selectIdx(103))
    .expect(row(103, "noko.workflow.serve.runtime.models", "Serve_Read", "Loopback", "Reads_Store,Listens", "Stream", "64 KiB response"))

  run cancel_run = init
    .then(lookupKey("noko.workflow.serve.control.cancel"))
    .expect(row(104, "noko.workflow.serve.control.cancel", "Serve_Control", "Loopback_Write", "Reads_Store,Writes_Store,Listens", "Stream", "R 1 to 4096"))
    .then(selectIdx(104))
    .expect(row(104, "noko.workflow.serve.control.cancel", "Serve_Control", "Loopback_Write", "Reads_Store,Writes_Store,Listens", "Stream", "R 1 to 4096"))

  run resume_run = init
    .then(lookupKey("noko.workflow.serve.control.resume"))
    .expect(row(105, "noko.workflow.serve.control.resume", "Serve_Control", "Loopback_Store_Launch", "Reads_Store,Writes_Store,Launches,Listens", "Stream", "R 1 to 4096"))
    .then(selectIdx(105))
    .expect(row(105, "noko.workflow.serve.control.resume", "Serve_Control", "Loopback_Store_Launch", "Reads_Store,Writes_Store,Launches,Listens", "Stream", "R 1 to 4096"))

  run continue_host_run = init
    .then(lookupKey("noko.workflow.serve.control.continue"))
    .expect(row(106, "noko.workflow.serve.control.continue", "Serve_Control", "Loopback_Store_Launch", "Reads_Store,Writes_Store,Launches,Listens", "Stream", "R 1 to 4096"))
    .then(selectIdx(106))
    .expect(row(106, "noko.workflow.serve.control.continue", "Serve_Control", "Loopback_Store_Launch", "Reads_Store,Writes_Store,Launches,Listens", "Stream", "R 1 to 4096"))

  run local_continue_run = init
    .then(lookupKey("noko.workflow.continue"))
    .expect(row(107, "noko.workflow.continue", "Continue", "Store_Launch", "Reads_Store,Writes_Store,Launches", "Report", "72 tokens"))
    .then(selectIdx(107))
    .expect(row(107, "noko.workflow.continue", "Continue", "Store_Launch", "Reads_Store,Writes_Store,Launches", "Report", "72 tokens"))

  run status_run = init
    .then(lookupKey("noko.workflow.serve.runtime"))
    .expect(hit and ordinal == 70 and group == "Runtime" and grant == "Loopback" and safe)
    .then(lookupKey("noko.work.serve")).expect(hit and ordinal == 71 and group == "Work_Service" and safe)
    .then(lookupKey("noko.session.diff")).expect(hit and ordinal == 75 and grant == "None" and safe)

  run lineage_run = init
    .then(lookupKey("noko.workflow.rerun")).expect(hit and ordinal == 96 and group == "Derive" and safe)
    .then(selectIdx(96)).expect(hit and id == "noko.workflow.rerun" and safe)
    .then(lookupKey("noko.session.lineage")).expect(hit and ordinal == 97 and group == "Lineage" and grant == "None" and safe)
    .then(selectIdx(97)).expect(hit and id == "noko.session.lineage" and safe)

  run worker_run = init
    .then(lookupKey("noko.worker.classify"))
    .expect(row(115, "noko.worker.classify", "Worker", "Store_Launch", "Reads_Local,Writes_Store,Launches", "Json", "5 seconds per attempt"))
    .then(selectIdx(115))
    .expect(row(115, "noko.worker.classify", "Worker", "Store_Launch", "Reads_Local,Writes_Store,Launches", "Json", "5 seconds per attempt"))
    .then(lookupKey("noko.worker.resume"))
    .expect(row(116, "noko.worker.resume", "Worker", "Store_Launch", "Reads_Store,Writes_Store,Launches", "Json", "two attempts per item"))
    .then(selectIdx(116))
    .expect(row(116, "noko.worker.resume", "Worker", "Store_Launch", "Reads_Store,Writes_Store,Launches", "Json", "two attempts per item"))
    .then(lookupKey("noko.worker.cancel"))
    .expect(row(117, "noko.worker.cancel", "Worker", "Store_Write", "Reads_Store,Writes_Store", "Json", "repeats keep the first"))
    .then(selectIdx(117))
    .expect(row(117, "noko.worker.cancel", "Worker", "Store_Write", "Reads_Store,Writes_Store", "Json", "repeats keep the first"))
    .then(lookupKey("noko.worker.inspect"))
    .expect(row(118, "noko.worker.inspect", "Worker", "None", "Reads_Store", "Json", "at most 16 items"))
    .then(selectIdx(118))
    .expect(row(118, "noko.worker.inspect", "Worker", "None", "Reads_Store", "Json", "at most 16 items"))

  run near_miss_run = init
    .then(lookupKey("noko.workflow.serve.session")).expect(not(hit) and ordinal == -1 and safe)
    .then(lookupKey("noko.workflow.serve.runtime.event")).expect(not(hit) and safe)
    .then(lookupKey("noko.workflow.serve.control")).expect(not(hit) and safe)
    .then(lookupKey("noko.workflow.continue.local")).expect(not(hit) and safe)
    .then(lookupKey("NOKO.WORKFLOW.CONTINUE")).expect(not(hit) and safe)
    .then(lookupKey("noko.workflow.serve.runtime.models ")).expect(not(hit) and safe)
    .then(lookupKey("")).expect(not(hit) and safe)
    .then(lookupKey("noko.worker")).expect(not(hit) and safe)
    .then(lookupKey("noko.worker.__child")).expect(not(hit) and safe)
    .then(lookupKey("noko.worker.child")).expect(not(hit) and safe)
    .then(lookupKey("noko.worker.inspect ")).expect(not(hit) and safe)
    .then(lookupKey("NOKO.WORKER.INSPECT")).expect(not(hit) and safe)

  run invalid_index_run = init
    .then(selectIdx(-1)).expect(not(hit) and ordinal == -1 and safe)
    .then(selectIdx(119)).expect(not(hit) and safe)
    .then(selectIdx(120)).expect(not(hit) and safe)
    .then(selectIdx(118)).expect(hit and ordinal == 118 and id == "noko.worker.inspect" and safe)
    .then(selectIdx(115)).expect(hit and ordinal == 115 and id == "noko.worker.classify" and safe)
    .then(selectIdx(114)).expect(hit and ordinal == 114 and id == "noko.drone" and safe)
    .then(selectIdx(108)).expect(hit and ordinal == 108 and id == "noko.service.key.issue" and safe)
    .then(selectIdx(107)).expect(hit and ordinal == 107 and safe)
    .then(selectIdx(0)).expect(hit and id == "noko.cli.version" and safe)
}
