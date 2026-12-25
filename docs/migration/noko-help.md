# Noko command help and agent guides

Slice `noko-help`, base `a7b0d28`. Rust reference: `git show 3c7ee38:PATH`.

* **N18**: `noko model --help` and `noko workflow --help` print complete help and exit 0.
* **N62**: `noko help COMMAND` prints a usable guide for agents.

Status: implemented. Nothing has been built or run. `odin/guides`, `odin/flowgraph` and
`odin/operator` pass `odin check -vet` with their test files; `odin/cmd/noko` passes it in
a scratch copy with a prepared TLS package. No test, control or task has run.

**Prerequisite for the type check.** This checkout has no prepared TLS package:
`vendor/odin-http-client/.raven/tls` is missing, so `odin check odin/cmd/noko` fails on
the unchanged base too, in `vendor/odin-http-client/odin/http/tls_gate.odin:5`.
`mise run build:http-tls` prepares it, but builds are forbidden in this phase and vendor/ may not
be edited by hand. The operator has to prepare it, or the gate's product check fails
whatever this slice contains. Gate attempt 1 failed for this reason alone: all three failures
are this one missing path, and `odin/cmd/noko` has exit 0 in a scratch copy that has the package.
Attempt 2 failed in the same way with the package still missing; the scratch check of the revised
tree, test files included, has exit 0 again.

## 1. Verified gap

| Fact | Where |
| --- | --- |
| `noko model --help` is a usage error, exit 2. `model_main` knows only `refresh`, `default` and `model_parse`, which refuses every flag as first word. The text on stderr leaves out `refresh` and `default`. | `odin/cmd/noko/model_cli_darwin.odin:18`, `:104-111`; main.odin:379 |
| `noko model VERB --help` is also exit 2. `refresh` and `default` print their own usage errors. | `model_refresh_darwin.odin:19-20` |
| A check pins the wrong behaviour: `["--help"]` is in the list of bad calls. | `tests/model_list/check.py`, `grammar()` |
| `noko workflow --help` exits 0 but shows one of 38 actions, `inspect FILE`. `noko workflow -h` is exit 2, while `noko -h` works. | `odin/flowgraph/types.odin:78`, `odin/flowgraph/run.odin` `route_ex` |
| `noko help ...`, `noko --skill` and `noko COMMAND --skill` do not exist. They reach the parser of the agent command or of COMMAND and exit 2. | last line of `odin/cmd/noko/main.odin` |
| No guide text exists. `noko --help` is a registry dump of more than 64 KiB that has no entry for 29 of the 53 commands, for example `model`, `plugin` and `package`. | `odin/operator/render.odin` |
| `research`, `plugin`, `sandbox`, `mesh` and `gmail` have no `--help`. `package`, `node`, `session` and `setup` have none for the bare word, only for some or all of their actions (`noko package list --help`, `noko node install --help`, `noko session prune --help`, `noko setup container --help`). | their parsers, see section 6 |

The audit was right about N18 and N62. Two of its details are wrong: Rust has no
`src/commands/model.rs` (the text is in `src/commands/catalog.rs:342`), and
`noko workflow --help` does not fail, it is incomplete.

### What Rust did

* `noko model --help` printed `Usage: noko model <list|show> [arguments]`, and
  `noko workflow --help` one line naming 24 actions. `-h` was equal. Help anywhere
  before `--` won over parsing, and `noko model list --help` printed the leaf.
* `noko help` printed the list of 42 commands, whatever followed it.
* `noko --skill` and `noko COMMAND [SUB...] --skill` printed an embedded
  `SKILL.md` before any configuration was read. There were 43 files.

### Where this differs from Rust, and why

| Difference | Reason |
| --- | --- |
| `noko help COMMAND` prints the guide. Rust ignored COMMAND. | This is the requested operation. `COMMAND --skill` gives the same bytes. |
| `noko help` prints the root guide with one line per command, not bare names. | Same command list, and an agent can choose from it. |
| `--skill` is accepted only as `noko --skill` and `noko COMMAND --skill`. A deeper path such as `noko workflow show --skill` stays a usage error of that command. | Rust needed a second inventory of all subcommands to tell a request from an operand spelled `--skill`. The exact rule cannot mistake data for a request. |
| Help texts give the syntax of each action, not only its name. | "Complete" is the requirement, and the Odin grammar differs from Rust. |
| The guides are new text. The Rust files are used only as a model of form. | They describe options and stores that Odin does not have. Copying them would make agents send refused commands. |
| 11 more guides: `ai`, `connector`, `document`, `gmail`, `google`, `pdf`, `search-index`, `service`, `web`, `work`, `worker`. | These commands are new in Odin. |
| `noko` alone keeps its present result. Rust printed the list. | It belongs to the agent command parser and is not part of this slice. |

## 2. User journey

An agent that knows nothing runs `noko help`. It reads the rules that hold for all
commands and picks a line. It runs `noko help workflow` and gets the actions, their
syntax, two or three runnable examples, what each effect needs and the exit codes. It
then runs the command. A person who tries `noko workflow --help` or
`noko model refresh --help` gets the grammar on stdout with exit 0. A misspelled
command gives one line on stderr that points to `noko help`, exit 2.

## 3. Invariants

1. Help has no effect. It opens no file or store, reads no stdin, environment or HOME,
   starts nothing and uses no network. It is decided before
   `model_args_apply`, which can read the models file.
2. Help goes to stdout with empty stderr and exit 0. A refused help request writes only
   to stderr and exits 2. A failed write exits 1.
3. The word `help` always ends in this feature. It never falls through to another parser.
4. `--skill` is a request only when it is the whole tail or the whole tail after a known
   command. Every other argv reaches its present parser unchanged.
5. No diagnostic repeats argv.
6. Every top-level word dispatched by main.odin except `help` has exactly one guide, and
   every guide has a dispatched word.
7. Every operation of the `odin/operator` registry of the form `noko WORD ACTION` is
   named in the guide of WORD.
8. Short storage gives no text. Nothing truncated is ever published as a guide.
9. Guides are ASCII and contain no machine path, no concrete model name and no secret.

## 4. Packages and ownership

`odin/guides` is a new package with no imports. It holds the texts, the table, the
request decision and the rendering. It is separate from `odin/operator` because the
registry is ordered, has pinned ordinals and is imported by `workcli`, `documentcli` and
others, which should not carry 53 texts. `odin/cmd/noko` owns the process effects.
`odin/flowgraph` keeps its own help route, so `workflow --help` needs no new branch in
main.odin.

All strings are static or borrow argv for one call. The only buffer is a 16 KiB stack
array in `guide_main`. There is no allocation, thread, handle or `defer`. Failure paths
are: unknown command, extra words, short buffer (a defect caught by a test) and a failed
write.

Cost: a guide request compares argv with at most 53 words. Every other start of `noko`
compares two strings more than today.

## 5. API

### `odin/guides/guides.odin`

Write this file as below, with all 53 rows of section 6 in TABLE, sorted by word.

```odin
// Embedded agent guides, one per top-level command, plus the root index. Pure:
// the text is compiled in and nothing here reads a file, the environment or argv
// beyond the borrowed slice. See docs/migration/noko-help.md.
package guides

// Seeded defects for the controls in tests/help_guides. Empty in every real build.
MUTANT :: #config(GUIDES_MUTANT, "")

// Longest accepted body, and a buffer that holds every rendered guide.
BODY_MAX :: 8192
RENDER_CAP :: 16384

// All strings are static.
Guide :: struct {
	word:    string,
	summary: string,
	body:    string,
}

@(private)
ROOT :: Guide{"", "Navigate the noko commands and their guides.", #load("text/noko.md", string)}

// Sorted by word. Every top-level command of cmd/noko has exactly one row.
@(private, rodata)
TABLE := [?]Guide {
	{"gql", "Use the short name of noko graphql.", #load("text/gql.md", string)},
	{"model", "List models and choose the default model of each route.", #load("text/model.md", string)},
}

count :: proc "contextless" () -> int {
	return len(TABLE)
}

at :: proc "contextless" (i: int) -> (g: Guide, ok: bool) {
	if i < 0 || i >= len(TABLE) {return {}, false}
	return TABLE[i], true
}

// Exact word only.
find :: proc "contextless" (word: string) -> (g: Guide, ok: bool) {
	for row in TABLE {
		if row.word == word {return row, true}
	}
	return {}, false
}

Request :: enum u8 {
	Pass, // not a guide request: the ordinary dispatch continues
	Root,
	Command,
	Unknown,
	Usage,
}

// Decide argv after the program name. `--skill` counts only as the whole tail of a
// known command, so an operand spelled --skill always reaches its own parser.
route :: proc "contextless" (args: []string) -> (r: Request, g: Guide) {
	if len(args) == 0 {return .Pass, {}}
	if args[0] == "help" {
		if len(args) == 1 {return .Root, {}}
		if len(args) > 2 {return .Usage, {}}
		if args[1] == "--help" || args[1] == "-h" || args[1] == "help" {return .Root, {}}
		row, known := find(args[1])
		if !known {return .Unknown, {}}
		return .Command, row
	}
	if args[len(args) - 1] != "--skill" {return .Pass, {}}
	if len(args) == 1 {return .Root, {}}
	when MUTANT != "skill_anywhere" {
		if len(args) != 2 {return .Pass, {}}
	}
	row, known := find(args[0])
	if !known {return .Pass, {}}
	return .Command, row
}

@(private)
Writer :: struct {
	buf:   []u8,
	total: int,
}

@(private)
put :: proc "contextless" (w: ^Writer, s: string) {
	if w.total + len(s) <= len(w.buf) {copy(w.buf[w.total:], s)}
	w.total += len(s)
}

@(private)
finish :: proc "contextless" (w: ^Writer) -> (text: string, ok: bool) {
	when MUTANT == "publish_short" {
		return string(w.buf[:min(w.total, len(w.buf))]), true
	}
	if w.total > len(w.buf) {return "", false}
	return string(w.buf[:w.total]), true
}

@(private)
put_head :: proc "contextless" (w: ^Writer, g: Guide) {
	put(w, "---\nname: noko")
	if g.word != "" {
		put(w, "-")
		put(w, g.word)
	}
	put(w, "\ndescription: ")
	put(w, g.summary)
	put(w, "\n---\n\n")
	put(w, g.body)
}

// One guide as a skill document. The result borrows storage. Short storage
// gives no text at all.
render :: proc "contextless" (g: Guide, storage: []u8) -> (text: string, ok: bool) {
	w := Writer{buf = storage}
	put_head(&w, g)
	return finish(&w)
}

// The root guide followed by one generated line per command.
render_root :: proc "contextless" (storage: []u8) -> (text: string, ok: bool) {
	w := Writer{buf = storage}
	put_head(&w, ROOT)
	put(&w, "\n## Commands\n\n")
	for row in TABLE {
		put(&w, "- `")
		put(&w, row.word)
		put(&w, "`: ")
		put(&w, row.summary)
		put(&w, "\n")
	}
	return finish(&w)
}
```

### `odin/cmd/noko/help_main.odin` (new, `package main`)

```odin
// Help that has no owner elsewhere: the agent guides and `noko model --help`.
// Nothing here opens a file, reads stdin or looks at the environment.

import flowrun "../../flowrun"
import guides "../../guides"
import pdfcli "../../pdfcli"

GUIDE_UNKNOWN :: "noko: error: help: unknown command, run noko help for the list\n"
GUIDE_USAGE :: "noko: error: usage: noko help [COMMAND]\n"

@(private)
help_write :: proc(text: string) -> int {
	if pdfcli.write_all(.Out, text) {return 0}
	_ = pdfcli.write_all(.Err, "noko: error: writing the result failed\n")
	return 1
}

// args is argv after the program name. handled is false when this is no guide
// request, and then nothing was written.
guide_main :: proc(args: []string) -> (code: int, handled: bool) {
	request, guide := guides.route(args)
	if request == .Pass {return 0, false}
	flowrun.native_ignore_sigpipe()
	buf: [guides.RENDER_CAP]u8
	text: string
	ok: bool
	switch request {
	case .Pass:
	case .Unknown:
		_ = pdfcli.write_all(.Err, GUIDE_UNKNOWN)
		return 2, true
	case .Usage:
		_ = pdfcli.write_all(.Err, GUIDE_USAGE)
		return 2, true
	case .Root: text, ok = guides.render_root(buf[:])
	case .Command: text, ok = guides.render(guide, buf[:])
	}
	if !ok {
		_ = pdfcli.write_all(.Err, "noko: error: help: the guide does not fit\n")
		return 1, true
	}
	return help_write(text), true
}

// The help of `noko model`, chosen from the words after `model`. Help wins at any
// place before `--`, as no option value may start with a dash. An unknown verb is
// not helped, so it stays a usage error.
model_help :: proc "contextless" (args: []string) -> (text: string, ok: bool) {
	asked := false
	for arg in args {
		if arg == "--" {break}
		if arg == "--help" || arg == "-h" {asked = true}
	}
	if !asked {return "", false}
	switch args[0] {
	case "list": return MODEL_LIST_HELP, true
	case "show": return MODEL_SHOW_HELP, true
	case "refresh": return MODEL_REFRESH_HELP, true
	case "default": return MODEL_DEFAULT_HELP, true
	}
	if len(args[0]) > 0 && args[0][0] == '-' {return MODEL_HELP, true}
	return "", false
}
```

`asked` is true only when `args` has an element, but that element can be the empty string
(`noko model "" --help`), hence the length test.

Keep the help constants in the same file. Compose them so that each grammar exists once:

```odin
@(private) MODEL_LIST_USE :: "noko model list [--provider NAME] [--output text|json] [PROFILE]\n"
@(private) MODEL_SHOW_USE :: "noko model show ID [--output text|json] [PROFILE]\n"
@(private) MODEL_REFRESH_USE :: "noko model refresh --route ROUTE [--source SOURCE] [--authorize-launch --codex ABS] [--credential-fd FD]\n"
@(private) MODEL_DEFAULT_USE :: "noko model default set --route ROUTE MODEL\n" +
	"       noko model default show [--route ROUTE] [--output text|json]\n" +
	"       noko model default clear --route ROUTE\n"
@(private) MODEL_PROFILE_TEXT :: `
PROFILE is --profile-dir ROOT --profile NAME [--actor ACTOR]. ROOT is an absolute private (0700)
directory. Without PROFILE the default profile under HOME is read. ACTOR defaults to local.
`
@(private) MODEL_ROUTE_TEXT :: `
ROUTE is claude-code, codex, cursor, cursor-acp, kiro-acp, muse-acp, opencode-acp, pi-rpc,
antigravity, openai, anthropic, gemini, openrouter or cursor-api.
`
@(private) MODEL_REFRESH_TEXT :: `
refresh is the only verb that starts a program or uses the network. It fetches the model list
of one route and stores it in the private models file. No other command refreshes by itself.
SOURCE               routes                                   needs
codex-app-server     codex                                    --authorize-launch --codex ABS
anthropic-models-api claude-code, anthropic                   --credential-fd FD
openai-models-api    openai                                   --credential-fd FD
gemini-models-api    gemini                                   --credential-fd FD
openrouter-models-api openrouter                              nothing
models-dev           claude-code, anthropic, openai, gemini   nothing
Without --source, codex and openrouter use their own source. The other routes use their API when
--credential-fd is given and models-dev when not. A route without a source refuses refresh:
set its default yourself. FD is an inherited descriptor, 3 to 65535, that yields the key.
--test-loopback PORT is for the test suite only.
`
@(private) MODEL_DEFAULT_TEXT :: `
default set stores your choice for one route and wins over a fetched default. default show prints
the model in effect and its origin. default clear removes your choice. Commands that start an
agent without a model option use this default and refuse when there is none.
`
@(private) MODEL_EXIT_TEXT :: `
exit: 0 success, 1 failure or unknown model, 2 usage or a refused value
`
```

`MODEL_HELP` is `"usage: "` + LIST_USE + indent + SHOW_USE + indent + REFRESH_USE + indent
+ DEFAULT_USE + PROFILE_TEXT + ROUTE_TEXT + REFRESH_TEXT + DEFAULT_TEXT + EXIT_TEXT,
where indent is seven spaces, the width of `usage: `. The `MODEL_*_USE` constants do not hold
the prefix, so each leaf text adds it once:

```odin
@(private) MODEL_LIST_HELP :: "usage: " + MODEL_LIST_USE + MODEL_PROFILE_TEXT + MODEL_EXIT_TEXT
@(private) MODEL_SHOW_HELP :: "usage: " + MODEL_SHOW_USE + MODEL_PROFILE_TEXT + MODEL_EXIT_TEXT
@(private) MODEL_REFRESH_HELP :: "usage: " + MODEL_REFRESH_USE + MODEL_ROUTE_TEXT + MODEL_REFRESH_TEXT + MODEL_EXIT_TEXT
@(private) MODEL_DEFAULT_HELP :: "usage: " + MODEL_DEFAULT_USE + MODEL_ROUTE_TEXT + MODEL_DEFAULT_TEXT + MODEL_EXIT_TEXT
```

ROUTE_TEXT names all 14 values of `mc.Route` (`odin/modelconfig/modelconfig.odin:19`). `cursor-api`
has no source in `mc.source_allowed`, so it is absent from the SOURCE table. Before
writing, compare each sentence with `model_refresh_parse`, `source_allowed`
(`odin/modelconfig/modelconfig.odin:162`), `model_parse` and
`model_default_main`, and correct the text if the code says otherwise. In particular
check in `mf.source_keyed` that openrouter needs no key.

`model_main` starts with:

```odin
	if text, ok := model_help(args); ok {return help_write(text)}
```

`main.odin` already ignores SIGPIPE before `model_main`.

### `odin/cmd/noko/main.odin`

Directly after the root help branch and before `model_args_apply`:

```odin
	// Embedded agent guides: `help [COMMAND]`, `--skill` and `COMMAND --skill` only.
	if len(args) >= 2 && (args[1] == "help" || args[len(args) - 1] == "--skill") {
		if code, handled := guide_main(args[1:]); handled { os.exit(code) }
	}
```

`"help"` joins `SERVICE_RESERVED` after `"graphql"` in `service_serve.odin`. The existing test
`service_reserved_covers_every_shipped_top_level_command` finds the new literal in
main.odin and requires this.

### `odin/flowgraph/help.odin` (new)

Move `HELP_TEXT` out of `types.odin` into this file with the text below. `route_ex` accepts
`-h` like `--help` when it is the only word. `VALIDATE_HELP_TEXT` stays.

```text
usage: noko workflow ACTION [ARGUMENTS]

Registered workflows in the catalog
  list         [QUERY] [--source user|package] [--package NAME] [--activation active|deactivated] [--description TEXT] [--scope auto|user|project] [--output text|json|jsonl|table]
  show         ID [--compact] [--scope auto|user|project] [--output text|json]
  register     SOURCE [--id ID] [--overwrite] [--output text|json]
  import       PATH... [--overwrite] [--output text|json]
  export       ID [--file FILE | --dir DIR] [--compact] [--scope auto|user|project] [--output text|json]
  update       ID FILE [--expected-revision N] [--scope auto|user|project] [--origin-id TOKEN] [--output text|json]   (FILE - reads standard input)
  delete       ID [--scope auto|user|project] [--origin-id TOKEN] [--output text|json]
  activate     ID [--scope auto|user] [--origin-id TOKEN] [--expected SNAPSHOT] [--expected-active true|false] [--output text|json]
  deactivate   ID [the options of activate]
  checkout     ID [--destination DIR] [--scope auto|project] [--overwrite]
  create       NAME --source ID [--destination DIR] [--scope auto|project] [--overwrite]
  consolidate  --source ID --source-origin ID=SNAPSHOT (2 to 7 sources) --replacement FILE --retire deactivate --request KEY [--output text|json]
  self-improve ID --source-session-id N (--dry-run | --yes --change-set-id ID --expected-digest HEX --reason TEXT) [--proposal-id ID]
  catalog      COMMAND ...   explicit catalog directories, see noko workflow catalog --help

Versions
  versions     ID [--limit N] [--before-snapshot SNAPSHOT] [--output text|json]
  version      show ID VERSION [--output text|json] | diff ID VERSION VERSION [--output text|json] | restore ID VERSION --yes [--output text|json]
  restore      ID VERSION --yes [--output text|json]
  definition   history ID [--limit N]
               show ID [--version V] [--field POINTER] [--authored]
               diff ID [--from V] [--to V | --to-source true|false]
               update ID (--patch JSON | --file FILE | --from-file FILE) [--request-id HEX] [EDIT]
               restore ID --version V [--request-id HEX] [EDIT]
               import ID [--from-file FILE] [--force] [--request-id HEX] [EDIT]   (only --force publishes)
               export ID (--to PATH | --file PATH) [--version V] [--overwrite] [--dry-run]
               update-prompt ID HEAD (--text TEXT | --text-file PATH) [--node ID] [--field promptTemplate] [AUDIT]
               undo|redo ID HEAD [AUDIT]
               prune|purge-history ID (--dry-run [FENCE] | --yes --request-id HEX FENCE [--expected-plan HEX]) [AUDIT]
               prune|purge-history --all-workflows (--dry-run | --yes --request-id HEX --expected-plan HEX) [AUDIT]
               prune also takes [--keep N]
               serve --read [--once] [--source] [--author] [--public-contract [--source-file NAME=PATH]... [--allow-source-export]]
               FENCE is --expected-version V --expected-revision R, HEAD is FENCE (--dry-run | --yes --request-id HEX)
               AUDIT is [--reason TEXT] [--actor NAME] [--actor-kind KIND] [--evidence TEXT]
               EDIT is [--expected-version V] [--expected-revision R] [--history-retention N] [--dry-run] [AUDIT]
               every form except serve takes [--output text|json|table]

Files and descriptions, never started
  inspect      [--check-agent] [--file] FILE | ID --output text|json|jsonl [--structure] [--executable]
  usage        ID [--output text|json|jsonl]
  validate     [--check-agent] --file FILE
  manifest     validate PATH [--working-dir DIR] [--output text|json]
  package      ACTION ...    the same actions as noko package

Runs
  run          [OPTIONS] FILE | --store ROOT --run-id N [OPTIONS] FILE   (see run --help and run --store --help)
  review-run   --verify ID --review ID --repair ID --accept ID --authorize-launch --review-driver ABS --workdir ABS --home ABS [OPTIONS] FILE
  status       --store ROOT --run-id N | ID [--output text|json|jsonl]
  cancel       --store ROOT --run-id N
  resume       --store ROOT --run-id N [--param K=V]... [--allow-dependency ID]... [GRANT]
  continue     --store ROOT --run-id N --question-id Q --if-revision R --answer true|false GRANT
  reconcile    --store ROOT --run-id N --revision REV --digest HEAD --operation OP --dispatch-revision D --dispatch-digest HASH --confirm-failure [GRANT]   (in this order)
  rerun        --store ROOT --run-id NEW --from-run N --from-step STEP [GRANT]
  run-child    --store ROOT --run-id N [--max-steps K] [--deadline-ms D] PARENT CHILD
  resume-child --store ROOT --run-id N
  cancel-child --store ROOT --run-id N
  model        inspect --store ROOT --run-id N | set --store ROOT --run-id N --if-revision R --step STEP [--step STEP]... (--model NAME | --profile ID)
  manager      ACTION --store ROOT --run-id N --manager-session-id M [OPTIONS]   (actions: noko workflow manager --help)
  git-finalize --store ROOT --run-id N --revision R --digest D --authorize-local-repo PATH --ref REF --predecessor P --commit C | status --store ROOT --run-id N --revision R --digest D
  serve        FILE | a loopback mode   see noko workflow serve --help

Agent steps start only with an explicit launch grant. noko workflow run --help shows it.
noko help workflow prints examples and the rules of each group.
exit: 0 success, 1 failure, 2 usage
```

Every action stands alone at the start of its line after two spaces, so a check can read
the names. Compare each line with the parser named in section 6 before writing it and
correct the line, not the parser. `restore` and `version` come from `parse_versions` in
`odin/definitioncli/parse.odin`; `checkout` and `create` from
`odin/cmd/noko/workflow_copy_args.odin`.

### `odin/operator/render.odin`

One line in HEADER after the line "Every command also has its own help where listed; ...":

```text
noko help prints a short guide per command for agents: noko help COMMAND.
```

`odin/operator/tests/check.py` has its own copy of HEADER and gets the same line.

## 6. The guides

One file per row: `odin/guides/text/WORD.md`, plus `odin/guides/text/noko.md`.

### Form

The table supplies front matter, so a file starts directly with its heading:

    # noko WORD

    Two to five sentences: what it works on, which store or directory it uses, what it
    never does.

    ## Commands

    ```text
    noko WORD ACTION OPERANDS [OPTIONS]
    ```

    ## Examples

    ```sh
    noko WORD ...
    ```

    ## Notes

    Grants, limits, what stdout holds, exit codes, and related guides as `noko help OTHER`.

Rules:

* The command block has one line per form and starts each with `noko WORD`. Spell every
  action out as its own word at least once. `a|b` counts as two words.
* Take the syntax from the parser in the table, not from Rust and not from memory. Leave
  out an option rather than guess. If an action accepts options that are not listed,
  end the line with `[OPTIONS]` and name where they are printed.
* Write `noko X Y --help` only when the parser answers that exact form with exit 0. The
  built-binary check runs each such form.
* A sentence of the form "options are printed by `noko X --help`" or "there is no help form"
  is a claim about a parser. Open the help constant and confirm that it names them.
* A required option is never hidden in `[OPTIONS]`. An operand such as ID is always shown.
* `[OPTIONS]` is allowed only when the guide names the exact `--help` form that prints those options
  (`noko events --help` does not print those of `events emit`). Where the parser has no such help,
  as for `workflow definition`, `plugin config` and the default-store `session list`, spell them out.
* Examples are complete commands with placeholders as shell variables: `"$ROOT"`,
  `"$FILE"`, `"$MODEL"`. Never a real model name, account, host or home path. Local
  loopback addresses are allowed.
* State effects plainly: what is written, what starts an agent, what uses the network.
  Where a command starts an agent, say which grant it needs and what access the agent
  then has, as its parser defines it (`send`, `drone`, `run`, `ai`).
* State what is refused in this build. `noko gmail` refuses every route, because the
  shipped binary has no account context or transport (`odin/cmd/noko/main.odin:667`).
* ASCII, LF, one final newline, at most 8192 bytes, no line over 400 bytes. Aim for
  1 to 3 KiB. `workflow` and `work` may be longer.

### Rows

"Required words" are the actions that must appear in the guide. They were read from the
parsers for this design and are the expected values of the Python check. Copy them into
the check from here, not from the guide texts.

| word | summary | required words | grammar source under `odin/` |
| --- | --- | --- | --- |
| ai | Run one agent turn or inspect a quota response. | run quota | `aicli/render.odin:13`, `quotacli/cli.odin:34` |
| auth | Invite and revoke local web users. | invite users revoke-user revoke-key | `authcli/cli_darwin.odin` |
| board | Edit and read the default local work board. | create move locate unlocate status comment promote list show view link | `workcli/board.odin:11` |
| cache | Store, read and prune cached workflow data. | configure put get keys protect reconcile maintain delete prune | `cachecli/parse.odin` |
| call-step | Run one step of a registered workflow. | (none) | `callstep/args.odin:11` |
| config | Read and change configuration and profile settings. | path show init validate set | `cmd/noko/local_args.odin:160` |
| connector | Install and call versioned local connectors. | list create install inspect activate resolve invoke revoke remove upgrade | `connectors/host/cli_darwin.odin:113` |
| doctor | Report offline readiness of a profile and its storage. | storage | `cmd/noko/local_args.odin:217`, `doctor_storage_darwin.odin:14` |
| document | Detect and convert local documents. | detect convert | `documentcli/cli.odin`, `connectors/catalog/catalog.odin` |
| drone | Follow and control delegated agents. | list status monitor answer cancel approve | `workcli/delegation.odin:38,250-315`, `delegate/parse.odin` |
| environment | Report and reload the settings a process uses. | status reload session | `cmd/noko/local_args.odin:191` |
| events | Receive, replay and serve local events. | init receive replay deliver ack reconcile occurrence schedules validate emit serve list replies | `cmd/noko/events_*.odin`, `eventvalidationcli/host_darwin.odin:27` |
| gc | Preview expired local storage, or delete it with --yes. | (none) | `cmd/noko/gc_darwin.odin:18` |
| gmail | Read mail, once an account is connected. | message messages collect resume digest profile labels thread threads attachment | `connectors/gmail/gmail.odin:150-260` |
| google | Sign in to Google accounts. | auth login accounts status refresh logout revoke | `connectors/google/cli.odin:32` |
| gql | Use the short name of noko graphql. | the words of graphql | `cmd/noko/graphql_darwin.odin` |
| graphql | Run local GraphQL documents and session operations. | execute document schema session inspect-session workflow-session session-health session-progress manager-session send-manager-message replay-communication retry-communication retry-communication-delivery | `cmd/noko/graphql_darwin.odin:20`, `snapshot_cli_darwin.odin:17`, `activity_cli_darwin.odin:27`, `graphmanagercli/command.odin` |
| hook | Record agent hook events and accept one hook request. | claude codex cursor gemini intake | `hookcli/hookcli.odin`, `cmd/noko/hook_darwin.odin` |
| instance | Create, run and stop named workflow instances. | create show list update remove serve reload run executions cancel | `cmd/noko/instance_darwin.odin:14-81`, `instance_execution_darwin.odin` |
| knowledge | Keep notes and attachments in notebooks. | add update show list search attach link find related export read-attachment create edit delete | `knowledgecli/help.odin` |
| loop | Read, compare and start review loops. | status evidence gates list history stats baseline findings regress diff promote recover start | `loopcli/help.odin`, `loopbaselinecli/parse.odin:9`, `loopops/args.odin:30` |
| memory | Keep versioned records and raw values. | save load search tags related-ids metadata history undo redo show-version restore-version retire-history get put update delete snapshot gc | `memoryrecordcli/parse.odin`, `memorycli/run_darwin.odin:17` |
| mesh | Administer the local mesh identity and peers. | init peer serve nodes telemetry delegate-policy | `meshcli/parse.odin:55` |
| model | List models and choose the default model of each route. | list show refresh default | section 5 |
| node | Search, install and run single nodes. | list search run install | `cmd/noko/node_catalog.odin:12`, `noderun/args.odin:45`, `pluginexec/local/ops_darwin.odin:14` |
| package | Create, install, run and publish workflow packages. | init validate list status pack search registry publish install ci update remove checkout sync run temp-run | `pkgcli/parse.odin:43`, `cmd/noko/package_store_darwin.odin:15` |
| pdf | Read one local PDF file. | info pages text outline validate attachments images extract-attachments extract-images | `pdfcli/render.odin:10` |
| plugin | Install, trust, configure and run plugins. | list enable disable log install link unlink uninstall update trust search download action exec config config-dir | `pluginregistry/request.odin:36`, `plugincli/cli_darwin.odin:19`, `pluginexec/local/ops_darwin.odin:15` |
| provider | Manage local provider entries. | list show add update refresh remove serve | `cmd/noko/providers_cli_darwin.odin:16` |
| research | Ask research questions and keep the threads. | ask show close promote | `researchcli/parse.odin` |
| routine | Keep a registry of recurring work. | create inspect list disable set-status set-overlap-policy complete delete serve | `cmd/noko/routine_darwin.odin:18` |
| rrun | Run one node, the short name of noko node run. | (none) | `noderun/args.odin:46` |
| run | Run a registered workflow or a workflow file. | (none) | `directrun/args.odin:6` |
| sandbox | Register container profiles for sandboxed work. | container list register remove default show | `containercli/parse.odin` |
| search | Search committed local stores. | (none) | `searchcli/parse.odin:12` |
| search-index | Build and query a persistent search index. | rebuild sync status query | `searchcli/parse.odin:30` |
| send | Hand one instruction to a host or a local agent. | (none) | `sendcli/parse.odin:49`, `delegate/parse.odin` |
| serve | Run or probe the loopback web console. | status health overview graphql | `webcli/webcli_darwin.odin:16` |
| service | Discover local services and issue access keys. | discover serve key issue inspect revoke | `cmd/noko/service_main.odin`, `service_serve.odin:16`, `service_key_darwin.odin:20` |
| session | Inspect, continue and maintain saved runs. | list latest show status logs export monitor events diff family lineage result reconcile prune health handover continue progress rerun resume step-runs | `runhost/session_darwin.odin:56`, `runhost/session_report.odin:56`, `cmd/noko/default_session_darwin.odin:37`, `sessioncli/parse.odin`, `sessionhandover/args.odin:13`, `runhost/session_maintenance_darwin.odin:65` |
| setup | Prepare a container runtime. | container | `containerops/args.odin:6` |
| specialist | Delegate tasks and run specialist jobs. | submit status cancel smoke reconcile execute serve catalog catalog-refresh preview delegate renew run handover release resume retry | `specialistcli/cli.odin:17`, `workcli/delegation.odin:38`, `cmd/noko/specialist_catalog_darwin.odin:65` |
| storage | Move objects and compact local storage. | put get head list delete compact container | `storagecli/parse.odin:75`, `storagecli/compact_parse.odin:20`, `containerops/args.odin:5` |
| task | Answer, run and hand over runtime tasks. | list show run answer decide reconcile bind handover seal handovers awaiting serve head takeover | `cmd/noko/task_commands_darwin.odin:20`, `task_darwin.odin:16`, `task_attempts_darwin.odin:18`, `task_reconcile_darwin.odin:19` |
| topic | Manage topics and their policy. | list show activity create set-policy rename reorder pin unpin pause snooze resume settle archive | `topiccli/run_darwin.odin:56` |
| tui | View and control a saved run in the terminal. | (none) | `tui/status_darwin.odin:9`, `tui/control_darwin.odin:21` |
| version | Print the build version. | (none) | `cmd/noko/local_args.odin:227` |
| voice | Capture speech to an inbox. | listen devices | `voice/parse.odin:12` |
| web | Read public web pages and feeds. | fetch feed | `connectors/web/cli.odin:12` |
| work | Edit a work board with explicit grants. | register create retitle move locate unlocate status link unlink comment promote list lanes show tree dependencies depend undepend unblock assign deliver accept reject retry supersede reopen handover-show serve deliverable-record deliverable-list deliverable-verify | `workcli/help.odin`, work entries of `operator/operator.odin` and `operator/tree.odin` |
| worker | Classify documents in isolated local processes. | classify resume cancel inspect | `workerhost/cli_darwin.odin:20` |
| workflow | Register, version, run and serve workflows. | the 38 actions of section 5 | section 5, `planhost/cli/`, `runhost/types.odin`, `workflowcli/workflowcli.odin` |
| workflow-call | Call one workflow from another. | (none) | `directrun/args.odin:12` |

If a parser proves that a required word is wrong, correct this table and the check
together and record it in `notes/implementation.md`.

`text/noko.md` starts with `# noko` and holds, in at most 3 KiB: what Noko is; how to get
help (`noko help COMMAND`, `noko COMMAND --skill`, `noko --help` for the registry of
operations with effect and authority); where data lives (`HOME/.noko` unless a command names
a store); the common notation (ROOT private 0700 directory, run IDs are positive
decimals, the launch grant); that agent work starts only with an explicit grant; and the common
exit codes 0 success, 1 failure, 2 usage, with the note that single commands define
more. It contains no command list, because the renderer appends it.

## 7. Files

New: `odin/guides/guides.odin`, `odin/guides/guides_test.odin`, `odin/guides/text/*.md`
(54), `odin/flowgraph/help.odin`, `odin/cmd/noko/help_main.odin`,
`odin/cmd/noko/help_main_test.odin`, `tests/help_guides/check.py`.

Changed: `odin/cmd/noko/main.odin` (4 lines), `odin/cmd/noko/service_serve.odin` (1 word),
`odin/cmd/noko/model_cli_darwin.odin` (1 line), `odin/flowgraph/types.odin`,
`odin/flowgraph/run.odin`, `odin/flowgraph/flowgraph_test.odin`,
`odin/flowgraph/tests/check.py`, `odin/flowgraph/design.md` (the help paragraph),
`odin/operator/render.odin` (1 line), `odin/operator/tests/check.py` (1 line),
`tests/model_list/check.py`, `ODIN-PACKAGES.md` (one paragraph on `odin/guides`),
`mise.toml`.

## 8. Proofs and models

None. There is no state, concurrency or arithmetic beyond one bounded length sum over
static text. `route` is a total function of argv with five results, and the test enumerates
its cases. A Quint model would only repeat the function.

## 9. Acceptance tests

### `odin/guides/guides_test.odin`, 8 tests

1. `table_is_sorted_and_unique`: each word is greater than the one before, matches
   `[a-z][a-z-]*`, and `find` returns the row at the same index. `count()` is the literal 53.
2. `every_body_has_the_form`: starts with `# noko WORD\n`; contains `\n## Commands\n`,
   `\n## Examples\n` and `\n## Notes\n`, each once and in this order; ends with exactly one
   LF; is ASCII without CR or tab; is at most BODY_MAX bytes; no line is over 400 bytes.
   Summaries have 10 to 80 bytes, end with a period and contain no `:` followed by a space,
   which would break the YAML line.
3. `bodies_name_no_machine_or_model`: none of `/Users`, `/Volumes`, `~/Library`, `claude-opus`,
   `claude-sonnet`, `gpt-`, `gemini-3`, `gemini-4` in a body or in `noko.md`.
4. `help_words_route`: literal cases. `{}` Pass; `{"help"}`, `{"help","--help"}`,
   `{"help","-h"}`, `{"help","help"}` Root; `{"help","model"}` Command with word `model`;
   `{"help","nosuch"}`, `{"help",""}`, `{"help","Model"}` Unknown;
   `{"help","workflow","run"}` Usage; `{"model","list"}` Pass.
5. `skill_is_exact`: `{"--skill"}` Root; `{"model","--skill"}` Command `model`;
   `{"nosuch","--skill"}`, `{"--skill","model"}`, `{"send","text","--skill"}`,
   `{"workflow","show","--skill"}`, `{"model","--skill","x"}` Pass.
6. `render_writes_front_matter`: a local Guide `{"x", "Sum.", "# noko x\n"}` gives the
   literal `"---\nname: noko-x\ndescription: Sum.\n---\n\n# noko x\n"`.
7. `render_refuses_one_byte_short`: the literal of test 6 has 49 bytes. Storage of 49 bytes
   succeeds and storage of 48 bytes gives `"", false`. The same comparison for the root with
   its own length and length minus 1.
8. `root_lists_every_command_once_and_fits`: with RENDER_CAP bytes the root renders, starts
   with `---\nname: noko\n`, and holds the line "- `WORD`: SUMMARY" once for each row. Every
   guide renders in RENDER_CAP bytes.

Count for test 7: `---\n` 4, `name: noko-x\n` 13, `description: Sum.\n` 18, `---\n` 4, LF 1,
`# noko x\n` 9, together 49. The test holds the literals 49 and 48, not `len` of the text.

### `odin/cmd/noko/help_main_test.odin`, 5 tests

1. `guides_match_the_dispatch`: reuse `add_dispatch_words` from `service_serve_test.odin`.
   Every dispatched word except `help` has a guide, and every guide word is dispatched.
2. `guides_name_every_registered_operation`: for each `operator` entry and each `|`
   alternative of its syntax that starts with `noko WORD ACTION`, where both match `[a-z-]+`
   and WORD does not start with a dash, the body of WORD contains ACTION as a whole word
   (neighbours are not `[a-z0-9-]`). At least 80 pairs are compared, so an empty loop fails.
3. `guide_branch_precedes_the_model_defaults`: in `MAIN_SOURCE` the text `guide_main(args[1:])`
   occurs once, after `root_help())` and before `model_args_apply(args)`.
4. `model_help_selects_its_text`: literal cases. `{}`, `{"list"}`, `{"lists","--help"}`,
   `{"","--help"}`, `{"show","--","--help"}` give none. `{"--help"}`, `{"-h"}`,
   `{"--output","json","-h"}` give MODEL_HELP. `{"list","--help"}`, `{"show","x","-h"}`,
   `{"refresh","--route","codex","--help"}`, `{"default","set","--help"}` give their leaf text.
   MODEL_HELP and the four leaf texts each start with `usage: noko model ` and hold `usage: ` once.
5. `model_help_names_every_route_and_source`: every `mc.route_name` and every
   `mc.source_name` except None and Test_Loopback occurs in MODEL_HELP and
   MODEL_REFRESH_HELP as a whole word (neighbours are not `[a-z0-9-]`), so that `cursor-acp`
   does not stand in for `cursor`. MODEL_DEFAULT_HELP names every route in the same way. Every table row SOURCE and route agrees with `mc.source_allowed`: for
   each source, the routes printed on its line are exactly the allowed ones.

### `odin/flowgraph`

Replace the pinned text in `test_command_surface`. `{"--help"}` and `{"-h"}` both exit 0, print
`HELP_TEXT`, have empty stderr and take no snapshot. `HELP_TEXT` starts with
`usage: noko workflow ACTION`, and each of the 38 authored names stands at a line start as
`"\n  NAME "`. Remove `{"-h"}` from the bad tails and add `{"-h","x"}`. The number of tests
in the package does not change. In `odin/flowgraph/tests/check.py` replace `HELP` with the
same authored list, move `["-h"]` out of the usage list and add `["-h", "x"]`.

### `tests/model_list/check.py`

Remove `["--help"]` from `bad`. Add: `["--help"]`, `["-h"]`, `["list", "--help"]`,
`["refresh", "--help"]` and `["default", "set", "-h"]` exit 0 with empty stderr and stdout
that starts with `usage: noko model`.

### `tests/help_guides/check.py`

`check.py source` reads files only. `check.py run NOKO WORK` drives the built command with
stdin at `/dev/null`, `PATH=/usr/bin:/bin`, and HOME and the working directory as new empty
private directories. `check.py controls WORK` runs the mutation controls. The expected words
are one literal dict `WORDS` copied from section 6 and one literal list `ACTIONS` of the 38
workflow actions.

`source`:

* The words compared with `args[1]` in main.odin, comments removed, minus `help`, equal
  `set(WORDS)` and equal the file names in `odin/guides/text` minus `noko`.
* Every `args[2] == "X"` in a condition that also has `args[1] == "workflow"` is in `ACTIONS`.
* Every word in `WORDS[w]` is a whole word in `text/w.md`. For `workflow` it is `ACTIONS`.

`run`:

* For each word: `help W` exits 0, stderr is empty, stdout starts with
  `---\nname: noko-W\ndescription: ` and ends with the bytes of `text/W.md`. `W --skill` gives
  equal bytes.
* `help`, `help --help`, `help -h` and `--skill` are equal, and list all words.
* `help nosuch-canary` and `help a b` exit 2 with empty stdout, one stderr line and no canary.
* Every inline or block text `noko A [B ...] --help` in a guide, taken as whole tokens of
  `[a-z-]+`, exits 0 with nonempty stdout. At least 20 are found.
* `workflow --help` and `workflow -h` are equal, exit 0, empty stderr, and hold each name of
  `ACTIONS` at a line start.
* Each listed action has an owner: `workflow NAME --no-such-option` does not give exactly
  `noko: workflow: usage\n`, which only the last fallback prints. Exempt `inspect` and
  `validate`, whose owner prints this line, and use `package list` and `manifest validate`
  for the two that need a second word. Control: `workflow nosuch --no-such-option` gives
  exactly that line.
* The model help cases of `tests/model_list/check.py`, plus `model nosuch --help` exit 2.
* Refused data stays data: `workflow show --skill` exits 2 with empty stdout.
* stdout closed before start (`noko help workflow` into a pipe whose reader is closed): exit 1,
  no signal death.
* After all calls HOME and the working directory are still empty, except for the calls with
  `--no-such-option`, which run in a separate HOME.

### Mutation controls, `check.py controls`

| Control | Seeded defect | Must fail | Must still pass |
| --- | --- | --- | --- |
| `skill_anywhere` | `-define:GUIDES_MUTANT=skill_anywhere` | `guides.skill_is_exact` | `guides.help_words_route` |
| `publish_short` | `-define:GUIDES_MUTANT=publish_short` | `guides.render_refuses_one_byte_short` | `guides.render_writes_front_matter` |
| `new_command` | a copy of main.odin with one more `args[1] == "zzcommand"` branch | the `source` comparison, naming `zzcommand` | unchanged main.odin |
| `lost_action` | the text of `text/session.md` with the whole word `lineage` replaced by `x` | the `source` word check, naming `session lineage` | the unchanged text |

The first two build the package tests into WORK. Each argv is `odin test odin/guides -vet`
with `check_modes.tool()` as its one mode flag (`-o:none` unless `ODIN_CHECK_RELEASE=1`),
`ODIN_TEST_NAMES` and `-out:`. A mutant build adds its define and `-keep-executable`, because
`odin test` deletes its binary after the run. The script imports `check_modes` from `scripts/`;
rules R3, R5 and R6 of `scripts/verify_check_modes.py` require this form. A clean run of the
four named tests comes first. Each mutant is compiled once: `odin test` runs the test that must
still pass, then the kept binary runs the one that must fail with `-tests:NAME` (nonzero exit
and the test name in the output). The runner exits 0 when no name matches, so every run also
requires the exact count: `Finished 4 tests in` for the clean run, `Finished 1 test in` for
the others. The last two call the
check functions with changed text in memory, so no file in the checkout is touched.

## 10. The mise task

Add `"verify:help-guides"` to `[tasks.test] depends`, and this task beside
`verify:discovery`. The counts 8 and 5 are those of section 9.

```toml
[tasks."verify:help-guides"]
description = "Verify noko help, the embedded agent guides and the help of noko model and noko workflow: package boundary, unit tests, source drift, the built command without network, and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
d="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/guides --forbid odin/operator --forbid odin/cmd --forbid odin/pdfcli --forbid vendor
python -B "$deps" odin/cmd/noko --require odin/guides --require odin/flowgraph --require odin/operator
python -B tests/help_guides/check.py source
names=main.guides_match_the_dispatch,main.guides_name_every_registered_operation,main.guide_branch_precedes_the_model_defaults,main.model_help_selects_its_text,main.model_help_names_every_route_and_source
count() {
  want=$1; shift
  out=$(odin test "$@" -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 2>&1) || { echo "$out"; exit 1; }
  echo "$out"
  echo "$out" | grep -Eq "Finished $want tests"
}
for mode in $check_modes; do
  count 8 odin/guides -o:"$mode" -out:"$d/guides-$mode"
  count 5 odin/cmd/noko -vet-packages:main -o:"$mode" -define:ODIN_TEST_NAMES="$names" -out:"$d/noko-help-$mode"
done
odin test odin/flowgraph -vet -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/flowgraph"
python -B tests/help_guides/check.py run "$check_noko" "$d/run"
python -B tests/help_guides/check.py controls "$d/controls"
'''
```

## 11. Implementation instructions

1. Read the odin-safety SKILL.md, then sections 5 and 6 here. Record the output of
   `git show 3c7ee38:skills/noko-graphql/SKILL.md` as an example of form only.
2. Create `odin/guides/guides.odin` from section 5 with all 53 rows and summaries of section 6.
3. Write `text/noko.md` and the 53 guides, one at a time: open the named parser, list its
   actions and options, write the file, then compare each command line with the parser again.
   Do `workflow`, `run`, `session`, `model`, `work`, `package`, `plugin` and `send` first, as
   they are used most. `gql.md` names all actions itself and says that `noko graphql` is the
   same family.
4. Run `odin check odin/guides -vet -no-entry-point`, also with each `GUIDES_MUTANT`.
5. Create `odin/flowgraph/help.odin`, remove `HELP_TEXT` from `types.odin`, admit `-h` in
   `route_ex`, and update the package test, its Python check and `design.md`.
6. Create `odin/cmd/noko/help_main.odin`. Add the branch to main.odin, `"help"` to
   `SERVICE_RESERVED` and the first line of `model_main`.
7. Add the header line to `odin/operator/render.odin` and to `odin/operator/tests/check.py`.
8. Write the two test files and `tests/help_guides/check.py`. Trace each case by hand.
9. Update `tests/model_list/check.py` and `ODIN-PACKAGES.md`, then `mise.toml`.
10. `python3 -B tests/help_guides/check.py source` reads files only and is not a build. Whether
    it may run now is the owner's rule: only the type checks are allowed, so do not run
    it. Trace it by reading and mark it NOT RUN.
11. Run the whole type check named in the brief. Repair every finding on a changed line.
12. Write `notes/implementation.md`: files, every test and control as NOT RUN, each place
    where this design was corrected from a parser, and the expected failures of section 12.

Do not edit `odin/flowplan`, `odin/flowrun`, `odin/runhost`, `odin/runstore`, `odin/planhost`,
`vendor/` or any Rust file.

## 12. Left open

* **Three checks in packages owned by `noko-command-steps` pin the old help of
  `noko workflow --help` and fail in the build phase until they are changed:**
  `odin/flowrun/check.py:477` (`stage_preserve`), `odin/flowrun/tests/check.py:827` and
  `odin/planhost/tests/check.py:272`. This slice may not edit those packages. The change at the
  merge is the same in each: require exit 0, empty stderr and stdout that starts with
  `b"usage: noko workflow ACTION"` instead of the exact old bytes.
* Slices that add a top-level command (notion, events and others) must add one guide file,
  one row, one entry in `WORDS` and raise the count 53. Otherwise test 1 of section 9 and the
  `source` check fail after the merge. That is intended. Slices that change a grammar, among
  them gmail, plugins, packages and gc, should correct their guide line.
* `--help` for the commands that have none (`research`, `plugin`, `sandbox`, `mesh`, `gmail`) and
  for the bare words `package`, `node`, `session` and `setup`. Their guides cover the need. A later slice can point their usage
  errors to `noko help COMMAND`.
* `noko COMMAND SUB --skill` and `noko help COMMAND ACTION` (one action only).
* Installing the guides as skill files for other agents. Rust did not do this either.

There are no Gekko gaps: this slice has no user interface.
