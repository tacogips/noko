// Independent history of the shared usage settlement over every Miko vendor.
// Each state records the operation inputs so that the replay package can drive
// production from init through every step. One integer value stands for every
// present field of a sample. Its cost is value * 250000000 nanodollars.
module Settlement {
  type Slot = { phase: str, vendor: str, present: Set[str], value: int }
  type View = {
    status: str,
    sealed: int,
    pending: int,
    known: str -> int,
    total: str -> int,
    sum: str -> int,
    complete: str -> bool
  }

  pure val VENDORS: Set[str] = Set("claude", "codex", "antigravity", "pi-rpc", "cursor-acp", "kiro-acp",
    "opencode-acp", "muse-acp", "cursor", "cursor-api", "openai", "anthropic", "gemini", "openrouter")
  pure val TRANSPORTS: Set[str] = Set("claude-stream", "codex-app-server", "acp", "pi-rpc", "cursor-cli", "http")
  pure val MEASURES: Set[str] = Set("input", "output", "cached", "total", "reasoning", "cost")
  pure val SAMPLE: Set[str] = MEASURES.union(Set("context_used", "window"))
  pure val SERIALS: Set[int] = 1.to(14).union(Set(256))
  pure val EMPTY: Slot = { phase: "empty", vendor: "", present: Set(), value: 0 }

  pure def transportOf(v: str): str =
    if (v == "claude") "claude-stream"
    else if (v == "codex") "codex-app-server"
    else if (v == "pi-rpc") "pi-rpc"
    else if (v == "cursor") "cursor-cli"
    else if (Set("cursor-api", "openai", "anthropic", "gemini", "openrouter").contains(v)) "http"
    else "acp"

  pure def styleOf(v: str): str = if (v == "cursor") "standalone" else "serial"

  pure def admits(flt: str, v: str): bool = VENDORS.contains(v) and (flt == "All" or flt == v)

  pure def summarize(m: int -> Slot, flt: str): View =
    val rows = m.keys().filter(k => m.get(k).phase == "sealed" and admits(flt, m.get(k).vendor))
    val waiting = m.keys().filter(k => m.get(k).phase == "open" and admits(flt, m.get(k).vendor))
    val reported = MEASURES.mapBy(x => rows.filter(k => m.get(k).present.contains(x)).size())
    {
      status: if (flt == "All" or VENDORS.contains(flt)) "Applied" else "Invalid_Argument",
      sealed: rows.size(),
      pending: waiting.size(),
      known: reported,
      total: MEASURES.mapBy(x => rows.size()),
      sum: MEASURES.mapBy(x => rows.filter(k => m.get(k).present.contains(x)).fold(0, (acc, k) => acc + m.get(k).value)),
      complete: MEASURES.mapBy(x => rows.size() > 0 and reported.get(x) == rows.size() and waiting.size() == 0)
    }

  var slots: int -> Slot
  var opKind: str
  var opVendor: str
  var opSerial: int
  var opPresent: Set[str]
  var opValue: int
  var opBad: bool
  var opArg: str
  var outcome: str
  var view: View
  var shape: str
  var accepted: Set[int]

  action init = all {
    slots' = SERIALS.mapBy(s => EMPTY),
    opKind' = "init", opVendor' = "", opSerial' = 0, opPresent' = Set(), opValue' = 0,
    opBad' = false, opArg' = "", outcome' = "Applied",
    view' = summarize(SERIALS.mapBy(s => EMPTY), "All"), shape' = "serial", accepted' = Set()
  }

  action commit(kind: str, vendor: str, serial: int, present: Set[str], value: int, bad: bool,
      arg: str, result: str, after: int -> Slot, flt: str): bool = all {
    slots' = after,
    opKind' = kind, opVendor' = vendor, opSerial' = serial, opPresent' = present, opValue' = value,
    opBad' = bad, opArg' = arg, outcome' = result,
    view' = summarize(after, flt), shape' = styleOf(vendor),
    accepted' = if (kind == "settle" and result == "Applied") accepted.union(Set(serial)) else accepted
  }

  action settle(vendor: str, serial: int, present: Set[str], value: int, bad: bool): bool =
    val result =
      if (not(SERIALS.contains(serial))) "Unbound"
      else if (bad) "Invalid_Usage"
      else if (slots.get(serial).phase == "empty") "Applied"
      else if (slots.get(serial).vendor == vendor) "Duplicate"
      else "Wrong_Owner"
    val after =
      if (result == "Applied") slots.set(serial, { phase: "sealed", vendor: vendor, present: present, value: value })
      else slots
    commit("settle", vendor, serial, present, value, bad, "", result, after, "All")

  action redeliver(vendor: str, serial: int, present: Set[str], value: int): bool = all {
    SERIALS.contains(serial),
    slots.get(serial).phase == "sealed",
    val old = slots.get(serial)
    val result =
      if (old.vendor != vendor) "Wrong_Owner"
      else if (old.present == present and (present.size() == 0 or old.value == value)) "Duplicate"
      else "Conflict"
    commit("redeliver", vendor, serial, present, value, false, "", result, slots, "All")
  }

  // Reserve, observe sequence one, then offer a receipt of sequence zero.
  action stale(vendor: str, serial: int, present: Set[str], value: int): bool = all {
    SERIALS.contains(serial),
    slots.get(serial).phase == "empty",
    commit("stale", vendor, serial, present, value, false, "", "Stale",
      slots.set(serial, { phase: "open", vendor: vendor, present: present, value: value }), "All")
  }

  action mismatch(vendor: str, serial: int, transport: str): bool = all {
    SERIALS.contains(serial),
    transport != transportOf(vendor),
    commit("mismatch", vendor, serial, Set(), 0, false, transport, "Invalid_Key", slots, "All")
  }

  action query(flt: str): bool =
    commit("query", "", 0, Set(), 0, false, flt, summarize(slots, flt).status, slots, flt)

  action show(serial: int): bool = all {
    SERIALS.contains(serial),
    val old = slots.get(serial)
    val result = if (old.phase == "sealed") "Applied" else if (old.phase == "open") "Pending" else "Empty"
    commit("show", old.vendor, serial, Set(), 0, false, "", result, slots, "All")
  }

  action step = {
    nondet vendor = VENDORS.oneOf()
    nondet serial = Set(0, 1, 2, 3, 256, 257).oneOf()
    nondet present = SAMPLE.powerset().oneOf()
    nondet value = Set(0, 3, 7).oneOf()
    nondet bad = Set(false, false, true).oneOf()
    nondet transport = TRANSPORTS.oneOf()
    nondet flt = VENDORS.union(Set("All", "Invalid", "Bad")).oneOf()
    any {
      settle(vendor, serial, present, value, bad),
      redeliver(vendor, serial, present, value),
      stale(vendor, serial, present, value),
      mismatch(vendor, serial, transport),
      query(flt),
      show(serial)
    }
  }

  val invariant =
    view.sealed <= accepted.size()
    and summarize(slots, "All").sealed == accepted.size()
    and MEASURES.forall(x => view.known.get(x) <= view.total.get(x))

  run mapping_run = init
    .then(settle("claude", 1, Set("input"), 3, false))
    .then(settle("codex", 2, Set("input"), 3, false))
    .then(settle("antigravity", 3, Set("input"), 3, false))
    .then(settle("pi-rpc", 4, Set("input"), 3, false))
    .then(settle("cursor-acp", 5, Set("input"), 3, false))
    .then(settle("kiro-acp", 6, Set("input"), 3, false))
    .then(settle("opencode-acp", 7, Set("input"), 3, false))
    .then(settle("muse-acp", 8, Set("input"), 3, false))
    .then(settle("cursor", 9, Set("input"), 3, false))
    .then(settle("cursor-api", 10, Set("input"), 3, false))
    .then(settle("openai", 11, Set("input"), 3, false))
    .then(settle("anthropic", 12, Set("input"), 3, false))
    .then(settle("gemini", 13, Set("input"), 3, false))
    .then(settle("openrouter", 14, Set("input"), 3, false))
    .then(query("claude")).then(query("codex")).then(query("antigravity")).then(query("pi-rpc"))
    .then(query("cursor-acp")).then(query("kiro-acp")).then(query("opencode-acp")).then(query("muse-acp"))
    .then(query("cursor")).then(query("cursor-api")).then(query("openai")).then(query("anthropic"))
    .then(query("gemini")).then(query("openrouter"))
    .then(query("All"))
    .expect(view.sealed == 14 and view.sum.get("input") == 42 and view.complete.get("input"))

  run mixed_run = init
    .then(settle("claude", 1, Set("input", "output"), 3, false))
    .then(settle("gemini", 2, Set("input"), 7, false))
    .then(query("All"))
    .expect(view.sum.get("input") == 10 and view.complete.get("input") and not(view.complete.get("output")))

  run duplicate_run = init
    .then(settle("codex", 1, Set("input"), 7, false))
    .then(settle("codex", 1, Set("input"), 7, false))
    .then(settle("openai", 1, Set("input"), 7, false))
    .then(redeliver("codex", 1, Set("input"), 7))
    .then(redeliver("codex", 1, Set("input"), 3))
    .then(redeliver("openai", 1, Set("input"), 7))
    .expect(outcome == "Wrong_Owner" and view.sealed == 1 and view.sum.get("input") == 7)

  run stale_run = init
    .then(stale("muse-acp", 1, Set("input"), 3))
    .then(show(1))
    .then(query("muse-acp"))
    .expect(view.pending == 1)
    .then(query("codex"))
    .expect(view.pending == 0)

  run pair_run = init
    .then(mismatch("codex", 1, "claude-stream"))
    .then(mismatch("cursor-api", 2, "acp"))
    .expect(outcome == "Invalid_Key" and view.sealed == 0)

  run filter_run = init
    .then(settle("claude", 1, Set("input"), 3, false))
    .then(query("Invalid"))
    .expect(outcome == "Invalid_Argument" and view.sealed == 0)
    .then(query("Bad"))
    .expect(outcome == "Invalid_Argument" and view.sealed == 0)

  run limit_run = init
    .then(settle("kiro-acp", 0, Set("input"), 3, false))
    .then(settle("kiro-acp", 257, Set("input"), 3, false))
    .then(settle("kiro-acp", 1, Set("input"), 3, true))
    .expect(outcome == "Invalid_Usage" and view.sealed == 0)
    .then(settle("kiro-acp", 256, Set("input"), 3, false))
    .expect(outcome == "Applied" and view.sealed == 1)

  run cursor_run = init
    .then(settle("cursor", 1, SAMPLE, 3, false))
    .then(show(1))
    .then(settle("cursor-acp", 2, SAMPLE, 7, false))
    .then(show(2))
    .then(show(3))
    .expect(outcome == "Empty")

  run zero_run = init
    .then(settle("openrouter", 1, SAMPLE, 0, false))
    .then(show(1))
    .expect(view.complete.get("cost") and view.sum.get("cost") == 0)

  run missing_run = init
    .then(settle("anthropic", 1, Set(), 0, false))
    .then(show(1))
    .expect(view.sealed == 1 and not(view.complete.get("input")))
}
