// Quint model of the admission and row mapping of `noko pdf outline`
// (impl-plans/noko-outline/design.md, Admission and ownership).
//
// Written from the design, independently of outline.odin, run.odin and
// machine.odin. One operation per step: a whole command run over one set of
// input facts (snapshot status, load status, page count, outline status and
// rows, write result). The post-state records the inputs and every observable
// the replay compares: the exit code, the number of loads, outline calls,
// closes and stdout writes, whether stdout carried a line, and the rows that
// line carried. The replay runs the production `execute` on a scripted host
// built from the inputs alone and decodes its stdout.
//
// A row is abstract: `title` is an index into the replay's own static title
// table (0 is the empty title and 5 is invalid UTF-8; both are refused),
// `level` is the structural depth, `hasPage` and `page` are the library pair.
//
// Out of model scope (package tests and the executable check cover them): the
// 20000 row and 16 MiB title caps, JSON escaping, writer bounds, allocator
// failure, path validation and argument parsing, which pdfcli.qnt models.
module pdfoutline {
  type Row = { title: int, level: int, hasPage: bool, page: int }

  // op: "init" | "run". snap, load and ost are spelled like the Odin enum members.
  type Inp = { op: str, snap: str, load: str, pages: int, ost: str, rows: List[Row], writeOk: bool }

  type Out = {
    code: int, loads: int, outlines: int, closes: int, writes: int, published: bool, rows: List[Row]
  }

  val MAXDOC: int = 100000
  val MAXLEVEL: int = 15

  val INP0: Inp = { op: "init", snap: "Ok", load: "Ok", pages: 1, ost: "Ok", rows: List(), writeOk: true }
  val RUN0: Inp = { ...INP0, op: "run", pages: 3 }

  // --- the model's own tables -------------------------------------------------

  pure def snapCode(s: str): int =
    if (s == "Open_Failed") 7
    else if (s == "Not_Regular") 3
    else if (s == "Empty") 4
    else if (s == "Too_Large") 5
    else if (s == "Read_Failed") 7
    else if (s == "Changed") 7
    else if (s == "No_Memory") 1
    else 0

  pure def loadCode(s: str): int =
    if (s == "Invalid") 4
    else if (s == "Encrypted") 6
    else if (s == "No_Memory") 1
    else 0

  // Only Ok renders. Invalid and Overflow are internal; the three limits stop with 5.
  pure def ostCode(s: str): int =
    if (s == "Invalid" or s == "Overflow" or s == "No_Memory") 1
    else if (s == "Entry_Limit" or s == "Byte_Limit" or s == "Work_Limit") 5
    else 0

  // A row is admitted only with a known nonempty title, a level 0 through 15 and a
  // page pair that is either (true, 1 through pageCount) or (false, 0).
  pure def validRow(r: Row, pages: int): bool = and {
    r.title >= 1,
    r.title <= 4,
    r.level >= 0,
    r.level <= MAXLEVEL,
    if (r.hasPage) and { r.page >= 1, r.page <= pages } else r.page == 0,
  }

  pure def allValid(rows: List[Row], pages: int): bool =
    rows.foldl(true, (acc, r) => acc and validRow(r, pages))

  pure def outcome(i: Inp): Out = {
    val none = { code: 0, loads: 0, outlines: 0, closes: 0, writes: 0, published: false, rows: List() }
    if (snapCode(i.snap) != 0)
      { ...none, code: snapCode(i.snap) }
    else if (loadCode(i.load) != 0)
      { ...none, code: loadCode(i.load), loads: 1 }
    else if (i.pages < 1)
      { ...none, code: 4, loads: 1, closes: 1 }
    else if (i.pages > MAXDOC)
      { ...none, code: 5, loads: 1, closes: 1 }
    else if (ostCode(i.ost) != 0)
      { ...none, code: ostCode(i.ost), loads: 1, outlines: 1, closes: 1 }
    else if (not(allValid(i.rows, i.pages)))
      { ...none, code: 1, loads: 1, outlines: 1, closes: 1 }
    else if (not(i.writeOk))
      { ...none, code: 1, loads: 1, outlines: 1, closes: 1, writes: 1 }
    else
      { code: 0, loads: 1, outlines: 1, closes: 1, writes: 1, published: true, rows: i.rows }
  }

  // --- state ------------------------------------------------------------------

  var inp: Inp
  var phase: str
  var exitCode: int
  var loads: int
  var outlines: int
  var closes: int
  var writes: int
  var published: bool
  var rows: List[Row]

  action init = all {
    inp' = INP0,
    phase' = "Start",
    exitCode' = -1,
    loads' = 0,
    outlines' = 0,
    closes' = 0,
    writes' = 0,
    published' = false,
    rows' = List(),
  }

  action doRun(i: Inp): bool = {
    val o = outcome(i)
    all {
      inp' = i,
      phase' = "Done",
      exitCode' = o.code,
      loads' = o.loads,
      outlines' = o.outlines,
      closes' = o.closes,
      writes' = o.writes,
      published' = o.published,
      rows' = o.rows,
    }
  }

  action keep = all {
    inp' = inp, phase' = phase, exitCode' = exitCode, loads' = loads, outlines' = outlines,
    closes' = closes, writes' = writes, published' = published, rows' = rows,
  }

  action check(c: bool): bool = all { c, keep }

  // --- simulation -----------------------------------------------------------------

  val R_A: Row = { title: 1, level: 0, hasPage: true, page: 1 }
  val R_B: Row = { title: 2, level: 1, hasPage: true, page: 2 }
  val R_NULL: Row = { title: 3, level: 15, hasPage: false, page: 0 }
  val R_LAST: Row = { title: 4, level: 0, hasPage: true, page: 3 }

  val ROWSETS: Set[List[Row]] = Set(
    List(),
    List(R_A),
    List(R_A, R_B, R_NULL, R_LAST),
    List(R_B, R_B),
    List(R_A, { ...R_B, title: 0 }),
    List(R_A, { ...R_B, title: 5 }),
    List(R_A, { ...R_B, level: 16 }),
    List(R_A, { ...R_B, page: 0 }),
    List(R_A, { ...R_B, page: 4 }),
    List(R_A, { ...R_NULL, page: 1 })
  )

  action step = {
    nondet ss = Set("Ok", "Open_Failed", "Not_Regular", "Empty", "Too_Large", "No_Memory", "Read_Failed", "Changed").oneOf()
    nondet ls = Set("Ok", "Invalid", "Encrypted", "No_Memory").oneOf()
    nondet n = Set(0, 1, 3, 100000, 100001).oneOf()
    nondet os = Set("Ok", "Invalid", "No_Memory", "Entry_Limit", "Byte_Limit", "Work_Limit", "Overflow").oneOf()
    nondet rs = ROWSETS.oneOf()
    nondet w = Set(false, true).oneOf()
    doRun({ op: "run", snap: ss, load: ls, pages: n, ost: os, rows: rs, writeOk: w })
  }

  // --- invariant, written from the design statements ---------------------------------

  val safe = and {
    // The exit code is known exactly when the run is done.
    (phase == "Done") == (exitCode >= 0),
    // At most one load, one outline call, one close; a close pairs with a load.
    loads <= 1,
    outlines <= 1,
    closes <= loads,
    // The library is asked only on a loaded, accepted document, and only once.
    outlines == 0 or (loads == 1 and closes == 1 and inp.snap == "Ok" and inp.load == "Ok"),
    outlines == 0 or (inp.pages >= 1 and inp.pages <= MAXDOC),
    // An encrypted document never reaches the outline call.
    inp.load != "Encrypted" or outlines == 0,
    // A line is published only on exit 0, after one write, and only admitted rows.
    published == (phase == "Done" and exitCode == 0),
    not(published) or writes == 1,
    not(published) or (inp.ost == "Ok" and rows == inp.rows and allValid(rows, inp.pages)),
    // Errors publish nothing and carry no rows.
    published or rows == List(),
    // A refusing library status never publishes and exits 1 or 5 only.
    not(outlines == 1 and inp.ost != "Ok") or (not(published) and (exitCode == 1 or exitCode == 5)),
    // The exit codes of the table.
    phase != "Done" or exitCode == 0 or exitCode == 1 or exitCode == 3 or exitCode == 4 or
      exitCode == 5 or exitCode == 6 or exitCode == 7,
  }

  // --- named runs; the replay checks every state of every trace ----------------------

  // The fixed first-page trace: page 1 must stay page 1 and page 2 page 2. A page-minus-one
  // defect turns the first row into page 0 (refused) and the second into page 1.
  run first_page_run =
    init
      .then(doRun({ ...RUN0, rows: List(R_A, R_B) }))
      .then(check(exitCode == 0 and published and outlines == 1 and closes == 1 and writes == 1
                  and rows == List(R_A, R_B)))

  run null_page_and_depth_run =
    init
      .then(doRun({ ...RUN0, rows: List(R_NULL, R_LAST) }))
      .then(check(exitCode == 0 and published and rows == List(R_NULL, R_LAST)))

  run empty_outline_run =
    init
      .then(doRun(RUN0))
      .then(check(exitCode == 0 and published and rows == List() and outlines == 1))

  run encrypted_run =
    init
      .then(doRun({ ...RUN0, load: "Encrypted", rows: List(R_A) }))
      .then(check(exitCode == 6 and not(published) and outlines == 0 and loads == 1 and closes == 0))

  run inaccessible_run =
    init
      .then(doRun({ ...RUN0, snap: "Open_Failed" }))
      .then(check(exitCode == 7 and loads == 0 and outlines == 0))
      .then(doRun({ ...RUN0, snap: "Not_Regular" }))
      .then(check(exitCode == 3 and loads == 0 and outlines == 0))

  run page_count_edges_run =
    init
      .then(doRun({ ...RUN0, pages: 0 }))
      .then(check(exitCode == 4 and outlines == 0 and closes == 1))
      .then(doRun({ ...RUN0, pages: 100000, rows: List({ ...R_A, page: 100000 }) }))
      .then(check(exitCode == 0 and published))
      .then(doRun({ ...RUN0, pages: 100001 }))
      .then(check(exitCode == 5 and outlines == 0 and not(published)))

  run library_statuses_run =
    init
      .then(doRun({ ...RUN0, ost: "Invalid", rows: List(R_A) }))
      .then(check(exitCode == 1 and not(published) and rows == List()))
      .then(doRun({ ...RUN0, ost: "Overflow" }))
      .then(check(exitCode == 1))
      .then(doRun({ ...RUN0, ost: "No_Memory" }))
      .then(check(exitCode == 1))
      .then(doRun({ ...RUN0, ost: "Entry_Limit" }))
      .then(check(exitCode == 5))
      .then(doRun({ ...RUN0, ost: "Byte_Limit" }))
      .then(check(exitCode == 5))
      .then(doRun({ ...RUN0, ost: "Work_Limit" }))
      .then(check(exitCode == 5 and outlines == 1 and closes == 1 and not(published)))

  run bad_rows_run =
    init
      .then(doRun({ ...RUN0, rows: List(R_A, { ...R_B, title: 0 }) }))
      .then(check(exitCode == 1 and not(published) and writes == 0))
      .then(doRun({ ...RUN0, rows: List(R_A, { ...R_B, level: 16 }) }))
      .then(check(exitCode == 1 and not(published)))
      .then(doRun({ ...RUN0, rows: List(R_A, { ...R_B, page: 4 }) }))
      .then(check(exitCode == 1 and not(published)))
      .then(doRun({ ...RUN0, rows: List(R_A, { ...R_NULL, page: 1 }) }))
      .then(check(exitCode == 1 and not(published)))

  run failed_write_run =
    init
      .then(doRun({ ...RUN0, rows: List(R_A), writeOk: false }))
      .then(check(exitCode == 1 and not(published) and writes == 1 and rows == List()))
}
