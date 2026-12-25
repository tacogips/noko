#+test
package cliargs

// Native baseline tests for design.md section 8. They run against production
// `parse` directly, independent of the Quint replay. Oracles below are written
// from the design tables and from section 5 by counting over argv, not by
// calling production helpers (except `classify` where a test checks C1/C2).

import "core:reflect"
import "core:strings"
import "core:testing"

BOTH :: bit_set[Remote_Cap; u8]{.Named, .All}
NAMED_ONLY :: bit_set[Remote_Cap; u8]{.Named}
ALL_ONLY :: bit_set[Remote_Cap; u8]{.All}

// 0 output (Value, single, -o), 1 var (Value, multi), 2 verbose (Flag, multi, -v),
// 3 quiet (Flag, single, -q).
CMD_OPTIONS := [4]Option_Spec{
    {long = "output", short = 'o', arity = .Value},
    {long = "var", arity = .Value, multi = true},
    {long = "verbose", short = 'v', arity = .Flag, multi = true},
    {long = "quiet", short = 'q', arity = .Flag},
}

cmd_spec :: proc(caps: bit_set[Remote_Cap; u8], max_pos: int) -> Command_Spec {
    return Command_Spec{options = CMD_OPTIONS[:], remote = caps, max_positionals = max_pos}
}

// A reject or help result carries nothing but the outcome and diagnostic.
is_empty_result :: proc(p: Parsed) -> bool {
    return p.target == .None && p.remote == "" && len(p.items) == 0 && len(p.rest) == 0 && !p.has_terminator
}

// -------------------------------------------------------------------------
// 1. Section 7 rows
// -------------------------------------------------------------------------

Row :: struct {
    args:      []string,
    caps:      bit_set[Remote_Cap; u8],
    max_pos:   int,
    buf_n:     int,  // 0 means the default of 8
    empty_buf: bool,
    outcome:   Outcome,
    target:    Target,
    remote:    string,
    code:      Code,
    idx:       i32,
    opt:       i16,
    rest_len:  int,
}

@(test)
test_section7_rows :: proc(t: ^testing.T) {
    long_name: [64]u8
    for k in 0 ..< len(long_name) { long_name[k] = 'a' }
    ok63 := string(long_name[:63])
    bad64 := string(long_name[:64])

    rows := []Row{
        {args = {}, caps = BOTH, outcome = .Dispatch, target = .Local},
        {args = {"--remote", "prod"}, caps = BOTH, outcome = .Dispatch, target = .Named, remote = "prod"},
        {args = {"--remote=prod"}, caps = BOTH, outcome = .Dispatch, target = .Named, remote = "prod"},
        {args = {"--remote", ok63}, caps = BOTH, outcome = .Dispatch, target = .Named, remote = ok63},
        {args = {"--all-remotes"}, caps = BOTH, outcome = .Dispatch, target = .All},
        {args = {"--remote=a", "--remote=b"}, caps = BOTH, outcome = .Reject, code = .Duplicate_Remote, idx = 1, opt = OPT_REMOTE},
        {args = {"--remote", "a", "--remote"}, caps = BOTH, outcome = .Reject, code = .Duplicate_Remote, idx = 2, opt = OPT_REMOTE},
        {args = {"--all-remotes", "--all-remotes"}, caps = BOTH, outcome = .Reject, code = .Duplicate_All_Remotes, idx = 1, opt = OPT_ALL_REMOTES},
        {args = {"--remote=a", "--all-remotes"}, caps = BOTH, outcome = .Reject, code = .Remote_Conflict, idx = 1, opt = OPT_ALL_REMOTES},
        {args = {"--all-remotes", "--remote=a"}, caps = BOTH, outcome = .Reject, code = .Remote_Conflict, idx = 1, opt = OPT_REMOTE},
        {args = {"--remote"}, caps = BOTH, outcome = .Reject, code = .Missing_Value, idx = 0, opt = OPT_REMOTE},
        {args = {"--remote", "--all-remotes"}, caps = BOTH, outcome = .Reject, code = .Flag_Like_Value, idx = 1, opt = OPT_REMOTE},
        {args = {"--remote", "--"}, caps = BOTH, outcome = .Reject, code = .Flag_Like_Value, idx = 1, opt = OPT_REMOTE},
        {args = {"--remote", "-x"}, caps = BOTH, outcome = .Reject, code = .Flag_Like_Value, idx = 1, opt = OPT_REMOTE},
        {args = {"--remote", "--bogus"}, caps = BOTH, outcome = .Reject, code = .Flag_Like_Value, idx = 1, opt = OPT_REMOTE},
        {args = {"--remote="}, caps = BOTH, outcome = .Reject, code = .Remote_Name_Empty, idx = 0, opt = OPT_REMOTE},
        {args = {"--remote", ""}, caps = BOTH, outcome = .Reject, code = .Remote_Name_Empty, idx = 1, opt = OPT_REMOTE},
        {args = {"--remote=*"}, caps = BOTH, outcome = .Reject, code = .Remote_Name_Wildcard, idx = 0, opt = OPT_REMOTE},
        {args = {"--remote", "a*"}, caps = BOTH, outcome = .Reject, code = .Remote_Name_Wildcard, idx = 1, opt = OPT_REMOTE},
        {args = {"--remote=a?"}, caps = BOTH, outcome = .Reject, code = .Remote_Name_Wildcard, idx = 0, opt = OPT_REMOTE},
        {args = {"--remote=../x"}, caps = BOTH, outcome = .Reject, code = .Remote_Name_Unsafe, idx = 0, opt = OPT_REMOTE},
        {args = {"--remote=-x"}, caps = BOTH, outcome = .Reject, code = .Remote_Name_Unsafe, idx = 0, opt = OPT_REMOTE},
        {args = {"--remote=.a"}, caps = BOTH, outcome = .Reject, code = .Remote_Name_Unsafe, idx = 0, opt = OPT_REMOTE},
        {args = {"--remote", "-"}, caps = BOTH, outcome = .Reject, code = .Remote_Name_Unsafe, idx = 1, opt = OPT_REMOTE},
        {args = {"--remote", bad64}, caps = BOTH, outcome = .Reject, code = .Remote_Name_Unsafe, idx = 1, opt = OPT_REMOTE},
        {args = {"--remote", "a\x00b"}, caps = BOTH, outcome = .Reject, code = .Remote_Name_Unsafe, idx = 1, opt = OPT_REMOTE},
        {args = {"--remote", "a b"}, caps = BOTH, outcome = .Reject, code = .Remote_Name_Unsafe, idx = 1, opt = OPT_REMOTE},
        {args = {"--remote", "\xc3\xa9"}, caps = BOTH, outcome = .Reject, code = .Remote_Name_Unsafe, idx = 1, opt = OPT_REMOTE},
        {args = {"--all-remotes=true"}, caps = BOTH, outcome = .Reject, code = .Unexpected_Value, idx = 0, opt = OPT_ALL_REMOTES},
        {args = {"--all-remotes="}, caps = BOTH, outcome = .Reject, code = .Unexpected_Value, idx = 0, opt = OPT_ALL_REMOTES},
        {args = {"--help=1"}, caps = BOTH, outcome = .Reject, code = .Unexpected_Value, idx = 0, opt = OPT_HELP},
        {args = {"--remote=prod"}, caps = {}, outcome = .Reject, code = .Remote_Unsupported, idx = 0, opt = OPT_REMOTE},
        {args = {"--remote=prod"}, caps = ALL_ONLY, outcome = .Reject, code = .Remote_Unsupported, idx = 0, opt = OPT_REMOTE},
        {args = {"--all-remotes"}, caps = {}, outcome = .Reject, code = .Remote_Unsupported, idx = 0, opt = OPT_ALL_REMOTES},
        {args = {"--all-remotes"}, caps = NAMED_ONLY, outcome = .Reject, code = .Remote_Unsupported, idx = 0, opt = OPT_ALL_REMOTES},
        {args = {"--remotes"}, caps = BOTH, outcome = .Reject, code = .Unknown_Option, idx = 0, opt = OPT_NONE},
        {args = {"--Remote"}, caps = BOTH, outcome = .Reject, code = .Unknown_Option, idx = 0, opt = OPT_NONE},
        {args = {"--all-remote"}, caps = BOTH, outcome = .Reject, code = .Unknown_Option, idx = 0, opt = OPT_NONE},
        {args = {"-r"}, caps = BOTH, outcome = .Reject, code = .Unknown_Option, idx = 0, opt = OPT_NONE},
        {args = {"--=x"}, caps = BOTH, outcome = .Reject, code = .Unknown_Option, idx = 0, opt = OPT_NONE},
        {args = {"---x"}, caps = BOTH, outcome = .Reject, code = .Unknown_Option, idx = 0, opt = OPT_NONE},
        {args = {"--", "--remote=*", "--all-remotes"}, caps = BOTH, outcome = .Dispatch, target = .Local, rest_len = 2},
        {args = {"--remote=prod", "--", "--all-remotes"}, caps = BOTH, outcome = .Dispatch, target = .Named, remote = "prod", rest_len = 1},
        {args = {"--output=--remote=x"}, caps = BOTH, outcome = .Dispatch, target = .Local},
        {args = {"--output", "--remote=x"}, caps = BOTH, outcome = .Reject, code = .Flag_Like_Value, idx = 1, opt = 0},
        {args = {"--help"}, caps = BOTH, outcome = .Help},
        {args = {"-h"}, caps = BOTH, outcome = .Help},
        {args = {"--help", "--bogus"}, caps = BOTH, outcome = .Reject, code = .Unknown_Option, idx = 1, opt = OPT_NONE},
        {args = {"--bogus", "--help"}, caps = BOTH, outcome = .Reject, code = .Unknown_Option, idx = 0, opt = OPT_NONE},
        {args = {"--help", "--"}, caps = BOTH, outcome = .Help},
        {args = {"--", "--help"}, caps = BOTH, outcome = .Dispatch, target = .Local, rest_len = 1},
        {args = {"-vv"}, caps = BOTH, outcome = .Reject, code = .Unknown_Option, idx = 0, opt = OPT_NONE},
        {args = {"-1"}, caps = BOTH, outcome = .Reject, code = .Unknown_Option, idx = 0, opt = OPT_NONE},
        {args = {"-ojson"}, caps = BOTH, outcome = .Reject, code = .Unknown_Option, idx = 0, opt = OPT_NONE},
        {args = {"a", "b", "c"}, caps = BOTH, max_pos = 2, outcome = .Reject, code = .Unexpected_Positional, idx = 2, opt = OPT_NONE},
        {args = {"a", "b"}, caps = BOTH, max_pos = 2, outcome = .Dispatch, target = .Local},
        {args = {"-v", "-v", "-v", "-v", "-v", "-v", "-v", "-v", "-v"}, caps = BOTH, outcome = .Reject, code = .Too_Many_Items, idx = 8, opt = 2},
        {args = {"--output"}, caps = BOTH, empty_buf = true, outcome = .Reject, code = .Missing_Value, idx = 0, opt = 0},
        {args = {"--output", "x"}, caps = BOTH, empty_buf = true, outcome = .Reject, code = .Too_Many_Items, idx = 0, opt = 0},
        {args = {"--remote=prod"}, caps = BOTH, empty_buf = true, outcome = .Dispatch, target = .Named, remote = "prod"},
    }

    items: [8]Item
    for row, k in rows {
        buf := items[:]
        if row.empty_buf { buf = items[:0] }
        p := parse(row.args, cmd_spec(row.caps, row.max_pos), buf)
        good := p.outcome == row.outcome && p.target == row.target && p.remote == row.remote &&
            p.diag.code == row.code && p.diag.arg_index == row.idx && p.diag.option == row.opt &&
            len(p.rest) == row.rest_len
        testing.expectf(t, good, "row %d mismatch", k)
        if row.outcome != .Dispatch {
            testing.expectf(t, is_empty_result(p), "row %d non-empty non-dispatch result", k)
        }
        // A malformed or empty selection never becomes Local or All.
        if row.outcome == .Reject {
            testing.expectf(t, p.target == .None, "row %d reject carried a target", k)
        }
    }
}

@(test)
test_invalid_spec_and_big_argv :: proc(t: ^testing.T) {
    opts: [65]Option_Spec
    items: [4]Item
    p := parse({}, Command_Spec{options = opts[:]}, items[:])
    testing.expect_value(t, p.outcome, Outcome.Reject)
    testing.expect_value(t, p.diag.code, Code.Invalid_Spec)
    testing.expect_value(t, p.diag.arg_index, i32(-1))
    testing.expect_value(t, p.diag.option, i16(OPT_NONE))

    // MAX_ARGS positionals then one more.
    big := make([]string, MAX_ARGS + 2)
    defer delete(big)
    for k in 0 ..< len(big) { big[k] = "x" }
    store := make([]Item, MAX_ARGS + 2)
    defer delete(store)
    spec := Command_Spec{options = CMD_OPTIONS[:], remote = BOTH, max_positionals = 1 << 30}
    p = parse(big[:MAX_ARGS + 1], spec, store)
    testing.expect_value(t, p.diag.code, Code.Too_Many_Args)
    testing.expect_value(t, p.diag.arg_index, i32(MAX_ARGS))
    testing.expect_value(t, p.diag.option, i16(OPT_NONE))
    testing.expect_value(t, p.outcome, Outcome.Reject)

    // Exactly MAX_ARGS positionals are fine.
    p = parse(big[:MAX_ARGS], spec, store)
    testing.expect_value(t, p.outcome, Outcome.Dispatch)
    testing.expect_value(t, len(p.items), MAX_ARGS)
    testing.expect_value(t, p.items[MAX_ARGS - 1].arg_index, i32(MAX_ARGS - 1))

    // MAX_ARGS - 1 positionals, `--output v`, then one more: index MAX_ARGS + 1.
    big[MAX_ARGS - 1] = "--output"
    big[MAX_ARGS] = "v"
    big[MAX_ARGS + 1] = "y"
    p = parse(big[:MAX_ARGS + 2], spec, store)
    testing.expect_value(t, p.diag.code, Code.Too_Many_Args)
    testing.expect_value(t, p.diag.arg_index, i32(MAX_ARGS + 1))
    testing.expect_value(t, p.diag.option, i16(OPT_NONE))

    // `--` followed by MAX_ARGS arguments: the tail is never counted.
    big[0] = "--"
    for k in 1 ..< len(big) { big[k] = "--remote=*" }
    p = parse(big[:MAX_ARGS + 1], spec, store)
    testing.expect_value(t, p.outcome, Outcome.Dispatch)
    testing.expect_value(t, p.target, Target.Local)
    testing.expect_value(t, len(p.rest), MAX_ARGS)
    testing.expect(t, p.has_terminator, "terminator")
}

// -------------------------------------------------------------------------
// 2. Classification
// -------------------------------------------------------------------------

has_byte :: proc(s: string, c: u8) -> bool {
    for k in 0 ..< len(s) {
        if s[k] == c { return true }
    }
    return false
}

inside :: proc(sub, whole: string) -> bool {
    if len(sub) == 0 { return true }
    a := uintptr(raw_data(sub))
    b := uintptr(raw_data(whole))
    return a >= b && a + uintptr(len(sub)) <= b + uintptr(len(whole))
}

// Returns false on the first violation. Oracle: design.md 4.1 table.
check_classify :: proc(s: string) -> bool {
    tok := classify(s)
    want: Token_Kind
    switch {
    case s == "--":
        want = .Terminator
    case len(s) >= 2 && s[0] == '-' && s[1] == '-':
        want = .Long
        if has_byte(s[2:], '=') { want = .Long_Attached }
    case s == "-":
        want = .Positional
    case len(s) >= 1 && s[0] == '-':
        want = .Short
    case:
        want = .Positional
    }
    if tok.kind != want { return false }
    // C1
    flaglike := len(s) >= 2 && s[0] == '-'
    if flaglike != (tok.kind != .Positional) { return false }
    // Terminator iff `--`
    if (tok.kind == .Terminator) != (s == "--") { return false }
    if !inside(tok.name, s) || !inside(tok.value, s) { return false }
    switch tok.kind {
    case .Positional:
        return tok.value == s
    case .Terminator:
        return tok.name == "" && tok.value == ""
    case .Long:
        return tok.name == s[2:] && !has_byte(tok.name, '=')
    case .Long_Attached:
        return len(tok.name) + 1 + len(tok.value) == len(s) - 2 &&
            !has_byte(tok.name, '=') && s[2 + len(tok.name)] == '='
    case .Short:
        return tok.name == s[1:]
    }
    return false
}

// Advance a mixed-radix counter; false when it wraps.
odometer :: proc(idx: []int, base: int) -> bool {
    for k := len(idx) - 1; k >= 0; k -= 1 {
        idx[k] += 1
        if idx[k] < base { return true }
        idx[k] = 0
    }
    return false
}

@(test)
test_classify_fixed :: proc(t: ^testing.T) {
    testing.expect_value(t, classify("--").kind, Token_Kind.Terminator)
    testing.expect_value(t, classify("-").kind, Token_Kind.Positional)
    testing.expect_value(t, classify("").kind, Token_Kind.Positional)
    testing.expect_value(t, classify("a").value, "a")
    tok := classify("--a=b=c")
    testing.expect_value(t, tok.kind, Token_Kind.Long_Attached)
    testing.expect_value(t, tok.name, "a")
    testing.expect_value(t, tok.value, "b=c")
    tok = classify("--=x")
    testing.expect_value(t, tok.kind, Token_Kind.Long_Attached)
    testing.expect_value(t, tok.name, "")
    testing.expect_value(t, classify("--a").kind, Token_Kind.Long)
    testing.expect_value(t, classify("-a").kind, Token_Kind.Short)
    testing.expect_value(t, classify("-ab").name, "ab")
    testing.expect_value(t, classify("---x").name, "-x")
}

@(test)
test_classify_exhaustive :: proc(t: ^testing.T) {
    bytes: [4]u8
    fails := 0
    // All strings of length 0 to 2 over every byte.
    fails += 0 if check_classify("") else 1
    for a in 0 ..< 256 {
        bytes[0] = u8(a)
        fails += 0 if check_classify(string(bytes[:1])) else 1
        for b in 0 ..< 256 {
            bytes[1] = u8(b)
            fails += 0 if check_classify(string(bytes[:2])) else 1
        }
    }
    // Lengths 3 and 4 over a 7-byte alphabet.
    alphabet := [7]u8{'-', '=', 'a', 'h', '*', 0x00, 0xFF}
    for n in 3 ..= 4 {
        idx: [4]int
        for {
            for k in 0 ..< n { bytes[k] = alphabet[idx[k]] }
            fails += 0 if check_classify(string(bytes[:n])) else 1
            if !odometer(idx[:n], len(alphabet)) { break }
        }
    }
    testing.expect_value(t, fails, 0)
}

// -------------------------------------------------------------------------
// 3. Names
// -------------------------------------------------------------------------

name_oracle :: proc(s: string) -> Code {
    if len(s) == 0 { return .Remote_Name_Empty }
    for k in 0 ..< len(s) {
        if s[k] == '*' || s[k] == '?' { return .Remote_Name_Wildcard }
    }
    first := s[0]
    first_ok := (first >= '0' && first <= '9') || (first >= 'A' && first <= 'Z') || (first >= 'a' && first <= 'z')
    if !first_ok || len(s) > 63 { return .Remote_Name_Unsafe }
    for k in 1 ..< len(s) {
        c := s[k]
        good := (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
            c == '.' || c == '_' || c == '-'
        if !good { return .Remote_Name_Unsafe }
    }
    return .None
}

@(test)
test_remote_names :: proc(t: ^testing.T) {
    bytes: [70]u8
    fails := 0
    for b in 0 ..< 256 {
        one_buf := [1]u8{u8(b)}
        two_buf := [2]u8{'a', u8(b)}
        for s in ([2]string{string(one_buf[:]), string(two_buf[:])}) {
            got := remote_name_check(s)
            if got != name_oracle(s) { fails += 1 }
            // C2: a safe name is a positional token.
            if got == .None && classify(s).kind != .Positional { fails += 1 }
        }
    }
    for k in 0 ..< len(bytes) { bytes[k] = 'a' }
    for n in ([?]int{1, 62, 63, 64, 65, 70}) {
        s := string(bytes[:n])
        want := Code.None
        if n > 63 { want = .Remote_Name_Unsafe }
        if remote_name_check(s) != want { fails += 1 }
    }
    bytes[69] = '*'
    if remote_name_check(string(bytes[:70])) != .Remote_Name_Wildcard { fails += 1 }
    testing.expect_value(t, remote_name_check(""), Code.Remote_Name_Empty)
    testing.expect_value(t, remote_name_check("prod-1.a_b"), Code.None)
    testing.expect_value(t, fails, 0)
}

// -------------------------------------------------------------------------
// 4, 5, 7. Exhaustive selection, tail independence, first-error stability
// -------------------------------------------------------------------------

ORACLE_ALPHABET := [11]string{
    "--remote", "--remote=prod", "--remote=", "--remote=*", "--all-remotes",
    "--all-remotes=true", "--bad", "--", "--help", "-h", "prod",
}

has_prefix :: proc(s, prefix: string) -> bool {
    return len(s) >= len(prefix) && s[:len(prefix)] == prefix
}

spelled_arg :: proc(a: string) -> bool {
    return a == "--remote" || a == "--all-remotes" || has_prefix(a, "--remote=") || has_prefix(a, "--all-remotes=")
}

first_term :: proc(args: []string) -> int {
    for a, k in args {
        if a == "--" { return k }
    }
    return len(args)
}

// T1, T2, T4, T5, T6, T9 computed by counting over argv. Returns violations.
check_contract :: proc(args: []string, caps: bit_set[Remote_Cap; u8], nopts: int, p: Parsed) -> int {
    bad := 0
    tt := first_term(args)
    // T1
    if (p.outcome == .Dispatch) != (p.target != .None) { bad += 1 }
    if (p.outcome == .Reject) != (p.diag.code != .None) { bad += 1 }
    if p.outcome != .Dispatch {
        if p.remote != "" || len(p.items) != 0 || len(p.rest) != 0 || p.has_terminator { bad += 1 }
    }
    if (p.target == .Named) != (p.remote != "") { bad += 1 }
    if p.target == .Named && remote_name_check(p.remote) != .None { bad += 1 }
    // T9
    if p.outcome == .Reject {
        if p.diag.arg_index < 0 || int(p.diag.arg_index) >= len(args) { bad += 1 }
        if !((p.diag.option >= -4 && p.diag.option <= -1) || (p.diag.option >= 0 && int(p.diag.option) < nopts)) {
            bad += 1
        }
    }
    if p.outcome != .Dispatch { return bad }
    // T2
    if p.has_terminator != (tt < len(args)) { bad += 1 }
    want_rest := args[tt + 1:] if tt < len(args) else args[len(args):]
    if len(p.rest) != len(want_rest) { bad += 1 } else if len(want_rest) > 0 && raw_data(p.rest) != raw_data(want_rest) { bad += 1 }
    for it in p.items {
        if int(it.arg_index) >= tt { bad += 1 }
    }
    // T4, T5, T6
    count := 0
    at := -1
    for k in 0 ..< tt {
        if spelled_arg(args[k]) {
            count += 1
            at = k
        }
    }
    switch p.target {
    case .None:
        bad += 1
    case .Local:
        if count != 0 { bad += 1 }
    case .All:
        if .All not_in caps || count != 1 || args[at] != "--all-remotes" { bad += 1 }
    case .Named:
        if .Named not_in caps || count != 1 { bad += 1 } else {
            a := args[at]
            attached := has_prefix(a, "--remote=") && a[len("--remote="):] == p.remote
            separate := a == "--remote" && at + 1 < tt && args[at + 1] == p.remote
            if !(attached || separate) { bad += 1 }
        }
    }
    // T7: two selections never dispatch.
    if count >= 2 { bad += 1 }
    return bad
}

@(test)
test_exhaustive_selection :: proc(t: ^testing.T) {
    fails := 0
    total := 0
    items: [8]Item
    all_caps := [4]bit_set[Remote_Cap; u8]{{}, NAMED_ONLY, ALL_ONLY, BOTH}
    for caps in all_caps {
        spec := Command_Spec{remote = caps, max_positionals = 8}
        for n in 0 ..= 5 {
            idx: [5]int
            args: [5]string
            for {
                for k in 0 ..< n { args[k] = ORACLE_ALPHABET[idx[k]] }
                p := parse(args[:n], spec, items[:])
                total += 1
                fails += check_contract(args[:n], caps, 0, p)
                if !odometer(idx[:n], len(ORACLE_ALPHABET)) { break }
            }
        }
    }
    testing.expect(t, total > 600000, "enumeration size")
    testing.expect_value(t, fails, 0)
}

same_result :: proc(a, b: Parsed) -> bool {
    if a.outcome != b.outcome || a.target != b.target || a.remote != b.remote ||
       a.has_terminator != b.has_terminator || a.diag != b.diag || len(a.items) != len(b.items) {
        return false
    }
    for k in 0 ..< len(a.items) {
        if a.items[k] != b.items[k] { return false }
    }
    return true
}

@(test)
test_tail_independence :: proc(t: ^testing.T) {
    hostile := [4]string{"--remote=*", "--all-remotes", "--help", "\x00-x"}
    items_a: [8]Item
    items_b: [8]Item
    fails := 0
    all_caps := [4]bit_set[Remote_Cap; u8]{{}, NAMED_ONLY, ALL_ONLY, BOTH}
    for caps in all_caps {
        spec := Command_Spec{remote = caps, max_positionals = 8}
        for n in 1 ..= 4 {
            idx: [4]int
            args: [4]string
            for {
                for k in 0 ..< n { args[k] = ORACLE_ALPHABET[idx[k]] }
                tt := first_term(args[:n])
                if tt < n {
                    base := parse(args[:n], spec, items_a[:])
                    mutated: [4]string = args
                    for k in tt + 1 ..< n { mutated[k] = hostile[(k + idx[k]) % len(hostile)] }
                    other := parse(mutated[:n], spec, items_b[:])
                    if !same_result(base, other) { fails += 1 }
                    if base.outcome == .Dispatch {
                        if len(base.rest) != n - tt - 1 || (n - tt - 1 > 0 && raw_data(base.rest) != raw_data(args[tt + 1:n])) {
                            fails += 1
                        }
                    }
                }
                if !odometer(idx[:n], len(ORACLE_ALPHABET)) { break }
            }
        }
    }
    testing.expect_value(t, fails, 0)
}

@(test)
test_first_error_stable :: proc(t: ^testing.T) {
    suffixes := [?][]string{
        {"prod"}, {"--remote", "prod"}, {"--"}, {"--all-remotes"}, {"--bad"}, {"--remote="},
    }
    items: [8]Item
    items_b: [8]Item
    fails := 0
    checked := 0
    all_caps := [4]bit_set[Remote_Cap; u8]{{}, NAMED_ONLY, ALL_ONLY, BOTH}
    for caps in all_caps {
        spec := Command_Spec{remote = caps, max_positionals = 8}
        for n in 1 ..= 3 {
            idx: [3]int
            args: [3]string
            for {
                for k in 0 ..< n { args[k] = ORACLE_ALPHABET[idx[k]] }
                p := parse(args[:n], spec, items[:])
                if p.outcome == .Reject && p.diag.code != .Missing_Value {
                    for suffix in suffixes {
                        longer: [8]string
                        for k in 0 ..< n { longer[k] = args[k] }
                        for s, k in suffix { longer[n + k] = s }
                        q := parse(longer[:n + len(suffix)], spec, items_b[:])
                        checked += 1
                        if q.outcome != .Reject || q.diag != p.diag { fails += 1 }
                    }
                }
                if !odometer(idx[:n], len(ORACLE_ALPHABET)) { break }
            }
        }
    }
    testing.expect(t, checked > 1000, "enough rejected prefixes")
    testing.expect_value(t, fails, 0)
}

// -------------------------------------------------------------------------
// 6. Borrowing
// -------------------------------------------------------------------------

@(test)
test_borrowing :: proc(t: ^testing.T) {
    raw := [?]u8{'-', '-', 'r', 'e', 'm', 'o', 't', 'e', '=', 'p', 'r', 'o', 'd'}
    args := [?]string{string(raw[:])}
    items: [4]Item
    p := parse(args[:], Command_Spec{remote = BOTH}, items[:])
    testing.expect_value(t, p.target, Target.Named)
    testing.expect_value(t, p.remote, "prod")
    testing.expect(t, inside(p.remote, args[0]), "remote inside argument")
    testing.expect_value(t, uintptr(raw_data(p.remote)), uintptr(raw_data(args[0])) + 9)
    raw[9] = 'X'
    testing.expect_value(t, p.remote, "Xrod") // the result sees the mutation: no copy

    // Separate form: the value is the whole next element.
    sep := [?]string{"--remote", "prod", "--", "--x", "y"}
    p = parse(sep[:], Command_Spec{remote = BOTH}, items[:])
    testing.expect_value(t, raw_data(p.remote), raw_data(sep[1]))
    testing.expect_value(t, raw_data(p.rest), raw_data(sep[3:]))
    testing.expect_value(t, len(p.rest), 2)

    // Items alias buf; option values are substrings of their arguments.
    vals := [?]string{"file", "--output=json", "--var", "x"}
    p = parse(vals[:], cmd_spec({}, 4), items[:])
    testing.expect_value(t, p.outcome, Outcome.Dispatch)
    testing.expect_value(t, len(p.items), 3)
    testing.expect_value(t, raw_data(p.items), raw_data(items[:]))
    testing.expect_value(t, raw_data(p.items[0].value), raw_data(vals[0]))
    testing.expect_value(t, uintptr(raw_data(p.items[1].value)), uintptr(raw_data(vals[1])) + 9)
    testing.expect_value(t, raw_data(p.items[2].value), raw_data(vals[3]))
    testing.expect_value(t, p.items[2].arg_index, i32(2))
    // Item argument indices are strictly increasing.
    for k in 1 ..< len(p.items) {
        testing.expect(t, p.items[k - 1].arg_index < p.items[k].arg_index, "ordered items")
    }
}

// -------------------------------------------------------------------------
// 8. Diagnostics
// -------------------------------------------------------------------------

@(test)
test_diagnostics :: proc(t: ^testing.T) {
    marker := "ZZ_MARKER_ZZ"
    // Every code has a distinct, non-empty constant message without the marker.
    seen := make(map[string]Code)
    defer delete(seen)
    for code in Code {
        msg := message(code)
        testing.expectf(t, len(msg) > 0, "empty message for code %d", int(code))
        testing.expectf(t, !strings.contains(msg, marker), "marker in message for code %d", int(code))
        _, dup := seen[msg]
        testing.expectf(t, !dup, "duplicate message for code %d", int(code))
        seen[msg] = code
    }

    // A rejected argv built from the marker yields a diagnostic with no bytes of it.
    bad := [?]string{"--remote=ZZ_MARKER_ZZ*", "--ZZ_MARKER_ZZ", "--remote", "ZZ_MARKER_ZZ?"}
    items: [4]Item
    for k in 0 ..< len(bad) {
        args := bad[k:k + 1]
        if k == 2 { args = bad[2:4] }
        p := parse(args, Command_Spec{remote = BOTH}, items[:])
        testing.expect_value(t, p.outcome, Outcome.Reject)
        testing.expect(t, !strings.contains(message(p.diag.code), marker), "message free of argv")
    }

    // Diagnostic cannot hold strings, pointers or slices.
    types := reflect.struct_field_types(Diagnostic)
    testing.expect_value(t, len(types), 3)
    for ti in types {
        good := ti.id == typeid_of(Code) || ti.id == typeid_of(i32) || ti.id == typeid_of(i16)
        testing.expect(t, good, "Diagnostic field type")
    }
    testing.expect(t, size_of(Diagnostic) <= 12, "Diagnostic size")
}

@(test)
test_no_imports_in_production :: proc(t: ^testing.T) {
    src := #load("cliargs.odin", string)
    rest := src
    for line in strings.split_lines_iterator(&rest) {
        trimmed := strings.trim_left_space(line)
        testing.expect(t, !strings.has_prefix(trimmed, "import "), "production file must not import")
        testing.expect(t, !strings.has_prefix(trimmed, "foreign "), "production file must not use foreign")
    }
}

// -------------------------------------------------------------------------
// 9. Zero value
// -------------------------------------------------------------------------

@(test)
test_zero_value :: proc(t: ^testing.T) {
    p: Parsed
    testing.expect_value(t, p.outcome, Outcome.Reject)
    testing.expect_value(t, p.target, Target.None)
    testing.expect_value(t, Outcome(0), Outcome.Reject)
    testing.expect_value(t, Target(0), Target.None)
    testing.expect_value(t, Code(0), Code.None)
}

// -------------------------------------------------------------------------
// 10. Spec edge cases
// -------------------------------------------------------------------------

@(test)
test_spec_edges :: proc(t: ^testing.T) {
    items: [4]Item

    // 64 options are accepted and bit 63 works; 65 are rejected.
    opts: [64]Option_Spec
    opts[63] = Option_Spec{long = "last", arity = .Flag}
    p := parse({"--last"}, Command_Spec{options = opts[:]}, items[:])
    testing.expect_value(t, p.outcome, Outcome.Dispatch)
    testing.expect_value(t, len(p.items), 1)
    testing.expect_value(t, p.items[0].opt, i16(63))
    p = parse({"--last", "--last"}, Command_Spec{options = opts[:]}, items[:])
    testing.expect_value(t, p.diag.code, Code.Duplicate_Option)
    testing.expect_value(t, p.diag.option, i16(63))
    testing.expect_value(t, p.diag.arg_index, i32(1))

    // Duplicate long names resolve to the lowest index.
    dup := [2]Option_Spec{{long = "dup"}, {long = "dup"}}
    p = parse({"--dup"}, Command_Spec{options = dup[:]}, items[:])
    testing.expect_value(t, p.outcome, Outcome.Dispatch)
    testing.expect_value(t, p.items[0].opt, i16(0))

    // Reserved names cannot be redefined by the spec.
    shadow := [4]Option_Spec{
        {long = "remote", arity = .Flag},
        {long = "all-remotes", arity = .Flag},
        {long = "help", arity = .Flag},
        {short = 'h', arity = .Flag},
    }
    p = parse({"--remote=prod"}, Command_Spec{options = shadow[:], remote = BOTH}, items[:])
    testing.expect_value(t, p.target, Target.Named)
    testing.expect_value(t, len(p.items), 0)
    p = parse({"--remote=prod"}, Command_Spec{options = shadow[:]}, items[:])
    testing.expect_value(t, p.diag.code, Code.Remote_Unsupported)
    p = parse({"--all-remotes"}, Command_Spec{options = shadow[:]}, items[:])
    testing.expect_value(t, p.diag.code, Code.Remote_Unsupported)
    p = parse({"--help"}, Command_Spec{options = shadow[:], remote = BOTH}, items[:])
    testing.expect_value(t, p.outcome, Outcome.Help)
    p = parse({"-h"}, Command_Spec{options = shadow[:]}, items[:])
    testing.expect_value(t, p.outcome, Outcome.Help)

    // An option with no names never matches an empty or unknown name.
    blank := [1]Option_Spec{{}}
    p = parse({"--=x"}, Command_Spec{options = blank[:]}, items[:])
    testing.expect_value(t, p.diag.code, Code.Unknown_Option)

    // Negative max_positionals behaves as 0.
    p = parse({"a"}, Command_Spec{max_positionals = -3}, items[:])
    testing.expect_value(t, p.diag.code, Code.Unexpected_Positional)
    testing.expect_value(t, p.diag.arg_index, i32(0))

    // Empty buffer: nothing to store is fine, storing is Too_Many_Items.
    p = parse({}, Command_Spec{}, nil)
    testing.expect_value(t, p.outcome, Outcome.Dispatch)
    testing.expect_value(t, p.target, Target.Local)
    p = parse({"a"}, Command_Spec{max_positionals = 1}, nil)
    testing.expect_value(t, p.diag.code, Code.Too_Many_Items)
    testing.expect_value(t, p.diag.option, i16(OPT_NONE))
}

// -------------------------------------------------------------------------
// 11. Command options
// -------------------------------------------------------------------------

@(test)
test_command_options :: proc(t: ^testing.T) {
    items: [8]Item
    spec := cmd_spec(BOTH, 4)

    p := parse({"--output=json"}, spec, items[:])
    testing.expect_value(t, len(p.items), 1)
    testing.expect_value(t, p.items[0], Item{kind = .Value, opt = 0, value = "json", arg_index = 0})

    p = parse({"--output", "json"}, spec, items[:])
    testing.expect_value(t, len(p.items), 1)
    testing.expect_value(t, p.items[0], Item{kind = .Value, opt = 0, value = "json", arg_index = 0})

    p = parse({"--output="}, spec, items[:])
    testing.expect_value(t, p.outcome, Outcome.Dispatch)
    testing.expect_value(t, p.items[0].value, "")
    testing.expect_value(t, p.items[0].kind, Item_Kind.Value)

    p = parse({"--output=-x"}, spec, items[:])
    testing.expect_value(t, p.items[0].value, "-x")

    p = parse({"--output", "-"}, spec, items[:])
    testing.expect_value(t, p.outcome, Outcome.Dispatch)
    testing.expect_value(t, p.items[0].value, "-")

    p = parse({"--output", "-x"}, spec, items[:])
    testing.expect_value(t, p.diag.code, Code.Flag_Like_Value)
    testing.expect_value(t, p.diag.arg_index, i32(1))
    testing.expect_value(t, p.diag.option, i16(0))

    p = parse({"-o", "json"}, spec, items[:])
    testing.expect_value(t, p.items[0], Item{kind = .Value, opt = 0, value = "json", arg_index = 0})

    p = parse({"--var", "a", "--var=b", "--var", "c"}, spec, items[:])
    testing.expect_value(t, len(p.items), 3)
    testing.expect_value(t, p.items[0].arg_index, i32(0))
    testing.expect_value(t, p.items[1].arg_index, i32(2))
    testing.expect_value(t, p.items[2].arg_index, i32(3))
    testing.expect_value(t, p.items[2].value, "c")

    p = parse({"--output", "a", "--output", "b"}, spec, items[:])
    testing.expect_value(t, p.diag.code, Code.Duplicate_Option)
    testing.expect_value(t, p.diag.arg_index, i32(2))
    testing.expect_value(t, p.diag.option, i16(0))

    p = parse({"-v", "-v", "--verbose"}, spec, items[:])
    testing.expect_value(t, len(p.items), 3)
    testing.expect_value(t, p.items[0], Item{kind = .Flag, opt = 2, arg_index = 0})

    p = parse({"-q", "-q"}, spec, items[:])
    testing.expect_value(t, p.diag.code, Code.Duplicate_Option)
    testing.expect_value(t, p.diag.arg_index, i32(1))
    testing.expect_value(t, p.diag.option, i16(3))

    p = parse({"--quiet=1"}, spec, items[:])
    testing.expect_value(t, p.diag.code, Code.Unexpected_Value)
    testing.expect_value(t, p.diag.option, i16(3))

    // Options after positionals; a separate value consumes its argument.
    p = parse({"a", "--output", "json", "b", "-v"}, spec, items[:])
    testing.expect_value(t, p.outcome, Outcome.Dispatch)
    testing.expect_value(t, len(p.items), 4)
    testing.expect_value(t, p.items[0], Item{kind = .Positional, opt = OPT_NONE, value = "a", arg_index = 0})
    testing.expect_value(t, p.items[1], Item{kind = .Value, opt = 0, value = "json", arg_index = 1})
    testing.expect_value(t, p.items[2], Item{kind = .Positional, opt = OPT_NONE, value = "b", arg_index = 3})
    testing.expect_value(t, p.items[3], Item{kind = .Flag, opt = 2, arg_index = 4})

    // A flag-like value is data after `--`, never an option.
    p = parse({"--output=x", "--", "-v", "--remote=*"}, spec, items[:])
    testing.expect_value(t, p.target, Target.Local)
    testing.expect_value(t, len(p.items), 1)
    testing.expect_value(t, len(p.rest), 2)
    testing.expect_value(t, p.rest[1], "--remote=*")
}
