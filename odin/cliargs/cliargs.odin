package cliargs

// Noko command-line selection and option parser.
//
// Contract: odin/cliargs/design.md, proved model: proofs/Cliargs.lean.
// Every procedure is pure, `"contextless"`, never exits and never allocates.
// This package has no import declarations on purpose: with no `context`
// allocator and no imported allocator, nothing here can reach an allocator.
// A test asserts that rule.
//
// Ownership: `Token`, `Item.value`, `Parsed.remote`, `Parsed.items` and
// `Parsed.rest` borrow the caller's `args` and `buf`. A `Parsed` lives no
// longer than the shorter of those two. Nothing is copied.
//
// Overflow: indices are `int` internally. `MAX_ARGS` bounds every scanned
// index, so every reported index is at most `MAX_ARGS + 1` and fits `i32`.
// `MAX_OPTIONS` bounds option indices, so they fit `i16`.

MAX_OPTIONS     :: 64        // per command, bound of the `seen` bit set
MAX_ARGS        :: 1 << 20   // scanned arguments; keeps every index in i32
REMOTE_NAME_MAX :: 63

Token_Kind :: enum u8 {
    Positional,
    Terminator,
    Long,
    Long_Attached,
    Short,
}

// All strings are borrowed from the classified argument.
Token :: struct {
    kind:  Token_Kind,
    name:  string,
    value: string,
}

Arity :: enum u8 {
    Flag,
    Value,
}

Option_Spec :: struct {
    long:  string, // without dashes; "" means no long form
    short: u8,     // 0 means no short form
    arity: Arity,
    multi: bool,   // may repeat
}

Remote_Cap :: enum u8 {
    Named,
    All,
}

Command_Spec :: struct {
    options:         []Option_Spec,       // trusted, static
    remote:          bit_set[Remote_Cap; u8],
    max_positionals: int,                 // negative behaves as 0
}

Item_Kind :: enum u8 {
    Positional,
    Flag,
    Value,
}

Item :: struct {
    kind:      Item_Kind,
    opt:       i16,    // index into spec.options, -1 for Positional
    value:     string, // borrowed; "" for Flag
    arg_index: i32,    // argument that introduced the item
}

// The zero value is Reject, so a forgotten result never dispatches.
Outcome :: enum u8 {
    Reject = 0,
    Help,
    Dispatch,
}

// None has no dispatch arm. Local is never a default.
Target :: enum u8 {
    None = 0,
    Local,
    Named,
    All,
}

Code :: enum u8 {
    None = 0,
    Invalid_Spec,
    Unknown_Option,
    Missing_Value,
    Flag_Like_Value,
    Unexpected_Value,
    Duplicate_Option,
    Unexpected_Positional,
    Too_Many_Items,
    Remote_Unsupported,
    Duplicate_Remote,
    Duplicate_All_Remotes,
    Remote_Conflict,
    Remote_Name_Empty,
    Remote_Name_Wildcard,
    Remote_Name_Unsafe,
    Too_Many_Args,
}

OPT_NONE        :: -1
OPT_REMOTE      :: -2
OPT_ALL_REMOTES :: -3
OPT_HELP        :: -4

// No string, pointer or slice field: a diagnostic cannot hold argv bytes.
Diagnostic :: struct {
    code:      Code,
    arg_index: i32, // offending argument, -1 for Invalid_Spec
    option:    i16, // spec index or an OPT_ constant
}

Parsed :: struct {
    outcome:        Outcome,
    target:         Target,
    remote:         string,   // borrowed
    items:          []Item,   // prefix of the caller's buffer
    rest:           []string, // subslice of args after "--"
    has_terminator: bool,
    diag:           Diagnostic,
}

@(private)
flaglike :: proc "contextless" (arg: string) -> bool {
    return len(arg) >= 2 && arg[0] == '-'
}

// Section 4.1. Strings are byte sequences; nothing is decoded or trimmed.
classify :: proc "contextless" (arg: string) -> Token {
    if len(arg) < 2 || arg[0] != '-' {
        return Token{kind = .Positional, value = arg}
    }
    if arg[1] != '-' {
        return Token{kind = .Short, name = arg[1:]}
    }
    if len(arg) == 2 {
        return Token{kind = .Terminator}
    }
    body := arg[2:]
    for k in 0 ..< len(body) {
        if body[k] == '=' {
            return Token{kind = .Long_Attached, name = body[:k], value = body[k + 1:]}
        }
    }
    return Token{kind = .Long, name = body}
}

@(private)
is_alnum :: proc "contextless" (c: u8) -> bool {
    return (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')
}

@(private)
is_name_byte :: proc "contextless" (c: u8) -> bool {
    return is_alnum(c) || c == '.' || c == '_' || c == '-'
}

// Section 4.2. Returns None exactly when the name is safe.
remote_name_check :: proc "contextless" (name: string) -> Code {
    if len(name) == 0 {
        return .Remote_Name_Empty
    }
    for k in 0 ..< len(name) {
        if name[k] == '*' || name[k] == '?' {
            return .Remote_Name_Wildcard
        }
    }
    if !is_alnum(name[0]) || len(name) > REMOTE_NAME_MAX {
        return .Remote_Name_Unsafe
    }
    for k in 1 ..< len(name) {
        if !is_name_byte(name[k]) {
            return .Remote_Name_Unsafe
        }
    }
    return .None
}

// One constant message per code. Never contains argv bytes.
message :: proc "contextless" (code: Code) -> string {
    switch code {
    case .None:                  return "no error"
    case .Invalid_Spec:          return "invalid command specification"
    case .Unknown_Option:        return "unknown option"
    case .Missing_Value:         return "option requires a value"
    case .Flag_Like_Value:       return "option value looks like an option"
    case .Unexpected_Value:      return "option does not take a value"
    case .Duplicate_Option:      return "option given more than once"
    case .Unexpected_Positional: return "unexpected positional argument"
    case .Too_Many_Items:        return "too many parsed items"
    case .Remote_Unsupported:    return "command does not support this remote selection"
    case .Duplicate_Remote:      return "remote given more than once"
    case .Duplicate_All_Remotes: return "all-remotes given more than once"
    case .Remote_Conflict:       return "remote and all-remotes are mutually exclusive"
    case .Remote_Name_Empty:     return "remote name is empty"
    case .Remote_Name_Wildcard:  return "remote name contains a wildcard"
    case .Remote_Name_Unsafe:    return "remote name is not a safe name"
    case .Too_Many_Args:         return "too many arguments"
    }
    return "unknown error"
}

@(private)
Res_Kind :: enum u8 {
    Unknown,
    Help,
    Remote,
    All,
    Opt,
}

@(private)
Res :: struct {
    kind: Res_Kind,
    k:    int,
}

// Section 4.3. Reserved names are matched before the table.
@(private)
resolve_long :: proc "contextless" (spec: Command_Spec, n: string) -> Res {
    if n == "help" {
        return Res{kind = .Help}
    }
    if n == "remote" {
        return Res{kind = .Remote}
    }
    if n == "all-remotes" {
        return Res{kind = .All}
    }
    if n == "" {
        return Res{}
    }
    for opt, k in spec.options {
        if opt.long == n {
            return Res{kind = .Opt, k = k}
        }
    }
    return Res{}
}

@(private)
resolve_short :: proc "contextless" (spec: Command_Spec, n: string) -> Res {
    if len(n) != 1 {
        return Res{}
    }
    c := n[0]
    if c == 'h' {
        return Res{kind = .Help}
    }
    if c == 0 {
        return Res{}
    }
    for opt, k in spec.options {
        if opt.short == c {
            return Res{kind = .Opt, k = k}
        }
    }
    return Res{}
}

@(private)
reject :: proc "contextless" (code: Code, at: int, opt: int) -> Parsed {
    return Parsed{outcome = .Reject, diag = Diagnostic{code = code, arg_index = i32(at), option = i16(opt)}}
}

// Value of an option at argument `i`. Attached: the attached value, width 1.
// Separate: `args[i+1]`, width 2, and a flag-like argument is never consumed.
@(private)
take :: proc "contextless" (args: []string, i: int, t: Token) -> (value: string, width: int, code: Code, at: int) {
    if t.kind == .Long_Attached {
        return t.value, 1, .None, i
    }
    if i + 1 >= len(args) {
        return "", 0, .Missing_Value, i
    }
    next := args[i + 1]
    if flaglike(next) {
        return "", 0, .Flag_Like_Value, i + 1
    }
    return next, 2, .None, i
}

// Section 4.4. One shot: the whole argv yields one decision or one rejection.
// `buf` bounds the number of items; its contents are unspecified after a
// Reject or Help result.
parse :: proc "contextless" (args: []string, spec: Command_Spec, buf: []Item) -> Parsed {
    if len(spec.options) > MAX_OPTIONS {
        return reject(.Invalid_Spec, -1, OPT_NONE)
    }

    named: string
    has_named := false
    all := false
    help := false
    seen: u64
    npos := 0
    count := 0
    has_term := false
    rest: []string
    max_pos := spec.max_positionals
    if max_pos < 0 {
        max_pos = 0
    }

    i := 0
    scan: for i < len(args) {
        if i >= MAX_ARGS {
            return reject(.Too_Many_Args, i, OPT_NONE)
        }
        tok := classify(args[i])
        attached := tok.kind == .Long_Attached

        res: Res
        switch tok.kind {
        case .Terminator:
            has_term = true
            rest = args[i + 1:]
            break scan
        case .Positional:
            if npos >= max_pos {
                return reject(.Unexpected_Positional, i, OPT_NONE)
            }
            if count >= len(buf) {
                return reject(.Too_Many_Items, i, OPT_NONE)
            }
            buf[count] = Item{kind = .Positional, opt = OPT_NONE, value = tok.value, arg_index = i32(i)}
            count += 1
            npos += 1
            i += 1
            continue scan
        case .Long, .Long_Attached:
            res = resolve_long(spec, tok.name)
        case .Short:
            res = resolve_short(spec, tok.name)
        }

        switch res.kind {
        case .Unknown:
            return reject(.Unknown_Option, i, OPT_NONE)
        case .Help:
            if attached {
                return reject(.Unexpected_Value, i, OPT_HELP)
            }
            help = true
            i += 1
        case .All:
            if attached {
                return reject(.Unexpected_Value, i, OPT_ALL_REMOTES)
            }
            if .All not_in spec.remote {
                return reject(.Remote_Unsupported, i, OPT_ALL_REMOTES)
            }
            if all {
                return reject(.Duplicate_All_Remotes, i, OPT_ALL_REMOTES)
            }
            if has_named {
                return reject(.Remote_Conflict, i, OPT_ALL_REMOTES)
            }
            all = true
            i += 1
        case .Remote:
            if .Named not_in spec.remote {
                return reject(.Remote_Unsupported, i, OPT_REMOTE)
            }
            if has_named {
                return reject(.Duplicate_Remote, i, OPT_REMOTE)
            }
            if all {
                return reject(.Remote_Conflict, i, OPT_REMOTE)
            }
            value, width, tcode, tat := take(args, i, tok)
            if tcode != .None {
                return reject(tcode, tat, OPT_REMOTE)
            }
            ncode := remote_name_check(value)
            if ncode != .None {
                // The name sits at i when attached, at i+1 when separate.
                return reject(ncode, i + width - 1, OPT_REMOTE)
            }
            named = value
            has_named = true
            i += width
        case .Opt:
            k := res.k
            o := spec.options[k]
            bit := u64(1) << u64(k)
            switch o.arity {
            case .Flag:
                if attached {
                    return reject(.Unexpected_Value, i, k)
                }
                if seen & bit != 0 && !o.multi {
                    return reject(.Duplicate_Option, i, k)
                }
                if count >= len(buf) {
                    return reject(.Too_Many_Items, i, k)
                }
                buf[count] = Item{kind = .Flag, opt = i16(k), arg_index = i32(i)}
                count += 1
                seen |= bit
                i += 1
            case .Value:
                if seen & bit != 0 && !o.multi {
                    return reject(.Duplicate_Option, i, k)
                }
                value, width, tcode, tat := take(args, i, tok)
                if tcode != .None {
                    return reject(tcode, tat, k)
                }
                if count >= len(buf) {
                    return reject(.Too_Many_Items, i, k)
                }
                buf[count] = Item{kind = .Value, opt = i16(k), value = value, arg_index = i32(i)}
                count += 1
                seen |= bit
                i += width
            }
        }
    }

    if help {
        return Parsed{outcome = .Help}
    }
    target := Target.Local
    if has_named {
        target = .Named
    } else if all {
        target = .All
    }
    return Parsed{
        outcome        = .Dispatch,
        target         = target,
        remote         = named,
        items          = buf[:count],
        rest           = rest,
        has_terminator = has_term,
    }
}
