// Independent finite model of `workflow manifest validate`. It never reads the
// implementation. replay/main.odin drives the production command with each
// action input over an in memory reader and compares every observable.
//
// argv: 0 valid, 1 missing path, 2 extra operand, 3 bad output, 4 unknown
// option, 5 removed option.
// leaf: 0 exact legacy name, 1 current name, 2 case variant, 3 suffixed name.
// body: 0 absent file, 1 current manifest, 2 name only, 3 native pin,
// 4 unknown key without algorithm, 5 self dependency with native pin,
// 6 integrity without algorithm.
module model {
  type State = { stage: str, src: str, reads: int, code: int, out: str, why: str }
  type Input = { op: str, argv: int, leaf: int, body: int, exe: bool, json: bool }

  pure val blank: State = { stage: "Idle", src: "Noko", reads: 0, code: 0, out: "", why: "" }

  var cur: State
  var inp: Input
  var status: str

  pure def mk(argv: int, leaf: int, body: int, exe: bool, json: bool): Input =
    { op: "validate", argv: argv, leaf: leaf, body: body, exe: exe, json: json }

  pure def usageReason(argv: int): str =
    if (argv == 1) "missing_path"
    else if (argv == 2) "extra_operand"
    else if (argv == 3) "bad_output"
    else if (argv == 4) "unknown_option"
    else "removed_option"

  pure def sourceOf(leaf: int): str = if (leaf == 0) "Riela" else "Noko"

  pure def decodeReason(body: int, src: str): str =
    if (body == 2 and src == "Noko") "missing_version"
    else if (body == 4) "unsupported_key"
    else if (body == 5) "self_dependency"
    else if (body == 6 and src == "Noko") "missing_algorithm"
    else ""

  pure def stop(stage: str, src: str, why: str): State =
    { stage: stage, src: src, reads: 1, code: 1, out: "", why: why }

  pure def advance(a: Input): State =
    if (a.argv != 0)
      { stage: "Parse", src: "Noko", reads: 0, code: 2, out: "", why: usageReason(a.argv) }
    else {
      val src = sourceOf(a.leaf)
      if (a.body == 0) stop("Read", src, "os2")
      else if (decodeReason(a.body, src) != "") stop("Decode", src, decodeReason(a.body, src))
      else if (a.body == 3 and (src == "Noko" or a.exe)) stop("Execution", src, "d20")
      else { stage: "Done", src: src, reads: 1, code: 0, out: if (a.json) "json" else "text", why: "" }
    }

  action act(a: Input): bool = {
    val s = advance(a)
    all {
      cur' = s,
      inp' = a,
      status' = s.stage,
    }
  }

  action init = all {
    cur' = blank,
    inp' = { op: "init_state", argv: 0, leaf: 0, body: 0, exe: false, json: false },
    status' = "Idle",
  }

  action step = {
    nondet argv = oneOf(Set(0, 0, 0, 1, 2, 3, 4, 5))
    nondet leaf = oneOf(0.to(3))
    nondet body = oneOf(0.to(6))
    nondet exe = oneOf(Set(false, true))
    nondet json = oneOf(Set(false, true))
    act(mk(argv, leaf, body, exe, json))
  }

  val inv = and {
    cur.reads <= 1,
    cur.stage == "Parse" implies cur.reads == 0 and cur.code == 2,
    cur.out != "" iff cur.stage == "Done",
    cur.code == 0 iff (cur.stage == "Done" or cur.stage == "Idle"),
    cur.why == "d20" implies inp.exe or cur.src == "Noko",
  }

  run successTest = init
    .then(act(mk(0, 1, 1, false, false))).expect(cur.out == "text" and cur.src == "Noko")
    .then(act(mk(0, 0, 1, true, true))).expect(cur.out == "json" and cur.src == "Riela")
  run basenameTest = init
    .then(act(mk(0, 0, 2, false, false))).expect(status == "Done")
    .then(act(mk(0, 2, 2, false, false))).expect(cur.why == "missing_version")
    .then(act(mk(0, 3, 2, false, false))).expect(cur.why == "missing_version")
    .then(act(mk(0, 1, 2, false, false))).expect(cur.why == "missing_version")
  run usageTest = init
    .then(act(mk(1, 0, 0, false, false))).expect(cur.why == "missing_path" and cur.reads == 0)
    .then(act(mk(2, 0, 0, false, false))).expect(cur.why == "extra_operand")
    .then(act(mk(3, 0, 1, true, true))).expect(cur.why == "bad_output")
    .then(act(mk(4, 0, 1, false, false))).expect(cur.why == "unknown_option")
    .then(act(mk(5, 0, 1, false, false))).expect(cur.why == "removed_option" and cur.code == 2)
  run readTest = init
    .then(act(mk(0, 0, 0, true, true))).expect(status == "Read" and cur.why == "os2")
  run precedenceTest = init
    .then(act(mk(0, 1, 4, false, false))).expect(cur.why == "unsupported_key")
    .then(act(mk(0, 1, 6, false, false))).expect(cur.why == "missing_algorithm")
    .then(act(mk(0, 0, 6, false, false))).expect(status == "Done")
    .then(act(mk(0, 0, 5, true, false))).expect(cur.why == "self_dependency")
  run executionTest = init
    .then(act(mk(0, 1, 3, false, false))).expect(cur.why == "d20")
    .then(act(mk(0, 0, 3, false, false))).expect(status == "Done")
    .then(act(mk(0, 0, 3, true, true))).expect(status == "Execution" and cur.out == "")
  run pairTest = init
    .then(act(mk(0, 1, 1, false, false))).expect(status == "Done")
    .then(act(mk(0, 1, 5, false, false))).expect(status == "Decode")
    .then(act(mk(0, 1, 1, false, false))).expect(status == "Done")
}
