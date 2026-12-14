package main

// ITF replay runner for odin/cliargs/cliargs.qnt (design.md section 6).
//
// Trace text is untrusted data. It never reaches the driver, the parser or a
// diagnostic as raw bytes:
//   - the action is decoded to an enum and an index into the model's finite
//     argument alphabet (ALPHABET). An unknown op, argument or capability set
//     is a decode fault with a fixed message;
//   - the replay builds its argv from ALPHABET entries (static strings), so
//     there is nothing to clone, free or leak;
//   - every expected outcome, target, code and item kind is decoded to the
//     cliargs enum. An unknown name is a decode fault with a fixed message;
//   - every state's argv is compared with the replay's own argv, by length and
//     by exact equality;
//   - a divergence reports field names, enum names, numbers and equality
//     flags, never argument bytes.
// Actual values come only from cliargs.parse. No expected field is read into
// the state.

import "core:mem"
import "core:os"
import "core:reflect"
import q "../../../vendor/raven/quint-odin"
import cliargs ".."

// The fixed command of the model: output (Value, single), var (Value, multi),
// verbose/-v (Flag, multi); two positionals; an item buffer of 8.
OPTIONS := [3]cliargs.Option_Spec{
    {long = "output", arity = .Value},
    {long = "var", arity = .Value, multi = true},
    {long = "verbose", short = 'v', arity = .Flag, multi = true},
}
MAX_POS :: 2
BUF :: 8

// The model's argument alphabet (TABLE keys in cliargs.qnt).
ALPHABET := [?]string{
    "--remote", "--remote=prod", "--remote=", "--remote=*", "--remote=../x",
    "--all-remotes", "--all-remotes=true", "--help", "-h", "--help=1", "--",
    "--output", "--output=json", "--var", "--var=-k", "-v", "-vv", "--bogus",
    "--=x", "-", "prod", "*", "file",
}

STATE_VARS := [?]string{
    "op", "arg", "caps", "argv", "outcome", "target", "remote", "code",
    "argIndex", "option", "items", "hasTerminator", "rest",
}
ITEM_FIELDS := [?]string{"kind", "opt", "value", "argIndex"}

State :: struct {
    caps:   int,
    argv:   [dynamic]string, // entries are ALPHABET strings, never owned
    buf:    [BUF]cliargs.Item,
    parsed: cliargs.Parsed,  // borrows argv and buf
}

Action_Init :: struct {
    caps: int,
}

Action_Reset :: struct {
    caps: int,
}

// arg_id indexes ALPHABET; the trace text is not kept.
Action_Push :: struct {
    caps:   int,
    arg_id: int,
}

Action :: union {
    Action_Init,
    Action_Reset,
    Action_Push,
}

Expected_Item :: struct {
    kind:      cliargs.Item_Kind,
    opt:       i64,
    value:     string, // compared, never printed
    arg_index: i64,
}

Expected :: struct {
    outcome:        cliargs.Outcome,
    target:         cliargs.Target,
    remote:         string, // compared, never printed
    code:           cliargs.Code,
    arg_index:      i64,
    option:         i64,
    items:          []Expected_Item,
    has_terminator: bool,
    rest:           []string, // compared, never printed
    argv:           []string, // compared, never printed
}

// Item view that carries no argument bytes into a diagnostic.
Item_View :: struct {
    kind:      cliargs.Item_Kind,
    opt:       i64,
    arg_index: i64,
    value_ok:  bool,
}

fault :: proc(detail: string) -> q.Decode_Error {
    return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

alphabet_index :: proc(s: string) -> (int, bool) {
    for a, k in ALPHABET {
        if a == s { return k, true }
    }
    return 0, false
}

// Decode a state name to an enum without echoing it.
enum_of :: proc($E: typeid, s: string, detail: string) -> (E, q.Decode_Error) {
    v, ok := reflect.enum_from_name(E, s)
    if !ok { return {}, fault(detail) }
    return v, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Action, q.Decode_Error) {
    if e := q.require_exact_fields(row, STATE_VARS[:]); e != nil {
        return nil, e
    }
    op, e_op := q.expect_string(q.field_value(row, "op"))
    if e_op != nil { return nil, q.in_field(e_op, "op") }
    caps, e_caps := q.expect_int(q.field_value(row, "caps"), int)
    if e_caps != nil { return nil, q.in_field(e_caps, "caps") }
    arg, e_arg := q.expect_string(q.field_value(row, "arg"))
    if e_arg != nil { return nil, q.in_field(e_arg, "arg") }
    if caps < 0 || caps > 3 { return nil, fault("capability set out of range") }
    switch op {
    case "init":
        if len(arg) != 0 { return nil, fault("init action carries an argument") }
        return Action_Init{caps = caps}, nil
    case "reset":
        if len(arg) != 0 { return nil, fault("reset action carries an argument") }
        return Action_Reset{caps = caps}, nil
    case "push":
        id, known := alphabet_index(arg)
        if !known { return nil, fault("push argument is outside the model alphabet") }
        return Action_Push{caps = caps, arg_id = id}, nil
    }
    return nil, fault("unknown op")
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
    q.require_exact_fields(row, STATE_VARS[:]) or_return
    outcome := q.expect_string(q.field_value(row, "outcome")) or_return
    switch outcome {
    case "reject":   r.outcome = .Reject
    case "help":     r.outcome = .Help
    case "dispatch": r.outcome = .Dispatch
    case:            return r, fault("unknown outcome")
    }
    target := q.expect_string(q.field_value(row, "target")) or_return
    switch target {
    case "none":  r.target = .None
    case "local": r.target = .Local
    case "named": r.target = .Named
    case "all":   r.target = .All
    case:         return r, fault("unknown target")
    }
    // Code and item kind names equal the Odin enum names.
    code := q.expect_string(q.field_value(row, "code")) or_return
    r.code = enum_of(cliargs.Code, code, "unknown code") or_return
    r.remote = q.expect_string(q.field_value(row, "remote")) or_return
    r.arg_index = q.expect_int(q.field_value(row, "argIndex"), i64) or_return
    r.option = q.expect_int(q.field_value(row, "option"), i64) or_return
    r.has_terminator = q.expect_bool(q.field_value(row, "hasTerminator")) or_return

    list := q.expect_list(q.field_value(row, "items")) or_return
    r.items = q.alloc_slice(Expected_Item, len(list), a) or_return
    for entry, k in list {
        rec := q.expect_record(entry) or_return
        q.require_exact_fields(rec, ITEM_FIELDS[:]) or_return
        kind := q.expect_string(q.field_value(rec, "kind")) or_return
        r.items[k].kind = enum_of(cliargs.Item_Kind, kind, "unknown item kind") or_return
        r.items[k].opt = q.expect_int(q.field_value(rec, "opt"), i64) or_return
        r.items[k].value = q.expect_string(q.field_value(rec, "value")) or_return
        r.items[k].arg_index = q.expect_int(q.field_value(rec, "argIndex"), i64) or_return
    }

    rest := q.expect_list(q.field_value(row, "rest")) or_return
    r.rest = q.alloc_slice(string, len(rest), a) or_return
    for entry, k in rest {
        r.rest[k] = q.expect_string(entry) or_return
    }

    argv := q.expect_list(q.field_value(row, "argv")) or_return
    r.argv = q.alloc_slice(string, len(argv), a) or_return
    for entry, k in argv {
        r.argv[k] = q.expect_string(entry) or_return
    }
    return
}

clear_argv :: proc(s: ^State) {
    clear(&s.argv)
}

set_caps :: proc(s: ^State, caps: int) -> bool {
    if caps < 0 || caps > 3 { return false }
    s.caps = caps
    return true
}

// Actual state comes only from parsing the replay's own argv.
reparse :: proc(s: ^State) {
    remote: bit_set[cliargs.Remote_Cap; u8]
    if s.caps & 1 != 0 { remote += {.Named} }
    if s.caps & 2 != 0 { remote += {.All} }
    spec := cliargs.Command_Spec{
        options         = OPTIONS[:],
        remote          = remote,
        max_positionals = MAX_POS,
    }
    s.parsed = cliargs.parse(s.argv[:], spec, s.buf[:])
}

apply_init :: proc(s: ^State, action: Action) -> bool {
    init, is_init := action.(Action_Init)
    if !is_init { return false }
    clear_argv(s)
    if !set_caps(s, init.caps) { return false }
    reparse(s)
    return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
    switch act in action {
    case Action_Init:
        return false // Init is only valid as the first state
    case Action_Reset:
        clear_argv(s)
        if !set_caps(s, act.caps) { return false }
    case Action_Push:
        if act.caps != s.caps { return false }
        if act.arg_id < 0 || act.arg_id >= len(ALPHABET) { return false }
        // Static string: nothing to free. A failed append leaves argv intact.
        if _, err := append(&s.argv, ALPHABET[act.arg_id]); err != nil {
            return false
        }
    }
    reparse(s)
    return true
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
    p := s.parsed

    actual_items := make([]Item_View, len(p.items), context.temp_allocator)
    expected_items := make([]Item_View, len(expected.items), context.temp_allocator)
    for it, k in p.items {
        actual_items[k] = Item_View{
            kind      = it.kind,
            opt       = i64(it.opt),
            arg_index = i64(it.arg_index),
            value_ok  = k < len(expected.items) && expected.items[k].value == it.value,
        }
    }
    for it, k in expected.items {
        expected_items[k] = Item_View{kind = it.kind, opt = it.opt, arg_index = it.arg_index, value_ok = true}
    }

    rest_equal := len(p.rest) == len(expected.rest)
    if rest_equal {
        for k in 0 ..< len(p.rest) {
            if p.rest[k] != expected.rest[k] { rest_equal = false }
        }
    }

    argv_equal := len(s.argv) == len(expected.argv)
    if argv_equal {
        for k in 0 ..< len(s.argv) {
            if s.argv[k] != expected.argv[k] { argv_equal = false }
        }
    }

    ok := q.check_field(diffs, "argv_len", i64(len(expected.argv)), i64(len(s.argv)))
    ok = q.check_field(diffs, "argv_equal", true, argv_equal) && ok
    ok = q.check_field(diffs, "outcome", expected.outcome, p.outcome) && ok
    ok = q.check_field(diffs, "target", expected.target, p.target) && ok
    ok = q.check_field(diffs, "remote_equal", true, expected.remote == p.remote) && ok
    ok = q.check_field(diffs, "remote_len", i64(len(expected.remote)), i64(len(p.remote))) && ok
    ok = q.check_field(diffs, "code", expected.code, p.diag.code) && ok
    ok = q.check_field(diffs, "argIndex", expected.arg_index, i64(p.diag.arg_index)) && ok
    ok = q.check_field(diffs, "option", expected.option, i64(p.diag.option)) && ok
    ok = q.check_list(diffs, "items", expected_items, actual_items) && ok
    ok = q.check_field(diffs, "hasTerminator", expected.has_terminator, p.has_terminator) && ok
    ok = q.check_field(diffs, "rest_len", i64(len(expected.rest)), i64(len(p.rest))) && ok
    ok = q.check_field(diffs, "rest_equal", true, rest_equal) && ok
    return ok
}

action_name :: proc(action: Action) -> string {
    switch _ in action {
    case Action_Init:  return "init"
    case Action_Reset: return "reset"
    case Action_Push:  return "push"
    }
    return "?"
}

cleanup :: proc(s: ^State) {
    delete(s.argv)
}

main :: proc() {
    driver := q.Driver(State, Expected, Action){
        name            = "cliargs",
        decode_action   = decode_action,
        decode_expected = decode_expected,
        apply_init      = apply_init,
        apply_step      = apply_step,
        compare         = compare,
        action_name     = action_name,
        cleanup         = cleanup,
    }
    os.exit(q.run_cli(driver))
}
