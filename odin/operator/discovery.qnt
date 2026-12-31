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
    "noko.worker.classify", "noko.worker.resume", "noko.worker.cancel", "noko.worker.inspect",
    // Local object storage, appended at 119 to 123 with every observable pinned.
    "noko.storage.put", "noko.storage.get", "noko.storage.head", "noko.storage.list", "noko.storage.delete",
    // Event reconciliation at 124 and hook intake at 125, every observable pinned.
    "noko.events.reconcile", "noko.hook.intake",
    // Persistent search index, appended at 126 to 129 with every observable pinned.
    "noko.search-index.rebuild", "noko.search-index.sync", "noko.search-index.status", "noko.search-index.query",
    // Local routine registry, appended at 130 to 138 with every observable pinned.
    "noko.routine.create", "noko.routine.inspect", "noko.routine.list", "noko.routine.disable",
    "noko.routine.set-status", "noko.routine.set-overlap-policy", "noko.routine.complete",
    "noko.routine.delete", "noko.routine.serve",
    // Work deliverables at 139 to 141 and hierarchy actions at 142 to 147, every observable pinned.
    "noko.work.deliverable-record", "noko.work.deliverable-list", "noko.work.deliverable-verify",
    "noko.work.tree", "noko.work.dependencies", "noko.work.unlink", "noko.work.depend",
    "noko.work.undepend", "noko.work.unblock",
    // Manual reconcile, appended at 148 with every observable pinned.
    "noko.workflow.reconcile",
    // Service catalog commands at 149 and 150, followed by managed key inventory.
    "noko.service.discover", "noko.service.serve", "noko.service.key.list",
    "noko.serve.client.enroll", "noko.serve.client.save", "noko.serve.client.list", "noko.serve.client.show",
    "noko.serve.client.use", "noko.serve.client.remove", "noko.serve.client.status",
    "noko.connector.google-service.projects.list", "noko.connector.google-service.projects.get",
    "noko.connector.google-service.services.list", "noko.connector.google-service.services.get",
    "noko.connector.google-service.keys.list", "noko.connector.google-service.keys.get",
    "noko.connector.google-service.iam.test", "noko.connector.google-service.quotas.list",
    "noko.connector.google-service.overrides.list", "noko.connector.google-service.services.enable",
    "noko.connector.google-service.overrides.create", "noko.connector.google-service.overrides.update",
    "noko.connector.google-service.overrides.delete", "noko.connector.google-service.keys.create",
    "noko.connector.google-service.keys.restrict", "noko.connector.google-service.projects.delete",
    "noko.connector.google-service.projects.restore", "noko.connector.google-service.keys.delete",
    "noko.connector.google-service.keys.restore", "noko.connector.google-service.billing.get",
    "noko.connector.google-service.billing.link", "noko.connector.google-service.billing.unlink"
  ]
  pure val COUNT = 181
  pure val CONNECTOR_FIRST = 159
  pure val CONNECTOR_GRANTS = [
    "projects.list", "projects.get", "services.list", "services.get",
    "keys.list", "keys.get", "iam.test", "quotas.list",
    "overrides.list", "services.enable", "overrides.create", "overrides.update",
    "overrides.delete", "keys.create", "keys.restrict", "projects.delete",
    "projects.restore", "keys.delete", "keys.restore", "billing.get",
    "billing.link", "billing.unlink"
  ]
  // Named segment starts. Each segment ends where the next begins.
  pure val STORAGE_FIRST = 119
  pure val RECONCILE_AT = 124
  pure val HOOK_AT = 125
  pure val INDEX_FIRST = 126
  pure val ROUTINE_FIRST = 130
  pure val DELIVERABLE_FIRST = 139
  pure val TREE_FIRST = 142
  pure val WORKFLOW_RECONCILE_AT = 148
  pure val SERVICE_FIRST = 149
  pure val KEY_LIST_AT = 151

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
    else if (i == 119 or i == 123) "Store_Write"
    else if (i >= 120 and i <= 122) "Store_Read"
    else if (i == 124) "Store_Write"
    else if (i == 125) "Loopback"
    else if (i == 126 or i == 127) "Store_Write"
    else if (i == 128 or i == 129) "None"
    else if (i == 131 or i == 132) "None"
    else if (i == 138) "Loopback"
    else if (i >= 130 and i <= 137) "Store_Write"
    else if (i == 139 or (i >= 144 and i <= 148)) "Store_Write"
    else if (i >= 140 and i <= 143) "None"
    else if (i == 149) "None"
    else if (i == 150) "Loopback"
    else if (i == KEY_LIST_AT) "Store_Write"
    else if (i == 152 or i == 153 or i == 156 or i == 157) "Profile_Write"
    else if (i == 154 or i == 155) "None"
    else if (i == 158) "Loopback"
    else if (i >= CONNECTOR_FIRST and i < COUNT) nth(CONNECTOR_GRANTS, i - CONNECTOR_FIRST)
    else "*"

  pure def effectsAt(i: int): str =
    if (i == 119) "Reads_Local,Reads_Store,Writes_Store"
    else if (i >= 120 and i <= 122) "Reads_Store"
    else if (i == 123) "Reads_Store,Writes_Store"
    else if (i == 115)"Reads_Local,Writes_Store,Launches"
    else if (i == 116) "Reads_Store,Writes_Store,Launches"
    else if (i == 117) "Reads_Store,Writes_Store"
    else if (i == 118) "Reads_Store"
    else if (i == 70 or i == 71 or i == 99 or i == 101 or i == 102 or i == 103) "Reads_Store,Listens"
    else if (i == 104) "Reads_Store,Writes_Store,Listens"
    else if (i == 105 or i == 106) "Reads_Store,Writes_Store,Launches,Listens"
    else if (i == 96 or i == 107) "Reads_Store,Writes_Store,Launches"
    else if (i == 98 or i == 100 or i == 148) "Reads_Store,Writes_Store"
    else if (i == 75 or i == 97) "Reads_Store"
    else if (i == 124 or i == 126 or i == 127) "Reads_Store,Writes_Store"
    else if (i == 125 or i == 138) "Reads_Store,Writes_Store,Listens"
    else if (i == 128 or i == 129 or i == 131 or i == 132) "Reads_Store"
    else if (i >= 130 and i <= 137) "Reads_Store,Writes_Store"
    else if (i == 139 or (i >= 144 and i <= 147)) "Reads_Store,Writes_Store"
    else if (i >= 140 and i <= 143) "Reads_Store"
    else if (i == 149) "Reads_Local"
    else if (i == 150) "Reads_Local,Listens"
    else if (i == KEY_LIST_AT) "Reads_Store,Writes_Store"
    else if (i == 152) "Reads_Profile,Writes_Profile,Network"
    else if (i == 153 or i == 156 or i == 157) "Reads_Profile,Writes_Profile"
    else if (i == 154 or i == 155) "Reads_Profile"
    else if (i == 158) "Reads_Profile,Network"
    else if (i >= CONNECTOR_FIRST and i < COUNT) "Reads_Store,Writes_Store,Network"
    else "*"

  pure def resultAt(i: int): str =
    if (i == 99 or (i >= 101 and i <= 106)) "Stream"
    else if (i == 107 or i == 96) "Report"
    else if (i == 97 or i == 98 or i == 100 or (i >= 115 and i <= 118) or i == 148) "Json"
    else if (i == 119 or i == 121 or i == 123) "Line"
    else if (i == 120) "Stream"
    else if (i == 122) "Report"
    else if (i == 124 or i == 125) "Json"
    else if (i >= 126 and i <= 129) "Report"
    else if (i == 138) "Stream"
    else if (i >= 130 and i <= 137) "Json"
    else if (i >= 139 and i <= 147) "Report"
    else if (i == 149) "Json"
    else if (i == 150) "Stream"
    else if (i >= KEY_LIST_AT and i < COUNT) "Json"
    else "*"

  // A substring that the visible limit or condition must contain. The storage,
  // search index and routine rows record the whole limit, which replay compares
  // exactly. The two event rows at 124 and 125 record excerpts.
  pure def boundAt(i: int): str =
    if (i == 124) "one event per request"
    else if (i == 125) "body at most 32768"
    else if (i >= 126 and i <= 128) "derived and rebuildable; no network"
    else if (i == 129) "query 1..4096 bytes, limit 1..50, local lexical coverage only"
    else if (i == 130) "N divides 60"
    else if (i == 131) "one record"
    else if (i == 132) "N is 1 to 1000"
    else if (i == 133) "active only"
    else if (i == 134) "completed is terminal"
    else if (i == 135) "caps only with queue or concurrent"
    else if (i == 136) "terminal until delete"
    else if (i == 137) "permanent"
    else if (i == 138) "one request, 60 seconds, 64 KiB response"
    else if (i == 119) "body up to 1 MiB and the grant ceiling; key up to 1024 bytes and 64 components"
    else if (i == 120) "object up to 1 MiB and the grant ceiling; key up to 1024 bytes and 64 components"
    else if (i == 121) "key up to 1024 bytes and 64 components"
    else if (i == 122) "limit 1 to 100, default 100; tree up to 4096 entries and 64 MiB"
    else if (i == 123) "key up to 1024 bytes and 64 components; an unknown outcome is never retried"
    else if (i == 98) "32 topics"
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
    else if (i == 139) "4096 rows"
    else if (i == 140) "32 rows per page"
    else if (i == 141) "at most 4096 bytes"
    else if (i == 142) "DEPTH 0 to 4095"
    else if (i == 143) "one task of the selected topic"
    else if (i == 144) "exact directed link"
    else if (i == 145) "4096 prerequisites"
    else if (i == 146) "exact prerequisite must exist"
    else if (i == 147) "every transitive prerequisite done"
    else if (i == 148) "positive decimals; HEAD, OP and HASH are 64 lowercase hex digits"
    else if (i == 149) "root path up to 1024 bytes, up to 16 --scope operands, 128 operations, 32 sources, 4 MiB total"
    else if (i == 150) "one request, 5 seconds (hard alarm 6), 16 KiB body, 8 KiB document, depth 7, 64 selections, 256 KiB response"
    else if (i == KEY_LIST_AT) "4096 grants"
    else if (i == 152) "32 bindings, 88-byte frame, 5 seconds per exchange, 64 KiB response"
    else if (i == 153) "32 bindings, 63-byte name"
    else if (i == 154) "32 bindings"
    else if (i == 155 or i == 157) "one binding"
    else if (i == 156) "one selected name"
    else if (i == 158) "four exchanges, 5 seconds per exchange, 64 KiB response"
    else if (i == 159 or i == 161 or i == 163 or i == 166 or i == 167) "10 pages, 100 items; 30 seconds; 1 MiB per body; 64 KiB JSON output"
    else if (i == 165) "32 distinct permissions; 30 seconds; 1 MiB response body; 64 KiB JSON output"
    else if ((i >= 168 and i <= 177) or i == 179 or i == 180) "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"
    else if (i >= CONNECTOR_FIRST and i < COUNT) "30 seconds; 1 MiB response body; 64 KiB JSON output"
    else "*"

  // The scope tag: which host or command family the entry belongs to.
  pure def groupAt(i: int): str =
    if (i == 149 or i == 150) "Service"
    else if (i >= KEY_LIST_AT and i < CONNECTOR_FIRST) "Managed"
    else if (i >= CONNECTOR_FIRST and i < COUNT) "Connector"
    else if (i == 98) "Topic"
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
    else if (i >= 119 and i <= 123) "Storage"
    else if (i == 124) "Events"
    else if (i == 125) "Hook"
    else if (i >= 126 and i <= 129) "Search_Index"
    else if (i >= 130 and i <= 138) "Routine"
    else if (i >= 139 and i <= 141) "Handover"
    else if (i >= 142 and i <= 147) "Work"
    else if (i == 148) "Durable"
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
    "NOKO.WORKER.INSPECT", "noko.workflow.reconcil", "noko.workflow.reconcile ", "NOKO.WORKFLOW.RECONCILE",
    "noko.storage", "noko.storage.PUT", "noko.storage.put ", "noko.storage.s3",
    "noko.events.reconcil", "noko.events.reconcile.retry", "noko.hook", "noko.hook.intake ", "NOKO.HOOK.INTAKE",
    "noko.search-index", "noko.search-index.", "noko.search-index.query ",
    "noko.routine", "noko.routine.", "noko.routine.serve ", "NOKO.ROUTINE.SERVE",
    "noko.service", "noko.service.", "noko.service.discover ", "noko.service.serve ",
    "NOKO.SERVICE.DISCOVER", "NOKO.SERVICE.SERVE",
    "noko.service.key.list ", "NOKO.SERVICE.KEY.LIST",
    "noko.connector.google-service", "noko.connector.google-service.projects.list ",
    "noko.connector.google-service.PROJECTS.LIST"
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
    (hit and ordinal >= 115 and ordinal <= 118) implies and {
      group == "Worker", grant != "*", effects != "*", result == "Json", bound != "*",
    },
    // Storage follows worker placement and pins no wildcard.
    find("noko.storage.put") == 119,
    find("noko.storage.get") == 120,
    find("noko.storage.head") == 121,
    find("noko.storage.list") == 122,
    find("noko.storage.delete") == 123,
    (hit and ordinal >= STORAGE_FIRST and ordinal < RECONCILE_AT) implies and {
      group == "Storage", grant != "*", effects != "*", result != "*", bound != "*",
    },
    // The two event additions follow storage and pin no wildcard.
    find("noko.events.reconcile") == RECONCILE_AT,
    find("noko.hook.intake") == HOOK_AT,
    (hit and ordinal == RECONCILE_AT) implies and {
      id == "noko.events.reconcile", group == "Events", grant == "Store_Write",
      effects == "Reads_Store,Writes_Store", result == "Json", bound == "one event per request",
    },
    (hit and ordinal == HOOK_AT) implies and {
      id == "noko.hook.intake", group == "Hook", grant == "Loopback",
      effects == "Reads_Store,Writes_Store,Listens", result == "Json", bound == "body at most 32768",
    },
    // The search index and then the routine registry close the table.
    find("noko.search-index.rebuild") == INDEX_FIRST,
    find("noko.search-index.sync") == INDEX_FIRST + 1,
    find("noko.search-index.status") == INDEX_FIRST + 2,
    find("noko.search-index.query") == INDEX_FIRST + 3,
    (hit and ordinal >= INDEX_FIRST and ordinal < ROUTINE_FIRST) implies and {
      group == "Search_Index", grant != "*", effects != "*", result == "Report", bound != "*",
    },
    find("noko.routine.create") == ROUTINE_FIRST,
    find("noko.routine.inspect") == ROUTINE_FIRST + 1,
    find("noko.routine.list") == ROUTINE_FIRST + 2,
    find("noko.routine.disable") == ROUTINE_FIRST + 3,
    find("noko.routine.set-status") == ROUTINE_FIRST + 4,
    find("noko.routine.set-overlap-policy") == ROUTINE_FIRST + 5,
    find("noko.routine.complete") == ROUTINE_FIRST + 6,
    find("noko.routine.delete") == ROUTINE_FIRST + 7,
    find("noko.routine.serve") == ROUTINE_FIRST + 8,
    (hit and ordinal >= ROUTINE_FIRST and ordinal < DELIVERABLE_FIRST) implies and {
      group == "Routine", grant != "*", effects != "*", result != "*", bound != "*",
    },
    // The nine work rows keep their places and pin no wildcard. Only the record
    // and the four hierarchy edits write.
    find("noko.work.deliverable-record") == DELIVERABLE_FIRST,
    find("noko.work.deliverable-list") == DELIVERABLE_FIRST + 1,
    find("noko.work.deliverable-verify") == DELIVERABLE_FIRST + 2,
    find("noko.work.tree") == TREE_FIRST,
    find("noko.work.dependencies") == TREE_FIRST + 1,
    find("noko.work.unlink") == TREE_FIRST + 2,
    find("noko.work.depend") == TREE_FIRST + 3,
    find("noko.work.undepend") == TREE_FIRST + 4,
    find("noko.work.unblock") == TREE_FIRST + 5,
    (hit and ordinal >= DELIVERABLE_FIRST and ordinal < WORKFLOW_RECONCILE_AT) implies and {
      group == (if (ordinal < TREE_FIRST) "Handover" else "Work"), grant != "*", effects != "*",
      result == "Report", bound != "*",
      (grant == "Store_Write") == (ordinal == DELIVERABLE_FIRST or ordinal >= TREE_FIRST + 2),
    },
    // Manual reconcile only reads and writes the store.
    find("noko.workflow.reconcile") == WORKFLOW_RECONCILE_AT,
    (hit and ordinal == WORKFLOW_RECONCILE_AT) implies and {
      id == "noko.workflow.reconcile", group == "Durable", grant == "Store_Write",
      effects == "Reads_Store,Writes_Store", result == "Json", bound != "*",
    },
    // The two service catalog commands neither write nor launch.
    find("noko.service.discover") == SERVICE_FIRST,
    find("noko.service.serve") == SERVICE_FIRST + 1,
    (hit and ordinal >= SERVICE_FIRST and ordinal < KEY_LIST_AT) implies and {
      group == "Service", bound != "*",
      grant == (if (ordinal == SERVICE_FIRST) "None" else "Loopback"),
      effects == (if (ordinal == SERVICE_FIRST) "Reads_Local" else "Reads_Local,Listens"),
      result == (if (ordinal == SERVICE_FIRST) "Json" else "Stream"),
    },
    find("noko.service.key.list") == KEY_LIST_AT,
    (hit and ordinal == KEY_LIST_AT) implies and {
      id == "noko.service.key.list", group == "Managed", grant == "Store_Write",
      effects == "Reads_Store,Writes_Store", result == "Json", bound == "4096 grants",
    },
    find("noko.serve.client.enroll") == 152,
    find("noko.serve.client.status") == 158,
    (hit and ordinal >= 152 and ordinal < CONNECTOR_FIRST) implies and {
      group == "Managed", result == "Json", bound != "*",
      effects == (if (ordinal == 152) "Reads_Profile,Writes_Profile,Network"
        else if (ordinal == 154 or ordinal == 155) "Reads_Profile"
        else if (ordinal == 158) "Reads_Profile,Network" else "Reads_Profile,Writes_Profile"),
      grant == (if (ordinal == 154 or ordinal == 155) "None"
        else if (ordinal == 158) "Loopback" else "Profile_Write"),
    },
    length(CONNECTOR_GRANTS) == COUNT - CONNECTOR_FIRST,
    find("noko.connector.google-service.projects.list") == CONNECTOR_FIRST,
    find("noko.connector.google-service.billing.unlink") == COUNT - 1,
    (hit and ordinal >= CONNECTOR_FIRST) implies and {
      group == "Connector", result == "Json", bound != "*",
      grant == nth(CONNECTOR_GRANTS, ordinal - CONNECTOR_FIRST),
      effects == "Reads_Store,Writes_Store,Network",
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

  run storage_run = init
    .then(lookupKey("noko.storage.put"))
    .expect(row(119, "noko.storage.put", "Storage", "Store_Write", "Reads_Local,Reads_Store,Writes_Store", "Line", "body up to 1 MiB and the grant ceiling; key up to 1024 bytes and 64 components"))
    .then(selectIdx(119))
    .expect(row(119, "noko.storage.put", "Storage", "Store_Write", "Reads_Local,Reads_Store,Writes_Store", "Line", "body up to 1 MiB and the grant ceiling; key up to 1024 bytes and 64 components"))
    .then(lookupKey("noko.storage.get"))
    .expect(row(120, "noko.storage.get", "Storage", "Store_Read", "Reads_Store", "Stream", "object up to 1 MiB and the grant ceiling; key up to 1024 bytes and 64 components"))
    .then(selectIdx(120))
    .expect(row(120, "noko.storage.get", "Storage", "Store_Read", "Reads_Store", "Stream", "object up to 1 MiB and the grant ceiling; key up to 1024 bytes and 64 components"))
    .then(lookupKey("noko.storage.head"))
    .expect(row(121, "noko.storage.head", "Storage", "Store_Read", "Reads_Store", "Line", "key up to 1024 bytes and 64 components"))
    .then(selectIdx(121))
    .expect(row(121, "noko.storage.head", "Storage", "Store_Read", "Reads_Store", "Line", "key up to 1024 bytes and 64 components"))
    .then(lookupKey("noko.storage.list"))
    .expect(row(122, "noko.storage.list", "Storage", "Store_Read", "Reads_Store", "Report", "limit 1 to 100, default 100; tree up to 4096 entries and 64 MiB"))
    .then(selectIdx(122))
    .expect(row(122, "noko.storage.list", "Storage", "Store_Read", "Reads_Store", "Report", "limit 1 to 100, default 100; tree up to 4096 entries and 64 MiB"))
    .then(lookupKey("noko.storage.delete"))
    .expect(row(123, "noko.storage.delete", "Storage", "Store_Write", "Reads_Store,Writes_Store", "Line", "key up to 1024 bytes and 64 components; an unknown outcome is never retried"))
    .then(selectIdx(123))
    .expect(row(123, "noko.storage.delete", "Storage", "Store_Write", "Reads_Store,Writes_Store", "Line", "key up to 1024 bytes and 64 components; an unknown outcome is never retried"))

  run reconcile_run = init
    .then(lookupKey("noko.events.reconcile"))
    .expect(row(124, "noko.events.reconcile", "Events", "Store_Write", "Reads_Store,Writes_Store", "Json", "one event per request"))
    .then(selectIdx(124))
    .expect(row(124, "noko.events.reconcile", "Events", "Store_Write", "Reads_Store,Writes_Store", "Json", "one event per request"))

  run hook_run = init
    .then(lookupKey("noko.hook.intake"))
    .expect(row(125, "noko.hook.intake", "Hook", "Loopback", "Reads_Store,Writes_Store,Listens", "Json", "body at most 32768"))
    .then(selectIdx(125))
    .expect(row(125, "noko.hook.intake", "Hook", "Loopback", "Reads_Store,Writes_Store,Listens", "Json", "body at most 32768"))

  run search_index_run = init
    .then(lookupKey("noko.search-index.rebuild"))
    .expect(row(126, "noko.search-index.rebuild", "Search_Index", "Store_Write", "Reads_Store,Writes_Store", "Report", "derived and rebuildable; no network"))
    .then(selectIdx(126))
    .expect(row(126, "noko.search-index.rebuild", "Search_Index", "Store_Write", "Reads_Store,Writes_Store", "Report", "derived and rebuildable; no network"))
    .then(lookupKey("noko.search-index.sync"))
    .expect(row(127, "noko.search-index.sync", "Search_Index", "Store_Write", "Reads_Store,Writes_Store", "Report", "derived and rebuildable; no network"))
    .then(selectIdx(127))
    .expect(row(127, "noko.search-index.sync", "Search_Index", "Store_Write", "Reads_Store,Writes_Store", "Report", "derived and rebuildable; no network"))
    .then(lookupKey("noko.search-index.status"))
    .expect(row(128, "noko.search-index.status", "Search_Index", "None", "Reads_Store", "Report", "derived and rebuildable; no network"))
    .then(selectIdx(128))
    .expect(row(128, "noko.search-index.status", "Search_Index", "None", "Reads_Store", "Report", "derived and rebuildable; no network"))
    .then(lookupKey("noko.search-index.query"))
    .expect(row(129, "noko.search-index.query", "Search_Index", "None", "Reads_Store", "Report", "query 1..4096 bytes, limit 1..50, local lexical coverage only"))
    .then(selectIdx(129))
    .expect(row(129, "noko.search-index.query", "Search_Index", "None", "Reads_Store", "Report", "query 1..4096 bytes, limit 1..50, local lexical coverage only"))

  run routine_run = init
    .then(lookupKey("noko.routine.create"))
    .expect(row(130, "noko.routine.create", "Routine", "Store_Write", "Reads_Store,Writes_Store", "Json", "N divides 60"))
    .then(selectIdx(130))
    .expect(row(130, "noko.routine.create", "Routine", "Store_Write", "Reads_Store,Writes_Store", "Json", "N divides 60"))
    .then(lookupKey("noko.routine.inspect"))
    .expect(row(131, "noko.routine.inspect", "Routine", "None", "Reads_Store", "Json", "one record"))
    .then(selectIdx(131))
    .expect(row(131, "noko.routine.inspect", "Routine", "None", "Reads_Store", "Json", "one record"))
    .then(lookupKey("noko.routine.list"))
    .expect(row(132, "noko.routine.list", "Routine", "None", "Reads_Store", "Json", "N is 1 to 1000"))
    .then(selectIdx(132))
    .expect(row(132, "noko.routine.list", "Routine", "None", "Reads_Store", "Json", "N is 1 to 1000"))
    .then(lookupKey("noko.routine.disable"))
    .expect(row(133, "noko.routine.disable", "Routine", "Store_Write", "Reads_Store,Writes_Store", "Json", "active only"))
    .then(selectIdx(133))
    .expect(row(133, "noko.routine.disable", "Routine", "Store_Write", "Reads_Store,Writes_Store", "Json", "active only"))
    .then(lookupKey("noko.routine.set-status"))
    .expect(row(134, "noko.routine.set-status", "Routine", "Store_Write", "Reads_Store,Writes_Store", "Json", "completed is terminal"))
    .then(selectIdx(134))
    .expect(row(134, "noko.routine.set-status", "Routine", "Store_Write", "Reads_Store,Writes_Store", "Json", "completed is terminal"))
    .then(lookupKey("noko.routine.set-overlap-policy"))
    .expect(row(135, "noko.routine.set-overlap-policy", "Routine", "Store_Write", "Reads_Store,Writes_Store", "Json", "caps only with queue or concurrent"))
    .then(selectIdx(135))
    .expect(row(135, "noko.routine.set-overlap-policy", "Routine", "Store_Write", "Reads_Store,Writes_Store", "Json", "caps only with queue or concurrent"))
    .then(lookupKey("noko.routine.complete"))
    .expect(row(136, "noko.routine.complete", "Routine", "Store_Write", "Reads_Store,Writes_Store", "Json", "terminal until delete"))
    .then(selectIdx(136))
    .expect(row(136, "noko.routine.complete", "Routine", "Store_Write", "Reads_Store,Writes_Store", "Json", "terminal until delete"))
    .then(lookupKey("noko.routine.delete"))
    .expect(row(137, "noko.routine.delete", "Routine", "Store_Write", "Reads_Store,Writes_Store", "Json", "permanent"))
    .then(selectIdx(137))
    .expect(row(137, "noko.routine.delete", "Routine", "Store_Write", "Reads_Store,Writes_Store", "Json", "permanent"))
    .then(lookupKey("noko.routine.serve"))
    .expect(row(138, "noko.routine.serve", "Routine", "Loopback", "Reads_Store,Writes_Store,Listens", "Stream", "one request, 60 seconds, 64 KiB response"))
    .then(selectIdx(138))
    .expect(row(138, "noko.routine.serve", "Routine", "Loopback", "Reads_Store,Writes_Store,Listens", "Stream", "one request, 60 seconds, 64 KiB response"))

  run deliverable_run = init
    .then(lookupKey("noko.work.deliverable-record"))
    .expect(row(139, "noko.work.deliverable-record", "Handover", "Store_Write", "Reads_Store,Writes_Store", "Report", "4096 rows"))
    .then(selectIdx(139))
    .expect(row(139, "noko.work.deliverable-record", "Handover", "Store_Write", "Reads_Store,Writes_Store", "Report", "4096 rows"))
    .then(lookupKey("noko.work.deliverable-list"))
    .expect(row(140, "noko.work.deliverable-list", "Handover", "None", "Reads_Store", "Report", "32 rows per page"))
    .then(selectIdx(140))
    .expect(row(140, "noko.work.deliverable-list", "Handover", "None", "Reads_Store", "Report", "32 rows per page"))
    .then(lookupKey("noko.work.deliverable-verify"))
    .expect(row(141, "noko.work.deliverable-verify", "Handover", "None", "Reads_Store", "Report", "at most 4096 bytes"))
    .then(selectIdx(141))
    .expect(row(141, "noko.work.deliverable-verify", "Handover", "None", "Reads_Store", "Report", "at most 4096 bytes"))

  run hierarchy_run = init
    .then(lookupKey("noko.work.tree"))
    .expect(row(142, "noko.work.tree", "Work", "None", "Reads_Store", "Report", "DEPTH 0 to 4095"))
    .then(selectIdx(142))
    .expect(row(142, "noko.work.tree", "Work", "None", "Reads_Store", "Report", "DEPTH 0 to 4095"))
    .then(lookupKey("noko.work.dependencies"))
    .expect(row(143, "noko.work.dependencies", "Work", "None", "Reads_Store", "Report", "one task of the selected topic"))
    .then(selectIdx(143))
    .expect(row(143, "noko.work.dependencies", "Work", "None", "Reads_Store", "Report", "one task of the selected topic"))
    .then(lookupKey("noko.work.unlink"))
    .expect(row(144, "noko.work.unlink", "Work", "Store_Write", "Reads_Store,Writes_Store", "Report", "exact directed link"))
    .then(selectIdx(144))
    .expect(row(144, "noko.work.unlink", "Work", "Store_Write", "Reads_Store,Writes_Store", "Report", "exact directed link"))
    .then(lookupKey("noko.work.depend"))
    .expect(row(145, "noko.work.depend", "Work", "Store_Write", "Reads_Store,Writes_Store", "Report", "4096 prerequisites"))
    .then(selectIdx(145))
    .expect(row(145, "noko.work.depend", "Work", "Store_Write", "Reads_Store,Writes_Store", "Report", "4096 prerequisites"))
    .then(lookupKey("noko.work.undepend"))
    .expect(row(146, "noko.work.undepend", "Work", "Store_Write", "Reads_Store,Writes_Store", "Report", "exact prerequisite must exist"))
    .then(selectIdx(146))
    .expect(row(146, "noko.work.undepend", "Work", "Store_Write", "Reads_Store,Writes_Store", "Report", "exact prerequisite must exist"))
    .then(lookupKey("noko.work.unblock"))
    .expect(row(147, "noko.work.unblock", "Work", "Store_Write", "Reads_Store,Writes_Store", "Report", "every transitive prerequisite done"))
    .then(selectIdx(147))
    .expect(row(147, "noko.work.unblock", "Work", "Store_Write", "Reads_Store,Writes_Store", "Report", "every transitive prerequisite done"))

  run workflow_reconcile_run = init
    .then(lookupKey("noko.workflow.reconcile"))
    .expect(row(148, "noko.workflow.reconcile", "Durable", "Store_Write", "Reads_Store,Writes_Store", "Json", "positive decimals; HEAD, OP and HASH are 64 lowercase hex digits"))
    .then(selectIdx(148))
    .expect(row(148, "noko.workflow.reconcile", "Durable", "Store_Write", "Reads_Store,Writes_Store", "Json", "positive decimals; HEAD, OP and HASH are 64 lowercase hex digits"))


  run service_run = init
    .then(lookupKey("noko.service.discover"))
    .expect(row(149, "noko.service.discover", "Service", "None", "Reads_Local", "Json", "root path up to 1024 bytes, up to 16 --scope operands, 128 operations, 32 sources, 4 MiB total"))
    .then(selectIdx(149))
    .expect(row(149, "noko.service.discover", "Service", "None", "Reads_Local", "Json", "root path up to 1024 bytes, up to 16 --scope operands, 128 operations, 32 sources, 4 MiB total"))
    .then(lookupKey("noko.service.serve"))
    .expect(row(150, "noko.service.serve", "Service", "Loopback", "Reads_Local,Listens", "Stream", "one request, 5 seconds (hard alarm 6), 16 KiB body, 8 KiB document, depth 7, 64 selections, 256 KiB response"))
    .then(selectIdx(150))
    .expect(row(150, "noko.service.serve", "Service", "Loopback", "Reads_Local,Listens", "Stream", "one request, 5 seconds (hard alarm 6), 16 KiB body, 8 KiB document, depth 7, 64 selections, 256 KiB response"))

  run key_list_run = init
    .then(lookupKey("noko.service.key.list")).expect(row(151, "noko.service.key.list", "Managed", "Store_Write", "Reads_Store,Writes_Store", "Json", "4096 grants"))
    .then(selectIdx(151)).expect(row(151, "noko.service.key.list", "Managed", "Store_Write", "Reads_Store,Writes_Store", "Json", "4096 grants"))

  run client_run = init
    .then(lookupKey("noko.serve.client.enroll")).expect(row(152, "noko.serve.client.enroll", "Managed", "Profile_Write", "Reads_Profile,Writes_Profile,Network", "Json", "32 bindings, 88-byte frame, 5 seconds per exchange, 64 KiB response"))
    .then(selectIdx(152)).expect(row(152, "noko.serve.client.enroll", "Managed", "Profile_Write", "Reads_Profile,Writes_Profile,Network", "Json", "32 bindings, 88-byte frame, 5 seconds per exchange, 64 KiB response"))
    .then(lookupKey("noko.serve.client.save")).expect(row(153, "noko.serve.client.save", "Managed", "Profile_Write", "Reads_Profile,Writes_Profile", "Json", "32 bindings, 63-byte name"))
    .then(selectIdx(153)).expect(row(153, "noko.serve.client.save", "Managed", "Profile_Write", "Reads_Profile,Writes_Profile", "Json", "32 bindings, 63-byte name"))
    .then(lookupKey("noko.serve.client.list")).expect(row(154, "noko.serve.client.list", "Managed", "None", "Reads_Profile", "Json", "32 bindings"))
    .then(selectIdx(154)).expect(row(154, "noko.serve.client.list", "Managed", "None", "Reads_Profile", "Json", "32 bindings"))
    .then(lookupKey("noko.serve.client.show")).expect(row(155, "noko.serve.client.show", "Managed", "None", "Reads_Profile", "Json", "one binding"))
    .then(selectIdx(155)).expect(row(155, "noko.serve.client.show", "Managed", "None", "Reads_Profile", "Json", "one binding"))
    .then(lookupKey("noko.serve.client.use")).expect(row(156, "noko.serve.client.use", "Managed", "Profile_Write", "Reads_Profile,Writes_Profile", "Json", "one selected name"))
    .then(selectIdx(156)).expect(row(156, "noko.serve.client.use", "Managed", "Profile_Write", "Reads_Profile,Writes_Profile", "Json", "one selected name"))
    .then(lookupKey("noko.serve.client.remove")).expect(row(157, "noko.serve.client.remove", "Managed", "Profile_Write", "Reads_Profile,Writes_Profile", "Json", "one binding"))
    .then(selectIdx(157)).expect(row(157, "noko.serve.client.remove", "Managed", "Profile_Write", "Reads_Profile,Writes_Profile", "Json", "one binding"))
    .then(lookupKey("noko.serve.client.status")).expect(row(158, "noko.serve.client.status", "Managed", "Loopback", "Reads_Profile,Network", "Json", "four exchanges, 5 seconds per exchange, 64 KiB response"))
    .then(selectIdx(158)).expect(row(158, "noko.serve.client.status", "Managed", "Loopback", "Reads_Profile,Network", "Json", "four exchanges, 5 seconds per exchange, 64 KiB response"))
    .then(lookupKey("noko.serve.client")).expect(not(hit) and safe)
    .then(lookupKey("noko.serve.client.status ")).expect(not(hit) and safe)
    .then(lookupKey("NOKO.SERVE.CLIENT.STATUS")).expect(not(hit) and safe)
    .then(selectIdx(159)).expect(hit and ordinal == 159 and id == "noko.connector.google-service.projects.list" and safe)
    .then(selectIdx(COUNT)).expect(not(hit) and safe)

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
    .then(lookupKey("noko.workflow.reconcil")).expect(not(hit) and safe)
    .then(lookupKey("noko.workflow.reconcile ")).expect(not(hit) and safe)
    .then(lookupKey("NOKO.WORKFLOW.RECONCILE")).expect(not(hit) and safe)

  // Near misses of the later rows. A separate run keeps each `.then` chain short,
  // because every link nests the expression one level deeper.
  run near_miss_added_run = init
    .then(lookupKey("noko.storage")).expect(not(hit) and safe)
    .then(lookupKey("noko.storage.PUT")).expect(not(hit) and safe)
    .then(lookupKey("noko.storage.put ")).expect(not(hit) and safe)
    .then(lookupKey("noko.storage.s3")).expect(not(hit) and safe)
    .then(lookupKey("noko.events.reconcil")).expect(not(hit) and safe)
    .then(lookupKey("noko.events.reconcile.retry")).expect(not(hit) and safe)
    .then(lookupKey("noko.hook")).expect(not(hit) and safe)
    .then(lookupKey("noko.hook.intake ")).expect(not(hit) and safe)
    .then(lookupKey("NOKO.HOOK.INTAKE")).expect(not(hit) and safe)
    .then(lookupKey("noko.search-index")).expect(not(hit) and safe)
    .then(lookupKey("noko.search-index.")).expect(not(hit) and safe)
    .then(lookupKey("noko.search-index.query ")).expect(not(hit) and safe)
    .then(lookupKey("noko.routine")).expect(not(hit) and safe)
    .then(lookupKey("noko.routine.")).expect(not(hit) and safe)
    .then(lookupKey("noko.routine.serve ")).expect(not(hit) and safe)
    .then(lookupKey("NOKO.ROUTINE.SERVE")).expect(not(hit) and safe)
    .then(lookupKey("noko.service")).expect(not(hit) and safe)
    .then(lookupKey("noko.service.")).expect(not(hit) and safe)
    .then(lookupKey("noko.service.discover ")).expect(not(hit) and safe)
    .then(lookupKey("noko.service.serve ")).expect(not(hit) and safe)
    .then(lookupKey("NOKO.SERVICE.DISCOVER")).expect(not(hit) and safe)
    .then(lookupKey("NOKO.SERVICE.SERVE")).expect(not(hit) and safe)

  run key_list_miss_run = init
    .then(lookupKey("noko.service.key.list ")).expect(not(hit) and safe)
    .then(lookupKey("NOKO.SERVICE.KEY.LIST")).expect(not(hit) and safe)

  run invalid_index_run = init
    .then(selectIdx(-1)).expect(not(hit) and ordinal == -1 and safe)
    .then(selectIdx(COUNT)).expect(not(hit) and ordinal == -1 and safe)
    .then(selectIdx(COUNT + 1)).expect(not(hit) and ordinal == -1 and safe)
    .then(selectIdx(151)).expect(row(151, "noko.service.key.list", "Managed", "Store_Write", "Reads_Store,Writes_Store", "Json", "4096 grants"))
    .then(selectIdx(150)).expect(hit and ordinal == 150 and id == "noko.service.serve" and safe)
    .then(selectIdx(147)).expect(hit and ordinal == 147 and id == "noko.work.unblock" and safe)
    .then(selectIdx(140)).expect(hit and ordinal == 140 and id == "noko.work.deliverable-list" and safe)
    .then(selectIdx(139)).expect(hit and ordinal == 139 and id == "noko.work.deliverable-record" and safe)
    .then(selectIdx(138)).expect(hit and ordinal == 138 and id == "noko.routine.serve" and safe)
    .then(selectIdx(130)).expect(hit and ordinal == 130 and id == "noko.routine.create" and safe)
    .then(selectIdx(129)).expect(hit and ordinal == 129 and id == "noko.search-index.query" and safe)
    .then(selectIdx(126)).expect(hit and ordinal == 126 and id == "noko.search-index.rebuild" and safe)
    .then(selectIdx(125)).expect(hit and ordinal == 125 and id == "noko.hook.intake" and safe)
    .then(selectIdx(124)).expect(hit and ordinal == 124 and id == "noko.events.reconcile" and safe)
    .then(selectIdx(123)).expect(hit and ordinal == 123 and id == "noko.storage.delete" and safe)
    .then(selectIdx(120)).expect(hit and ordinal == 120 and id == "noko.storage.get" and safe)
    .then(selectIdx(119)).expect(hit and ordinal == 119 and id == "noko.storage.put" and safe)
    .then(selectIdx(118)).expect(hit and ordinal == 118 and id == "noko.worker.inspect" and safe)
    .then(selectIdx(115)).expect(hit and ordinal == 115 and id == "noko.worker.classify" and safe)
    .then(selectIdx(114)).expect(hit and ordinal == 114 and id == "noko.drone" and safe)
    .then(selectIdx(108)).expect(hit and ordinal == 108 and id == "noko.service.key.issue" and safe)
    .then(selectIdx(107)).expect(hit and ordinal == 107 and safe)
    .then(selectIdx(0)).expect(hit and id == "noko.cli.version" and safe)

  run connector_1_run = init
    .then(lookupKey("noko.connector.google-service.projects.list")).expect(row(159, "noko.connector.google-service.projects.list", "Connector", "projects.list", "Reads_Store,Writes_Store,Network", "Json", "10 pages, 100 items; 30 seconds; 1 MiB per body; 64 KiB JSON output"))
    .then(selectIdx(159)).expect(row(159, "noko.connector.google-service.projects.list", "Connector", "projects.list", "Reads_Store,Writes_Store,Network", "Json", "10 pages, 100 items; 30 seconds; 1 MiB per body; 64 KiB JSON output"))
    .then(lookupKey("noko.connector.google-service.projects.get")).expect(row(160, "noko.connector.google-service.projects.get", "Connector", "projects.get", "Reads_Store,Writes_Store,Network", "Json", "30 seconds; 1 MiB response body; 64 KiB JSON output"))
    .then(selectIdx(160)).expect(row(160, "noko.connector.google-service.projects.get", "Connector", "projects.get", "Reads_Store,Writes_Store,Network", "Json", "30 seconds; 1 MiB response body; 64 KiB JSON output"))
    .then(lookupKey("noko.connector.google-service.services.list")).expect(row(161, "noko.connector.google-service.services.list", "Connector", "services.list", "Reads_Store,Writes_Store,Network", "Json", "10 pages, 100 items; 30 seconds; 1 MiB per body; 64 KiB JSON output"))
    .then(selectIdx(161)).expect(row(161, "noko.connector.google-service.services.list", "Connector", "services.list", "Reads_Store,Writes_Store,Network", "Json", "10 pages, 100 items; 30 seconds; 1 MiB per body; 64 KiB JSON output"))
    .then(lookupKey("noko.connector.google-service.services.get")).expect(row(162, "noko.connector.google-service.services.get", "Connector", "services.get", "Reads_Store,Writes_Store,Network", "Json", "30 seconds; 1 MiB response body; 64 KiB JSON output"))
    .then(selectIdx(162)).expect(row(162, "noko.connector.google-service.services.get", "Connector", "services.get", "Reads_Store,Writes_Store,Network", "Json", "30 seconds; 1 MiB response body; 64 KiB JSON output"))
    .then(lookupKey("noko.connector.google-service.keys.list")).expect(row(163, "noko.connector.google-service.keys.list", "Connector", "keys.list", "Reads_Store,Writes_Store,Network", "Json", "10 pages, 100 items; 30 seconds; 1 MiB per body; 64 KiB JSON output"))
    .then(selectIdx(163)).expect(row(163, "noko.connector.google-service.keys.list", "Connector", "keys.list", "Reads_Store,Writes_Store,Network", "Json", "10 pages, 100 items; 30 seconds; 1 MiB per body; 64 KiB JSON output"))
    .then(lookupKey("noko.connector.google-service.keys.get")).expect(row(164, "noko.connector.google-service.keys.get", "Connector", "keys.get", "Reads_Store,Writes_Store,Network", "Json", "30 seconds; 1 MiB response body; 64 KiB JSON output"))
    .then(selectIdx(164)).expect(row(164, "noko.connector.google-service.keys.get", "Connector", "keys.get", "Reads_Store,Writes_Store,Network", "Json", "30 seconds; 1 MiB response body; 64 KiB JSON output"))
    .then(lookupKey("noko.connector.google-service")).expect(not(hit) and safe)
    .then(lookupKey("noko.connector.google-service.projects.list ")).expect(not(hit) and safe)
    .then(lookupKey("noko.connector.google-service.PROJECTS.LIST")).expect(not(hit) and safe)

  run connector_2_run = init
    .then(lookupKey("noko.connector.google-service.iam.test")).expect(row(165, "noko.connector.google-service.iam.test", "Connector", "iam.test", "Reads_Store,Writes_Store,Network", "Json", "32 distinct permissions; 30 seconds; 1 MiB response body; 64 KiB JSON output"))
    .then(selectIdx(165)).expect(row(165, "noko.connector.google-service.iam.test", "Connector", "iam.test", "Reads_Store,Writes_Store,Network", "Json", "32 distinct permissions; 30 seconds; 1 MiB response body; 64 KiB JSON output"))
    .then(lookupKey("noko.connector.google-service.quotas.list")).expect(row(166, "noko.connector.google-service.quotas.list", "Connector", "quotas.list", "Reads_Store,Writes_Store,Network", "Json", "10 pages, 100 items; 30 seconds; 1 MiB per body; 64 KiB JSON output"))
    .then(selectIdx(166)).expect(row(166, "noko.connector.google-service.quotas.list", "Connector", "quotas.list", "Reads_Store,Writes_Store,Network", "Json", "10 pages, 100 items; 30 seconds; 1 MiB per body; 64 KiB JSON output"))
    .then(lookupKey("noko.connector.google-service.overrides.list")).expect(row(167, "noko.connector.google-service.overrides.list", "Connector", "overrides.list", "Reads_Store,Writes_Store,Network", "Json", "10 pages, 100 items; 30 seconds; 1 MiB per body; 64 KiB JSON output"))
    .then(selectIdx(167)).expect(row(167, "noko.connector.google-service.overrides.list", "Connector", "overrides.list", "Reads_Store,Writes_Store,Network", "Json", "10 pages, 100 items; 30 seconds; 1 MiB per body; 64 KiB JSON output"))
    .then(lookupKey("noko.connector.google-service.services.enable")).expect(row(168, "noko.connector.google-service.services.enable", "Connector", "services.enable", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(selectIdx(168)).expect(row(168, "noko.connector.google-service.services.enable", "Connector", "services.enable", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(lookupKey("noko.connector.google-service.overrides.create")).expect(row(169, "noko.connector.google-service.overrides.create", "Connector", "overrides.create", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(selectIdx(169)).expect(row(169, "noko.connector.google-service.overrides.create", "Connector", "overrides.create", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(lookupKey("noko.connector.google-service.overrides.update")).expect(row(170, "noko.connector.google-service.overrides.update", "Connector", "overrides.update", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(selectIdx(170)).expect(row(170, "noko.connector.google-service.overrides.update", "Connector", "overrides.update", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))

  run connector_3_run = init
    .then(lookupKey("noko.connector.google-service.overrides.delete")).expect(row(171, "noko.connector.google-service.overrides.delete", "Connector", "overrides.delete", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(selectIdx(171)).expect(row(171, "noko.connector.google-service.overrides.delete", "Connector", "overrides.delete", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(lookupKey("noko.connector.google-service.keys.create")).expect(row(172, "noko.connector.google-service.keys.create", "Connector", "keys.create", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(selectIdx(172)).expect(row(172, "noko.connector.google-service.keys.create", "Connector", "keys.create", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(lookupKey("noko.connector.google-service.keys.restrict")).expect(row(173, "noko.connector.google-service.keys.restrict", "Connector", "keys.restrict", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(selectIdx(173)).expect(row(173, "noko.connector.google-service.keys.restrict", "Connector", "keys.restrict", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(lookupKey("noko.connector.google-service.projects.delete")).expect(row(174, "noko.connector.google-service.projects.delete", "Connector", "projects.delete", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(selectIdx(174)).expect(row(174, "noko.connector.google-service.projects.delete", "Connector", "projects.delete", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(lookupKey("noko.connector.google-service.projects.restore")).expect(row(175, "noko.connector.google-service.projects.restore", "Connector", "projects.restore", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(selectIdx(175)).expect(row(175, "noko.connector.google-service.projects.restore", "Connector", "projects.restore", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(lookupKey("noko.connector.google-service.keys.delete")).expect(row(176, "noko.connector.google-service.keys.delete", "Connector", "keys.delete", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(selectIdx(176)).expect(row(176, "noko.connector.google-service.keys.delete", "Connector", "keys.delete", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))

  run connector_4_run = init
    .then(lookupKey("noko.connector.google-service.keys.restore")).expect(row(177, "noko.connector.google-service.keys.restore", "Connector", "keys.restore", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(selectIdx(177)).expect(row(177, "noko.connector.google-service.keys.restore", "Connector", "keys.restore", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(lookupKey("noko.connector.google-service.billing.get")).expect(row(178, "noko.connector.google-service.billing.get", "Connector", "billing.get", "Reads_Store,Writes_Store,Network", "Json", "30 seconds; 1 MiB response body; 64 KiB JSON output"))
    .then(selectIdx(178)).expect(row(178, "noko.connector.google-service.billing.get", "Connector", "billing.get", "Reads_Store,Writes_Store,Network", "Json", "30 seconds; 1 MiB response body; 64 KiB JSON output"))
    .then(lookupKey("noko.connector.google-service.billing.link")).expect(row(179, "noko.connector.google-service.billing.link", "Connector", "billing.link", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(selectIdx(179)).expect(row(179, "noko.connector.google-service.billing.link", "Connector", "billing.link", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(lookupKey("noko.connector.google-service.billing.unlink")).expect(row(180, "noko.connector.google-service.billing.unlink", "Connector", "billing.unlink", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
    .then(selectIdx(180)).expect(row(180, "noko.connector.google-service.billing.unlink", "Connector", "billing.unlink", "Reads_Store,Writes_Store,Network", "Json", "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"))
}
