// Quint model of `noko pdf info|pages|text` (design.md sections 3 to 14).
//
// Written from the design and proofs/Pdfcli.lean, independently of machine.odin,
// decide.odin and select.odin. One operation per step; the post-state records
// the operation and every input in `inp`, and every observable the replay
// compares. The model has its own interval arithmetic for `--pages`.
//
// A command line is abstracted as a record of facts (Cmd). The replay builds a
// real argv from the facts out of a static table, runs pdfcli.decide on it and
// compares the decision with the model's.
//
// Enumerations are strings spelled like the Odin enum members. `exitCode` is -1
// before Done. History variables (`hist`) copy the inputs that were ACCEPTED in
// the current process, for the invariant.
//
// Out of model scope: rendering, escaping, text transcoding, geometry
// arithmetic, real file and native behaviour, argument numbers. Package tests
// and tests/check.py cover them.
module pdfcli {
  // ---------------------------------------------------------------------
  // Types
  // ---------------------------------------------------------------------

  // hi == 0: open end. The replay renders "lo-hi", "lo-" (hi == 0) or "lo"
  // (lo == hi), with the integers written in plain decimal.
  type Item = { lo: int, hi: int }

  // route: "info" | "pages" | "text" | "top" | "other".
  // fault: "None" or one syntax fault; its tokens come first in argv, except
  //   missingValue, a trailing --pages (hasPages false).
  // file: "ok" | "missing" | "two" | "empty" | "dash" | "long" | "url" | "marker" | "afterTerm".
  // specForm: "ok" | "leadingZero" | "empty" | "trailingComma" | "space" | "sevenDigits".
  // maxText: 0 absent, 1 valid (4096), 2 invalid.
  type Cmd = {
    route: str, fault: str, help: bool, file: str,
    hasPages: bool, spec: List[Item], specForm: str, maxText: int
  }

  type Inp = {
    op: str, cmd: Cmd, status: str, bytes: int, header: bool, pages: int, ok: bool
  }

  type Dec = { kind: str, stop: str, code: str, command: str, maxBytes: int }

  type Hist = {
    cmd: Cmd, snapSt: str, snapBytes: int, snapHeader: bool,
    loadSt: str, loadPages: int, rendSt: str
  }

  type S = {
    phase: str, stop: str, command: str, stdout: str,
    opens: int, loads: int, publications: int, faults: int,
    pageCount: int, selected: int, selFirst: int, selSum: int,
    dcode: str, reqOk: bool, maxTextBytes: int, hist: Hist
  }

  // ---------------------------------------------------------------------
  // Constants (the model's own tables)
  // ---------------------------------------------------------------------

  val MAXP: int = 100000
  val MAXDOC: int = 100000
  val MAXSEL: int = 10000
  val MAXIN: int = 67108864
  val DEFAULT_TEXT: int = 1048576

  val CMD0: Cmd = {
    route: "info", fault: "None", help: false, file: "ok",
    hasPages: false, spec: List(), specForm: "ok", maxText: 0
  }

  val HIST_ZERO: Hist = {
    cmd: CMD0, snapSt: "None", snapBytes: 0, snapHeader: false,
    loadSt: "None", loadPages: 0, rendSt: "None"
  }

  val FAULT_CODE: str -> str = Map(
    "unknown" -> "Unknown_Option",
    "output" -> "Unknown_Option",
    "duplicate" -> "Duplicate_Option",
    "remote" -> "Remote_Unsupported",
    "allRemotes" -> "Remote_Unsupported",
    "missingValue" -> "Missing_Value",
    "flagLike" -> "Flag_Like_Value",
    "helpValue" -> "Unexpected_Value",
    "stray" -> "Unexpected_Positional",
    "pagesOnInfo" -> "Unknown_Option"
  )

  val COMMAND_OF: str -> str = Map("info" -> "Info", "pages" -> "Pages", "text" -> "Text")

  val MAXT_VALUE: int -> int = Map(0 -> 1048576, 1 -> 4096, 2 -> 0)

  val SNAP_STOP: str -> str = Map(
    "Open_Failed" -> "Open_Failed", "Not_Regular" -> "Not_Regular", "Empty" -> "Input_Empty",
    "Too_Large" -> "Input_Too_Large", "No_Memory" -> "No_Memory", "Read_Failed" -> "Read_Failed",
    "Changed" -> "Input_Changed"
  )

  val REND_STOP: str -> str = Map(
    "Geometry_Invalid" -> "Geometry_Invalid", "Native_Failed" -> "Native_Failed",
    "No_Memory" -> "No_Memory"
  )

  val EXIT: str -> int = Map(
    "None" -> 1,
    "Help" -> 0, "Completed" -> 0,
    "Command_Required" -> 2, "Unknown_Command" -> 2, "Syntax" -> 2,
    "File_Required" -> 2, "File_Arity" -> 2, "File_Invalid" -> 2, "File_Stdin" -> 2,
    "File_Too_Long" -> 2, "File_Url" -> 2, "Pages_Invalid" -> 2, "Pages_Duplicate" -> 2,
    "Max_Text_Invalid" -> 2, "Page_Out_Of_Range" -> 2,
    "Not_Regular" -> 3,
    "Input_Empty" -> 4, "Invalid_Pdf" -> 4, "Geometry_Invalid" -> 4,
    "Input_Too_Large" -> 5, "Too_Many_Pages" -> 5, "Selection_Too_Large" -> 5,
    "Encrypted" -> 6,
    "Open_Failed" -> 7, "Read_Failed" -> 7, "Input_Changed" -> 7,
    "No_Memory" -> 1, "Native_Failed" -> 1, "Output_Failed" -> 1, "Internal" -> 1
  )

  val USAGE_STOPS: Set[str] = Set(
    "Command_Required", "Unknown_Command", "Syntax", "File_Required", "File_Arity",
    "File_Invalid", "File_Stdin", "File_Too_Long", "File_Url", "Pages_Invalid",
    "Pages_Duplicate", "Max_Text_Invalid"
  )

  // ---------------------------------------------------------------------
  // Page selection arithmetic (section 6), independent of select.odin
  // ---------------------------------------------------------------------

  pure def endOf(i: Item): int = if (i.hi == 0) MAXP else i.hi

  pure def itemOk(i: Item): bool = and {
    i.lo >= 1, i.lo <= MAXP, i.hi >= 0, i.hi <= MAXP,
    i.hi == 0 or i.hi >= i.lo,
  }

  pure def meets(i: Item, j: Item): bool = i.lo <= endOf(j) and j.lo <= endOf(i)

  pure def specFormOk(c: Cmd): bool = and {
    c.specForm == "ok",
    c.spec.length() >= 1,
    c.spec.length() <= 32,
    c.spec.indices().forall(k => itemOk(c.spec.nth(k))),
  }

  pure def specDup(c: Cmd): bool =
    c.spec.indices().exists(i =>
      c.spec.indices().exists(j => i < j and meets(c.spec.nth(i), c.spec.nth(j))))

  pure def closeEnd(i: Item, n: int): int = if (i.hi == 0) n else i.hi

  // The closed items of a selection over a document of n pages.
  pure def effItems(c: Cmd, n: int): List[Item] =
    if (not(c.hasPages)) List({ lo: 1, hi: n })
    else c.spec.foldl(List(), (acc, i) => acc.append({ lo: i.lo, hi: closeEnd(i, n) }))

  pure def outOfRange(c: Cmd, n: int): bool =
    c.hasPages and c.spec.indices().exists(k =>
      c.spec.nth(k).lo > n or (c.spec.nth(k).hi != 0 and c.spec.nth(k).hi > n))

  pure def totalOf(items: List[Item]): int =
    items.foldl(0, (a, i) => a + (i.hi - i.lo + 1))

  pure def sumOf(items: List[Item]): int =
    items.foldl(0, (a, i) => a + ((i.lo + i.hi) * (i.hi - i.lo + 1)) / 2)

  // ---------------------------------------------------------------------
  // Pure decision (sections 3 and 5)
  // ---------------------------------------------------------------------

  pure def usageDec(s: str, c: str): Dec =
    { kind: "Usage", stop: s, code: c, command: "None", maxBytes: 0 }

  val HELP_DEC: Dec = { kind: "Help", stop: "Help", code: "None", command: "None", maxBytes: 0 }

  pure def decideCmd(c: Cmd): Dec =
    if (c.route == "other") usageDec("Unknown_Command", "None")
    else if (c.fault != "None") usageDec("Syntax", FAULT_CODE.get(c.fault))
    else if (c.help) HELP_DEC
    else if (c.route == "top") usageDec("Command_Required", "None")
    else if (c.file == "missing") usageDec("File_Required", "None")
    else if (c.file == "two") usageDec("File_Arity", "None")
    else if (c.file == "empty") usageDec("File_Invalid", "None")
    else if (c.file == "dash") usageDec("File_Stdin", "None")
    else if (c.file == "long") usageDec("File_Too_Long", "None")
    else if (c.file == "url") usageDec("File_Url", "None")
    else if (c.hasPages and not(specFormOk(c))) usageDec("Pages_Invalid", "None")
    else if (c.hasPages and specDup(c)) usageDec("Pages_Duplicate", "None")
    else if (c.maxText == 2) usageDec("Max_Text_Invalid", "None")
    else {
      kind: "Run", stop: "None", code: "None",
      command: COMMAND_OF.get(c.route), maxBytes: MAXT_VALUE.get(c.maxText)
    }

  // A complete command line that passes every check (the facts of a valid run).
  pure def validCmd(c: Cmd): bool = and {
    c.route == "info" or c.route == "pages" or c.route == "text",
    c.fault == "None",
    not(c.help),
    Set("ok", "marker", "afterTerm").contains(c.file),
    not(c.hasPages) or (specFormOk(c) and not(specDup(c))),
    c.maxText != 2,
  }

  // ---------------------------------------------------------------------
  // Machine transitions (section 13)
  // ---------------------------------------------------------------------

  pure def refuse(s: S): S =
    { ...s, faults: if (s.faults < 255) s.faults + 1 else s.faults }

  pure def toReport(s: S, stop: str): S = { ...s, phase: "Report", stop: stop }

  pure def decideOp(s: S, c: Cmd): S =
    if (s.phase != "Start") refuse(s)
    else {
      val d = decideCmd(c)
      val h = { ...s.hist, cmd: c }
      if (d.kind == "Help") { ...s, phase: "Report", stop: "Help", stdout: "Help", hist: h }
      else if (d.kind == "Usage") { ...s, phase: "Report", stop: d.stop, dcode: d.code, hist: h }
      else { ...s, phase: "Need_Input", command: d.command, reqOk: true, maxTextBytes: d.maxBytes, hist: h }
    }

  pure def snapshotOp(s: S, st: str, b: int, hd: bool): S =
    if (s.phase != "Need_Input") refuse(s)
    else {
      val t = { ...s, opens: s.opens + 1,
                hist: { ...s.hist, snapSt: st, snapBytes: b, snapHeader: hd } }
      if (st == "Ok")
        (if (b < 1 or b > MAXIN) toReport(t, "Internal")
         else if (hd) { ...t, phase: "Loaded" }
         else toReport(t, "Invalid_Pdf"))
      else toReport(t, SNAP_STOP.get(st))
    }

  pure def loadedOp(s: S, st: str, n: int): S =
    if (s.phase != "Loaded") refuse(s)
    else {
      val t = { ...s, loads: s.loads + 1, hist: { ...s.hist, loadSt: st, loadPages: n } }
      val c = s.hist.cmd
      if (st == "Invalid") toReport(t, "Invalid_Pdf")
      else if (st == "Encrypted") toReport(t, "Encrypted")
      else if (st == "No_Memory") toReport(t, "No_Memory")
      else if (n == 0) toReport(t, "Invalid_Pdf")
      else if (n > MAXDOC) toReport(t, "Too_Many_Pages")
      else if (s.command == "Info")
        { ...t, phase: "Ready", pageCount: n, selected: 0, selFirst: 0, selSum: 0 }
      else if (outOfRange(c, n)) toReport(t, "Page_Out_Of_Range")
      else if (totalOf(effItems(c, n)) > MAXSEL) toReport(t, "Selection_Too_Large")
      else {
        ...t, phase: "Ready", pageCount: n,
        selected: totalOf(effItems(c, n)),
        selFirst: effItems(c, n).nth(0).lo,
        selSum: sumOf(effItems(c, n))
      }
    }

  pure def renderedOp(s: S, st: str): S =
    if (s.phase != "Ready") refuse(s)
    else {
      val t = { ...s, hist: { ...s.hist, rendSt: st } }
      if (st == "Ok") { ...t, phase: "Report", stop: "Completed", stdout: "Result" }
      else toReport(t, REND_STOP.get(st))
    }

  pure def writtenOp(s: S, ok: bool): S =
    if (s.phase != "Report") refuse(s)
    else if (s.stdout == "None") { ...s, phase: "Done" }
    else {
      ...s, phase: "Done", publications: s.publications + 1,
      stop: if (ok) s.stop else "Output_Failed"
    }

  val ZERO: S = {
    phase: "Start", stop: "None", command: "None", stdout: "None",
    opens: 0, loads: 0, publications: 0, faults: 0,
    pageCount: 0, selected: 0, selFirst: 0, selSum: 0,
    dcode: "None", reqOk: false, maxTextBytes: 0, hist: HIST_ZERO
  }

  pure def tr(s: S, i: Inp): S =
    if (i.op == "decide") decideOp(s, i.cmd)
    else if (i.op == "snapshot") snapshotOp(s, i.status, i.bytes, i.header)
    else if (i.op == "loaded") loadedOp(s, i.status, i.pages)
    else if (i.op == "rendered") renderedOp(s, i.status)
    else if (i.op == "written") writtenOp(s, i.ok)
    else s

  // ---------------------------------------------------------------------
  // State variables
  // ---------------------------------------------------------------------

  var inp: Inp
  var phase: str
  var stop: str
  var exitCode: int
  var stdout: str
  var command: str
  var opens: int
  var loads: int
  var publications: int
  var faults: int
  var pageCount: int
  var selected: int
  var selFirst: int
  var selSum: int
  var code: str
  var dcode: str
  var reqOk: bool
  var maxTextBytes: int
  var hist: Hist

  val cur: S = {
    phase: phase, stop: stop, command: command, stdout: stdout,
    opens: opens, loads: loads, publications: publications, faults: faults,
    pageCount: pageCount, selected: selected, selFirst: selFirst, selSum: selSum,
    dcode: dcode, reqOk: reqOk, maxTextBytes: maxTextBytes, hist: hist
  }

  action commit(n: S, i: Inp): bool = all {
    inp' = i,
    phase' = n.phase,
    stop' = n.stop,
    exitCode' = if (n.phase == "Done") EXIT.get(n.stop) else -1,
    stdout' = n.stdout,
    command' = n.command,
    opens' = n.opens,
    loads' = n.loads,
    publications' = n.publications,
    faults' = n.faults,
    pageCount' = n.pageCount,
    selected' = n.selected,
    selFirst' = n.selFirst,
    selSum' = n.selSum,
    code' = if (n.stop == "Syntax") n.dcode else "None",
    dcode' = n.dcode,
    reqOk' = n.reqOk,
    maxTextBytes' = n.maxTextBytes,
    hist' = n.hist,
  }

  // ---------------------------------------------------------------------
  // Input constructors
  // ---------------------------------------------------------------------

  pure def mk(o: str): Inp =
    { op: o, cmd: CMD0, status: "Ok", bytes: 0, header: true, pages: 0, ok: true }

  pure def decideI(c: Cmd): Inp = { ...mk("decide"), cmd: c }
  pure def snapI(st: str, b: int, hd: bool): Inp = { ...mk("snapshot"), status: st, bytes: b, header: hd }
  pure def loadI(st: str, n: int): Inp = { ...mk("loaded"), status: st, pages: n }
  pure def rendI(st: str): Inp = { ...mk("rendered"), status: st }
  pure def writtenI(ok: bool): Inp = { ...mk("written"), ok: ok }

  action doOp(i: Inp): bool = commit(tr(cur, i), i)

  action initOp: bool = commit(ZERO, mk("init"))

  // A new process: fresh machine. The replay re-initializes.
  action resetOp: bool = commit(ZERO, mk("reset"))

  // A named case asserts a condition and records a state that changes nothing.
  action check(c: bool): bool = all {
    assert(c),
    commit(cur, { ...inp, op: "check" }),
  }

  // A new process that has decided on the command line c.
  action start(c: Cmd): bool = initOp.then(doOp(decideI(c)))

  // ---------------------------------------------------------------------
  // Commands
  // ---------------------------------------------------------------------

  val INFO_OK: Cmd = CMD0
  val PAGES_OK: Cmd = { ...CMD0, route: "pages" }
  val TEXT_OK: Cmd = { ...CMD0, route: "text" }

  pure def pagesOf(c: Cmd, sp: List[Item]): Cmd = { ...c, hasPages: true, spec: sp }

  val SP_3_1: List[Item] = List({ lo: 3, hi: 3 }, { lo: 1, hi: 1 })
  val SP_2_OPEN: List[Item] = List({ lo: 2, hi: 0 })
  val SP_1_3_5_OPEN: List[Item] = List({ lo: 1, hi: 3 }, { lo: 5, hi: 0 })
  val SP_OVERLAP: List[Item] = List({ lo: 1, hi: 3 }, { lo: 3, hi: 3 })
  val SP_SAME: List[Item] = List({ lo: 2, hi: 2 }, { lo: 2, hi: 2 })
  val SP_OPEN_OVERLAP: List[Item] = List({ lo: 5, hi: 0 }, { lo: 7, hi: 7 })
  val SP_OPEN_BELOW: List[Item] = List({ lo: 5, hi: 0 }, { lo: 3, hi: 3 })
  val SP_RANGE_OPEN: List[Item] = List({ lo: 1, hi: 3 }, { lo: 2, hi: 0 })
  val SP_DESC: List[Item] = List({ lo: 5, hi: 3 })
  val SP_ZERO: List[Item] = List({ lo: 0, hi: 0 })
  val SP_BIG: List[Item] = List({ lo: 100001, hi: 100001 })
  val SP_FOUR: List[Item] = List({ lo: 4, hi: 4 })
  val SP_4_9: List[Item] = List({ lo: 4, hi: 9 })
  val SP_ALL: List[Item] = List({ lo: 1, hi: 100000 })
  val SP_32: List[Item] = range(0, 32).foldl(List(), (a, k) => a.append({ lo: 2 * k + 1, hi: 2 * k + 1 }))
  val SP_33: List[Item] = range(0, 33).foldl(List(), (a, k) => a.append({ lo: 2 * k + 1, hi: 2 * k + 1 }))

  val CMDS: Set[Cmd] = Set(
    INFO_OK, PAGES_OK, TEXT_OK,
    { ...INFO_OK, help: true }, { ...PAGES_OK, help: true }, { ...TEXT_OK, help: true },
    { ...TEXT_OK, help: true, file: "missing" },
    { ...TEXT_OK, maxText: 1 },
    { ...TEXT_OK, maxText: 2 },
    { ...TEXT_OK, maxText: 1, fault: "unknown" },
    pagesOf(PAGES_OK, SP_3_1),
    pagesOf(PAGES_OK, SP_2_OPEN),
    pagesOf(PAGES_OK, SP_1_3_5_OPEN),
    pagesOf(PAGES_OK, SP_OPEN_BELOW),
    pagesOf(PAGES_OK, SP_FOUR),
    pagesOf(PAGES_OK, SP_4_9),
    pagesOf(PAGES_OK, SP_ALL),
    pagesOf(PAGES_OK, SP_32),
    pagesOf(TEXT_OK, SP_3_1),
    pagesOf(TEXT_OK, SP_2_OPEN),
    pagesOf(TEXT_OK, SP_FOUR),
    pagesOf(PAGES_OK, SP_OVERLAP),
    pagesOf(PAGES_OK, SP_SAME),
    pagesOf(PAGES_OK, SP_OPEN_OVERLAP),
    pagesOf(PAGES_OK, SP_RANGE_OPEN),
    pagesOf(TEXT_OK, SP_OVERLAP),
    pagesOf(PAGES_OK, SP_DESC),
    pagesOf(PAGES_OK, SP_ZERO),
    pagesOf(PAGES_OK, SP_BIG),
    pagesOf(PAGES_OK, SP_33),
    pagesOf(PAGES_OK, List()),
    { ...pagesOf(PAGES_OK, SP_3_1), specForm: "leadingZero" },
    { ...pagesOf(PAGES_OK, SP_3_1), specForm: "empty" },
    { ...pagesOf(PAGES_OK, SP_3_1), specForm: "trailingComma" },
    { ...pagesOf(PAGES_OK, SP_3_1), specForm: "space" },
    { ...pagesOf(PAGES_OK, SP_3_1), specForm: "sevenDigits" },
    { ...pagesOf(PAGES_OK, SP_OVERLAP), file: "missing" },
    { ...INFO_OK, file: "marker" },
    { ...INFO_OK, file: "afterTerm" },
    { ...PAGES_OK, file: "marker" },
    { ...INFO_OK, file: "missing" },
    { ...INFO_OK, file: "two" },
    { ...INFO_OK, file: "empty" },
    { ...INFO_OK, file: "dash" },
    { ...INFO_OK, file: "long" },
    { ...INFO_OK, file: "url" },
    { ...INFO_OK, fault: "unknown" },
    { ...INFO_OK, fault: "output" },
    { ...INFO_OK, fault: "remote" },
    { ...INFO_OK, fault: "allRemotes" },
    { ...INFO_OK, fault: "helpValue" },
    { ...INFO_OK, fault: "stray" },
    { ...INFO_OK, fault: "pagesOnInfo" },
    { ...PAGES_OK, fault: "duplicate" },
    { ...PAGES_OK, fault: "missingValue" },
    { ...PAGES_OK, fault: "flagLike" },
    { ...TEXT_OK, fault: "duplicate" },
    { ...CMD0, route: "top" },
    { ...CMD0, route: "top", help: true },
    { ...CMD0, route: "top", fault: "unknown" },
    { ...CMD0, route: "top", fault: "remote" },
    { ...CMD0, route: "top", fault: "helpValue" },
    { ...CMD0, route: "other" },
    { ...CMD0, route: "other", help: true }
  )

  val SNAP_STATUSES: Set[str] = Set(
    "Ok", "Open_Failed", "Not_Regular", "Empty", "Too_Large", "No_Memory", "Read_Failed", "Changed"
  )
  val LOAD_STATUSES: Set[str] = Set("Ok", "Invalid", "Encrypted", "No_Memory")
  val REND_STATUSES: Set[str] = Set("Ok", "Geometry_Invalid", "Native_Failed", "No_Memory")

  // ---------------------------------------------------------------------
  // Simulation: every operation is enabled in every phase (refusals included)
  // ---------------------------------------------------------------------

  action init = initOp

  action step = {
    nondet c = CMDS.oneOf()
    nondet ss = SNAP_STATUSES.oneOf()
    nondet b = Set(0, 5, 1000, MAXIN, MAXIN + 1).oneOf()
    nondet hd = Set(false, true).oneOf()
    nondet ls = LOAD_STATUSES.oneOf()
    nondet n = Set(0, 1, 2, 4, 9, 10000, 10001, 100000, 100001).oneOf()
    nondet rs = REND_STATUSES.oneOf()
    nondet ok = Set(false, true).oneOf()
    any {
      doOp(decideI(c)),
      doOp(snapI(ss, b, hd)),
      doOp(loadI(ls, n)),
      doOp(rendI(rs)),
      doOp(writtenI(ok)),
      resetOp,
    }
  }

  // ---------------------------------------------------------------------
  // Invariant (section 14), written from the statements
  // ---------------------------------------------------------------------

  val safe = and {
    // S1 single use
    opens <= 1,
    loads <= 1,
    publications <= 1,
    // S2 no I/O without a valid command
    opens == 0 or validCmd(hist.cmd),
    // S3 a load needs a bounded, PDF-headed snapshot
    loads == 0 or and {
      opens == 1, hist.snapSt == "Ok", hist.snapBytes >= 1, hist.snapBytes <= MAXIN, hist.snapHeader,
    },
    // S4 a result needs every check
    stdout != "Result" or and {
      loads == 1, hist.loadSt == "Ok", hist.loadPages >= 1, hist.loadPages <= MAXDOC,
      hist.rendSt == "Ok", pageCount == hist.loadPages, selected <= MAXSEL,
      command == "Info" or and {
        selected >= 1, selFirst >= 1, selFirst <= pageCount,
        not(outOfRange(hist.cmd, hist.loadPages)),
      },
    },
    // S5 an encrypted document never publishes
    hist.loadSt != "Encrypted" or (stop == "Encrypted" and stdout == "None"),
    // S6 publication
    publications == 0 or (phase == "Done" and stdout != "None"),
    not(phase == "Done" and stdout == "None") or publications == 0,
    // S7 exit zero exactly for help and completion
    phase != "Done" or ((exitCode == 0) == (stop == "Help" or stop == "Completed")),
    stop != "Completed" or stdout == "Result",
    not(phase == "Done" and stop == "Completed") or publications == 1,
    // S8 exit table, and -1 before Done
    phase != "Done" or exitCode == EXIT.get(stop),
    phase == "Done" or exitCode == -1,
    // S9 usage and help never open
    not(USAGE_STOPS.contains(stop) or stop == "Help") or (opens == 0 and loads == 0),
    // S10 the selection is sound once ready
    not(phase == "Ready" or hist.rendSt != "None") or
      (if (command == "Info") selected == 0
       else and {
         selected >= 1, selected <= MAXSEL, selected <= pageCount,
         selFirst >= 1, selFirst <= pageCount,
       }),
    // S11 an overlapping --pages never opens
    opens == 0 or not(hist.cmd.hasPages and specDup(hist.cmd)),
  }

  // ---------------------------------------------------------------------
  // Named cases
  // ---------------------------------------------------------------------

  // A valid document: Ok snapshot, Ok load with four pages, Ok render, one write.
  action okFlow(n: int): bool =
    doOp(snapI("Ok", 1000, true))
      .then(doOp(loadI("Ok", n)))
      .then(doOp(rendI("Ok")))
      .then(doOp(writtenI(true)))

  run success_run =
    start(INFO_OK)
      .then(okFlow(4))
      .then(check(phase == "Done" and exitCode == 0 and stdout == "Result" and opens == 1
                  and loads == 1 and publications == 1 and pageCount == 4 and selected == 0
                  and command == "Info" and reqOk and maxTextBytes == 1048576))

  run pages_success_run =
    start(PAGES_OK)
      .then(okFlow(4))
      .then(check(exitCode == 0 and stdout == "Result" and publications == 1 and selected == 4
                  and selFirst == 1 and selSum == 10 and command == "Pages"))

  run text_success_run =
    start({ ...TEXT_OK, maxText: 1 })
      .then(okFlow(3))
      .then(check(exitCode == 0 and stdout == "Result" and selected == 3 and selSum == 6
                  and maxTextBytes == 4096 and command == "Text"))

  // The written order is the output order.
  run selection_order_run =
    start(pagesOf(PAGES_OK, SP_3_1))
      .then(okFlow(4))
      .then(check(exitCode == 0 and selected == 2 and selFirst == 3 and selSum == 4))

  run open_range_run =
    start(pagesOf(PAGES_OK, SP_2_OPEN))
      .then(okFlow(4))
      .then(check(exitCode == 0 and selected == 3 and selFirst == 2 and selSum == 9))

  run help_run =
    start({ ...CMD0, route: "top", help: true })
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 0 and stdout == "Help" and opens == 0 and loads == 0 and publications == 1))

  // Help wins over every other check of a command, after an error-free scan.
  run help_in_command_run =
    start({ ...TEXT_OK, help: true, file: "missing" })
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 0 and stdout == "Help" and opens == 0))

  run command_required_run =
    start({ ...CMD0, route: "top" })
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "Command_Required" and opens == 0 and publications == 0))

  run unknown_command_run =
    start({ ...CMD0, route: "other", help: true })
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "Unknown_Command" and stdout == "None" and opens == 0))

  // A write option is an unknown option: there is no write command.
  run write_option_run =
    start({ ...INFO_OK, fault: "output" })
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "Syntax" and code == "Unknown_Option" and opens == 0))

  run remote_rejected_run =
    start({ ...INFO_OK, fault: "remote" })
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and code == "Remote_Unsupported" and opens == 0))
      .then(start({ ...INFO_OK, fault: "allRemotes" }))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and code == "Remote_Unsupported" and opens == 0))

  run duplicate_option_run =
    start({ ...PAGES_OK, fault: "duplicate" })
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and code == "Duplicate_Option" and opens == 0))

  run pages_on_info_run =
    start({ ...INFO_OK, fault: "pagesOnInfo" })
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and code == "Unknown_Option" and opens == 0))

  run missing_file_run =
    start({ ...INFO_OK, file: "missing" })
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "File_Required" and opens == 0))

  run two_files_run =
    start({ ...INFO_OK, file: "two" })
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "File_Arity" and opens == 0))

  run url_file_run =
    start({ ...INFO_OK, file: "url" })
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "File_Url" and opens == 0))

  run stdin_file_run =
    start({ ...INFO_OK, file: "dash" })
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "File_Stdin" and opens == 0))

  // A name that starts with - is data after the terminator.
  run file_after_terminator_run =
    start({ ...INFO_OK, file: "afterTerm" })
      .then(okFlow(2))
      .then(check(exitCode == 0 and stdout == "Result" and opens == 1))

  run bad_pages_run =
    start({ ...pagesOf(PAGES_OK, SP_3_1), specForm: "leadingZero" })
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "Pages_Invalid" and opens == 0))

  run overlap_pages_run =
    start({ ...pagesOf(PAGES_OK, SP_OVERLAP), file: "ok" })
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "Pages_Duplicate" and opens == 0))

  run open_overlap_run =
    start(pagesOf(PAGES_OK, SP_OPEN_OVERLAP))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "Pages_Duplicate" and opens == 0))

  // An open end below a later closed item is accepted: 5- and 3 share no page.
  run open_below_run =
    start(pagesOf(PAGES_OK, SP_OPEN_BELOW))
      .then(okFlow(9))
      .then(check(exitCode == 0 and selected == 6 and selFirst == 5))

  run descending_pages_run =
    start(pagesOf(PAGES_OK, SP_DESC))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "Pages_Invalid" and opens == 0))

  run bad_max_text_run =
    start({ ...TEXT_OK, maxText: 2 })
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "Max_Text_Invalid" and opens == 0))

  run open_failed_run =
    start(INFO_OK)
      .then(doOp(snapI("Open_Failed", 0, false)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 7 and stop == "Open_Failed" and opens == 1 and loads == 0))

  run not_regular_run =
    start(INFO_OK)
      .then(doOp(snapI("Not_Regular", 0, false)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 3 and stop == "Not_Regular" and loads == 0))

  run empty_run =
    start(INFO_OK)
      .then(doOp(snapI("Empty", 0, false)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 4 and stop == "Input_Empty" and loads == 0))

  run too_large_run =
    start(INFO_OK)
      .then(doOp(snapI("Too_Large", 0, false)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 5 and stop == "Input_Too_Large" and loads == 0))

  run changed_run =
    start(INFO_OK)
      .then(doOp(snapI("Changed", 0, false)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 7 and stop == "Input_Changed" and loads == 0))

  run no_header_run =
    start(INFO_OK)
      .then(doOp(snapI("Ok", 1000, false)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 4 and stop == "Invalid_Pdf" and opens == 1 and loads == 0))

  run invalid_pdf_run =
    start(INFO_OK)
      .then(doOp(snapI("Ok", 1000, true)))
      .then(doOp(loadI("Invalid", 0)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 4 and stop == "Invalid_Pdf" and loads == 1 and stdout == "None"))

  run encrypted_run =
    start(TEXT_OK)
      .then(doOp(snapI("Ok", 1000, true)))
      .then(doOp(loadI("Encrypted", 0)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 6 and stop == "Encrypted" and stdout == "None" and publications == 0))

  run zero_pages_run =
    start(INFO_OK)
      .then(doOp(snapI("Ok", 1000, true)))
      .then(doOp(loadI("Ok", 0)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 4 and stop == "Invalid_Pdf" and stdout == "None"))

  run too_many_pages_run =
    start(INFO_OK)
      .then(doOp(snapI("Ok", 1000, true)))
      .then(doOp(loadI("Ok", 100001)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 5 and stop == "Too_Many_Pages" and stdout == "None"))

  run out_of_range_run =
    start(pagesOf(PAGES_OK, SP_4_9))
      .then(doOp(snapI("Ok", 1000, true)))
      .then(doOp(loadI("Ok", 4)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 2 and stop == "Page_Out_Of_Range" and loads == 1 and stdout == "None"))

  // The default selection of a document with more than 10 000 pages.
  run selection_too_large_run =
    start(PAGES_OK)
      .then(doOp(snapI("Ok", 1000, true)))
      .then(doOp(loadI("Ok", 10001)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 5 and stop == "Selection_Too_Large" and stdout == "None"))

  run geometry_invalid_run =
    start(PAGES_OK)
      .then(doOp(snapI("Ok", 1000, true)))
      .then(doOp(loadI("Ok", 4)))
      .then(doOp(rendI("Geometry_Invalid")))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 4 and stop == "Geometry_Invalid" and stdout == "None" and publications == 0))

  run native_failed_run =
    start(TEXT_OK)
      .then(doOp(snapI("Ok", 1000, true)))
      .then(doOp(loadI("Ok", 4)))
      .then(doOp(rendI("Native_Failed")))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 1 and stop == "Native_Failed" and stdout == "None"))

  run no_memory_run =
    start(TEXT_OK)
      .then(doOp(snapI("No_Memory", 0, false)))
      .then(doOp(writtenI(true)))
      .then(check(exitCode == 1 and stop == "No_Memory" and loads == 0))

  run output_failed_run =
    start(INFO_OK)
      .then(okFlow(4))
      .then(check(exitCode == 0))
      .then(start(INFO_OK))
      .then(doOp(snapI("Ok", 1000, true)))
      .then(doOp(loadI("Ok", 4)))
      .then(doOp(rendI("Ok")))
      .then(doOp(writtenI(false)))
      .then(check(exitCode == 1 and stop == "Output_Failed" and stdout == "Result" and publications == 1))

  run help_output_failed_run =
    start({ ...CMD0, route: "top", help: true })
      .then(doOp(writtenI(false)))
      .then(check(exitCode == 1 and stop == "Output_Failed" and stdout == "Help"))

  // Out-of-order calls change nothing but the fault counter.
  run out_of_order_run =
    initOp
      .then(doOp(snapI("Ok", 1000, true)))
      .then(doOp(loadI("Ok", 4)))
      .then(doOp(rendI("Ok")))
      .then(doOp(writtenI(true)))
      .then(check(phase == "Start" and faults == 4 and opens == 0 and exitCode == -1))
      .then(doOp(decideI(INFO_OK)))
      .then(doOp(decideI(INFO_OK)))
      .then(check(phase == "Need_Input" and faults == 5 and opens == 0))

  // A marker in the path is data: it only reaches the request, never a result.
  run marker_path_run =
    start({ ...INFO_OK, file: "marker" })
      .then(okFlow(2))
      .then(check(exitCode == 0 and stdout == "Result" and opens == 1))
}
