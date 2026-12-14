# cliargs design

Status: design for review. No Lean, no implementation here.
Toolchain: Odin dev-2026-12, Quint 0.35.0, Lean 4.36.0 through `.raven/raven`.
Gate: `mise run test:cliargs` (`scripts/check-noko.sh cliargs`, which runs
`scripts/verify-design.sh cliargs` first).

## 1. Purpose and scope

`cliargs` is the single place where Noko turns one command's argv into a
dispatch decision: which target (local, one named remote, all remotes), which
command options, which positionals, and which verbatim tail after `--`.
It is a pure function over borrowed input. It does no IO, never exits, never
allocates and never formats argv bytes into a message.

In scope: token classification, remote selection, a small per-command option
table, help, the `--` terminator, structured diagnostics.

Out of scope: subcommand routing, help text rendering, environment and config
paths, output-format and scope enums (the Rust `common` and `config_paths`
modules), typed value conversion. Callers own those.

### Workload evidence from Rust (3c7ee38)

- 40 command parsers import only `Scanner` and `Token`; each hand-writes the
  same loop: `next_token`, match long flag, `consume_value(true)`.
- `validate_remote_selector(remote, all_remotes)` exists, but no command wires
  `--remote` or `--all-remotes` through it. The flags appear only in catalog
  rows (`model list`, `provider list`, `bot list`). Selection is therefore
  designed here from the requirement, not ported.
- Defects in the Rust shape that this design removes:
  1. `LeadingDashValue(String)` and `InvalidOutputFormat(String)` carry argv
     bytes into error text.
  2. `validate_remote_selector` takes an `Option` and a `bool`, so a caller
     that drops a duplicate or a parse error gets `Local` by default.
  3. Only `""` and `"*"` are rejected as names. `a*`, `../x`, `-x` pass.
  4. `Scanner::rest` and tokens clone every string.
  5. `consume_value` after an attached-value flag silently takes the next
     argument as well; each caller has to get this right.

### core:flags

Not used. It fills a tagged struct through RTTI, allocates for collections and
messages, reports errors as text that includes argument content, and offers an
exiting entry point. None of that fits a borrowed, allocation-free parser with
value-free diagnostics, and it has no notion of remote exclusivity. The package
imports nothing. Implementer: confirm against the pinned `core/flags` source
and record any disagreement in the implementation notes; the decision stands
either way because of the diagnostic and allocation requirements.

## 2. Layout

```
odin/cliargs/
  design.md            this file
  design-review.md     Opus, line one APPROVED plus rationale
  proofs/Cliargs.lean  Opus only
  cliargs.qnt          model, invariant `safe`, `*_run` tests
  cliargs.odin         production (Sonnet)
  cliargs_test.odin    package tests (Sonnet)
  replay/main.odin     ITF replay runner, package main (Sonnet)
  tests/               minimized failing ITF traces kept as regressions
```

Everything generated goes under `.raven/noko-cliargs/`.

## 3. API

All procedures are `proc "contextless"` and the package has no import
declarations. Together these make allocation practically unreachable: there
is no `context.allocator` and no imported allocator to call. (Review note:
`"contextless"` alone does not forbid an explicit allocator argument, so the
no-import rule is part of the guarantee and is asserted by a test.)

```odin
package cliargs

MAX_OPTIONS     :: 64        // per command, bound of the `seen` bit set
MAX_ARGS        :: 1 << 20   // scanned arguments; keeps every index in i32
REMOTE_NAME_MAX :: 63

Token_Kind :: enum u8 { Positional, Terminator, Long, Long_Attached, Short }
Token :: struct { kind: Token_Kind, name, value: string }   // borrowed

Arity :: enum u8 { Flag, Value }
Option_Spec :: struct {
    long:  string,   // without dashes; "" means no long form
    short: u8,       // 0 means no short form
    arity: Arity,
    multi: bool,     // may repeat
}
Remote_Cap  :: enum u8 { Named, All }
Command_Spec :: struct {
    options:         []Option_Spec,   // trusted, static
    remote:          bit_set[Remote_Cap; u8],
    max_positionals: int,             // negative behaves as 0
}

Item_Kind :: enum u8 { Positional, Flag, Value }
Item :: struct {
    kind:      Item_Kind,
    opt:       i16,      // index into spec.options, -1 for Positional
    value:     string,   // borrowed; "" for Flag
    arg_index: i32,      // argument that introduced the item
}

Outcome :: enum u8 { Reject = 0, Help, Dispatch }
Target  :: enum u8 { None = 0, Local, Named, All }

Code :: enum u8 {
    None = 0,
    Invalid_Spec, Unknown_Option, Missing_Value, Flag_Like_Value,
    Unexpected_Value, Duplicate_Option, Unexpected_Positional, Too_Many_Items,
    Remote_Unsupported, Duplicate_Remote, Duplicate_All_Remotes,
    Remote_Conflict, Remote_Name_Empty, Remote_Name_Wildcard,
    Remote_Name_Unsafe, Too_Many_Args,
}
OPT_NONE :: -1; OPT_REMOTE :: -2; OPT_ALL_REMOTES :: -3; OPT_HELP :: -4
Diagnostic :: struct {
    code:      Code,
    arg_index: i32,   // offending argument, -1 for Invalid_Spec
    option:    i16,   // spec index or an OPT_ constant
}

Parsed :: struct {
    outcome:        Outcome,
    target:         Target,
    remote:         string,     // borrowed
    items:          []Item,     // prefix of the caller's buffer
    rest:           []string,   // subslice of args after "--"
    has_terminator: bool,
    diag:           Diagnostic,
}

classify          :: proc "contextless" (arg: string) -> Token
remote_name_check :: proc "contextless" (name: string) -> Code
parse             :: proc "contextless" (args: []string, spec: Command_Spec, buf: []Item) -> Parsed
message           :: proc "contextless" (code: Code) -> string
```

Design points that carry the safety argument:

- The zero value of `Parsed` is `Reject` with `target = None`. `Local` is never
  a default. A caller dispatches by switching on `target`; `None` has no
  dispatch arm.
- `Diagnostic` has no string, pointer or slice field. It cannot hold argv
  bytes. `message` returns one constant per code. A caller that wants to name
  the option uses `spec.options[diag.option].long`, which is trusted static
  text, or the fixed names for the `OPT_` constants.
- `parse` is one shot. A command never sees a partial selection; there is no
  accumulator to forget to finish.
- `rest` is `args[t+1:]`, the same backing memory. Values are substrings of
  the elements of `args`. Lifetime of `Parsed` is the shorter of `args` and
  `buf`. Nothing is copied.
- `args` is the command's own argv, with program name and command path
  already removed by the caller.

## 4. Semantics

Strings are byte sequences. No UTF-8 decoding, no case folding, no trimming.

### 4.1 Classification

`classify(a)`, first match:

| condition | token |
| --- | --- |
| `a == "--"` | Terminator |
| starts with `--`, body `a[2:]` contains `=` | Long_Attached, name before the first `=`, value after it |
| starts with `--` | Long, name `a[2:]` |
| `a == "-"` | Positional |
| starts with `-` | Short, name `a[1:]` |
| otherwise, including `""` | Positional, value `a` |

Define `flaglike(a) := len(a) >= 2 and a[0] == '-'`.
Fact C1: `flaglike(a)` iff `classify(a).kind != Positional`.

### 4.2 Remote names

`remote_name_check(v)`, first match:

1. `v == ""` gives `Remote_Name_Empty`.
2. `v` contains `*` or `?` gives `Remote_Name_Wildcard`.
3. `v` does not match `[A-Za-z0-9][A-Za-z0-9._-]{0,62}` gives
   `Remote_Name_Unsafe`. This covers `/`, `\`, NUL, control bytes, spaces,
   non-ASCII, a leading `-` or `.`, and length over 63.
4. Otherwise `None`. Write `safe(v)`.

Fact C2: `safe(v)` implies `classify(v).kind == Positional`.

### 4.3 Option resolution

For a Long or Long_Attached token with name `n`, or a Short token whose name is
the single byte `c`, first match:

1. `n == "help"` or `c == 'h'`: HELP.
2. `n == "remote"`: REMOTE.
3. `n == "all-remotes"`: ALL.
4. the lowest `k` with `spec.options[k].long == n` and `n != ""`, or
   `spec.options[k].short == c` and `c != 0`: OPT(k).
5. otherwise unresolved. A Short token whose name is not exactly one byte is
   always unresolved. There are no clusters and no `-ovalue`.

Reserved names are matched before the table, so no spec can shadow or redefine
the remote flags. Spec quality (unique names, no `=` in names) is a caller
concern and is not a precondition of any safety theorem.

### 4.4 Scan

State: `i`, `named: Maybe(string)`, `all: bool`, `help: bool`,
`seen: bit_set over 0..<64`, `npos`, `items` (length at most `len(buf)`).
The first error stops the scan and is the result.

Start: `len(spec.options) > MAX_OPTIONS` rejects with `Invalid_Spec`, index -1.

`take(i, opt)`, used by value-taking options at argument `i`:
- Long_Attached: value is the attached value, next index `i+1`.
- otherwise: `i+1 == len(args)` gives `Missing_Value` at `i`;
  `flaglike(args[i+1])` gives `Flag_Like_Value` at `i+1`;
  else value is `args[i+1]`, next index `i+2`.

`push(item, i)`: `len(items) == len(buf)` gives `Too_Many_Items` at `i`.

While `i < len(args)`, let `a = args[i]`, `t = classify(a)`:

- First, `i >= MAX_ARGS` gives `Too_Many_Args` at `i`, option `OPT_NONE`.
  The check is lazy (per scanned argument), so a long tail after `--` is never
  counted, and a prefix that already failed keeps its error under appending
  (T8).
- Terminator: `has_terminator = true`, `rest = args[i+1:]`, stop scanning.
- Positional: `npos >= max(spec.max_positionals, 0)` gives
  `Unexpected_Positional` at `i`; else push, `npos += 1`, `i += 1`.
- unresolved: `Unknown_Option` at `i`, option `OPT_NONE`.
- HELP: attached gives `Unexpected_Value` at `i`; else `help = true`.
- ALL, in order: attached gives `Unexpected_Value`; `.All` not in
  `spec.remote` gives `Remote_Unsupported`; `all` gives
  `Duplicate_All_Remotes`; `named` set gives `Remote_Conflict`; else
  `all = true`. All at `i`.
- REMOTE, in order: `.Named` not in `spec.remote` gives `Remote_Unsupported`;
  `named` set gives `Duplicate_Remote`; `all` gives `Remote_Conflict` (all at
  `i`); then `take`; then `remote_name_check(v)` failure is reported at the
  argument that holds the name (`i` attached, `i+1` separate); else
  `named = v`.
- OPT(k) with Flag arity: attached gives `Unexpected_Value`; `k in seen` and
  not `multi` gives `Duplicate_Option`; else push Flag item, mark seen.
- OPT(k) with Value arity: `k in seen` and not `multi` gives
  `Duplicate_Option`; then `take`; then push Value item, mark seen. The value
  is not inspected. An attached value may be empty or begin with `-`.

`diag.option` (fixed for every code; review repair): the resolution of the
token at argument `i` being processed when the error is raised. That is `k`
for OPT(k), `OPT_REMOTE`, `OPT_ALL_REMOTES` or `OPT_HELP` for the reserved
names, and `OPT_NONE` for Positional, unresolved, `Too_Many_Args` and
`Invalid_Spec`. Errors raised for a separate value at `i+1`
(`Flag_Like_Value`, a remote name code) carry the option that takes the
value. `Too_Many_Items` for a positional carries `OPT_NONE`, for an option
item carries `k`.

Finish:

- error: `outcome = Reject`, `diag` set, every other field zero. The contents
  of `buf` are unspecified after `Reject` or `Help` (a prefix may have been
  written); callers read items only through `Parsed.items`.
- else `help`: `outcome = Help`, every other field zero.
- else `outcome = Dispatch`, `target` is `Named` if `named` is set, `All` if
  `all`, otherwise `Local`; `remote`, `items`, `rest`, `has_terminator` set.

Help is returned only for an otherwise well-formed argv before the terminator.
`--bogus --help` is a rejection. This keeps one rule (first error wins) and no
case where malformed input is treated as benign. Help after `--` is data.

## 5. Mathematical contract

Let `A = args`, `S = spec`, `B = len(buf)`, `R = parse(A, S, buf)`.
Let `T` be the index of the first element of `A` equal to `"--"`, or `len(A)`
if there is none. `spelled(a)` holds when `a` is `--remote`, `--all-remotes`,
or begins with `--remote=` or `--all-remotes=`. All statements quantify over
every `A`, every `S` and every `B`; none assumes a well-formed spec.

- T1 Totality and shape. `parse` terminates, reads only indices below
  `len(A)`, and `R` satisfies:
  `R.outcome == Dispatch` iff `R.target != None`;
  `R.outcome == Reject` iff `R.diag.code != None`;
  `R.outcome != Dispatch` implies `remote == ""`, `items` and `rest` empty,
  `has_terminator == false`;
  `R.target == Named` iff `R.remote != ""`, and then `safe(R.remote)`.
- T2 Terminator. If `R.outcome == Dispatch` then
  `R.has_terminator` iff `T < len(A)`, and `R.rest == A[T+1:]` (empty when
  `T == len(A)`). No argument at index `>= T` contributes to `target`,
  `remote` or `items`.
- T3 Tail independence. For all `P`, `X`, `Y`: `parse(P ++ ["--"] ++ X)` and
  `parse(P ++ ["--"] ++ Y)` agree on `outcome`, `target`, `remote`, `items`,
  `has_terminator` and `diag`.
- T4 Local is exact. `R.target == Local` implies no `j < T` has
  `spelled(A[j])`.
- T5 All is exact. `R.target == All` implies `.All in S.remote`, exactly one
  `j < T` has `spelled(A[j])`, and `A[j] == "--all-remotes"`.
- T6 Named is exact. `R.target == Named` implies `.Named in S.remote`,
  exactly one `j < T` has `spelled(A[j])`, and either
  `A[j] == "--remote=" ++ R.remote`, or `A[j] == "--remote"`, `j+1 < T` and
  `A[j+1] == R.remote`.
- T7 No silent downgrade (corollary of T4 to T6, stated for review). If two or
  more `j < T` are spelled, or one spelled argument carries an empty, wildcard
  or unsafe name, or is `--all-remotes=...`, or is `--remote` with no
  following positional before `T`, then `R.outcome != Dispatch`.
- T8 First error is stable. If `parse(P)` rejects with diagnostic `d` and
  `d.code != Missing_Value`, then for every `Z`, `parse(P ++ Z)` rejects
  with `d`. `Missing_Value` is excluded because it is the one error raised by
  the end of input.
- T9 Diagnostic range. On `Reject`, `-1 <= diag.arg_index < len(A)`, and
  `diag.arg_index == -1` iff `diag.code == Invalid_Spec`.
  `diag.option` is one of the four `OPT_` constants or a valid index
  `0 <= diag.option < len(S.options)`. Because of `MAX_ARGS`,
  `diag.arg_index <= MAX_ARGS + 1` and every `Item.arg_index < MAX_ARGS`, so
  the `i32` fields never truncate for any `len(A)`. (Review repair D6: the
  bound is `MAX_ARGS + 1`, not `MAX_ARGS`. A separate-value option at
  `MAX_ARGS - 1` consumes index `MAX_ARGS`, and the next scanned argument
  reports `Too_Many_Args` at `MAX_ARGS + 1`.)
- T10 Borrowing. Every `Item.value` and `R.remote` is either a whole element
  `A[j]` or the suffix of an element `A[j]` after its first `=`, with
  `j < T`. `len(R.items) <= B`. Item `arg_index` values are strictly
  increasing.

Proof guidance (the proof author decides the encoding): the scan can be
modelled over a list of classified arguments, with `classify`,
`remote_name_check` and resolution as parameters. The only string facts the
theorems need are C1, C2 and "Terminator iff `a == "--"`", plus the definition
of `spelled` as resolution to REMOTE or ALL. If the proof takes these as
explicit hypotheses rather than proving them over bytes, the review must list
them, and they are then discharged by the exhaustive classification tests in
section 8, not by Lean. No `sorry`, no admits, no new axioms. A claim that
cannot be proved is reported, not weakened.

Review repair: `proofs/Cliargs.lean` models arguments as byte lists and
defines `classify`, `remote_name_check`, resolution and the scan concretely,
so C1, C2 and "Terminator iff `--`" are proved there rather than assumed.
`spelled` is defined as "classifies as Long or Long_Attached with name
`remote` or `all-remotes`", which is the byte definition above. T5 and T6
are stated as decompositions `A[0:T] = P1 ++ x :: P2` (or
`P1 ++ "--remote" :: name :: P2`) with no spelled argument in `P1 ++ P2`;
this implies the "exactly one j" form and is what the T7 corollaries use.

Proof scope: the Lean model of section 4. Lean says nothing about the Odin
code. The Odin code is tied to the model by replay and tests, reported
separately.

## 6. Quint model

`odin/cliargs/cliargs.qnt`. The model feeds one argument per step from a fixed
alphabet and records the expected result of parsing the argv so far.

- Alphabet (real argv strings): `--remote`, `--remote=prod`, `--remote=`,
  `--remote=*`, `--remote=../x`, `--all-remotes`, `--all-remotes=true`,
  `--help`, `-h`, `--help=1`, `--`, `--output`, `--output=json`, `--var`,
  `--var=-k`, `-v`, `-vv`, `--bogus`, `--=x`, `-`, `prod`, `*`, `file`.
  The model classifies them with its own static table, not by string
  operations.
- Fixed command spec: `output` (Value, single), `var` (Value, multi),
  `verbose` short `v` (Flag, multi); `max_positionals = 2`; item buffer 8.
- State: `op` (`"init"`, `"push"`, `"reset"`), `arg` (input of `push`),
  `caps` (0..3, bit 0 Named, bit 1 All; chosen at `init` and `reset`),
  `argv`, and the expected observables `outcome`, `target`, `remote`, `code`,
  `argIndex`, `option`, `items` (kind, opt, value, argIndex),
  `hasTerminator`, `rest`.
- `init` and `reset` start an empty argv with a nondeterministic `caps`.
  `push` appends one alphabet element. The expected observables are computed
  by a pure fold written from section 4.
- `safe` is written from section 5 over `argv` by counting, independent of the
  fold: T1 shape, T2 with `T` computed as the first index of `--`, T4, T5,
  T6, T9, and "at most 8 items". It must not call the fold's helpers other
  than the alphabet table.
- `*_run` tests, each a fixed action sequence ending in an assertion:
  `local_run`, `named_attached_run`, `named_separate_run`, `all_run`,
  `duplicate_remote_run`, `duplicate_all_run`, `conflict_run` (both orders),
  `missing_value_run`, `flag_like_value_run` (`--remote --`),
  `bad_name_run` (empty, wildcard, unsafe), `unsupported_run` (caps 0),
  `terminator_run` (spelled flags after `--` stay data), `help_run`,
  `help_after_error_run`, `unknown_run`, `too_many_items_run`.

The gate simulates 100 traces of at most 60 steps and runs 1000 samples. That
is sampling, not exhaustive checking; report it as such.

### Replay

`odin/cliargs/replay` holds the fixed spec, `caps`, and an owned copy of the
argv (trace strings are borrowed and expire, so each pushed argument is copied
into storage that lives for the trace; replay may allocate, production may
not). `init` and `reset` decode `caps` and clear the argv. `push` decodes
`arg` from the row and appends it. `matches` calls `cliargs.parse` on the whole
argv and compares every observable listed above with the row. Actual values
come only from `parse`; the runner never reads an expected field into the
state. A divergence prints field names, codes and indices, not argument bytes.

## 7. Failure cases reviewed

| input (caps Named and All unless noted) | result |
| --- | --- |
| empty argv | Dispatch Local |
| `--remote prod`, `--remote=prod` | Dispatch Named `prod` |
| `--all-remotes` | Dispatch All |
| `--remote=a --remote=b`, `--remote a --remote` | Duplicate_Remote at the second |
| `--all-remotes --all-remotes` | Duplicate_All_Remotes |
| `--remote=a --all-remotes`, reversed | Remote_Conflict at the second |
| `--remote` at end | Missing_Value |
| `--remote --all-remotes`, `--remote --`, `--remote -x` | Flag_Like_Value at index 1 |
| `--remote=`, `--remote ""` | Remote_Name_Empty |
| `--remote=*`, `--remote 'a*'`, `--remote=a?` | Remote_Name_Wildcard |
| `--remote=../x`, `--remote=-x`, `--remote=.a`, `--remote -`, 64 bytes, NUL, space, non-ASCII | Remote_Name_Unsafe |
| `--all-remotes=true`, `--all-remotes=`, `--help=1` | Unexpected_Value |
| `--remote=prod`, caps without Named | Remote_Unsupported |
| `--remotes`, `--Remote`, `--all-remote`, `-r`, `--=x`, `---x` | Unknown_Option |
| `-- --remote=* --all-remotes` | Dispatch Local, rest has both, untouched |
| `--remote=prod -- --all-remotes` | Dispatch Named, rest `--all-remotes` |
| `--output=--remote=x` | Value item `--remote=x`, target Local |
| `--output --remote=x` | Flag_Like_Value; never Local with a dropped flag |
| `--help`, `-h` | Help |
| `--help --bogus`, `--bogus --help` | Unknown_Option |
| `-- --help` | Dispatch Local, rest `--help` |
| `-vv`, `-1`, `-ojson` | Unknown_Option |
| third positional with `max_positionals = 2` | Unexpected_Positional |
| ninth item with a buffer of 8 | Too_Many_Items |
| 65 options in the spec | Invalid_Spec, index -1 |
| `MAX_ARGS` positionals then one more (max_positionals large) | Too_Many_Args at index `MAX_ARGS`, option `OPT_NONE` |
| `MAX_ARGS - 1` positionals, `--output v`, then one more | Too_Many_Args at index `MAX_ARGS + 1` |
| `--` followed by `MAX_ARGS` arguments | Dispatch Local, rest holds them all |
| `--remote --bogus` | Flag_Like_Value at 1, option `OPT_REMOTE` |
| `--output` at end, full buffer | Missing_Value at 0, option of `output` (take precedes push) |

Deliberate consequences to accept or overrule at review:

- A separate value can never begin with `-` unless it is exactly `-`. Negative
  numbers and dash-leading values use the attached form or go after `--`.
- Help does not override an error elsewhere before the terminator.
- `Named` with a name the config does not know is a dispatch-time error in the
  caller. This package validates shape only.
- A command without remote capability rejects the remote flags with
  `Remote_Unsupported` instead of ignoring them.

## 8. Acceptance tests

Package tests (`odin test odin/cliargs`, `-debug` and `-o:speed`, bad memory
fails the run):

1. Every row of section 7, asserting the full `Parsed` value including
   `diag.arg_index` and `diag.option`.
2. Classification: the table of 4.1 on fixed inputs, then exhaustively on all
   byte strings of length 0 to 2 and on all strings of length 3 and 4 over
   `{'-', '=', 'a', 'h', '*', 0x00, 0xFF}`, checking C1 and "Terminator iff
   `--`".
3. Names: every single byte 0..255 as a name and as second byte after `a`;
   lengths 62, 63, 64; C2 on every accepted case.
4. Exhaustive selection: all argv of length 0 to 5 over the oracle alphabet
   `--remote`, `--remote=prod`, `--remote=`, `--remote=*`, `--all-remotes`,
   `--all-remotes=true`, `--bad`, `--`, `--help`, `-h`, `prod`, checked
   against T1, T2, T4, T5, T6 and T9 computed directly from the argv by
   counting, for caps 0 to 3.
5. Tail independence: for each such argv containing `--`, replacing the tail
   with hostile strings leaves every field but `rest` unchanged (T3), and
   `raw_data(rest) == raw_data(args[T+1:])` with equal length.
6. Borrowing: `raw_data` of `remote` and of each item value lies inside the
   corresponding `args` element at the offset T10 states; `items` aliases
   `buf`. Mutating a byte of an argument after `parse` is visible through the
   result.
7. First error stability (T8) on the argv set of test 4 with appended
   suffixes.
8. Diagnostics: `message` is non-empty for every code, distinct per code, and
   for a rejected argv built from a unique marker string no message contains
   the marker. `size_of(Diagnostic)` and its field types are asserted so a
   later string field fails the test.
9. Zero value: `Parsed{}` has `outcome == .Reject` and `target == .None`.
10. Spec edge cases: 64 options accepted, 65 rejected; duplicate long names
    resolve to the lowest index; a spec entry named `remote`, `all-remotes` or
    `help` is unreachable; `max_positionals` negative; empty `buf`.
11. Command options: attached and separate values, empty attached value,
    dash-leading attached value, `-` as separate value, repeated `multi`,
    repeated single, short flag, short value option with separate value,
    options after positionals.

Allocation-freedom is established by the `"contextless"` signatures and by
`odin check -vet` with no imports; test 6 confirms no copies.

Gate: `mise run test:cliargs` exits 0, with the full log kept under
`.raven/noko-cliargs/`. Report separately: Lean theorems proved and any
hypotheses they take; Quint samples and steps replayed; Odin test counts.

## 9. Open points for review

1. `scripts/check-noko.sh` does not replay `odin/cliargs/tests/*.itf.json`.
   Until the owner adds that, the implementer replays the directory by hand
   with the gate's replay binary and records the command and exit status.
   Review: accepted as an owner follow-up; not a design defect.
2. Whether `Remote_Unsupported` should instead be `Unknown_Option`. Review:
   keep the distinct code. Both are rejections and T7f proves no dispatch to
   an unsupported target either way.
3. The name grammar admits uppercase. Review: keep it. The grammar is a safety
   shape check; whether a name exists, and how it is compared, is the
   caller's dispatch-time lookup. Tightening later only removes accepted
   inputs and cannot weaken any theorem.

## 10. Review repairs (design-review.md)

R1 `diag.option` is fixed per code (section 4.4). R2 `MAX_ARGS` and
`Too_Many_Args` bound every reported index to `i32` (sections 3, 4.4, 5).
R3 `buf` contents are unspecified after `Reject` and `Help`. R4 the
allocation argument names the no-import rule. R5 the proof models bytes, so
C1, C2 and the terminator fact are theorems, not hypotheses (section 5).
R6 the T9 index bound is `MAX_ARGS + 1` (section 5), proved as `T9_width`.
