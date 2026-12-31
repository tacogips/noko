"""Exact offline checks of root discovery on the built composed `noko` binary.

Usage: check.py NOKO_BINARY

The expected index is authored here, separately from odin/operator, and
compared byte for byte. Nothing launches a provider, binds a socket or opens a
window. Scratch directories are created under TMPDIR and left for the owner of
the run to reclaim.
"""
import hashlib
import json
import os
import re
import stat
import subprocess
import sys
import tempfile

EXE = os.path.abspath(sys.argv[1])
REPO = os.getcwd()
FAILS = []


def check(cond, what):
    if not cond:
        FAILS.append(what)
        print(f"FAIL: {what}", file=sys.stderr)


# --------------------------------------------------------------------------
# Independently authored expectation for the root index.

HEADER = (
    "noko: shipped operations (noko --help | noko -h)\n"
    "Every command also has its own help where listed; help never reads files, starts agents or writes.\n"
    "noko help prints a short guide per command for agents: noko help COMMAND.\n"
    "Listing a command grants nothing: launches and writes need the explicit options shown.\n"
    "\n"
    "key:\n"
    "  GRANT  --authorize-launch --claude ABS --workdir ABS --home ABS [--model NAME]\n"
    "         (use --codex ABS in place of --claude; see the second noko.ai.run example)\n"
    "  ROOT   private store directory; N is the run id, a positive decimal\n"
    "  ABS    absolute path; $FILE, $ROOT, $WORK are your own local paths\n"
    "  PROFILES  existing private (0700) absolute directory of profiles; NAME is [a-z][a-z0-9_-]{0,31}\n"
    "  DIR    private work board directory (absolute, mode 0700); TOPIC is topic:SLUG\n"
    "  READ   --store DIR --topic TOPIC [--json]\n"
    "  EDIT   READ options plus --profile local --target local --operation noko.work.ACTION --write --expected VERSION\n"
    "  PGRANT --authorize-launch --workdir ABS --default-profile ID --profile ID EXECUTABLE PRIVATE_ROOT\n"
    "         (repeat --profile for 1-3 distinct IDs from claude, codex, agy; never combined with GRANT)\n"
    "  CAT    NOKO_CATALOG_CONFIG and NOKO_CATALOG_STORE: absolute private (0700) directories or paired _FD descriptors;\n"
    "         FILE operands need NOKO_CATALOG_PROJECT or its _FD in the same mode; $KEY is 32 hex, $HEAD and $OLD are AUTHORITY/ID/N\n"
    "  SCOPE  --store ABS --library L --notebook B (--topic T | --topicless); ABS is a private (0700) store directory, no links\n"
    "  CONSENT  --confirm VERB user ID L B (topic T|topicless) V R [PEER P] equal to the command; V the store version, R the note revision\n"
    "  RUNTIME  N is the run id, ROOT a private store; token and bearer as for --catalog\n"
    "  Durable runs may seal one distinct --allow-model with an explicit base model;\n"
    "  repeat the matching GRANT on resume to launch. Model set needs the current\n"
    "  revision and a sealed model, and never authorizes launch or redirects running work.\n"
    "  Launch --profile ID (PGRANT, model set --profile) picks a provider, model and effort for durable steps;\n"
    "  config --profile NAME only picks local settings under --profile-dir. Neither supplies the other's authority.\n"
    "  A profile switch starts a fresh provider session at the next dispatch with the recorded predecessor outputs as\n"
    "  context; no provider session is transferred, and resume needs the whole PGRANT again.\n"
    "  Catalog verbs pass only their own right; run launches nothing and refuses agent steps. noko workflow serve --catalog\n"
    "  is the loopback catalog host; noko workflow serve FILE stays the read-only file server.\n"
)
FOOTER = ("\nmore: noko ai run --help, noko pdf --help, noko tui --help,\n"
          "      noko config --help, noko environment --help, noko doctor --help, noko work --help, noko work serve --help,\n"
          "      noko workflow catalog --help, noko workflow serve --catalog --help, noko workflow serve --runtime --help,\n      noko knowledge --help, noko search --help, noko document --help, noko ai quota --help,\n"
          "      noko service key --help, noko workflow serve --managed --help, noko storage --help\n")
ROOT_LIMIT = 131072
DOCUMENT_GROUP = "local documents (read-only, untrusted output; explicit read authorization)"
QUOTA_GROUP = "offline quota inspection (one response on stdin; no provider, no model start)"
GIT_FINAL_GROUP = "local Git finalization (one explicit request, one private local repository, one fixed branch update)"
FAMILY_GROUP = "local child reservations (one parent call of one child under one private journal; no agent, no provider)"
LOCAL_GROUP = "local profiles and readiness (this process only; no daemon contacted)"
KNOWLEDGE_GROUP = "local user notes (one private store directory; no chat, system, index or remote access)"
RUNTIME_GROUP = "local workflow runtime (one loopback GraphQL read of one saved run; no launch, no write)"
WORK_SERVICE_GROUP = "local work list over loopback GraphQL"
COMPARE_GROUP = "local session comparison (two saved runs, read-only, one shared store lock; no launch, no write)"
SEARCH_GROUP ="local search (committed stores you name; no network, no writes)"

# group, id, label, syntax, examples, effect, auth, offline
ROWS = [
    ("general", "noko.cli.version", "print the build version",
     "noko --version | noko version [--output text|json]", ["noko version --output json"],
     "prints the build version", "none", "itself; noko version --help"),
    ("local workflows", "noko.workflow.inspect", "preview a workflow topology",
     "noko workflow inspect [--check-agent] [--file] FILE", ['noko workflow inspect "$FILE"'],
     "reads FILE", "none", "itself"),
    ("local workflows", "noko.workflow.validate", "report admission digests",
     "noko workflow validate [--check-agent] --file FILE", ['noko workflow validate --file "$FILE"'],
     "reads FILE, never launches", "none", "itself; noko workflow validate --help"),
    ("local workflows", "noko.workflow.run", "run a workflow once, bounded",
     "noko workflow run [GRANT] [--file] FILE", ['noko workflow run GRANT "$FILE"'],
     "reads FILE, launches agent steps", "GRANT for agent steps; HTTP providers: noko workflow run --http --help",
     'noko workflow validate --file "$FILE"; noko workflow run --help'),
    ("local workflows", "noko.workflow.review-run", "run a review workflow through a driver",
     "noko workflow review-run --verify V --review R --repair P --accept A --authorize-launch --review-driver ABS --workdir ABS --home ABS [--max-steps N] [--deadline-ms MS] [--param K=V ...] [--allow-dependency ID ...] FILE",
     ['noko workflow review-run --verify v --review r --repair p --accept a --authorize-launch --review-driver "$DRIVER" --workdir "$WORK" --home "$HOME_DIR" "$FILE"'],
     "launches the review driver", "--authorize-launch and absolute driver, workdir and home",
     'noko workflow validate --file "$FILE"; noko workflow review-run --help'),
    ("local workflows", "noko.workflow.serve", "serve a read-only loopback GraphQL view",
     "noko workflow serve [--once] [--check-agent] [--file] FILE", ['noko workflow serve --once "$FILE"'],
     "binds loopback and serves one immutable graph", "launcher secret on stdin, bearer on each request",
     'noko workflow inspect "$FILE"; noko workflow serve --help'),
    ("durable runs and sessions", "noko.workflow.run.durable", "run with durable saved state",
     "noko workflow run --store ROOT --run-id N [GRANT [--allow-model NAME] | PGRANT] (FILE | --catalog-snapshot AUTHORITY/ID/SEQ [--param K=V ...] [--allow-dependency ID ...])"
     " | noko workflow run --store ROOT --run-id N --durable-window [--max-steps N] [--deadline-ms MS] [GRANT] FILE",
     ['noko workflow run --store "$ROOT" --run-id 7 --durable-window GRANT "$FILE"',
      'noko workflow run --store "$ROOT" --run-id 7 --authorize-launch --workdir "$WORK" --default-profile claude --profile claude "$CLAUDE" "$PRIVATE" "$FILE"'],
     "creates store state, launches agent steps",
     "private ROOT; GRANT (one distinct --allow-model needs an explicit base) or PGRANT, never both; the grant seals what later steps may use"
     "; --durable-window takes the single Claude GRANT, never PGRANT or --allow-model, and no grant for pure plans"
     "; --durable-window goes right after --run-id, once, and only on run or resume; one local session owns the window; status and cancel by ID take no flag and never launch",
     'noko workflow validate --file "$FILE"; noko workflow run --help'),
    ("durable runs and sessions", "noko.workflow.status", "read a saved run status",
     "noko workflow status --store ROOT --run-id N", ['noko workflow status --store "$ROOT" --run-id 7'],
     "reads the store", "private ROOT", "itself"),
    ("durable runs and sessions", "noko.session.status", "read a confirmed session receipt",
     "noko session status N --store ROOT [--output json]", ['noko session status 7 --store "$ROOT" --output json'],
     "reads the store", "private ROOT", "itself"),
    ("durable runs and sessions", "noko.tui.status", "view a saved run in the terminal",
     "noko tui --store ROOT --run-id N", ['noko tui --store "$ROOT" --run-id 7 > "$SNAPSHOT"'],
     "reads the store; interactive view on a terminal", "private ROOT",
     "redirect stdout for a plain snapshot; noko tui --help"),
    ("durable runs and sessions", "noko.workflow.cancel", "request cancellation of a saved run",
     "noko workflow cancel --store ROOT --run-id N", ['noko workflow cancel --store "$ROOT" --run-id 7'],
     "records the request in the store", "private ROOT",
     'noko workflow status --store "$ROOT" --run-id 7; noko workflow cancel --help'),
    ("durable runs and sessions", "noko.workflow.resume", "continue saved work",
     "noko workflow resume --store ROOT --run-id N [GRANT [--allow-model NAME] | PGRANT]"
     " | noko workflow resume --store ROOT --run-id N --durable-window [GRANT]"
     " | noko workflow resume --store ROOT --run-id N [GRANT [--allow-model NAME] | PGRANT] [--param K=V ...] [--allow-dependency ID ...]",
     ['noko workflow resume --store "$ROOT" --run-id 7 --durable-window GRANT',
      'noko workflow resume --store "$ROOT" --run-id 7 --authorize-launch --workdir "$WORK" --default-profile claude --profile claude "$CLAUDE" "$PRIVATE"'],
     "may write the store and launch agent steps in a new process; same run, journal and prior outputs",
     "private ROOT; repeat the entire matching GRANT or PGRANT to launch"
     "; --durable-window needs fresh matching single GRANT to launch, none for grant-free recovery, never PGRANT"
     "; --durable-window goes right after --run-id, once, and only on run or resume; one local session owns the window; status and cancel by ID take no flag and never launch",
     'noko workflow status --store "$ROOT" --run-id 7; noko workflow resume --help'),
    ("durable runs and sessions", "noko.workflow.model.inspect",
     "read sealed models or profiles, desired versus last dispatched, and history",
     "noko workflow model inspect --store ROOT --run-id N", ['noko workflow model inspect --store "$ROOT" --run-id 7'],
     "reads the store; works while a run owner is live", "private ROOT", "itself"),
    ("durable runs and sessions", "noko.workflow.model.set", "record a future per-step model or launch-profile choice",
     "noko workflow model set --store ROOT --run-id N --if-revision R --step STEP [--step STEP] (--model NAME | --profile ID)",
     ['noko workflow model set --store "$ROOT" --run-id 7 --if-revision 0 --step review --model "$MODEL"',
      'noko workflow model set --store "$ROOT" --run-id 7 --if-revision 0 --step review --step revision --profile codex'],
     "records one atomic choice for future steps, never launches or changes dispatched work",
     "private ROOT; current revision R; --model needs a sealed model, --profile ID needs a profile sealed by the run",
     'noko workflow model inspect --store "$ROOT" --run-id 7; noko workflow model set --help'),
    ("agent turns", "noko.ai.run", "run one authorized agent turn",
     "noko ai run --authorize-launch --claude ABS --workdir ABS --home ABS [--model NAME] --prompt-stdin"
     " | noko ai run --authorize-launch --protocol PROFILE --grant-launcher PROFILE --executable ABS"
     " --workdir ABS --scratch-root ABS --model ID --grant-model ID --prompt-stdin"
     " | noko ai run --authorize-launch --http PROVIDER --grant-provider PROVIDER --model ID --grant-model ID"
     " --endpoint BASE --grant-endpoint BASE --credential-fd FD [--revoke-fd FD] --prompt-stdin",
     ['noko ai run --authorize-launch --claude "$CLAUDE" --workdir "$WORK" --home "$HOME_DIR" --prompt-stdin < "$PROMPT"',
      'noko ai run --authorize-launch --codex "$CODEX" --workdir "$WORK" --home "$WORK/empty-home" --model "$MODEL" --trusted-profile --prompt-stdin < "$PROMPT"'],
     "launches one agent turn or, for --http, sends one request to the one granted endpoint; reads the prompt on stdin",
     "GRANT with absolute paths; PROFILE is pi-rpc, cursor-acp, kiro-acp, opencode-acp or muse-acp"
     " with its own launcher and model grant; PROVIDER is cursor-api, openai, anthropic, gemini or openrouter"
     " with its own exact provider, model and endpoint grant and a private credential pipe"
     " (a public base sends over the internet); trust conditions in noko ai run --help", "noko ai run --help"),
    ("local PDF files", "noko.pdf.info", "read PDF metadata",
     "noko pdf info FILE", ['noko pdf info "$FILE"'], "reads FILE", "none", "itself"),
    ("local PDF files", "noko.pdf.pages", "read PDF page geometry",
     "noko pdf pages [--pages SPEC] FILE", ['noko pdf pages --pages 1,3-5 "$FILE"'], "reads FILE", "none", "itself"),
    ("local PDF files", "noko.pdf.text", "extract PDF text",
     "noko pdf text [--pages SPEC] [--max-text-bytes N] FILE", ['noko pdf text --pages 1-2 "$FILE"'],
     "reads FILE", "none", "itself"),
    ("local PDF files", "noko.pdf.outline", "read PDF outline",
     "noko pdf outline FILE", ['noko pdf outline "$FILE"'], "reads FILE", "none", "itself"),
]
ORIGINAL_IDS = [r[1] for r in ROWS[:-1]]
check(ROWS[-1][1] == "noko.pdf.outline", "outline is the last PDF action")
check(len(ORIGINAL_IDS) == 18 and len(set(ORIGINAL_IDS)) == 18, "reference holds the original 18 distinct IDs")
P = '--profile-dir "$PROFILES" --profile dev'
ROWS += [
    (LOCAL_GROUP, "noko.config.path", "report a profile settings path",
     "noko config path --profile-dir PROFILES --profile NAME [--output text|json]", [f"noko config path {P}"],
     "prints the path, never opens it", "none", "itself; noko config --help"),
    (LOCAL_GROUP, "noko.config.init", "create a private profile with revision 1 settings",
     "noko config init --profile-dir PROFILES --profile NAME [--output text|json]", [f"noko config init {P}"],
     "creates PROFILES/NAME and its settings file, owner-only",
     "existing private (0700) PROFILES; fails if the profile exists",
     f"noko config validate {P}; noko config --help"),
    (LOCAL_GROUP, "noko.config.show", "show stored or effective settings",
     "noko config show [--effective] --profile-dir PROFILES --profile NAME [--output text|json]",
     [f"noko config show --effective {P} --output json"],
     "reads the profile settings, never creates them", "none", "itself; noko config --help"),
    (LOCAL_GROUP, "noko.config.validate", "report profile presence, validity and reason",
     "noko config validate --profile-dir PROFILES --profile NAME [--output text|json]", [f"noko config validate {P}"],
     "reads the profile settings, never creates them", "none", "itself; noko config --help"),
    (LOCAL_GROUP, "noko.config.set", "change run_store or artifact_root at an expected revision",
     "noko config set KEY VALUE --expected-revision R --profile-dir PROFILES --profile NAME [--output text|json]",
     [f'noko config set run_store runs --expected-revision 1 {P}'],
     "atomically replaces the settings file at revision R+1",
     "R is the current revision, else exit 3; VALUE a lowercase leaf name inside the profile directory",
     f"noko config show {P}; noko config --help"),
    (LOCAL_GROUP, "noko.environment.status", "report the admitted local settings revision",
     "noko environment status --profile-dir PROFILES --profile NAME [--output text|json]",
     [f"noko environment status {P}"],
     "reads the profile settings in this process; no daemon contacted", "none", "itself; noko environment --help"),
    (LOCAL_GROUP, "noko.environment.reload", "reread settings in this process only",
     "noko environment reload --profile-dir PROFILES --profile NAME [--output text|json]",
     [f"noko environment reload {P}"],
     "rereads settings in this process; no daemon is reloaded", "none",
     f"noko config validate {P}; noko environment --help"),
    (LOCAL_GROUP, "noko.environment.session", "read a session receipt from the profile run store",
     "noko environment session N --profile-dir PROFILES --profile NAME [--output text|json]",
     [f"noko environment session 7 {P} --output json"],
     "reads settings, then the configured run store read-only", "configured private run store",
     f"noko doctor {P}; noko environment --help"),
    (LOCAL_GROUP, "noko.doctor", "report offline readiness of profile, stores and platform",
     "noko doctor --profile-dir PROFILES --profile NAME [--output text|json]", [f"noko doctor {P}"],
     "file metadata only; runs no program, no network, no credentials", "none", "itself; noko doctor --help"),
]
# Local work board entries, authored independently of the registry.
W_GROUP = "local work board"
W_EDIT_FX = "one atomic edit of board.img in DIR; unchanged repeats keep the version"
W_EDIT_AUTH = "private DIR; EDIT grant naming this exact operation and the current store VERSION"
W_EDIT_OFF = "noko work list --store DIR --topic TOPIC; noko work ACTION --help"
W_READ_FX = "reads board.img; never creates, locks or repairs"
W_READ_AUTH = "private DIR; read only, no grant"
G = "--profile local --target local --operation noko.work.%s --write --expected %s"


def w_edit(action, label, syntax_tail, expected, tail):
    ex = f'noko work {action} --store "$DIR" --topic topic:demo ' + (G % (action, expected)) + tail
    return (W_GROUP, f"noko.work.{action}", label, f"noko work {action} EDIT{syntax_tail}", [ex],
            W_EDIT_FX, W_EDIT_AUTH, W_EDIT_OFF)


def w_read(action, label, syntax_tail, tail, off):
    ex = f'noko work {action} --store "$DIR" --topic topic:demo' + tail
    return (W_GROUP, f"noko.work.{action}", label, f"noko work {action} READ{syntax_tail}", [ex],
            W_READ_FX, W_READ_AUTH, off)


ROWS += [
    w_edit("register", "register a topic without an anchor", "", "0", ""),
    w_edit("create", "create a folder, project or task", " KIND TITLE [PARENT]", "1", ' project "Ship the board"'),
    w_edit("retitle", "replace an item title", " TASK TITLE", "2", ' 2 "Ship the board v1"'),
    w_edit("move", "replace or remove the primary placement", " TASK PARENT|none", "3", " 3 2"),
    w_edit("locate", "add a placement", " TASK PARENT", "4", " 3 1"),
    w_edit("unlocate", "remove a placement", " TASK PARENT", "5", " 3 1"),
    w_edit("status", "move an item through the status policy", " TASK STATUS REVISION", "6", " 3 todo 0"),
    w_edit("link", "add a directed link", " FROM TO", "7", " 3 2"),
    w_edit("comment", "append a comment", " TASK BODY [REPLY]", "8", ' 3 "Split the docs work out"'),
    w_edit("promote", "promote a comment to a backlog child", " TASK COMMENT", "9", " 3 1"),
    w_read("list", "list a topic in ID order with its anchor", "", " --json", "itself; noko work list --help"),
    w_read("lanes", "show the eleven status lanes with hierarchy", "", "", "itself; noko work lanes --help"),
    w_read("show", "show one item with placements, comments and links", " TASK", " 3", "itself; noko work show --help"),
]
# register is the only edit whose example has no operands after the grant.
check(len(ROWS) == 41, "the first 41 entries are unchanged in number")
# Workflow catalog, authored independently of clispec and the registry.
C_GROUP = "local workflow catalog (explicit private directories; offline, no provider)"
CP = "noko workflow catalog "
C_INPUTS = " [--param K=V ...] [--allow-dependency ID ...]"
C_COMPARE_INPUTS = " [--left-param K=V ...] [--right-param K=V ...] [--left-allow-dependency ID ...] [--right-allow-dependency ID ...]"
C_OFF = "itself; noko workflow catalog --help"
C_FILE_OFF = 'noko workflow validate --file "$FILE"; noko workflow catalog --help'
CATALOG_VERBS = ["init", "import", "update", "restore", "delete", "list", "versions", "show", "export", "compare",
                 "receipt", "inspect", "validate", "run"]


def c_row(verb, label, usage, examples, effect, auth, offline=C_OFF):
    return (C_GROUP, f"noko.workflow.catalog.{verb}", label, CP + usage, [CP + e for e in examples], effect, auth, offline)


ROWS += [
    c_row("init", "initialize the private catalog explicitly", "init", ["init"],
          "creates the catalog authority and database once; fails if present", "CAT; Admin right"),
    c_row("import", "import 1-8 ID and FILE pairs atomically", "import ID FILE [ID FILE ...] --request KEY --reason TEXT" + C_INPUTS,
          ['import demo "$FILE" --request $KEY --reason "first import"'],
          "reads each FILE, commits every pair or none", "CAT with PROJECT; Author right", C_FILE_OFF),
    c_row("update", "replace the live head with a new FILE", "update ID FILE --expected SNAPSHOT --request KEY --reason TEXT" + C_INPUTS,
          ['update demo "$FILE" --expected $HEAD --request $KEY --reason "edit"'],
          "reads FILE, appends it when the expected head is live", "CAT with PROJECT; Author right", C_FILE_OFF),
    c_row("restore", "append a historical snapshot as the head", "restore ID SNAPSHOT --expected SNAPSHOT --request KEY --reason TEXT" + C_INPUTS,
          ['restore demo $OLD --expected $HEAD --request $KEY --reason "revert"'],
          "appends the earlier content when the expected head is live", "CAT; Author right",
          "noko workflow catalog show demo $OLD; noko workflow catalog --help"),
    c_row("delete", "append a tombstone, keeping history", "delete ID --expected SNAPSHOT --request KEY --reason TEXT",
          ['delete demo --expected $HEAD --request $KEY --reason "retire"'],
          "appends a tombstone when the expected head is live; history kept", "CAT; Delete (independent of Author) right",
          "noko workflow catalog show demo $HEAD; noko workflow catalog --help"),
    c_row("list", "page the catalog heads", "list [--after CURSOR] [--limit N]", ["list --limit 25", "list --after $HEAD --limit 100"],
          "reads heads; writes nothing, never creates a store", "CAT; Read right"),
    c_row("versions", "page one ID's history", "versions ID [--before-snapshot SNAPSHOT] [--limit N]",
          ["versions demo --limit 10", "versions demo --before-snapshot $HEAD"],
          "reads one ID's history; writes nothing", "CAT; Read right"),
    c_row("show", "show snapshot metadata without source", "show ID [SNAPSHOT]" + C_INPUTS, ["show demo $HEAD"],
          "reads metadata only, never the source; writes nothing", "CAT; Read right"),
    c_row("export", "write the exact source bytes", "export ID [SNAPSHOT]" + C_INPUTS, ["export demo $HEAD"],
          "prints the exact source bytes, no added newline; refuses a tombstone", "CAT; Read and Source rights"),
    c_row("compare", "compare two snapshots as byte edits", "compare ID SNAPSHOT SNAPSHOT" + C_COMPARE_INPUTS, ["compare demo $OLD $HEAD"],
          "prints common prefix and suffix with the removed and inserted bytes; each side takes its own params and dependencies for this call only", "CAT; Read and Source rights"),
    c_row("receipt", "recover a change receipt by request key", "receipt KEY", ["receipt $KEY"],
          "reads the original receipt; writes nothing", "CAT; Read right"),
    c_row("inspect", "preview node, step, edge and entry counts", "inspect ID [SNAPSHOT]" + C_INPUTS, ["inspect demo"],
          "reads admitted bytes, prints counts; never launches", "CAT; Read right"),
    c_row("validate", "report an admitted snapshot valid", "validate ID [SNAPSHOT]" + C_INPUTS, ["validate demo $HEAD"],
          "prints valid for an admitted snapshot; never launches", "CAT; Read right"),
    c_row("run", "run the expected live head from pinned bytes", "run ID --expected SNAPSHOT" + C_INPUTS, ["run demo --expected $HEAD"],
          "runs the live head from catalog bytes, no FILE reread; agent steps refused; params and dependencies apply to this call only",
          "CAT; Read for selection only; no launch right",
          "noko workflow catalog inspect demo; noko workflow catalog --help"),
    (C_GROUP, "noko.workflow.serve.catalog", "serve the catalog over loopback GraphQL, 12 fields",
     "noko workflow serve --catalog [--once] [--read] [--source] [--author] [--delete] [--allow-dependency ID ...]",
     ['noko workflow serve --catalog --once --read --source < "$TOKEN"'],
     "binds 127.0.0.1 only; changes need --author or --delete, none by default",
     "CAT; 64-hex token on stdin, bearer on each request; at least one right flag, --source needs --read; no init or run field",
     "noko workflow serve --catalog --help; the file server stays noko workflow serve FILE"),
]
WANT_IDS = [r[1] for r in ROWS]
check(len(WANT_IDS) == 56 and len(set(WANT_IDS)) == 56 and WANT_IDS[:18] == ORIGINAL_IDS,
      "reference holds 56 distinct IDs, the original 18 first and unchanged")
EXTRA_EXAMPLES = sum(len(r[4]) - 1 for r in ROWS)
check(EXTRA_EXAMPLES == 6, "six entries carry a second example")

S = '--store "$STORE" --library lib --notebook book --topicless'
KS = "noko knowledge"
# Authored here, apart from the registry: the eleven local note operations.
ROWS += [
    (KNOWLEDGE_GROUP, "noko.knowledge.create", "create a note from bounded Markdown",
     "noko knowledge create SCOPE ID --actor user --version V --revision 0 CONSENT (--file ABS | --stdin) [--tag CLASS:VALUE]... [--output text|json]",
     [f'{KS} create {S} 7 --actor user --version 0 --revision 0 --confirm create user 7 lib book topicless 0 0 --file "$NOTE"'],
     "after admission reads one Markdown file or stdin, then writes the store once",
     "private STORE; CONSENT equal to the command; V the current store version; ID unused and chosen by you",
     f'{KS} list {S}; {KS} --help'),
    (KNOWLEDGE_GROUP, "noko.knowledge.show", "show a note's metadata, tags and attachments",
     "noko knowledge show SCOPE ID [--output text|json]", [f"{KS} show {S} 7 --output json"],
     "reads the store, never the body", "private STORE; absent, hidden and deleted notes look the same",
     "itself; noko knowledge --help"),
    (KNOWLEDGE_GROUP, "noko.knowledge.export", "write a note's Markdown unchanged to stdout",
     "noko knowledge export SCOPE ID --revision R --raw-stdout", [f'{KS} export {S} 7 --revision 1 --raw-stdout > "$OUT"'],
     "reads the store, writes only raw bytes to stdout", "stdout is not a terminal; R is the current revision",
     f"{KS} show {S} 7; {KS} --help"),
    (KNOWLEDGE_GROUP, "noko.knowledge.list", "list notes of one scope and report the store version",
     "noko knowledge list SCOPE [--after ID] [--limit N] [--output text|json]",
     [f'{KS} list --store "$STORE" --library lib --notebook book --topic "東京" --limit 20 --output json'],
     "reads titles and revisions, never bodies", "private STORE; always prints the version V for a first write",
     "itself; noko knowledge --help"),
    (KNOWLEDGE_GROUP, "noko.knowledge.find", "find the first note whose title slug matches",
     "noko knowledge find SCOPE --title TEXT [--output text|json]", [f'{KS} find {S} --title "Weekly plan"'],
     "reads titles in the scope", "title only: no body, ranked or indexed search", "itself; noko knowledge --help"),
    (KNOWLEDGE_GROUP, "noko.knowledge.edit", "replace a note's Markdown, tags kept unless replaced or cleared",
     "noko knowledge edit SCOPE ID --actor user --version V --revision R CONSENT (--file ABS | --stdin) [--tag CLASS:VALUE]... | --clear-tags [--output text|json]",
     [f'{KS} edit {S} 7 --actor user --version 1 --revision 1 --confirm edit user 7 lib book topicless 1 1 --stdin < "$NOTE"'],
     "after admission reads one Markdown file or stdin, then writes the store once",
     "private STORE; CONSENT equal to the command; V and R current; the topic cannot move",
     f"{KS} show {S} 7; {KS} --help"),
    (KNOWLEDGE_GROUP, "noko.knowledge.attach", "attach immutable bytes to a note",
     "noko knowledge attach SCOPE ID --actor user --version V --revision R CONSENT --media-type TYPE/SUBTYPE (--file ABS | --stdin) [--output text|json]",
     [f'{KS} attach {S} 7 --actor user --version 2 --revision 2 --confirm attach user 7 lib book topicless 2 2 --media-type image/png --file "$IMAGE"'],
     "after admission reads one file or stdin, stores the object, then writes the store once",
     "private STORE; CONSENT equal to the command; V and R current; the same bytes again change nothing",
     f"{KS} show {S} 7; {KS} --help"),
    (KNOWLEDGE_GROUP, "noko.knowledge.read-attachment", "write verified attachment bytes unchanged to stdout",
     "noko knowledge read-attachment SCOPE ID --revision R --digest HEX --raw-stdout",
     [f'{KS} read-attachment {S} 7 --revision 3 --digest "$DIGEST" --raw-stdout > "$OUT"'],
     "reads the store, writes only raw bytes to stdout",
     "stdout is not a terminal; HEX is 64 lowercase digits listed by show; R current",
     f"{KS} show {S} 7; {KS} --help"),
    (KNOWLEDGE_GROUP, "noko.knowledge.link", "link a note to a peer note in the same scope",
     "noko knowledge link SCOPE ID PEER --actor user --version V --revision R --peer-revision P CONSENT [--output text|json]",
     [f"{KS} link {S} 7 8 --actor user --version 3 --revision 3 --peer-revision 1 --confirm link user 7 lib book topicless 3 3 PEER 8"],
     "writes one directed edge to the store", "private STORE; CONSENT with PEER equal to the command; both revisions current",
     f"{KS} related {S} 7; {KS} --help"),
    (KNOWLEDGE_GROUP, "noko.knowledge.related", "list outgoing links to notes you can read",
     "noko knowledge related SCOPE ID [--output text|json]", [f"{KS} related {S} 7"],
     "reads the store", "unreadable peers are left out", "itself; noko knowledge --help"),
    (KNOWLEDGE_GROUP, "noko.knowledge.delete", "permanently retire a note and its links",
     "noko knowledge delete SCOPE ID --actor user --version V --revision R CONSENT [--output text|json]",
     [f"{KS} delete {S} 7 --actor user --version 4 --revision 4 --confirm delete user 7 lib book topicless 4 4"],
     "removes the note, its edges and bindings; the ID is never reused",
     "private STORE; CONSENT equal to the command; V and R current",
     f"{KS} show {S} 7; {KS} --help"),
]
# Authored here, apart from the registry: the local search operation.
ROWS += [
    (SEARCH_GROUP, "noko.search", "search committed tasks, comments and notes in stores you name",
     "noko search [--board DIR --board-topic SLUG] [--knowledge DIR (--note-scope LIB BOOK TOPIC | --note-scope-none LIB BOOK)] [--scope all|tasks|comments|notes] [--topic NAME | --topicless] [--mode literal|word] [--limit N] [--output text|json] [--] QUERY...",
     ['noko search --board "$BOARD" --board-topic ops --scope tasks quartzneedle',
      'noko search --board "$BOARD" --board-topic ops --knowledge "$KNOWLEDGE" --note-scope lib book ops --output json -- -quartzneedle'],
     "reads the named private store directories under shared locks; writes nothing, no network",
     "private BOARD and KNOWLEDGE directories, exactly one binding per source the scope needs",
     "itself; noko search --help"),
]
KNOWLEDGE_IDS = [row[1] for row in ROWS if row[0] == KNOWLEDGE_GROUP]
check(len(KNOWLEDGE_IDS) == 11 and ROWS[-1][1] == "noko.search", "knowledge and search operations")
PRIOR_IDS = [r[1] for r in ROWS]
AUTH = "--authorize-read asserts DIR is an absolute private (0700) local directory in your exclusive custody"
ROWS += [
    (DOCUMENT_GROUP, "noko.document.detect", "classify local CSV, text, Markdown, RTF, PDF, EPUB and Office documents without converting",
     "noko document detect --authorize-read --directory ABS --file LEAF [--file LEAF ...] [--policy stop|continue] [--max-input-kib N] [--output json]",
     ['noko document detect --authorize-read --directory "$DIR" --file report.csv --file notes.pdf'],
     "reads a bounded prefix of each LEAF inside DIR but an eligible size-capped EPUB is read in full to index it, never converts or follows links", AUTH,
     "itself; noko document detect --help"),
    (DOCUMENT_GROUP, "noko.document.convert", "convert local CSV, text, Markdown, RTF, PDF text, EPUB and Office documents to untrusted Markdown",
     "noko document convert --authorize-read --directory ABS --file LEAF [--file LEAF ...] [--policy stop|continue] [--max-input-kib N] [--max-output-kib N] [--output json]",
     ['noko document convert --authorize-read --directory "$DIR" --file report.csv --policy continue'],
     "reads each LEAF inside DIR (an eligible size-capped EPUB is read in full) and prints bounded Markdown as untrusted data, never executes it", AUTH,
     'noko document detect --authorize-read --directory "$DIR" --file report.csv; noko document convert --help'),
]
ROWS += [
    (RUNTIME_GROUP, "noko.workflow.serve.runtime", "serve one confirmed session receipt over loopback GraphQL",
     "noko workflow serve --runtime N --store ROOT --once",
     ['noko workflow serve --runtime 7 --store "$ROOT" --once < "$TOKEN"'],
     "binds 127.0.0.1 only; reads one saved run's confirmed receipt once; never launches or writes",
     "private ROOT; 64-hex token on stdin, bearer on the one request; sessionStatus only",
     'noko session status 7 --store "$ROOT" --output json; noko workflow serve --runtime --help'),
    (WORK_SERVICE_GROUP, "noko.work.serve", "serve the committed task list of one topic over loopback GraphQL",
     "noko work serve --store ROOT --topic TOPIC --once",
     ['noko work serve --store "$DIR" --topic topic:ops --once < "$TOKEN"'],
     "binds 127.0.0.1 only; reads one committed snapshot of the one named topic once; never writes, creates or launches",
     "private DIR (0700) and one TOPIC fixed at launch; 64-hex token on stdin, bearer on the one request; workList only",
     'noko work list --store "$DIR" --topic topic:ops --json; noko work serve --help'),
]
RUNTIME_PRIOR_IDS = [r[1] for r in ROWS]
check(len(RUNTIME_PRIOR_IDS) == 72 and RUNTIME_PRIOR_IDS[:len(PRIOR_IDS)] == PRIOR_IDS
      and RUNTIME_PRIOR_IDS[68:70] == ["noko.document.detect", "noko.document.convert"]
      and RUNTIME_PRIOR_IDS[70] == "noko.workflow.serve.runtime" and RUNTIME_PRIOR_IDS[71] == "noko.work.serve",
      "the prior 72 IDs are frozen in order, documents pinned at 68 and 69, runtime at 70, work service at 71")
ROWS += [
    (QUOTA_GROUP, "noko.ai.quota", "inspect one provider quota response from stdin, offline and read-only",
     "noko ai quota --route ROUTE --source SOURCE < RESPONSE",
     ['noko ai quota --route kiro --source text < "$RESPONSE"',
      r"""printf '%s\n' '{"five_hour":{"utilization":0}}' | noko ai quota --route claude --source oauth"""],
     "reads one bounded response from stdin and writes one JSON line; no file, environment, process or network",
     "none; the caller asserts the route and source of the response, which grants no model access",
     "itself; noko ai quota --help"),
]
EXPORT_GROUP = "explicit stored result export (one private store; writes only stdout)"
ROWS += [
    (EXPORT_GROUP, "noko.session.result", "export the confirmed root result bytes of a successful session",
     "noko session result N --store ROOT",
     ['noko session result 7 --store "$ROOT" > "$OUT"'],
     "reads the store; writes only the exact verified result bytes to stdout, nothing else",
     "private ROOT; confirmed successful session whose root result matches its receipt",
     'noko session status 7 --store "$ROOT" --output json'),
]
HISTORY_GROUP = "confirmed session history (read-only event pages from a private store; no launch, no write)"
ROWS += [
    (HISTORY_GROUP, "noko.session.events", "read one page of confirmed session events",
     "noko session events N --store ROOT [--after N] [--limit N]",
     ['noko session events 7 --store "$ROOT" --after 1 --limit 8'],
     "reads the store; redacted structural rows only", "private ROOT",
     'noko session status 7 --store "$ROOT"'),
]
RUNTIME_PRIOR = [r[1] for r in ROWS]
ROWS += [
    (COMPARE_GROUP, "noko.session.diff", "compare two confirmed saved runs",
     "noko session diff LEFT RIGHT --store ROOT [--output json]",
     ['noko session diff 7 8 --store "$ROOT" --output json'],
     "reads two saved runs under one shared store lock; redacted result, never launches or writes",
     "private ROOT; LEFT and RIGHT are run ids; both runs confirmed under one lock, no live writer",
     'noko session status 7 --store "$ROOT" --output json'),
]
SESSION_PRIOR = [r[1] for r in ROWS]
ROWS += [
    (GIT_FINAL_GROUP, "noko.workflow.git-finalize", "advance one local branch once for one confirmed successful run",
     "noko workflow git-finalize --store ROOT --run-id ID --revision N --digest D --authorize-local-repo PATH --ref REF --predecessor P --commit C",
     ['noko workflow git-finalize --store "$ROOT" --run-id 7 --revision "$N" --digest "$D" --authorize-local-repo "$REPO" --ref refs/heads/noko-finalize/main --predecessor "$P" --commit "$C"'],
     "records one durable intent in the run directory and compare-and-swaps one existing local branch from P to C through fixed local Git; never creates commits, never pushes, never touches a checkout",
     "private ROOT; REVISION and DIGEST of the confirmed successful session; PATH is a private disposable nonbare local repository; REF under refs/heads/noko-finalize/; P and C full lowercase commit IDs, C with the single parent P",
     'noko session status 7 --store "$ROOT" --output json; noko workflow git-finalize status --store "$ROOT" --run-id 7 --revision "$N" --digest "$D"'),
    (GIT_FINAL_GROUP, "noko.workflow.git-finalize.status", "read the durable finalization record of one run",
     "noko workflow git-finalize status --store ROOT --run-id ID --revision N --digest D",
     ['noko workflow git-finalize status --store "$ROOT" --run-id 7 --revision "$N" --digest "$D"'],
     "reads the store, never runs Git and never adopts or repairs",
     "private ROOT; REVISION and DIGEST of the confirmed successful session",
     "itself"),
]
GIT_PRIOR = [r[1] for r in ROWS]
MEMORY_GROUP = "versioned durable memory (one private store directory; offline, no provider, only an explicit gc --apply deletes unreachable blobs)"
ROWS += [
    (MEMORY_GROUP, "noko.memory", "read and write scoped versioned values with history, diff, snapshots and explicit retention",
     "noko memory (get | put | update | delete | history | diff | restore | snapshot (capture | list | inspect) | snapshot | snapshot-get | pin | unpin | stage | release | rebuild | query | gc) --store DIR [options]",
     ['printf alpha | noko memory put --store "$DIR" --scope a --key k --expected 0 --delivery d1'],
     "put, update and stage read one value from stdin then write once to DIR; get, history, diff, snapshot-get, query and gc --dry-run only read; snapshot list and inspect write only pin lifetime observations; gc --apply deletes only unreachable blobs",
     "private DIR with mode 0700; only put may initialize it; EXPECTED must equal the current version; a repeated DELIVERY replays; snapshot capture and restore need the exact scope epoch from snapshot list and append only; gc --apply needs the token of an exact dry run",
     'noko memory history --store "$DIR" --scope a --key k; noko memory snapshot list --store "$DIR" --scope a; noko memory --help'),
]
MEMORY_PRIOR = [r[1] for r in ROWS]
ROWS += [
    (FAMILY_GROUP, "noko.workflow.run-child", "run a parent workflow whose second step calls one child workflow",
     "noko workflow run-child --store ROOT --run-id N [--max-steps K] [--deadline-ms D] PARENT CHILD",
     ['noko workflow run-child --store "$ROOT" --run-id 7 "$PARENT" "$CHILD"'],
     "reads PARENT and CHILD once, creates one journal that holds both, starts no agent",
     "private ROOT; two different noko-local-v1 workflows of pass steps; one call, depth one",
     'noko workflow validate --file "$PARENT"; noko workflow run-child --help'),
    (FAMILY_GROUP, "noko.workflow.resume-child", "continue a saved child reservation run",
     "noko workflow resume-child --store ROOT --run-id N", ['noko workflow resume-child --store "$ROOT" --run-id 7'],
     "continues the saved journal from its checked prefix; takes no new input, budget or deadline",
     "private ROOT", 'noko session family 7 --store "$ROOT"; noko workflow resume-child --help'),
    (FAMILY_GROUP, "noko.workflow.cancel-child", "stop a saved child reservation run",
     "noko workflow cancel-child --store ROOT --run-id N", ['noko workflow cancel-child --store "$ROOT" --run-id 7'],
     "commits one root stop that freezes both members",
     "private ROOT", 'noko session family 7 --store "$ROOT"; noko workflow cancel-child --help'),
    (FAMILY_GROUP, "noko.session.family", "read the confirmed root and child rows of a saved run",
     "noko session family N --store ROOT [--output json]", ['noko session family 7 --store "$ROOT" --output json'],
     "reads the store; at most one root row and one child row", "private ROOT", "itself; noko session family --help"),
]
FAMILY_PRIOR = [r[1] for r in ROWS]
HANDOVER_GROUP = "local task handover (signed by caller-held keys; the CLI never sees a private key)"
HANDOVER_AUTH = ("private DIR; EDIT grant naming this exact operation and the current store VERSION; HEX is lowercase hex, "
                 "--request the canonical signed request, --signature its 64 byte detached Ed25519 signature made offline "
                 "by the key the action requires")
HANDOVER_EFFECT = "one atomic signed edit of board.img in DIR; history is append only and payload bytes stay in the store"
HANDOVER_OFFLINE = "noko work handover-show --store DIR --topic TOPIC TASK; noko work ACTION --help"
for action, label in (("assign", "enroll the owner and assign a worker and reviewer"),
                      ("deliver", "seal one delivery for review"),
                      ("reject", "return a delivery to its worker with a finding"),
                      ("retry", "restart rejected work with a fresh attempt"),
                      ("supersede", "replace the current attempt with a new assignment"),
                      ("accept", "accept a verified delivery and close the task"),
                      ("reopen", "reopen closed work with a new assignment")):
    ROWS.append((HANDOVER_GROUP, f"noko.work.{action}", label,
                 f"noko work {action} EDIT --request HEX --signature HEX",
                 [f'noko work {action} --store "$DIR" --topic topic:demo --profile local --target local '
                  f'--operation noko.work.{action} --write --expected 3 --request "$REQUEST" --signature "$SIGNATURE"'],
                 HANDOVER_EFFECT, HANDOVER_AUTH, HANDOVER_OFFLINE))
ROWS.append((HANDOVER_GROUP, "noko.work.handover-show", "show signing inputs and signed history of one task",
             "noko work handover-show READ TASK", ['noko work handover-show --store "$DIR" --topic topic:demo 3'],
             "reads board.img; never creates, locks or repairs; offers a fresh nonce for an unbound store without writing",
             "private DIR; read only, no grant", "itself; noko work handover-show --help"))
HANDOVER_PRIOR = [r[1] for r in ROWS]
EVENTS_GROUP = "local event ledger (one explicit private store; offline, explicit requests only, no schedule, network or run state)"
EVENTS_REPLAY = 'noko events replay --store "$ROOT" --instance local --source feed --event e1'
ROWS += [
    (EVENTS_GROUP, "noko.events.init", "create a local event ledger and bind its instance",
     "noko events init --store ROOT --instance ID",
     ['noko events init --store "$ROOT" --instance local'],
     "creates the ledger, inbox and sink inside the empty private ROOT; never recreates or repairs",
     "absolute private ROOT (0700) that is empty; the instance ID is bound for good",
     "itself; noko events init --help"),
    (EVENTS_GROUP, "noko.events.receive", "receive one event envelope from the private inbox",
     "noko events receive --store ROOT --instance ID --source ID --event ID --cursor N --file NAME",
     ['noko events receive --store "$ROOT" --instance local --source feed --event e1 --cursor 1 --file e1.env'],
     "reads one file of ROOT/inbox, stores the pending event and its token; exact duplicates return the stored result",
     "private ROOT; request and envelope agree on instance, source, event and next cursor",
     EVENTS_REPLAY),
    (EVENTS_GROUP, "noko.events.replay", "read one stored event with its phase, token and receipt",
     "noko events replay --store ROOT --instance ID --source ID --event ID",
     [EVENTS_REPLAY],
     "reads the ledger only; never rereads the inbox, delivers, repairs or writes",
     "private ROOT; the event was received",
     "itself; noko events replay --help"),
    (EVENTS_GROUP, "noko.events.deliver", "publish one pending event to the private sink once",
     "noko events deliver --store ROOT --instance ID --source ID --event ID --cursor N --token TOKEN",
     ['noko events deliver --store "$ROOT" --instance local --source feed --event e1 --cursor 1 --token "$TOKEN"'],
     "issues the event, then publishes one framed file to ROOT/sink; an unconfirmed attempt is never repeated",
     "private ROOT; the exact cursor and the token returned by receive; run completion is not an input",
     EVENTS_REPLAY),
    (EVENTS_GROUP, "noko.events.ack", "acknowledge one published event from verified sink evidence",
     "noko events ack --store ROOT --instance ID --source ID --event ID --cursor N --token TOKEN",
     ['noko events ack --store "$ROOT" --instance local --source feed --event e1 --cursor 1 --token "$TOKEN"'],
     "reopens the sink file, compares the whole frame, then records one receipt and advances the cursor",
     "private ROOT; the exact cursor and token; missing or altered sink evidence blocks the cursor",
     EVENTS_REPLAY),
]
EVENTS_PRIOR = [r[1] for r in ROWS]
DERIVE_GROUP = "derived reruns (one settled run in a private store becomes a new linked run; the source is never changed)"
LINEAGE_GROUP = "derived run lineage (read-only report of a saved derived run; no launch, no write)"
ROWS += [
    (DERIVE_GROUP, "noko.workflow.rerun", "derive a new run from a settled run at one step",
     "noko workflow rerun --store ROOT --run-id NEW --from-run SOURCE --from-step STEP [GRANT]",
     ['noko workflow rerun --store "$ROOT" --run-id 8 --from-run 7 --from-step review GRANT'],
     "creates one linked child run NEW in the store and runs it, launching agent steps; SOURCE is never changed",
     "private ROOT; SOURCE confirmed and settled; GRANT repeats what SOURCE sealed; NEW distinct and unused",
     'noko session status 7 --store "$ROOT" --output json; noko workflow rerun --help'),
    (LINEAGE_GROUP, "noko.session.lineage", "read how a derived run was made",
     "noko session lineage N --store ROOT [--output json]",
     ['noko session lineage 8 --store "$ROOT" --output json'],
     "reads the store; ids, digests, keys and counts only, never inputs, grants or paths",
     "private ROOT; N is a confirmed derived run",
     'noko session status 8 --store "$ROOT" --output json; noko session lineage --help'),
]
# Appended to ROWS last, after the topic, generation and occurrence entries.
SERVE_DIFF_GROUP = "local session comparison host (one loopback GraphQL read of two saved runs; no launch, no write)"
SERVE_READ_GROUP = "local session read hosts (one loopback GraphQL event page or model read of one saved run; no launch, no write)"
SERVE_CONTROL_GROUP = "local workflow control hosts (one loopback GraphQL mutation of one saved run; each verb needs its own consent)"
CONTINUE_GROUP = "local answer and resume (one parked question of one saved run; the answer is consumed once)"
CONTROL_TAIL = "64-hex token on stdin, bearer on the one request"
CONTROL_STATUS = 'noko workflow status --store "$ROOT" --run-id 7; noko workflow serve --control --help'
SERVE_ROWS = [
    (SERVE_DIFF_GROUP, "noko.workflow.serve.session-diff", "serve one comparison of two saved runs over loopback GraphQL",
     "noko workflow serve --session-diff LEFT RIGHT --store ROOT --once",
     ['noko workflow serve --session-diff 7 8 --store "$ROOT" --once < "$TOKEN"'],
     "binds 127.0.0.1 only; reads two saved runs once, equal ids allowed; never launches, writes or repairs",
     f"private ROOT; LEFT and RIGHT fixed at launch; {CONTROL_TAIL}; sessionDiff only, no arguments or aliases; bounds 60 seconds, 8 KiB document, 512 entries, 16384 nodes, 512 KiB response",
     'noko session diff 7 8 --store "$ROOT" --output json; noko workflow serve --session-diff --help'),
    (SERVE_READ_GROUP, "noko.workflow.serve.runtime.events", "serve one page of confirmed session events over loopback GraphQL",
     "noko workflow serve --runtime N --store ROOT --once --events",
     ['noko workflow serve --runtime 7 --store "$ROOT" --once --events < "$TOKEN"'],
     "binds 127.0.0.1 only; reads one committed page of the journal once; never launches or writes",
     f"private ROOT; {CONTROL_TAIL}; sessionEvents only, replaces sessionStatus; after 0 to 4096 default 0, limit 1 to 64 default 32, 8 KiB document, 64 KiB response",
     'noko session events 7 --store "$ROOT"; noko workflow serve --runtime --help'),
    (SERVE_READ_GROUP, "noko.workflow.serve.runtime.models", "serve the sealed model choices of one saved run over loopback GraphQL",
     "noko workflow serve --runtime N --store ROOT --once --models",
     ['noko workflow serve --runtime 7 --store "$ROOT" --once --models < "$TOKEN"'],
     "binds 127.0.0.1 only; reads sealed choices once, no paths or digests; never probes a provider, launches or writes",
     f"private ROOT; {CONTROL_TAIL}; sessionModels only, no arguments, replaces sessionStatus; 8 KiB document, 64 KiB response",
     'noko workflow model inspect --store "$ROOT" --run-id 7; noko workflow serve --runtime --help'),
    (SERVE_CONTROL_GROUP, "noko.workflow.serve.control.cancel", "serve one confirmed cancellation request over loopback GraphQL",
     "noko workflow serve --control ID --store ROOT --once --allow cancel --if-revision R",
     ['noko workflow serve --control 7 --store "$ROOT" --once --allow cancel --if-revision 3 < "$TOKEN"'],
     "binds 127.0.0.1 only; records one cancellation request in the store if the revision matches; never launches",
     f"private ROOT; revision R matches the owned head and the mutation ifRevision; no launch grant; {CONTROL_TAIL}; workflowCancel only; R 1 to 4096, 8 KiB document, 64 KiB response",
     CONTROL_STATUS),
    (SERVE_CONTROL_GROUP, "noko.workflow.serve.control.resume", "serve one confirmed resume request over loopback GraphQL",
     "noko workflow serve --control ID --store ROOT --once --allow resume --if-revision R [GRANT]",
     ['noko workflow serve --control 7 --store "$ROOT" --once --allow resume --if-revision 3 GRANT < "$TOKEN"'],
     "binds 127.0.0.1 only; may write the store and launch agent steps in a new process if the revision matches; the bearer alone never grants launch",
     f"private ROOT; revision R matches the owned head and the mutation ifRevision; repeat the entire matching GRANT or PGRANT to launch, none only redisplays; {CONTROL_TAIL}; workflowResume only; R 1 to 4096, 8 KiB document, 64 KiB response",
     CONTROL_STATUS),
    (SERVE_CONTROL_GROUP, "noko.workflow.serve.control.continue", "serve one confirmed answer to a parked question over loopback GraphQL",
     "noko workflow serve --control ID --store ROOT --once --allow continue --if-revision R --question-id Q GRANT",
     ['noko workflow serve --control 7 --store "$ROOT" --once --allow continue --if-revision 3 --question-id "$QUESTION" GRANT < "$TOKEN"'],
     "binds 127.0.0.1 only; consumes one answer once and resumes the run if revision and question match; the bearer alone never grants launch",
     f"private ROOT; revision R and 224-hex question Q match the parked run and the mutation; the complete matching GRANT or PGRANT is required; the answer true or false is in the mutation only, both continue; {CONTROL_TAIL}; workflowContinue only; R 1 to 4096, 8 KiB document, 64 KiB response",
     CONTROL_STATUS),
    (CONTINUE_GROUP, "noko.workflow.continue", "answer one parked question and resume a saved run",
     "noko workflow continue --store ROOT --run-id ID --question-id Q --if-revision R --answer true|false GRANT",
     ['noko workflow continue --store "$ROOT" --run-id 7 --question-id "$QUESTION" --if-revision 3 --answer true GRANT'],
     "consumes the answer once and resumes the run, launching agent steps; never listens",
     "private ROOT; the pending question and revision from status; each of the three options once in any order; the complete matching GRANT or PGRANT, never both; execution denies a missing grant; at most 72 tokens after the store and run id",
     'noko workflow status --store "$ROOT" --run-id 7; noko workflow continue --help'),
]
WANT_IDS = [r[1] for r in ROWS]
check(len(EVENTS_PRIOR) == 96 and WANT_IDS[:96] == EVENTS_PRIOR and len(WANT_IDS) == 98
      and WANT_IDS[96] == "noko.workflow.rerun" and WANT_IDS[97] == "noko.session.lineage",
      "98 IDs, the prior 96 unchanged, workflow rerun appended at 96 and session lineage last at 97")
check(len(EVENTS_PRIOR) == 96 and WANT_IDS[:96] == EVENTS_PRIOR,
      "the prior 96 IDs are unchanged before rerun and lineage")
check(len(FAMILY_PRIOR) == 83 and FAMILY_PRIOR[:79] == MEMORY_PRIOR
      and FAMILY_PRIOR[79:] == ["noko.workflow.run-child", "noko.workflow.resume-child", "noko.workflow.cancel-child", "noko.session.family"]
      and WANT_IDS[:83] == FAMILY_PRIOR,
      "the family IDs follow memory, the handover IDs follow family, and the prior 83 are unchanged")
check(len(HANDOVER_PRIOR) == 91 and WANT_IDS[:91] == HANDOVER_PRIOR and WANT_IDS[91:96] == [
    "noko.events.init", "noko.events.receive", "noko.events.replay", "noko.events.deliver", "noko.events.ack"],
      "the prior 91 IDs are unchanged and the five event ledger leaves follow in order at 91 to 95")
check(len(MEMORY_PRIOR) == 79 and MEMORY_PRIOR[:78] == GIT_PRIOR and MEMORY_PRIOR[78] == "noko.memory"
      and WANT_IDS[:79] == MEMORY_PRIOR,
      "memory follows Git finalization and the prior 79 are unchanged")
check(len(set(WANT_IDS)) == len(WANT_IDS) and WANT_IDS[:len(PRIOR_IDS)] == PRIOR_IDS and len(WANT_IDS) == 98
      and WANT_IDS[83:91] == [f"noko.work.{a}" for a in (
          "assign", "deliver", "reject", "retry", "supersede", "accept", "reopen", "handover-show")]
      and WANT_IDS[91:96] == [
          "noko.events.init", "noko.events.receive", "noko.events.replay", "noko.events.deliver", "noko.events.ack"]
      and WANT_IDS[96:] == ["noko.workflow.rerun", "noko.session.lineage"]
      and WANT_IDS[:91] == HANDOVER_PRIOR and len(HANDOVER_PRIOR) == 91
      and WANT_IDS[:len(RUNTIME_PRIOR)] == RUNTIME_PRIOR and len(RUNTIME_PRIOR) == 75
      and WANT_IDS[:len(SESSION_PRIOR)] == SESSION_PRIOR and len(SESSION_PRIOR) == 76
      and WANT_IDS[:len(GIT_PRIOR)] == GIT_PRIOR and len(GIT_PRIOR) == 78 and WANT_IDS[78] == "noko.memory"
      and WANT_IDS[:18] == ORIGINAL_IDS and WANT_IDS[68:70] == ["noko.document.detect", "noko.document.convert"]
      and WANT_IDS[:72] == RUNTIME_PRIOR_IDS and WANT_IDS[70] == "noko.workflow.serve.runtime"
      and WANT_IDS[71] == "noko.work.serve" and WANT_IDS[72] == "noko.ai.quota"
      and WANT_IDS[73] == "noko.session.result" and WANT_IDS[74] == "noko.session.events"
      and WANT_IDS[75] == "noko.session.diff"
      and WANT_IDS[76:78] == ["noko.workflow.git-finalize", "noko.workflow.git-finalize.status"],
      "98 distinct IDs, the prior 76 unchanged, documents pinned at 68 and 69, runtime at 70, work service at 71, quota at 72, result export at 73, events at 74, diff at 75, git finalization at 76 and 77, memory at 78, family at 79 to 82, handover actions at 83 to 90, event ledger leaves at 91 to 95, workflow rerun at 96 and session lineage at 97")
LINEAGE_PRIOR = list(WANT_IDS)
TOPIC_GROUP = "local topic policy (one private store directory, one MainBot; offline, no provider, never launches)"
ROWS += [
    (TOPIC_GROUP, "noko.topic", "control topic policy and read scoped activity of the one MainBot",
     "noko topic (list | show | create | rename | reorder | pin | unpin | pause | snooze | resume | settle | archive | set-policy | activity) --store DIR --bot B [options]",
     ['noko topic pause --store "$DIR" --bot 42 --topic topic:alpha --profile local --target local --operation noko.topic.pause --write --expected 1'],
     "each write edits topics.img in DIR once under the store lock; list, show and activity only read; never launches",
     "private DIR with mode 0700; explicit BOT and TOPIC; a write needs --profile local --target local --operation noko.topic.ACTION --write --expected R",
     'noko topic list --store "$DIR" --bot 42; noko topic --help'),
]
WANT_IDS = [r[1] for r in ROWS]
check(len(LINEAGE_PRIOR) == 98 and len(WANT_IDS) == 99 and WANT_IDS[98] == "noko.topic"
      and WANT_IDS[:98] == LINEAGE_PRIOR and WANT_IDS[96:98] == ["noko.workflow.rerun", "noko.session.lineage"]
      and WANT_IDS[:len(MEMORY_PRIOR)] == MEMORY_PRIOR and len(MEMORY_PRIOR) == 79
      and len(set(WANT_IDS)) == 99,
      "99 distinct IDs, the prior 98 unchanged, the topic entry appended at 98")
TOPIC_PRIOR = list(WANT_IDS)
GENERATION_GROUP = "generation-controlled local serving (one trusted parent over private pipes; read-only, no write route)"
ROWS.append((GENERATION_GROUP, "noko.workflow.serve.generation",
             "serve one saved run's receipt to a trusted parent under a controlled generation",
             "noko workflow serve --generation G --runtime N --store ROOT",
             ['noko workflow serve --generation 1 --runtime 7 --store "$ROOT" < "$CONTROL" > "$ACKS"'],
             "binds 127.0.0.1 only; reads one saved run's confirmed receipt for each admitted request; never launches or writes",
             "private ROOT; G a positive decimal the parent never reuses; private stdin and stdout pipes; 64-hex bearer as the first stdin line, then control lines; sessionStatus only",
             'noko session status 7 --store "$ROOT" --output json; noko workflow serve --generation --help'))
WANT_IDS = [r[1] for r in ROWS]
check(len(TOPIC_PRIOR) == 99 and len(WANT_IDS) == 100 and WANT_IDS[:99] == TOPIC_PRIOR
      and WANT_IDS[99] == "noko.workflow.serve.generation" and WANT_IDS[98] == "noko.topic"
      and WANT_IDS[96:98] == ["noko.workflow.rerun", "noko.session.lineage"]
      and WANT_IDS[:len(HANDOVER_PRIOR)] == HANDOVER_PRIOR and len(set(WANT_IDS)) == 100,
      "100 distinct IDs, the prior 99 unchanged, generation serving appended at 99")
GENERATION_PRIOR = list(WANT_IDS)
# Appended after generation serving, so the events group heading appears again.
ROWS.append((EVENTS_GROUP, "noko.events.occurrence", "inspect or accept the latest due occurrence of one routine",
             "noko events occurrence --store ROOT --instance ID --routine ID --cursor N --at INSTANT --zone ZONE (--cron EXPR | --every N) --active N --queued N [--binding-policy P] [--binding-max-queued N] [--binding-max-concurrent N] [--workflow-policy P] [--workflow-max-queued N] [--workflow-max-concurrent N] [--accept]",
             ['noko events occurrence --store "$ROOT" --instance demo --routine report --cursor 1 --at 2024-02-29T12:00:01Z --zone UTC --every 5m --active 0 --queued 0',
              'noko events occurrence --store "$ROOT" --instance demo --routine report --cursor 1 --at 2024-02-29T12:00:01Z --zone UTC --every 5m --active 0 --queued 0 --accept'],
             "reads the ledger; with --accept stores one pending event for the latest due second and binds the source routine.ID; never delivers, starts a workflow or reads a clock",
             "private ROOT; the caller supplies the instant, instance, routine, next cursor and overlap counts; accept only after inspecting the same arguments",
             'itself without --accept; noko events replay --store "$ROOT" --instance demo --source routine.report --event at.20240229T120000Z'))
WANT_IDS = [r[1] for r in ROWS]
check(len(GENERATION_PRIOR) == 100 and len(WANT_IDS) == 101 and WANT_IDS[:100] == GENERATION_PRIOR
      and WANT_IDS[100] == "noko.events.occurrence" and WANT_IDS[99] == "noko.workflow.serve.generation"
      and len(set(WANT_IDS)) == 101,
      "101 distinct IDs, the prior 100 unchanged, event occurrence appended at 100")
OCCURRENCE_PRIOR = list(WANT_IDS)
ROWS += SERVE_ROWS
WANT_IDS = [r[1] for r in ROWS]
check(len(OCCURRENCE_PRIOR) == 101 and WANT_IDS[:101] == OCCURRENCE_PRIOR and len(WANT_IDS) == 108
      and WANT_IDS[96:101] == ["noko.workflow.rerun", "noko.session.lineage", "noko.topic",
                               "noko.workflow.serve.generation", "noko.events.occurrence"]
      and WANT_IDS[101:] == ["noko.workflow.serve.session-diff", "noko.workflow.serve.runtime.events",
                             "noko.workflow.serve.runtime.models", "noko.workflow.serve.control.cancel",
                             "noko.workflow.serve.control.resume", "noko.workflow.serve.control.continue",
                             "noko.workflow.continue"]
      and len(set(WANT_IDS)) == 108,
      "108 IDs, the prior 101 unchanged, seven installed host and continue entries appended at 101 to 107")
SERVE_PRIOR = list(WANT_IDS)
MANAGED_GROUP = "managed loopback grants (expiring, revocable; local only)"
ROWS += [
    (MANAGED_GROUP, "noko.service.key.issue", "issue an expiring loopback grant",
     "noko service key issue --keys DIR --instance I --generation G --scope S ... --ttl T --out FILE",
     ['noko service key issue --keys "$KEYS" --instance "$I" --generation 1 --scope catalog.read --ttl 600 --out "$OUT"'],
     "writes DIR and the token once to FILE", "0700 DIR; FILE missing in another 0700 directory",
     "noko service key issue --help"),
    (MANAGED_GROUP, "noko.service.key.inspect", "read one grant without its token",
     "noko service key inspect --keys DIR --id ID", ['noko service key inspect --keys "$KEYS" --id "$ID"'],
     "reads one grant and records the observed time", "private DIR", "noko service key inspect --help"),
    (MANAGED_GROUP, "noko.service.key.revoke", "revoke one grant for good",
     "noko service key revoke --keys DIR --id ID", ['noko service key revoke --keys "$KEYS" --id "$ID"'],
     "commits a terminal flag in DIR", "private DIR", "noko service key revoke --help"),
    (MANAGED_GROUP, "noko.workflow.serve.managed.catalog", "serve the local catalog to managed grants",
     "noko workflow serve --managed catalog --keys DIR --instance I --generation G --scope S ...",
     ['noko workflow serve --managed catalog --keys "$KEYS" --instance "$I" --generation 1 --scope catalog.read'],
     "binds 127.0.0.1 only; each request needs a current grant", "private DIR; new generation G; CAT",
     "noko workflow serve --managed catalog --help"),
    (MANAGED_GROUP, "noko.workflow.serve.managed.runtime", "serve one saved run to managed grants",
     "noko workflow serve --managed runtime N --store ROOT --keys DIR --instance I --generation G --scope session.status",
     ['noko workflow serve --managed runtime 7 --store "$ROOT" --keys "$KEYS" --instance "$I" --generation 2 --scope session.status'],
     "binds 127.0.0.1 only; reads run N per granted request", "private DIR and ROOT; new generation G",
     "noko workflow serve --managed runtime --help"),
]
DELEGATION_GROUP = "local specialist delegation (one board and one topic policy directory, offline, no provider, never launches)"
ROWS += [
    (DELEGATION_GROUP, "noko.specialist", "delegate one topic task to a local specialist under a scoped lease",
     "noko specialist (preview | delegate | renew | run | handover | release | resume | retry) --store DIR --topics DIR --bot B --topic TOPIC --task T --name NAME [options]",
     ['noko specialist preview --store "$DIR" --topics "$TOPICS" --bot 42 --topic topic:alpha --task 2 --name builder --worker "$WORKER" --reviewer "$REVIEWER" --ttl 60 --input ready'],
     "preview only reads; each signed edit publishes board.img once under the topic and board locks; run executes one local literal step; never launches",
     "private DIRs with mode 0700; an edit needs --profile local --target local --operation noko.specialist.ACTION --write --expected VERSION --request HEX --signature HEX; review with noko work accept or reject --topics DIR --bot B --name NAME",
     "noko specialist --help"),
    (DELEGATION_GROUP, "noko.drone", "inspect and control leased task attempts",
     "noko drone (list | status | monitor | answer | cancel) --store DIR --topics DIR --bot B --topic TOPIC [options]",
     ['noko drone list --store "$DIR" --topics "$TOPICS" --bot 42 --topic topic:alpha'],
     "list, status and monitor only read; answer and cancel each publish board.img once; never launches",
     "private DIRs with mode 0700; an edit needs --profile local --target local --operation noko.drone.ACTION --write --expected VERSION --request HEX --signature HEX",
     "noko drone --help"),
]
WANT_IDS = [r[1] for r in ROWS]
check(len(SERVE_PRIOR) == 108 and len(WANT_IDS) == 115 and WANT_IDS[:108] == SERVE_PRIOR
      and WANT_IDS[108:] == ["noko.service.key.issue", "noko.service.key.inspect", "noko.service.key.revoke",
                             "noko.workflow.serve.managed.catalog", "noko.workflow.serve.managed.runtime",
                             "noko.specialist", "noko.drone"]
      and len(set(WANT_IDS)) == 115,
      "115 IDs, the prior 108 unchanged, managed grants at 108 to 112 and delegation at 113 and 114")
# Snapshot the independent 115-row prefix before appending worker placement.
DELEGATION_PRIOR = list(WANT_IDS)
WORKER_GROUP = "offline worker placement (private local batches and enrolled loopback peers; native header classification with no provider)"
WORKER_OFFLINE = 'noko worker inspect --root "$ROOT"; noko worker --help'
ROWS += [
    (WORKER_GROUP, "noko.worker.classify", "classify document headers in two isolated local worker processes",
     "noko worker classify --root DIR --allow-native",
     ['noko worker classify --root "$ROOT" --allow-native < "$HEADERS"'],
     "reads one JSON array on stdin, writes the private batch store in a fresh empty ROOT and starts two copies of this executable with an empty environment and fixed limits; --remote-only ID submits one header to that enrolled peer over loopback",
     "absolute private empty ROOT; --allow-native; 1 to 16 items with a safe name and a canonical base64 head of at most 4096 bytes, at most 96 KiB of input; detection makes no parse guarantee; --remote-only ID --isolation native needs a scoped operate grant on fd 3 and bilateral native consent",
     WORKER_OFFLINE),
    (WORKER_GROUP, "noko.worker.resume", "recover an interrupted worker batch and finish it",
     "noko worker resume --root DIR --allow-native",
     ['noko worker resume --root "$ROOT" --allow-native'],
     "fences the earlier controller, verifies each old worker is gone, then continues from the committed inputs; charges already acknowledged are kept; lease forms start a controller or peer, or retry stored work after verified stop",
     "absolute private ROOT of an earlier batch; --allow-native; the same executable image that created it; --controller takes its bootstrap on fd 3 and loopback listener on fd 4; --peer ID takes its enrollment on fd 3; --remote-only ID --isolation native takes a scoped operate grant on fd 3",
     WORKER_OFFLINE),
    (WORKER_GROUP, "noko.worker.cancel", "record a durable cancellation request for a worker batch",
     "noko worker cancel --root DIR",
     ['noko worker cancel --root "$ROOT"'],
     "records the request in the batch store and cancels queued items, never starts a worker; --remote-only ID records a veto and --stop-peer ID withdraws a peer for verified shutdown",
     "absolute private ROOT of an earlier batch; lease forms need a scoped operate grant on fd 3",
     WORKER_OFFLINE),
    (WORKER_GROUP, "noko.worker.inspect", "read a consistent snapshot of a worker batch",
     "noko worker inspect --root DIR",
     ['noko worker inspect --root "$ROOT"'],
     "opens the batch store read-only; never creates, repairs, recovers, acknowledges or starts anything; --peer ID reads one enrolled peer and its lease from the controller store",
     "absolute private ROOT of an earlier batch; --peer ID needs a separate scoped read grant on fd 3",
     "itself; noko worker --help"),
]
WANT_IDS = [r[1] for r in ROWS]
check(len(DELEGATION_PRIOR) == 115 and WANT_IDS[:115] == DELEGATION_PRIOR and len(WANT_IDS) == 119
      and WANT_IDS[115:] == ["noko.worker.classify", "noko.worker.resume", "noko.worker.cancel", "noko.worker.inspect"]
      and len(set(WANT_IDS)) == 119,
      "119 IDs, the prior 115 unchanged, worker placement at 115 to 118")
WORKER_PRIOR = list(WANT_IDS)

# Local object storage: five verbs of `noko storage`, authored here from the design
# (docs/migration/noko-storage-soko.md), apart from odin/operator and odin/storagecli.
STORAGE_GROUP = ("local object storage (one private directory and one grant descriptor per process;"
                 " no server, no credentials, live S3 stays off)")
ST_ARGV = "--dir-fd N --grant-fd N --attempt N --owner N --generation N --bucket B"
ST_AUTH = ("private DIR on --dir-fd and one grant frame on --grant-fd, both inherited descriptors 3 to 255;"
           " the grant binds directory, owner, generation, bucket, prefix, verbs, byte ceiling and deadline;"
           " end of stream or expiry revokes")
ST_LOCAL = "; one local operation per process, live S3 stays off"
STORAGE_VERBS = ["put", "get", "head", "list", "delete"]
ST_SYNTAX = {
    "put": f"noko storage put {ST_ARGV} --key K < BODY",
    "get": f"noko storage get {ST_ARGV} --key K",
    "head": f"noko storage head {ST_ARGV} --key K",
    "list": f"noko storage list {ST_ARGV} --prefix P [--limit N] [--cursor C]",
    "delete": f"noko storage delete {ST_ARGV} --key K",
}
ROWS += [
    (STORAGE_GROUP, "noko.storage.put", "store one bounded object from stdin", ST_SYNTAX["put"],
     ['noko storage put --dir-fd 3 --grant-fd 4 --attempt 1 --owner 7 --generation 1 --bucket demo --key a/x < "$BODY"'],
     "reads one body from stdin, writes one object in DIR through the sibling worker, prints its size and etag" + ST_LOCAL,
     ST_AUTH + "; the write effect on KEY inside the grant prefix", "itself; noko storage put --help"),
    (STORAGE_GROUP, "noko.storage.get", "write one object's exact bytes to stdout", ST_SYNTAX["get"],
     ['noko storage get --dir-fd 3 --grant-fd 4 --attempt 2 --owner 7 --generation 1 --bucket demo --key a/x > "$OUT"'],
     "reads one object in DIR through the sibling worker and writes only its bytes to stdout, nothing on failure" + ST_LOCAL,
     ST_AUTH + "; the read effect on KEY inside the grant prefix", "itself; noko storage get --help"),
    (STORAGE_GROUP, "noko.storage.head", "read one object's size and etag", ST_SYNTAX["head"],
     ["noko storage head --dir-fd 3 --grant-fd 4 --attempt 3 --owner 7 --generation 1 --bucket demo --key a/x"],
     "reads the metadata of one object in DIR through the sibling worker, prints its size and etag" + ST_LOCAL,
     ST_AUTH + "; the metadata effect on KEY inside the grant prefix", "itself; noko storage head --help"),
    (STORAGE_GROUP, "noko.storage.list", "list one ordered page of objects under a prefix", ST_SYNTAX["list"],
     ["noko storage list --dir-fd 3 --grant-fd 4 --attempt 4 --owner 7 --generation 1 --bucket demo --prefix a/ --limit 10",
      'noko storage list --dir-fd 3 --grant-fd 4 --attempt 5 --owner 7 --generation 1 --bucket demo --prefix a/ --limit 10 --cursor "$CURSOR"'],
     "reads one page of object rows in DIR through the sibling worker, prints key, size and etag and at most one next cursor" + ST_LOCAL,
     ST_AUTH + "; the enumerate effect on a P of one slash-terminated prefix inside the grant prefix; the cursor binds grant, prefix and limit",
     "itself; noko storage list --help"),
    (STORAGE_GROUP, "noko.storage.delete", "remove one object, absent is success", ST_SYNTAX["delete"],
     ["noko storage delete --dir-fd 3 --grant-fd 4 --attempt 6 --owner 7 --generation 1 --bucket demo --key a/x"],
     "removes one object in DIR through the sibling worker, prints ok" + ST_LOCAL,
     ST_AUTH + "; the remove effect on KEY inside the grant prefix", "itself; noko storage delete --help"),
]
WANT_IDS = [r[1] for r in ROWS]
check(len(WORKER_PRIOR) == 119 and len(WANT_IDS) == 124 and WANT_IDS[:119] == WORKER_PRIOR
      and WANT_IDS[119:] == [f"noko.storage.{v}" for v in STORAGE_VERBS] and WANT_IDS[118] == "noko.worker.inspect"
      and len(set(WANT_IDS)) == 124,
      "124 distinct IDs, the prior 119 unchanged, the five storage verbs appended at 119 to 123 in verb order")
check(len({r[0] for r in ROWS[119:]}) == 1 and ROWS[119][0] != ROWS[118][0], "storage rows share one new group")
STORAGE_PRIOR = list(WANT_IDS)

# Appended after storage, so the events group title appears a second time.
HOOK_GROUP = ("verified local hook intake (one request on literal loopback into one private event ledger;"
              " no outbound call, no delivery, no schedule)")
ROWS += [
    (EVENTS_GROUP, "noko.events.reconcile", "retry or quarantine one uncertain event of a bound ledger",
     "noko events reconcile --store ROOT --instance ID --source ID --event ID --cursor N --token TOKEN --sink SINK --revision R --action retry|quarantine",
     ['noko events reconcile --store "$ROOT" --instance local --source feed --event e1 --cursor 1 --token "$TOKEN" --sink local-sink-1 --revision 3 --action retry'],
     "inspects the pinned sink without repair, then records one decision; sends, confirms and advances nothing",
     "bound ledger in a private ROOT owned by the caller; the exact cursor, token, sink and current revision of the uncertain head",
     EVENTS_REPLAY),
    (HOOK_GROUP, "noko.hook.intake", "admit one signed local hook request into the event ledger",
     "noko hook intake --once --store ROOT --instance ID --source ID --scope ID --address 127.0.0.1 --port N --body-limit N --skew S --deadline-ms MS --key-quota N --outcome-quota N",
     ['noko hook intake --once --store "$ROOT" --instance local --source feed --scope hooks --address 127.0.0.1 --port 0 --body-limit 32768 --skew 300 --deadline-ms 10000 --key-quota 1024 --outcome-quota 1024 < "$REGISTRATION"'],
     "binds 127.0.0.1 only and serves exactly one request; a verified record becomes one pending event or dead letter in ROOT; never delivers, acknowledges or moves the cursor",
     "initialized private ROOT; one synthetic registration on stdin that agrees with INSTANCE, SOURCE and SCOPE; the key is never an argument",
     'noko events replay --store "$ROOT" --instance local --source feed --event E; noko hook intake --help'),
]

SEARCH_INDEX_GROUP = "local persistent search index (one explicit private index directory; derived, rebuildable, no network, no provider)"
INDEX_BINDINGS = "[--board DIR --board-topic SLUG] [--knowledge DIR (--note-scope LIB BOOK TOPIC | --note-scope-none LIB BOOK)]"
INDEX_OFFLINE = "itself; noko search-index --help"
ROWS += [
    (SEARCH_INDEX_GROUP, "noko.search-index.rebuild", "build a new persistent search index generation from the committed stores",
     f"noko search-index rebuild --index DIR {INDEX_BINDINGS} [--output text|json]",
     ['noko search-index rebuild --index "$INDEX" --board "$BOARD" --board-topic ops'],
     "reads the named stores under shared locks, writes a new generation and the head inside INDEX only; the stores are never written",
     "private INDEX directory distinct from every store directory; one binding per source", INDEX_OFFLINE),
    (SEARCH_INDEX_GROUP, "noko.search-index.sync", "advance the published index by the exact difference since its watermark",
     f"noko search-index sync --index DIR {INDEX_BINDINGS} [--output text|json]",
     ['noko search-index sync --index "$INDEX" --board "$BOARD" --board-topic ops'],
     "reads the named stores under shared locks, copies and updates the published generation into a new one inside INDEX; an identical sync writes nothing",
     "private INDEX with a valid matching generation; refuses regression, a changed image or another binding", INDEX_OFFLINE),
    (SEARCH_INDEX_GROUP, "noko.search-index.status", "report the index watermark and its freshness against the stores",
     f"noko search-index status --index DIR {INDEX_BINDINGS} [--output text|json]",
     ['noko search-index status --index "$INDEX" --board "$BOARD" --board-topic ops --output json'],
     "reads the index and the named stores under shared locks; numbers only, no document data, nothing is written",
     "private INDEX with a valid generation and current authority", INDEX_OFFLINE),
    (SEARCH_INDEX_GROUP, "noko.search-index.query", "search through the persistent index when it matches the stores",
     f"noko search-index query --index DIR {INDEX_BINDINGS} [--scope all|tasks|comments|notes] [--topic NAME | --topicless] [--mode literal|word] [--limit N] [--output text|json] [--] QUERY...",
     ['noko search-index query --index "$INDEX" --board "$BOARD" --board-topic ops --scope tasks quartzneedle'],
     "reads the index and the named stores under shared locks; writes nothing and never syncs or falls back to disposable search",
     "private INDEX whose generation matches the requested sources and the current grant", INDEX_OFFLINE),
]

ROUTINE_GROUP = "local routine registry (records intent; active routines fire only under noko events serve --routine-store)"
ROUTINE_OFFLINE = "noko routine --help"
ROWS += [
    (ROUTINE_GROUP, "noko.routine.create", "record a routine for an approved workflow",
     "noko routine create --routine-store ROOT --name N --task T --workflow ID --catalog-token SNAP --request-id R --every Nm",
     ['noko routine create --routine-store "$ROOT" --name parity --task "synthetic task" --workflow example --catalog-token "$HEAD" --request-id "$KEY" --every 30m'],
     "reads the catalog, records one routine", "private ROOT; CAT; SNAP the live head of ID", ROUTINE_OFFLINE),
    (ROUTINE_GROUP, "noko.routine.inspect", "read one routine and optionally simulate eligibility",
     "noko routine inspect ID --routine-store ROOT [--active A --queued Q]",
     ['noko routine inspect "$ID" --routine-store "$ROOT"'],
     "reads the registry, never writes", "private ROOT", ROUTINE_OFFLINE),
    (ROUTINE_GROUP, "noko.routine.list", "list live routines in ID order",
     "noko routine list --routine-store ROOT [--status S] [--workflow ID] [--limit N]",
     ['noko routine list --routine-store "$ROOT" --status active'],
     "reads one snapshot", "private ROOT", ROUTINE_OFFLINE),
    (ROUTINE_GROUP, "noko.routine.disable", "disable an active routine",
     "noko routine disable ID --routine-store ROOT --request-id R --expected-revision V",
     ['noko routine disable "$ID" --routine-store "$ROOT" --request-id "$KEY" --expected-revision 1'],
     "one atomic edit and receipt", "private ROOT; current revision V", ROUTINE_OFFLINE),
    (ROUTINE_GROUP, "noko.routine.set-status", "switch between active and disabled",
     "noko routine set-status ID active|disabled --routine-store ROOT --request-id R --expected-revision V",
     ['noko routine set-status "$ID" active --routine-store "$ROOT" --request-id "$KEY" --expected-revision 2'],
     "one atomic edit and receipt", "private ROOT; CAT to reactivate", ROUTINE_OFFLINE),
    (ROUTINE_GROUP, "noko.routine.set-overlap-policy", "replace or clear the overlap override",
     "noko routine set-overlap-policy ID --routine-store ROOT --request-id R --expected-revision V (--policy P | --clear)",
     ['noko routine set-overlap-policy "$ID" --routine-store "$ROOT" --request-id "$KEY" --expected-revision 3 --policy queue'],
     "one atomic edit and receipt", "private ROOT; current revision V", ROUTINE_OFFLINE),
    (ROUTINE_GROUP, "noko.routine.complete", "complete a routine for good",
     "noko routine complete ID --routine-store ROOT --request-id R --expected-revision V [--note T]",
     ['noko routine complete "$ID" --routine-store "$ROOT" --request-id "$KEY" --expected-revision 4'],
     "freezes note and completion time", "private ROOT; current revision V", ROUTINE_OFFLINE),
    (ROUTINE_GROUP, "noko.routine.delete", "tombstone a routine",
     "noko routine delete ID --routine-store ROOT --request-id R --expected-revision V",
     ['noko routine delete "$ID" --routine-store "$ROOT" --request-id "$KEY" --expected-revision 5'],
     "hides the record; its ID is never reused", "private ROOT; current revision V", ROUTINE_OFFLINE),
    (ROUTINE_GROUP, "noko.routine.serve", "serve one registry request over loopback GraphQL",
     "noko routine serve --routine-store ROOT --once (--read | --mutate ACTION GRANTS)",
     ['noko routine serve --routine-store "$ROOT" --once --read < "$TOKEN"'],
     "binds 127.0.0.1 only; --read never writes",
     "private ROOT; 64-hex token on stdin, bearer on the request; one granted action",
     "noko routine serve --help"),
]

# Named segments of the appended tail, checked against the whole reference list.
RECONCILE_AT, HOOK_AT, INDEX_FIRST, ROUTINE_FIRST, TOTAL = 124, 125, 126, 130, 139
ROUTINE_ACTIONS = ("create", "inspect", "list", "disable", "set-status", "set-overlap-policy", "complete", "delete", "serve")
WANT_IDS = [r[1] for r in ROWS]
check(len(STORAGE_PRIOR) == RECONCILE_AT and WANT_IDS[:RECONCILE_AT] == STORAGE_PRIOR
      and WANT_IDS[RECONCILE_AT:HOOK_AT] == ["noko.events.reconcile"]
      and WANT_IDS[HOOK_AT:INDEX_FIRST] == ["noko.hook.intake"]
      and WANT_IDS[INDEX_FIRST:ROUTINE_FIRST] == [f"noko.search-index.{a}" for a in ("rebuild", "sync", "status", "query")]
      and WANT_IDS[ROUTINE_FIRST:] == [f"noko.routine.{a}" for a in ROUTINE_ACTIONS]
      and len(WANT_IDS) == TOTAL and len(set(WANT_IDS)) == TOTAL,
      "139 distinct IDs, the prior 124 unchanged, then reconcile, hook intake, search index and routine")
# Snapshot the independent 139-row prefix before appending deliverables, hierarchy actions and reconcile.
ROUTINE_PRIOR = list(WANT_IDS)
D_TAIL = " --store DIR --topic TOPIC --task N --revision R --generation G --attempt A --delivery HEX --accept HEX"
D_FENCE = ' --task 3 --revision 5 --generation 1 --attempt 1 --delivery "$DELIVERY" --accept "$ACCEPT"'
D_OFFLINE = "noko work handover-show --store DIR --topic TOPIC TASK; noko work deliverable-ACTION --help"
D_PREFIX = 'noko work deliverable-%s --store "$DIR" --topic topic:demo' + D_FENCE
ROWS += [
    (HANDOVER_GROUP, "noko.work.deliverable-record", "record one typed local deliverable for an accepted delivery",
     "noko work deliverable-record" + D_TAIL + " --profile local --target local --operation noko.work.deliverable-record --write --expected VERSION < FRAME",
     [D_PREFIX % "record" + " --profile local --target local --operation noko.work.deliverable-record --write --expected 7 < frame.bin"],
     "reads one frame from standard input, then commits one immutable row below DIR/deliverables; the board is never edited and no task is closed",
     "private DIR; grant naming this exact operation and the current board VERSION; FRAME is a four byte big endian length, one typed JSON value, then the exact signed delivery bytes through EOF",
     D_OFFLINE),
    (HANDOVER_GROUP, "noko.work.deliverable-list", "list the deliverables of one confirmed accepted delivery",
     "noko work deliverable-list" + D_TAIL + " [--after SEQ] [--limit N] [--json]",
     [D_PREFIX % "list" + " --json"],
     "takes the work lock, reloads the board and reads the database; creates nothing; missing storage is an empty list",
     "private DIR; the fence must match the confirmed accepted parent",
     D_OFFLINE),
    (HANDOVER_GROUP, "noko.work.deliverable-verify", "verify one stored deliverable against its signed delivery",
     "noko work deliverable-verify" + D_TAIL + " --id HEX [--export] [--json]",
     [D_PREFIX % "verify" + ' --id "$ID" --export'],
     "reopens the database, recomputes the ID, digest and length and compares every byte with the signed delivery; only an explicit --export writes the verified bytes to standard output",
     "private DIR; the fence must match the confirmed accepted parent; --export cannot be combined with --json",
     D_OFFLINE),
]
TREE_FX = "reads board.img; never creates, locks or repairs; refuses a malformed graph as corrupt_graph"
T_EDIT = 'noko work %s --store "$DIR" --topic topic:demo --profile local --target local --operation noko.work.%s --write --expected %s'


def t_edit(action, label, syntax_tail, expected, tail, off):
    return (W_GROUP, f"noko.work.{action}", label, f"noko work {action} EDIT{syntax_tail}",
            [T_EDIT % (action, action, expected) + tail], W_EDIT_FX, W_EDIT_AUTH, off)


def t_read(action, label, syntax_tail, tail):
    return (W_GROUP, f"noko.work.{action}", label, f"noko work {action} READ{syntax_tail}",
            [f'noko work {action} --store "$DIR" --topic topic:demo' + tail], TREE_FX, W_READ_AUTH,
            f"itself; noko work {action} --help")


T_DEPS_OFF = "noko work dependencies --store DIR --topic TOPIC TASK; noko work %s --help"
ROWS += [
    t_read("tree", "read the bounded placement graph below one item", " ROOT DEPTH", " 2 3"),
    t_read("dependencies", "read direct prerequisites, blockers and readiness of one task", " TASK", " 3"),
    t_edit("unlink", "remove one directed generic link", " FROM TO", "8", " 3 2", W_EDIT_OFF),
    t_edit("depend", "require one task to be done before another starts or closes", " TASK REQUIRED", "9", " 3 2",
           T_DEPS_OFF % "depend"),
    t_edit("undepend", "remove one prerequisite", " TASK REQUIRED", "10", " 3 2", T_DEPS_OFF % "undepend"),
    t_edit("unblock", "move a blocked task back to todo when its prerequisites are done", " TASK REVISION", "11", " 3 2",
           T_DEPS_OFF % "unblock"),
]
ROWS += [
    ("durable runs and sessions", "noko.workflow.reconcile", "fail a paused run whose one open dispatch cannot be confirmed",
     "noko workflow reconcile --store ROOT --run-id N --revision REV --digest HEAD --operation OP --dispatch-revision D --dispatch-digest HASH --confirm-failure [GRANT | PGRANT]",
     ['noko workflow reconcile --store "$ROOT" --run-id 7 --revision "$REV" --digest "$HEAD" --operation "$OP" --dispatch-revision "$D" --dispatch-digest "$HASH" --confirm-failure GRANT'],
     "appends one failure decision to a run opened with --pause-uncertain; never retries, launches or attests the remote effect",
     "private ROOT; exactly one open dispatch; REV, HEAD, OP, D and HASH copied from status; the entire matching GRANT or PGRANT of the run",
     'noko workflow status --store "$ROOT" --run-id 7; noko workflow reconcile --help'),
]
WANT_IDS = [r[1] for r in ROWS]
check(len(ROUTINE_PRIOR) == 139 and WANT_IDS[:139] == ROUTINE_PRIOR and len(WANT_IDS) == 149
      and WANT_IDS[139:142] == [f"noko.work.deliverable-{v}" for v in ("record", "list", "verify")]
      and WANT_IDS[142:148] == ["noko.work.tree", "noko.work.dependencies", "noko.work.unlink", "noko.work.depend",
                                "noko.work.undepend", "noko.work.unblock"]
      and WANT_IDS[148:] == ["noko.workflow.reconcile"] and len(set(WANT_IDS)) == 149,
      "149 distinct IDs, the prior 139 unchanged, deliverables at 139 to 141, hierarchy actions at 142 to 147 and workflow reconcile at 148")
# Snapshot the independent 149-row prefix before appending the service catalog commands.
RECONCILE_PRIOR = list(WANT_IDS)
SERVICE_GROUP = "local service catalog (read-only declarations and availability; never launches or writes)"
ROWS += [
    (SERVICE_GROUP, "noko.service.discover", "list shipped or private-root service declarations and availability",
     "noko service discover [--root DIR] --profile inspect|reader [--scope discover|read ...] [--id ID] [--executable-only]",
     ['noko service discover --profile inspect',
      'noko service discover --root "$DIR" --profile reader --scope discover --scope read --executable-only'],
     "compiles built-in connectors or reads private DIR once and prints JSON; executes nothing, writes nothing",
     "--profile inspect or reader; optional private DIR (0700, no links); requested --scope values must lie within the profile ceiling",
     "itself"),
    (SERVICE_GROUP, "noko.service.serve", "serve one compiled service catalog read over loopback GraphQL",
     "noko service serve --once --root DIR --profile inspect|reader",
     ['noko service serve --once --root "$DIR" --profile inspect < "$TOKEN"'],
     "binds 127.0.0.1 only; serves one read-only serviceManifest GraphQL query from compiled DIR; never writes or launches",
     "private DIR (0700, no links); --profile inspect or reader; 64-hex token on stdin, bearer with bound Host and matching or absent Origin; serviceManifest only",
     'noko service discover --root "$DIR" --profile inspect'),
]
WANT_IDS = [r[1] for r in ROWS]
check(len(RECONCILE_PRIOR) == 149 and WANT_IDS[:149] == RECONCILE_PRIOR and len(WANT_IDS) == 151
      and WANT_IDS[149:] == ["noko.service.discover", "noko.service.serve"] and len(set(WANT_IDS)) == 151,
      "151 distinct IDs, the prior 149 unchanged, then service discover and serve")


SERVICE_PREFIX_IDS = WANT_IDS[:]
check("noko.service.key.list" not in SERVICE_PREFIX_IDS, "list is fresh in the 151-entry prefix")
ROWS.append((MANAGED_GROUP, "noko.service.key.list", "list managed grants without tokens",
             "noko service key list --keys DIR", ['noko service key list --keys "$KEYS"'],
             "reads all grants and records the observed time", "private initialized DIR", "noko service key list --help"))
WANT_IDS = [r[1] for r in ROWS]
check(len(WANT_IDS) == len(set(WANT_IDS)) == 152 and WANT_IDS[:151] == SERVICE_PREFIX_IDS
      and WANT_IDS[151] == "noko.service.key.list", "append list after all 151 original IDs")


CLIENT_PREFIX_IDS = WANT_IDS[:]
ROWS += [
    (MANAGED_GROUP, "noko.serve.client.enroll", "enroll one managed loopback service binding",
     "noko serve client enroll --profile-dir P --endpoint U --instance I --generation G --ref R --run-id N --pid PID --auth-origin A --auth-pid APID --user USER",
     ['noko serve client enroll --profile-dir "$P" --endpoint "$U" --instance "$I" --generation "$G" --ref "$R" --run-id "$N" --pid "$PID_RUNTIME" --auth-origin "$A" --auth-pid "$PID_AUTH" --user "$USER_NAME" < "$PAIR"'],
     "collects one approved device pair, checks both pinned loopback processes and saves the binding",
     "private P, explicit listener PIDs, fresh delivered session.status key R and approved device pair on stdin",
     "noko serve client enroll --help"),
    (MANAGED_GROUP, "noko.serve.client.save", "name an enrolled managed service",
     "noko serve client save --profile-dir P NAME --endpoint U --instance I --generation G --ref R --run-id N",
     ['noko serve client save --profile-dir "$P" demo --endpoint "$U" --instance "$I" --generation "$G" --ref "$R" --run-id "$N"'],
     "names an existing enrolled binding in P", "private P, exact unnamed binding and a fresh name", "noko serve client save --help"),
    (MANAGED_GROUP, "noko.serve.client.list", "list saved managed services", "noko serve client list --profile-dir P",
     ['noko serve client list --profile-dir "$P"'], "reads public saved binding metadata from P in name order", "private P",
     "noko serve client list --help"),
    (MANAGED_GROUP, "noko.serve.client.show", "inspect one saved managed service", "noko serve client show --profile-dir P NAME",
     ['noko serve client show --profile-dir "$P" demo'], "reads public metadata for one name from P", "private P and an existing name",
     "noko serve client show --help"),
    (MANAGED_GROUP, "noko.serve.client.use", "select a saved managed service", "noko serve client use --profile-dir P NAME",
     ['noko serve client use --profile-dir "$P" demo'], "sets the selected name in P", "private P and an existing name",
     "noko serve client use --help"),
    (MANAGED_GROUP, "noko.serve.client.remove", "remove a saved managed service binding", "noko serve client remove --profile-dir P NAME",
     ['noko serve client remove --profile-dir "$P" demo'], "invalidates one saved binding and retires its private session",
     "private P and an existing name", "noko serve client remove --help"),
    (MANAGED_GROUP, "noko.serve.client.status", "read one authorized managed session status",
     "noko serve client status --profile-dir P (--endpoint U --instance I --generation G --ref R --run-id N | --remote NAME | --selected)",
     ['noko serve client status --profile-dir "$P" --selected'],
     "reads P and confirms fixed sessionStatus data and authorization on both pinned loopback processes",
     "private P, current enrolled binding, unchanged credentials and valid human and session.status grants",
     "noko serve client status --help"),
]
CLIENT_TAIL_IDS = ["noko.serve.client.enroll", "noko.serve.client.save", "noko.serve.client.list",
                   "noko.serve.client.show", "noko.serve.client.use", "noko.serve.client.remove", "noko.serve.client.status"]
WANT_IDS = [r[1] for r in ROWS]
check(WANT_IDS[:152] == CLIENT_PREFIX_IDS and WANT_IDS[152:] == CLIENT_TAIL_IDS
      and len(set(WANT_IDS)) == 159, "seven fresh service client IDs after the pinned prefix")


GOOGLE_SERVICE_GROUP = "Connector operations (explicit account and exact operation grant)"
GOOGLE_SERVICE_COMMAND = "noko connector google-service "
# Independent order, authority and argv oracle. The final column is the bound class for each operation.
GOOGLE_SERVICE = [
    ("projects.list", "reader", "Search for projects", "", "", "page"),
    ("projects.get", "reader", "Read a project", "--project PROJECT", "demo-project", "read"),
    ("services.list", "reader", "List enabled services for a project number", "--project NUMBER", "123456789", "page"),
    ("services.get", "reader", "Read service state", "--project PROJECT --service SERVICE", "demo-project api.example", "read"),
    ("keys.list", "reader", "List API key metadata", "--project NUMBER", "123456789", "page"),
    ("keys.get", "reader", "Read API key metadata", "--project NUMBER --key KEY", "123456789 demo-key", "read"),
    ("iam.test", "reader", "Test explicit IAM permissions", "--project PROJECT --permissions PERMISSIONS",
     "demo-project resourcemanager.projects.get", "iam"),
    ("quotas.list", "reader", "List service quota metrics", "--project NUMBER --service SERVICE", "123456789 api.example", "page"),
    ("overrides.list", "reader", "List quota overrides", "--project NUMBER --service SERVICE --metric METRIC --limit LIMIT",
     "123456789 api.example api.example/requests per-day", "page"),
    ("services.enable", "writer", "Enable a service", "--project NUMBER --service SERVICE", "123456789 api.example", "change"),
    ("overrides.create", "writer", "Create a quota override",
     "--project NUMBER --service SERVICE --metric METRIC --limit LIMIT --value VALUE",
     "123456789 api.example api.example/requests per-day 20", "change"),
    ("overrides.update", "writer", "Update a quota override",
     "--project NUMBER --service SERVICE --metric METRIC --limit LIMIT --override OVERRIDE --value VALUE",
     "123456789 api.example api.example/requests per-day demo-override 20", "change"),
    ("overrides.delete", "deleter", "Delete a quota override",
     "--project NUMBER --service SERVICE --metric METRIC --limit LIMIT --override OVERRIDE",
     "123456789 api.example api.example/requests per-day demo-override", "change"),
    ("keys.create", "writer", "Create a restricted API key", "--project NUMBER --service SERVICE", "123456789 api.example", "change"),
    ("keys.restrict", "writer", "Change API key restrictions", "--project NUMBER --service SERVICE --key KEY",
     "123456789 api.example demo-key", "change"),
    ("projects.delete", "deleter", "Delete a project", "--project PROJECT", "demo-project", "change"),
    ("projects.restore", "deleter", "Restore a project", "--project PROJECT", "demo-project", "change"),
    ("keys.delete", "deleter", "Delete an API key", "--project NUMBER --key KEY", "123456789 demo-key", "change"),
    ("keys.restore", "deleter", "Restore an API key", "--project NUMBER --key KEY", "123456789 demo-key", "change"),
    ("billing.get", "admin", "Read project billing information", "--project PROJECT", "demo-project", "read"),
    ("billing.link", "admin", "Link a billing account", "--project PROJECT --billing-account BILLING_ACCOUNT",
     "demo-project demo-billing", "change"),
    ("billing.unlink", "admin", "Unlink a billing account", "--project PROJECT", "demo-project", "change"),
]
GOOGLE_LIMITS = {
    "page": "10 pages, 100 items; 30 seconds; 1 MiB per body; 64 KiB JSON output",
    "read": "30 seconds; 1 MiB response body; 64 KiB JSON output",
    "iam": "32 distinct permissions; 30 seconds; 1 MiB response body; 64 KiB JSON output",
    "change": "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output",
}
GOOGLE_MUTATION = " (--plan | --apply ID --confirm DIGEST)"
GOOGLE_NOTICE = (
    "Google Service Connector\n\n"
    "Use an explicit account with the required role and pass the exact operation as --grant.\n"
    "services.list lists enabled services only. For a project number, use the numeric part of\n"
    "the projects/N result from a separately granted projects.get. Use services.get to check a named service's state.\n"
    "Preview changes with --plan. Apply with the reviewed intent ID and digest and the same operands.\n"
    "Use --status ID with the same operation, account and grant to reconcile a saved intent.\n\n"
    "Sign in with the role you need, for example:\n"
    "  noko google auth login --account cloud-read --service google-service:reader --no-browser --timeout 300\n"
    "  noko google auth login --account cloud-write --service google-service:writer --no-browser --timeout 300\n"
    "Finish in the running command. On expiry, rerun login and use the fresh sign-in link.\n"
    "Never paste a callback URL.\n\n"
)
prefix_ids = WANT_IDS[:]
google_bounds = {}
google_help = {}
accounts = {"reader": "cloud-read", "writer": "cloud-write", "deleter": "cloud-delete", "admin": "cloud-admin"}
for suffix, role, label, operands, example_values, kind in GOOGLE_SERVICE:
    ident = f"noko.connector.google-service.{suffix}"
    lead = f"{GOOGLE_SERVICE_COMMAND}{suffix} --account NAME --grant {suffix}"
    flags = operands.split()[::2]
    example = f"{GOOGLE_SERVICE_COMMAND}{suffix} --account {accounts[role]} --grant {suffix}"
    example += "".join(f" {flag} {value}" for flag, value in zip(flags, example_values.split(), strict=True))
    syntax = lead + (f" {operands}" if operands else "")
    family_syntax = lead + "".join(f" {flag} VALUE" for flag in flags)
    effect = "reads the private credential store; may save a refreshed credential; sends bounded Google requests"
    if kind == "change":
        syntax += GOOGLE_MUTATION
        family_syntax += GOOGLE_MUTATION
        example += " --plan"
        effect = "uses private credentials and intent records; may save a refreshed credential; sends at most one confirmed change"
    google_help[suffix] = f"{family_syntax}\n  {label}\n"
    if kind == "change":
        google_help[suffix] += f"  Reconcile with {lead} --status ID\n"
    condition = f"current Google Service {role} account and exact grant shown in syntax"
    ROWS.append((GOOGLE_SERVICE_GROUP, ident, label, syntax, [example], effect, condition, GOOGLE_SERVICE_COMMAND + "--help"))
    google_bounds[ident] = GOOGLE_LIMITS[kind]
WANT_IDS = [r[1] for r in ROWS]
check(len(prefix_ids) == 159 and WANT_IDS[:159] == prefix_ids and len(WANT_IDS) == len(set(WANT_IDS)) == 181
      and WANT_IDS[158:160] == ["noko.serve.client.status", "noko.connector.google-service.projects.list"]
      and WANT_IDS[180] == "noko.connector.google-service.billing.unlink",
      "exact connector suffix at 159 through 180, after all legacy operations")


def block(row):
    _, ident, label, syntax, examples, effect, auth, offline = row
    text = f"  {ident}  {label}\n    syntax:  {syntax}\n"
    for example in examples:
        text += f"    example: {example}\n"
    text += f"    effect:  {effect}\n    auth:    {auth}\n    offline: {offline}\n"
    if ident in google_bounds:
        text += f"    limit:   {google_bounds[ident]}\n"
    return text


def expected_index():
    text = HEADER
    last = None
    for row in ROWS:
        if row[0] != last:
            text += f"\n{row[0]}:\n"
            last = row[0]
        text += block(row)
    return (text + FOOTER).encode()


EXPECTED = expected_index()
EXAMPLE_COUNT = sum(len(examples) for _, _, _, _, examples, *_ in ROWS)
BLOCK = re.compile(rb"^  (noko\.[a-z.-]+)  ", re.M)


def ids_of(data):
    return [m.group(1).decode() for m in BLOCK.finditer(data)]


def structural(data):
    """Reject missing, duplicate, extra, reordered IDs or wrong field lines."""
    if ids_of(data) != WANT_IDS:
        return "ids"
    for field in (b"    syntax:  ", b"    effect:  ", b"    auth:    ", b"    offline: "):
        if data.count(field) != len(WANT_IDS):
            return field.decode()
    if data.count(b"    limit:   ") != len(GOOGLE_SERVICE):
        return "connector limit"
    if data.count(b"    example: ") != EXAMPLE_COUNT:
        return "example"
    return None


def blocks_of(data):
    starts = [m.start() for m in BLOCK.finditer(data)]
    first_end = starts[0]
    pieces = []
    for i, s in enumerate(starts):
        end = starts[i + 1] if i + 1 < len(starts) else data.index(b"\nmore: ")
        pieces.append(data[s:end])
    return first_end, pieces


check(structural(EXPECTED) is None, "reference passes its own structure check")

# --------------------------------------------------------------------------
# Scratch with spaces and punctuation, credential-free HOME, secret canary.

SCRATCH = os.path.realpath(tempfile.mkdtemp(prefix="noko discovery; $x '& "))
HOME = os.path.join(SCRATCH, "home dir; $HOME 'q'")
CWD = os.path.join(SCRATCH, "cwd dir (a b)")
WORK = os.path.join(SCRATCH, "work dir")
STORE = os.path.join(SCRATCH, "store root")  # deliberately never created
SENTINEL = os.path.join(SCRATCH, "launched sentinel")
CANARY = "CANARY-secret-8f1c2d"
for d in (HOME, CWD, WORK):
    os.mkdir(d, 0o700)
FAKE = os.path.join(SCRATCH, "fake claude")
with open(FAKE, "w") as f:
    f.write(f'#!/bin/sh\necho launched >> "{SENTINEL}"\nexit 0\n')
os.chmod(FAKE, 0o700)
ENV = {"PATH": "/usr/bin:/bin", "HOME": HOME, "TMPDIR": SCRATCH, "NOKO_CANARY": CANARY,
       "ANTHROPIC_API_KEY": CANARY, "OPENAI_API_KEY": CANARY}
FILE = os.path.join(REPO, "examples", "workflows", "fanout.json")


def tree(root):
    seen = {}
    for base, dirs, files in os.walk(root):
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            st = os.lstat(path)
            digest = ""
            if stat.S_ISREG(st.st_mode):
                with open(path, "rb") as fh:
                    digest = hashlib.sha256(fh.read()).hexdigest()
            seen[os.path.relpath(path, root)] = (st.st_mode, st.st_size, digest)
    return seen


def run(args, *, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=20, cwd=CWD, pre=None):
    """Run with an open, never-written stdin; a read of it would hit the timeout."""
    held_read, held_write = os.pipe()  # the write end stays open and unwritten
    try:
        return subprocess.run([EXE, *args], stdin=held_read, stdout=stdout, stderr=stderr,
                              env=ENV, cwd=cwd, preexec_fn=pre, timeout=timeout)
    except subprocess.TimeoutExpired:
        check(False, f"{args[:3]} waited for stdin or hung")
        return subprocess.CompletedProcess(args, -9, b"", b"")
    finally:
        os.close(held_read)
        os.close(held_write)


# --------------------------------------------------------------------------
# 1. Positive discovery: exact bytes, status 0, empty stderr, pipe and file.

def first_difference(got, want):
    got_lines, want_lines = got.split(b"\n"), want.split(b"\n")
    for n, (a, b) in enumerate(zip(got_lines, want_lines), 1):
        if a != b:
            return f"line {n}: got {a[:200]!r} want {b[:200]!r}"
    return f"lengths {len(got)} and {len(want)}, {len(got_lines)} and {len(want_lines)} lines"


before = tree(SCRATCH)
for alias in ("--help", "-h"):
    proc = run([alias])
    check(proc.returncode == 0, f"root {alias}: exit {proc.returncode}")
    check(proc.stderr == b"", f"root {alias}: stderr {proc.stderr!r}")
    check(proc.stdout == EXPECTED,
          f"root {alias}: pipe bytes differ from the independent index; "
          + (first_difference(proc.stdout, EXPECTED) if proc.stdout != EXPECTED else ""))
    check(structural(proc.stdout) is None, f"root {alias}: structure")
    with open(os.path.join(SCRATCH, "redirected.txt"), "wb") as sink:
        proc = run([alias], stdout=sink)
    with open(os.path.join(SCRATCH, "redirected.txt"), "rb") as fh:
        got = fh.read()
    check(proc.returncode == 0 and proc.stderr == b"", f"root {alias}: regular file status")
    check(got == EXPECTED, f"root {alias}: regular file bytes differ")
after = tree(SCRATCH)
after.pop("redirected.txt", None)
before.pop("redirected.txt", None)
check(before == after, "root help changed the scratch tree")
check(not os.path.exists(SENTINEL) and not os.path.exists(STORE), "root help launched or created a store")
check(os.listdir(HOME) == [] and os.listdir(CWD) == [], "root help wrote HOME or the working directory")
check(b"/Users" not in EXPECTED and b"/Volumes" not in EXPECTED and b"/tmp" not in EXPECTED,
      "index must not hold machine paths")
check(CANARY.encode() not in EXPECTED, "index must not echo the environment")

# Family help and every leaf go through the command entrypoint with held-open stdin
# and an empty private HOME. Match the complete bytes and fail on any scratch effect.
before_connector_help = tree(SCRATCH)
for args, rows in (
        (["--help"], "".join(google_help.values())),
        *(([suffix, "--help"], answer) for suffix, answer in google_help.items())):
    proc = run(["connector", "google-service", *args])
    check(proc.returncode == 0 and proc.stderr == b"" and proc.stdout == (GOOGLE_NOTICE + rows).encode(),
          f"Google Service help {args}: status or bytes differ")
check(tree(SCRATCH) == before_connector_help, "Google Service help changed the scratch tree")

# --------------------------------------------------------------------------
# 2. Mutation controls: the checkers must reject each defect.

first_end, pieces = blocks_of(EXPECTED)
check(len(pieces) == len(WANT_IDS), "one block per reference ID")
check(65536 < len(EXPECTED) <= ROOT_LIMIT, f"expected index {len(EXPECTED)} bytes outside (65536, {ROOT_LIMIT}]")
for i, piece in enumerate(pieces):
    deleted = EXPECTED.replace(piece, b"", 1)
    check(deleted != EXPECTED and structural(deleted) is not None, f"deleting block {WANT_IDS[i]} accepted")
    check(deleted != EXPECTED, f"deleting block {WANT_IDS[i]} equals the index")
    doubled = EXPECTED.replace(piece, piece + piece, 1)
    check(structural(doubled) is not None and doubled != EXPECTED, f"duplicating block {WANT_IDS[i]} accepted")
check(structural(EXPECTED.replace(b"noko.pdf.info", b"noko.pdf.pages", 1)) is not None, "wrong ID accepted")
check(structural(EXPECTED + pieces[0]) is not None, "extra block accepted")
check(structural(EXPECTED.replace(b"    auth:    none\n", b"", 1)) is not None, "missing field accepted")
reordered = EXPECTED.replace(pieces[1], b"@@", 1).replace(pieces[2], pieces[1], 1).replace(b"@@", pieces[2], 1)
check(structural(reordered) is not None, "reordered blocks accepted")

# The EPUB read-in-full disclosure appears in both document blocks and the old prefix-only claim is gone.
DISCLOSURE = b"an eligible size-capped EPUB is read in full"
STALE_DETECT = b"reads the first bytes of each LEAF inside DIR, never converts or follows links"


def disclosed(data):
    return data.count(DISCLOSURE) == 2 and STALE_DETECT not in data


check(disclosed(EXPECTED), "index must state that an eligible EPUB is read in full, in detect and convert")
check(not disclosed(EXPECTED.replace(
    b"reads a bounded prefix of each LEAF inside DIR but " + DISCLOSURE + b" to index it, never", STALE_DETECT, 1)),
    "restored prefix-only detect disclosure accepted")
check(not disclosed(EXPECTED.replace(b" (" + DISCLOSURE + b")", b"", 1)), "convert without the disclosure accepted")

# --------------------------------------------------------------------------
# 3. Closed and broken output: status 1, fixed stderr, never a signal death.

closed = run(["--help"], stdout=subprocess.DEVNULL, pre=lambda: os.close(1))
check(closed.returncode == 1, f"closed stdout: exit {closed.returncode}")
check(closed.stderr == b"noko: error: writing the result failed\n", f"closed stdout stderr {closed.stderr!r}")
for alias in ("--help", "-h"):
    read_end, write_end = os.pipe()
    os.close(read_end)
    broken = run([alias], stdout=write_end)
    os.close(write_end)
    check(broken.returncode == 1, f"broken pipe {alias}: exit {broken.returncode}")
    check(broken.stderr == b"noko: error: writing the result failed\n", f"broken pipe {alias}: stderr")

# --------------------------------------------------------------------------
# 4. Narrow help and routing stay as they were.

narrow = run(["ai", "--help"])
check(narrow.returncode == 0 and narrow.stderr == b"" and narrow.stdout.startswith(b"noko ai run:"), "ai --help")
check(b"more commands" not in narrow.stdout and b"noko.workflow" not in narrow.stdout, "ai --help has no index")
for args in (["ai", "run", "--help"], ["ai", "run", "--help", "--claude", "relative"],
             ["unknown-verb", "--help"], ["--version", "--help"]):
    proc = run(args)
    check(proc.returncode == 0 and proc.stderr == b"" and proc.stdout == narrow.stdout, f"{args}: narrow ai help")
    check(proc.stdout != EXPECTED, f"{args}: must not render the index")
check(run(["ai", "-h"]).stdout == narrow.stdout, "ai -h")
version = run(["--version"])
check(re.fullmatch(rb"noko \S+ \(odin\)\n", version.stdout) is not None and version.returncode == 0
      and version.stderr == b"", "--version stays one line")
proc = run([])
check(proc.returncode == 2 and proc.stdout == b"" and b"unknown command" in proc.stderr, "no arguments")
for args in (["unknown-verb"], ["--help=1"], ["--bogus"], ["-x"]):
    proc = run(args)
    check(proc.returncode == 2 and proc.stdout == b"", f"{args}: exit {proc.returncode}")
    check(proc.stdout != EXPECTED, f"{args}: no index")

pdf = run(["pdf", "--help"])
check(pdf.returncode == 0 and pdf.stderr == b"" and pdf.stdout.startswith(b"noko pdf:"), "pdf --help")
for leaf in ("info", "pages", "text", "outline"):
    proc = run(["pdf", leaf, "--help"])
    check(proc.returncode == 0 and proc.stdout == pdf.stdout and proc.stderr == b"", f"pdf {leaf} --help")
check(run(["pdf", "-h"]).stdout == pdf.stdout, "pdf -h")

tui_help = run(["tui", "--help"])
check(tui_help.returncode == 0 and tui_help.stderr == b"" and
      tui_help.stdout == b"noko tui\n  Lists your runs. Up/Down or j/k move   Enter open   b back   r refresh   / find   q quit\nnoko tui --topics [SEND]   noko tui --topic SLUG [SEND]\n  Enter open   m write   Tab next line   c cancel a turn   b back   SEND: options of noko send\nnoko tui --needs-you [GRANT]\n  Enter open   a yes   x no   b back   GRANT: grant of noko workflow continue\nnoko tui --store ROOT --run-id ID\n  j/k move   r refresh   q quit   / find   Redirect output for a plain snapshot.\n  While finding: Enter select   Backspace erase   Ctrl-G cancel.\n",
      "tui --help")

# Dedicated help for routes that provide it (sole --help only, never -h).
DEDICATED = {
    ("workflow", "validate", "--help"): b"usage: noko workflow validate [--check-agent] --file FILE\n",
    ("workflow", "run", "--help"): b"usage: noko workflow run [--max-steps N] [--deadline-ms N] [--authorize-launch --claude PATH --workdir DIR --home DIR [--model NAME]] FILE\n",
    ("workflow", "run", "--store", "--help"): b"usage: noko workflow run --store ROOT --run-id ID",
    ("workflow", "status", "--help"): b"usage: noko workflow status --store ROOT --run-id ID\n",
    ("workflow", "cancel", "--help"): b"usage: noko workflow cancel --store ROOT --run-id ID\n",
    ("workflow", "resume", "--help"): b"usage: noko workflow resume --store ROOT --run-id ID",
    ("workflow", "reconcile", "--help"): b"usage: noko workflow reconcile --store ROOT --run-id ID --revision REV",
    ("workflow", "review-run", "--help"): b"usage: noko workflow review-run --verify ID --review ID --repair ID --accept ID",
    ("workflow", "serve", "--help"): b"usage: noko workflow serve [--once] FILE\n",
    ("workflow", "model", "inspect", "--help"): b"usage: noko workflow model inspect --store ROOT --run-id ID\n",
    ("workflow", "model", "set", "--help"): b"usage: noko workflow model set --store ROOT --run-id ID",
}
for args, prefix in DEDICATED.items():
    proc = run(list(args))
    check(proc.returncode == 0 and proc.stderr == b"" and proc.stdout.startswith(prefix), f"{args}: dedicated help")
    check(proc.stdout != EXPECTED and proc.stdout != narrow.stdout, f"{args}: distinct from root and ai help")
    again = run(list(args))
    check(again.stdout == proc.stdout, f"{args}: help is deterministic")
# The workflow help is the reviewed text, exact to the byte, from the one file every check reads.
workflow_help = open(os.path.join(REPO, "odin/flowgraph/tests/workflow_help.golden"), "rb").read()
proc = run(["workflow", "--help"])
check((proc.returncode, proc.stdout, proc.stderr) == (0, workflow_help, b""),
      "workflow --help: dedicated help, bytes of odin/flowgraph/tests/workflow_help.golden")
check(proc.stdout != EXPECTED and proc.stdout != narrow.stdout, "workflow --help: distinct from root and ai help")
check(run(["workflow", "--help"]).stdout == proc.stdout, "workflow --help: help is deterministic")
# Session status and workflow inspect have no dedicated help: usage, exit 2.
for args in (["session", "status", "--help"], ["workflow", "inspect", "--help"]):
    proc = run(args)
    check(proc.returncode == 2 and proc.stdout == b"", f"{args}: usage exit {proc.returncode}")
    check(proc.stdout != EXPECTED, f"{args}: no index")

# --------------------------------------------------------------------------
# 5. Help and syntax rejection precede every effect, even on valid-looking tails.

GRANT = ["--authorize-launch", "--claude", FAKE, "--workdir", WORK, "--home", HOME]
TAILS = [
    ["workflow", "run", "--store", STORE, "--run-id", "7", *GRANT, FILE, "--help"],
    ["workflow", "run", "--store", STORE, "--run-id", "7", "--help", *GRANT, FILE],
    ["workflow", "run", *GRANT, FILE, "--help"],
    ["workflow", "resume", "--store", STORE, "--run-id", "7", *GRANT, "--help"],
    ["workflow", "cancel", "--store", STORE, "--run-id", "7", "--help"],
    ["workflow", "reconcile", "--store", STORE, "--run-id", "7", "--help"],
    ["workflow", "status", "--store", STORE, "--run-id", "7", "--help"],
    ["workflow", "status", "--help", "--store", STORE, "--run-id", "7"],
    ["workflow", "serve", "--once", "--help"],
    ["workflow", "serve", "--once", FILE, "--help"],
    ["workflow", "model", "set", "--store", STORE, "--run-id", "7", "--if-revision", "0", "--step", "--help"],
    ["workflow", "model", "set", "--step", "--help"],
    ["workflow", "model", "inspect", "--store", STORE, "--run-id", "7", "--help"],
    ["workflow", "review-run", "--verify", "v", "--review", "r", "--repair", "p", "--accept", "a",
     "--authorize-launch", "--review-driver", FAKE, "--workdir", WORK, "--home", HOME, FILE, "--help"],
    ["ai", "run", *GRANT, "--prompt-stdin", "--help"],
    ["ai", "run", *GRANT, "--prompt-stdin", "--help", "--help"],
    ["--store", STORE, "workflow", "run", FILE],
    ["tui", "--store", STORE, "--run-id", "7", "--help"],
    ["session", "status", "7", "--store", STORE, "--help"],
    ["workflow", "run", "--store", STORE, "--run-id", "7", *GRANT, *GRANT, FILE],
    ["workflow", "status", "--store", "--run-id", "7"],
    ["workflow", "status", "--store", STORE, "--run-id"],
    ["ai", "run", "--help", "--help=1"],
    ["pdf", "info", "--help", FILE],
    # Only a sole --help/-h is root discovery; any extra argument must not render the index.
    ["--help", "--help"],
    ["-h", "-h"],
    ["-h", "workflow"],
    ["--help", "extra"],
    ["--help", ""],
    ["", "--help"],
]
snapshot = tree(SCRATCH)
for args in TAILS:
    proc = run(args)
    label = " ".join(args[:4])
    check(proc.returncode in (0, 2), f"{label}...: exit {proc.returncode}")
    check(not os.path.exists(SENTINEL), f"{label}...: launched the fake provider")
    check(not os.path.exists(STORE), f"{label}...: created a store")
    check(tree(SCRATCH) == snapshot, f"{label}...: changed the scratch tree")
    check(os.listdir(HOME) == [] and os.listdir(CWD) == [], f"{label}...: wrote HOME or cwd")
    for stream in (proc.stdout, proc.stderr):
        check(CANARY.encode() not in stream, f"{label}...: echoed a secret")
    check(proc.stdout != EXPECTED, f"{label}...: rendered the root index")

# --------------------------------------------------------------------------
# 6. Local profile commands: help is offline and effect-free in a fresh process;
#    diagnosis of an absent profile reads only and never creates anything.

PROFILES = os.path.join(SCRATCH, "profiles dir; 'x'")
os.mkdir(PROFILES, 0o700)
LOCAL_HELP = [["config", "--help"], ["config", "-h"], ["config", "path", "--help"], ["config", "set", "--help"],
              ["environment", "--help"], ["environment", "-h"], ["environment", "session", "--help"],
              ["doctor", "--help"], ["doctor", "-h"], ["version", "--help"]]
snapshot = tree(SCRATCH)
for args in LOCAL_HELP:
    proc = run(args)
    check(proc.returncode == 0 and proc.stderr == b"" and proc.stdout.startswith(b"usage: noko "),
          f"{args}: local help exit {proc.returncode}")
    check(proc.stdout != EXPECTED, f"{args}: must not render the root index")
    check(tree(SCRATCH) == snapshot, f"{args}: help changed the scratch tree")
    check(CANARY.encode() not in proc.stdout + proc.stderr, f"{args}: echoed a secret")
for args in (["config"], ["config", "bogus"], ["config", "path", "--profile", "dev"], ["doctor", "--profile", "dev"],
             ["environment", "session", "--profile-dir", PROFILES, "--profile", "dev"],
             ["config", "set", "run_store", "x", "--profile-dir", PROFILES, "--profile", "dev"],
             ["doctor", "--profile-dir", "relative", "--profile", "dev", "extra"]):
    proc = run(args)
    check(proc.returncode == 2 and proc.stdout == b"", f"{args}: syntax rejection exit {proc.returncode}")
    check(tree(SCRATCH) == snapshot, f"{args}: rejection changed the scratch tree")
for sub in (["config", "validate"], ["doctor"], ["environment", "status"], ["config", "show"]):
    for out_mode in ("text", "json"):
        proc = run([*sub, "--profile-dir", PROFILES, "--profile", "dev", "--output", out_mode])
        check(proc.returncode == 1, f"{sub} {out_mode}: absent profile exit {proc.returncode}")
        check(tree(SCRATCH) == snapshot, f"{sub} {out_mode}: diagnosing an absent profile wrote files")
        check(CANARY.encode() not in proc.stdout + proc.stderr, f"{sub} {out_mode}: echoed a secret")
        check(not os.path.exists(os.path.join(PROFILES, "dev")), f"{sub} {out_mode}: created the profile")
check(os.listdir(HOME) == [] and os.listdir(CWD) == [], "local commands wrote HOME or the working directory")
check(not os.path.exists(SENTINEL), "local commands launched a program")

# --------------------------------------------------------------------------
# 7. The documented flow works as the registry describes it: init, inspect,
#    expected-revision set, and a stale writer rejected without changing state.

import json

LIVE = os.path.join(SCRATCH, "live profiles")
STORE2 = os.path.join(SCRATCH, "live store")
os.mkdir(LIVE, 0o700)
os.mkdir(STORE2, 0o700)
base = ["--profile-dir", LIVE, "--profile", "dev", "--output", "json"]
init = run(["config", "init", *base])
check(init.returncode == 0 and init.stderr == b"", f"documented init: exit {init.returncode} {init.stdout[:200]!r}")
shown = run(["config", "show", *base])
check(shown.returncode == 0, f"documented show: exit {shown.returncode}")
try:
    json.loads(shown.stdout)
except ValueError:
    check(False, "show --output json is not JSON")
#    The run store is a leaf inside the profile; the CLI never creates it, so
#    the operator makes it private before doctor can report it ready.
os.mkdir(os.path.join(LIVE, "dev", "runs"), 0o700)
setr = run(["config", "set", "run_store", "runs", "--expected-revision", "1", *base])
check(setr.returncode == 0, f"documented set: exit {setr.returncode}")
after_set = run(["config", "show", *base]).stdout
check(after_set != shown.stdout, "set did not change the stored settings")
stale = run(["config", "set", "run_store", "runs","--expected-revision", "1", *base])
check(stale.returncode != 0, "stale writer was accepted")
check(run(["config", "show", *base]).stdout == after_set, "stale writer changed the settings")
#    A profile directory reached through a link is refused before any write.
LINKED = os.path.join(SCRATCH, "linked profiles")
os.symlink(LIVE, LINKED)
snapshot = tree(LIVE)
linked = run(["config", "init", "--profile-dir", LINKED, "--profile", "other", "--output", "json"])
check(linked.returncode == 1 and json.loads(linked.stdout or b"{}").get("reason") == "unsafe",
      f"linked init: exit {linked.returncode} {linked.stdout[:200]!r}")
check(tree(LIVE) == snapshot, "linked init wrote through the link")
for sub in (["config", "validate"], ["environment", "status"], ["environment", "reload"], ["doctor"],
            ["config", "path"], ["config", "show", "--effective"]):
    proc = run([*sub, *base])
    check(proc.returncode == 0, f"documented {sub}: exit {proc.returncode}")
    try:
        json.loads(proc.stdout)
    except ValueError:
        check(False, f"{sub}: --output json is not JSON")
    check(CANARY.encode() not in proc.stdout + proc.stderr, f"{sub}: echoed a secret")
ver = run(["version", "--output", "json"])
check(ver.returncode == 0 and ver.stderr == b"", "version --output json")
try:
    json.loads(ver.stdout)
except ValueError:
    check(False, "version --output json is not JSON")
check(os.listdir(HOME) == [] and os.listdir(CWD) == [], "documented flow wrote HOME or the working directory")
check(not os.path.exists(SENTINEL), "documented flow launched a program")

# --------------------------------------------------------------------------
# 8. Catalog discovery: help is derived from the same table as the index, and
#    refusals leave no trace. Execution of every example lives in
#    odin/catalog/check_cli.py, which reads the examples back out of --help.

CAT_HELP = ("Usage: noko workflow catalog <command>\n"
            "Set NOKO_CATALOG_CONFIG and NOKO_CATALOG_STORE to absolute private directories.\n"
            + "".join(f"  {r[3][len(CP):]}\n" for r in ROWS if r[1].startswith("noko.workflow.catalog."))
            + "Launch admission: noko workflow activate|deactivate ID [--scope auto|user] [--origin-id TOKEN] [--output text|json] [--expected SNAPSHOT] [--expected-active true|false]\n"
            + "Deactivated workflows refuse new runs with Inactive. See noko workflow activate --help.\n")
snapshot = tree(SCRATCH)
proc = run(["workflow", "catalog", "--help"])
check(proc.returncode == 0 and proc.stderr == b"" and proc.stdout == CAT_HELP.encode(), "catalog --help bytes")
check(proc.stdout.count(b"\n  ") == 14, "catalog --help lists exactly fourteen verbs")
for verb in CATALOG_VERBS:
    check(f"\n  {verb} ".encode() in proc.stdout or f"\n  {verb}\n".encode() in proc.stdout, f"catalog --help lacks {verb}")
check(run(["workflow", "catalog", "--help"]).stdout == proc.stdout, "catalog --help is deterministic")
serve_help = run(["workflow", "serve", "--catalog", "--help"])
check(serve_help.returncode == 0 and serve_help.stderr == b"" and
      serve_help.stdout.startswith(b"usage: noko workflow serve --catalog [--once] [--read] [--source] [--author] [--delete] [--allow-dependency ID ...]\n"),
      "serve --catalog --help")
check(serve_help.stdout != run(["workflow", "serve", "--help"]).stdout, "catalog host help differs from file server help")
SNAP = "0123456789abcdef0123456789abcdef/demo/1"
KEY = "0123456789abcdef0123456789abcdef"
CAT_REFUSED = [
    ["workflow", "catalog"],
    ["workflow", "catalog", "bogus"],
    ["workflow", "catalog", "INIT"],
    ["workflow", "catalog", "init", "extra"],
    ["workflow", "catalog", "init", "--request", KEY],
    ["workflow", "catalog", "list", "--limit", "0"],
    ["workflow", "catalog", "list", "--limit", "101"],
    ["workflow", "catalog", "list", "--expected", SNAP],
    ["workflow", "catalog", "versions", "demo", "--after", SNAP],
    ["workflow", "catalog", "show", "demo", "other"],
    ["workflow", "catalog", "export", "demo", "0123456789abcdef0123456789abcdef/other/1"],
    ["workflow", "catalog", "compare", "demo", SNAP],
    ["workflow", "catalog", "compare", "demo", SNAP, SNAP, "--param", "k=v"],
    ["workflow", "catalog", "compare", "demo", SNAP, SNAP, "--left-param", "kv"],
    ["workflow", "catalog", "show", "demo", "--left-param", "k=v"],
    ["workflow", "catalog", "receipt", "0" * 32],
    ["workflow", "catalog", "run", "demo"],
    ["workflow", "catalog", "run", "demo", "--expected", SNAP, "--authorize-launch"],
    ["workflow", "catalog", "run", "demo", "--expected", SNAP, "--profile", "claude"],
    ["workflow", "catalog", "import", "demo", FILE, "--request", "0" * 32, "--reason", "r"],
    ["workflow", "catalog", "import", "demo", FILE, "demo", FILE, "--request", KEY, "--reason", "r"],
    ["workflow", "catalog", "update", "demo", FILE, "--expected", SNAP, "--request", KEY],
    ["workflow", "catalog", "delete", "demo", "--expected", SNAP, "--request", KEY, "--reason", " "],
    ["workflow", "catalog", "restore", "demo", SNAP, "--request", KEY, "--reason", "r"],
    ["workflow", "serve", "--catalog"],
    ["workflow", "serve", "--catalog", "--source"],
    ["workflow", "serve", "--catalog", "--read", "--read"],
    ["workflow", "serve", "--read", "--catalog"],
    ["workflow", "serve", "--catalog", FILE, "--read"],
    ["workflow", "serve", "--catalog", "--init"],
    ["workflow", "serve", "--catalog", "--run"],
]
for args in CAT_REFUSED:
    proc = run(args)
    check(proc.returncode == 2 and proc.stdout == b"", f"{args[2:6]}: expected usage exit 2, got {proc.returncode}")
    check(tree(SCRATCH) == snapshot, f"{args[2:6]}: refusal changed the scratch tree")
    check(not os.path.exists(SENTINEL), f"{args[2:6]}: launched a program")
    check(proc.stdout != EXPECTED, f"{args[2:6]}: rendered the index")
# A well-formed read without the private directories is refused (exit 1) and
# must never create a catalog.
for args in (["workflow", "catalog", "list"], ["workflow", "catalog", "receipt", KEY],
             ["workflow", "catalog", "run", "demo", "--expected", SNAP]):
    proc = run(args)
    check(proc.returncode == 1 and proc.stdout == b"", f"{args[2:4]}: unconfigured exit {proc.returncode}")
    check(tree(SCRATCH) == snapshot, f"{args[2:4]}: unconfigured read changed the scratch tree")
# 7a. Installed loopback hosts and local continue: offline help is exact, and
#     malformed tails exit 2 before any token read, bind, store access or launch.
#     Expected bytes are authored here, never read from the registry or the binary.

DIFF_USAGE = b"usage: noko workflow serve --session-diff LEFT RIGHT --store ROOT --once\n"
RUNTIME_USAGE = b"usage: noko workflow serve --runtime N --store ROOT --once\n"
CONTROL_USAGE = (b"usage: noko workflow serve --control ID --store ROOT --once --allow cancel|resume|continue "
                 b"--if-revision R [--question-id Q] [GRANT]\n")
DIFF_HELP = DIFF_USAGE + b"""Serve one confirmed comparison of two saved runs on 127.0.0.1 over GraphQL.
LEFT and RIGHT are run ids (positive decimals, equal ids compare a run with
itself) and ROOT an absolute private store. The ordered pair and the store are
fixed at launch and no request can name another. Nothing launches, resumes,
repairs or writes a run. stdin carries exactly 64 lowercase hex characters
and one LF, then EOF. The request sends it as
"Authorization: Bearer <secret>". On success stdout receives one line,
http://127.0.0.1:PORT/graphql. Exactly one request is served, the server
stops after 60 seconds (hard alarm at 61), and the response is at most 512 KiB.
Query: { sessionDiff {
  left { sessionId revision terminal rows }
  right { sessionId revision terminal rows }
  compatible equal definitionChanged policyChanged terminalChanged
  added removed changed unchanged
  entries { kind step wave item occurrence left right leftFailure rightFailure
            leftAttempt rightAttempt leftIssuances rightIssuances resultChanged } } }
One root field without arguments, no aliases, and a document of at most 8 KiB.
Any valid subset of the fields may be selected. The answer equals the diff of
noko session diff LEFT RIGHT --store ROOT --output json for the same confirmed
heads. Ids, revisions and attempts are decimal strings. The four counts are
null when the definitions are incompatible. A busy, missing, torn, stale or
mismatched run answers with the RESOLVER error and null data, with no read
detail.
"""
RUNTIME_HELP = RUNTIME_USAGE + b"""Serve one confirmed session receipt on 127.0.0.1 over GraphQL. N is the run id
(a positive decimal) and ROOT an absolute private store. Nothing launches,
resumes, repairs or writes a run. stdin carries exactly 64 lowercase hex
characters and one LF, then EOF; the request sends it as
"Authorization: Bearer <secret>". On success stdout receives one line,
http://127.0.0.1:PORT/graphql. Exactly one request is served, the server
stops after 60 seconds (hard alarm at 61), and the response is at most 64 KiB.
Query: { sessionStatus { sessionId revision terminal { cause } } }
With --events after --once the one root is instead sessionEvents(after: Int! = 0,
limit: Int! = 32), one confirmed page of the committed journal as
noko session events prints it. after is 0 to 4096 and limit is 1 to 64.
With --models after --once the one root is instead sessionModels, the sealed
model choices of the run as noko workflow model inspect reports them, with no
arguments. It reads the committed prefix once and reveals no digests or paths.
One root field and a document of at most 8 KiB. sessionId and revision are
decimal strings; terminal is null for a confirmed nonterminal receipt,
otherwise its cause. A missing, denied, corrupt or stale receipt answers with
the RESOLVER error and null data, with no read detail.
"""
CONTROL_HELP = b"""usage: noko workflow serve --control ID --store ROOT --once --allow cancel --if-revision R
       noko workflow serve --control ID --store ROOT --once --allow resume --if-revision R [GRANT]
       noko workflow serve --control ID --store ROOT --once --allow continue --if-revision R --question-id Q GRANT
Serve exactly one confirmed workflow mutation on 127.0.0.1 over GraphQL. ID is
the run id (a positive decimal), ROOT an absolute private store, R the checked
revision and Q the 224 hex character question id of a parked run. GRANT is the
complete launch grant of "noko workflow resume" and is separate consent. stdin
carries exactly 64 lowercase hex characters and one LF, then EOF; the request
sends it as "Authorization: Bearer <secret>". On success stdout receives one
line, http://127.0.0.1:PORT/graphql. Exactly one request is served, the server
stops after 60 seconds (hard alarm at 61), and the response is at most 64 KiB.
Mutation: workflowCancel(ifRevision: "R")
          workflowResume(ifRevision: "R")
          workflowContinue(ifRevision: "R", questionId: "Q", answer: true)
Only the named mutation is mounted. The answer is true or false and both
continue. The result is one String, the confirmed revision in decimal. A
refused, stale, busy, unconfirmed or expired operation answers with a fixed
error and no data. After a lost reply, inspect with "noko session status".

Session mutations on a run bound to the workflow ID W:
  --allow stopSession --if-revision R --workflow-id W
  --allow resumeSession --if-revision R --workflow-id W [GRANT]
  --allow continueSession --if-revision R --workflow-id W [GRANT]
  --allow continueSession --if-revision R --workflow-id W --question-id Q GRANT
Mutation: stopSession(input: {workflowId: "W", sessionId: "ID"})
          resumeSession(input: {workflowId: "W", sessionId: "ID"})
            { result { accepted status diagnostics } sessionId status
              lineage { sessionId parentSessionId rootSessionId entryMode sourceStepId } }
          continueSession(input: {workflowId: "W", sessionId: "ID", input: {}})
            { accepted status diagnostics }
With Q the input is {answer: true} or {answer: false}. Reasons, manager
sessions, acknowledgements and other input are refused before any read.
"""
CONTINUE_HELP = (b"usage: noko workflow continue --store ROOT --run-id ID --question-id Q --if-revision N --answer true|false GRANT\n"
                 b"Answers the pending boolean question of a durable run exactly once, then resumes the run.\n"
                 b"Q and N come from the pending_question object of the run, status or resume view.\n"
                 b"GRANT is the complete grant that sealed the run, as for noko workflow resume.\n")
snapshot = tree(SCRATCH)
for args, want_out in ((["workflow", "serve", "--session-diff", "--help"], DIFF_HELP),
                       (["workflow", "serve", "--runtime", "--help"], RUNTIME_HELP),
                       (["workflow", "serve", "--control", "--help"], CONTROL_HELP),
                       (["workflow", "continue", "--help"], CONTINUE_HELP)):
    proc = run(args)  # stdin stays open and unwritten, so any read would time out
    check(proc.returncode == 0 and proc.stderr == b"" and proc.stdout == want_out, f"{args[1:]}: exact help")
    check(tree(SCRATCH) == snapshot and not os.path.exists(STORE) and not os.path.exists(SENTINEL),
          f"{args[1:]}: help touched a store, the scratch tree or launched")
    check(proc.stdout != EXPECTED, f"{args[1:]}: rendered the root index")
for host_help in (DIFF_HELP, RUNTIME_HELP, CONTROL_HELP):
    check(b"127.0.0.1" in host_help and b"60 seconds" in host_help, "host help names loopback and its deadline")
# The registry's offline fields name exactly the help routes proved above.
for ident, route in (("noko.workflow.serve.session-diff", "noko workflow serve --session-diff --help"),
                     ("noko.workflow.serve.runtime.events", "noko workflow serve --runtime --help"),
                     ("noko.workflow.serve.runtime.models", "noko workflow serve --runtime --help"),
                     ("noko.workflow.serve.control.cancel", "noko workflow serve --control --help"),
                     ("noko.workflow.serve.control.resume", "noko workflow serve --control --help"),
                     ("noko.workflow.serve.control.continue", "noko workflow serve --control --help"),
                     ("noko.workflow.continue", "noko workflow continue --help")):
    row = [r for r in ROWS if r[1] == ident][0]
    check(row[7].endswith(route), f"{ident}: offline help route")

TOKEN_HEX = "0" * 64
QUESTION = "ab" * 112
GRANT_TAIL = list(GRANT)
USAGE_REJECTED = [
    # diff: missing once, missing operand, extra grant, alias-like operand, zero and leading-zero ids.
    (["--session-diff", "1", "2", "--store", STORE], DIFF_USAGE),
    (["--session-diff", "1", "--store", STORE, "--once"], DIFF_USAGE),
    (["--session-diff", "1", "2", "--store", STORE, "--once", *GRANT_TAIL], DIFF_USAGE),
    (["--session-diff", "1", "2", "--store", STORE, "--once", "--allow", "cancel"], DIFF_USAGE),
    (["--session-diff", "0", "2", "--store", STORE, "--once"], DIFF_USAGE),
    (["--session-diff", "01", "2", "--store", STORE, "--once"], DIFF_USAGE),
    (["--session-diff", "1", "2", "--store", "relative", "--once"], DIFF_USAGE),
    (["--session-diff", "1", "2", "--store", STORE, "--once", "--once"], DIFF_USAGE),
    # runtime: swapped, stacked and repeated suffixes, missing once, mixed selectors.
    (["--runtime", "7", "--store", STORE, "--events", "--once"], RUNTIME_USAGE),
    (["--runtime", "7", "--store", STORE, "--once", "--events", "--models"], RUNTIME_USAGE),
    (["--runtime", "7", "--store", STORE, "--once", "--models", "--events"], RUNTIME_USAGE),
    (["--runtime", "7", "--store", STORE, "--once", "--events", "--events"], RUNTIME_USAGE),
    (["--runtime", "7", "--store", STORE, "--once", "--models", "--models"], RUNTIME_USAGE),
    (["--runtime", "7", "--store", STORE, "--events"], RUNTIME_USAGE),
    (["--runtime", "7", "--store", STORE, "--once", "--session-diff", "1", "2"], RUNTIME_USAGE),
    (["--runtime", "7", "--store", STORE, "--once", "--control", "7"], RUNTIME_USAGE),
    (["--runtime", "0", "--store", STORE, "--once", "--events"], RUNTIME_USAGE),
    # control: revisions 0 and 4097, cancel with consent, missing continue inputs, answer on the host, bad hex.
    (["--control", "7", "--store", STORE, "--once", "--allow", "cancel", "--if-revision", "0"], CONTROL_USAGE),
    (["--control", "7", "--store", STORE, "--once", "--allow", "cancel", "--if-revision", "4097"], CONTROL_USAGE),
    (["--control", "7", "--store", STORE, "--once", "--allow", "resume", "--if-revision", "0"], CONTROL_USAGE),
    (["--control", "7", "--store", STORE, "--once", "--allow", "resume", "--if-revision", "4097"], CONTROL_USAGE),
    (["--control", "7", "--store", STORE, "--once", "--allow", "cancel", "--if-revision", "3", *GRANT_TAIL], CONTROL_USAGE),
    (["--control", "7", "--store", STORE, "--once", "--allow", "continue", "--if-revision", "3", *GRANT_TAIL], CONTROL_USAGE),
    (["--control", "7", "--store", STORE, "--once", "--allow", "continue", "--if-revision", "3", "--question-id", QUESTION], CONTROL_USAGE),
    (["--control", "7", "--store", STORE, "--once", "--allow", "continue", "--if-revision", "3", "--question-id", QUESTION,
      "--answer", "true", *GRANT_TAIL], CONTROL_USAGE),
    (["--control", "7", "--store", STORE, "--once", "--allow", "continue", "--if-revision", "3", "--question-id", "ab" * 111,
      *GRANT_TAIL], CONTROL_USAGE),
    (["--control", "7", "--store", STORE, "--once", "--allow", "continue", "--if-revision", "3", "--question-id", "AB" * 112,
      *GRANT_TAIL], CONTROL_USAGE),
    (["--control", "7", "--store", STORE, "--once", "--allow", "bogus", "--if-revision", "3"], CONTROL_USAGE),
    (["--control", "7", "--store", STORE, "--allow", "cancel", "--once", "--if-revision", "3"], CONTROL_USAGE),
    (["--control", "7", "--store", STORE, "--once", "--allow", "cancel", "--allow", "resume", "--if-revision", "3"], CONTROL_USAGE),
]


def session_tail(verb, revision="3", workflow="demo"):
    return ["--control", "7", "--store", STORE, "--once", "--allow", verb, "--if-revision", revision,
            "--workflow-id", workflow]


SESSION_REJECTED = [
    # grants: stop takes none, a question needs one, reserved flags never enter a grant.
    [*session_tail("stopSession"), *GRANT_TAIL],
    [*session_tail("continueSession"), "--question-id", QUESTION],
    *[[*session_tail("resumeSession"), *GRANT_TAIL, flag] for flag in ("--once", "--runtime", "--answer", "--workflow-id")],
    # question: only continueSession takes one, and only a complete well-formed one.
    *[[*session_tail(verb), "--question-id", QUESTION, *GRANT_TAIL] for verb in ("stopSession", "resumeSession")],
    *[[*session_tail("continueSession"), "--question-id", bad, *GRANT_TAIL] for bad in ("", "ab" * 111, "AB" * 112)],
    [*session_tail("continueSession"), "--question-id"],
    # revision
    *[session_tail(verb, bad) for verb in ("stopSession", "resumeSession", "continueSession")
      for bad in ("0", "4097", "03")],
    # workflow: missing, invalid, duplicated, or on a legacy verb.
    session_tail("stopSession")[:-2],
    session_tail("stopSession", workflow="bad name"),
    [*session_tail("resumeSession"), "--workflow-id", "demo"],
    *[session_tail(verb) for verb in ("cancel", "resume", "continue")],
]
USAGE_REJECTED += [(tail, CONTROL_USAGE) for tail in SESSION_REJECTED]
snapshot = tree(SCRATCH)
for tail, usage in USAGE_REJECTED:
    proc = run(["workflow", "serve", *tail])  # held-open stdin: a token read would time out
    label = " ".join(tail[:3]) + " ..."
    check(proc.returncode == 2 and proc.stdout == b"" and proc.stderr == usage,
          f"{label}: expected usage exit 2, got {proc.returncode} {proc.stderr[:60]!r}")
    check(tree(SCRATCH) == snapshot and not os.path.exists(STORE) and not os.path.exists(SENTINEL),
          f"{label}: rejection touched a store, the scratch tree or launched")
    check(CANARY.encode() not in proc.stdout + proc.stderr, f"{label}: echoed a secret")
# The web host owns `noko serve`. It never routes to the workflow control host.
proc = run(["serve", "--control", "--help"])  # held-open stdin
check(proc.returncode == 2 and proc.stdout == b"", f"serve --control: web host refusal, got {proc.returncode}")
check(proc.stderr != CONTROL_USAGE and CONTROL_HELP not in proc.stderr, "serve --control: routed to the workflow host")
check(tree(SCRATCH) == snapshot and not os.path.exists(STORE) and not os.path.exists(SENTINEL),
      "serve --control: refusal touched a store, the scratch tree or launched")
# Direct continue: the question options vary in order but occur once each.
DIRECT_BASE = ["--store", STORE, "--run-id", "7"]
DIRECT_OPTS = ["--question-id", QUESTION, "--if-revision", "3", "--answer", "true"]
DIRECT_BAD = [
    ["workflow", "continue"],
    ["workflow", "continue", *DIRECT_BASE],
    ["workflow", "continue", *DIRECT_BASE, "--question-id", QUESTION, "--if-revision", "3", *GRANT_TAIL],
    ["workflow", "continue", *DIRECT_BASE, "--if-revision", "3", "--answer", "true", *GRANT_TAIL],
    ["workflow", "continue", *DIRECT_BASE, *DIRECT_OPTS, "--answer", "false", *GRANT_TAIL],
    ["workflow", "continue", *DIRECT_BASE, *DIRECT_OPTS, "--question-id", QUESTION, *GRANT_TAIL],
    ["workflow", "continue", *DIRECT_BASE, *DIRECT_OPTS, "--if-revision", "4", *GRANT_TAIL],
    ["workflow", "continue", *DIRECT_BASE, "--question-id", "zz" * 112, "--if-revision", "3", "--answer", "true", *GRANT_TAIL],
    ["workflow", "continue", *DIRECT_BASE, "--question-id", QUESTION, "--if-revision", "3", "--answer", "maybe", *GRANT_TAIL],
    ["workflow", "continue", *DIRECT_BASE, "--question-id", QUESTION, "--if-revision", "3", "--answer"],
    ["workflow", "continue", *DIRECT_BASE, *DIRECT_OPTS, *(["--x"] * 70)],
]
for args in DIRECT_BAD:
    proc = run(args)
    label = " ".join(args[:5]) + " ..."
    check(proc.returncode == 2 and proc.stdout == b"", f"{label}: expected usage exit 2, got {proc.returncode}")
    check(tree(SCRATCH) == snapshot and not os.path.exists(STORE) and not os.path.exists(SENTINEL),
          f"{label}: rejection touched a store, the scratch tree or launched")


def run_eof(args):
    """Run with stdin at immediate EOF so a token read fails at once."""
    return subprocess.run([EXE, *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          env=ENV, cwd=CWD, timeout=20)


# Valid tails pass the real parser, then refuse after parsing (empty token or missing store): never usage,
# never an endpoint line, never a launch.
VALID_TAILS = [
    ["workflow", "serve", "--session-diff", "1", "1", "--store", STORE, "--once"],
    ["workflow", "serve", "--runtime", "7", "--store", STORE, "--once", "--events"],
    ["workflow", "serve", "--runtime", "7", "--store", STORE, "--once", "--models"],
    ["workflow", "serve", "--control", "7", "--store", STORE, "--once", "--allow", "cancel", "--if-revision", "1"],
    ["workflow", "serve", "--control", "7", "--store", STORE, "--once", "--allow", "resume", "--if-revision", "4096"],
    ["workflow", "serve", "--control", "7", "--store", STORE, "--once", "--allow", "resume", "--if-revision", "3", *GRANT_TAIL],
    ["workflow", "serve", "--control", "7", "--store", STORE, "--once", "--allow", "continue", "--if-revision", "3",
     "--question-id", QUESTION, *GRANT_TAIL],
    *[["workflow", "serve", *tail] for tail in (
        session_tail("stopSession"),
        session_tail("resumeSession"),
        [*session_tail("resumeSession"), *GRANT_TAIL],
        session_tail("continueSession"),
        [*session_tail("continueSession"), *GRANT_TAIL],
        [*session_tail("continueSession"), "--question-id", QUESTION, *GRANT_TAIL],
    )],
    ["workflow", "continue", *DIRECT_BASE, "--answer", "false", "--if-revision", "3", "--question-id", QUESTION, *GRANT_TAIL],
    ["workflow", "continue", *DIRECT_BASE, *DIRECT_OPTS, *GRANT_TAIL],
]
for args in VALID_TAILS:
    proc = run_eof(args)
    label = " ".join(args[:4]) + " ..."
    check(proc.returncode not in (0, 2) and proc.returncode > 0, f"{label}: expected post-parse refusal, got {proc.returncode}")
    check(b"usage:" not in proc.stderr and b"http://127.0.0.1" not in proc.stdout, f"{label}: usage or endpoint line")
    check(tree(SCRATCH) == snapshot and not os.path.exists(STORE) and not os.path.exists(SENTINEL),
          f"{label}: refusal created a store, changed the scratch tree or launched")
    check(CANARY.encode() not in proc.stdout + proc.stderr, f"{label}: echoed a secret")

# 7. Knowledge help is pure and exact; every ID in the index is a real verb.

snapshot = tree(SCRATCH)
khelp = run(["knowledge", "--help"])
check(khelp.returncode == 0 and khelp.stderr == b"" and khelp.stdout.startswith(b"noko knowledge:"),
      f"knowledge --help: exit {khelp.returncode}")
check(run(["knowledge", "-h"]).stdout == khelp.stdout, "knowledge -h equals --help")
check(khelp.stdout != EXPECTED, "knowledge help is not the root index")
for ident in KNOWLEDGE_IDS:
    verb = ident.split(".", 2)[2]
    check(f"noko knowledge {verb} ".encode() in khelp.stdout, f"knowledge help lacks {verb}")
for args in (["knowledge"], ["knowledge", "--help", "extra"], ["knowledge", "-h", "-h"], ["knowledge", "list", "--help"],
             ["knowledge", "bogus"], ["knowledge", "--help", "--help"]):
    proc = run(args)
    check(proc.returncode == 2 and proc.stdout == b"", f"{args}: usage exit {proc.returncode}")
    check(proc.stdout != EXPECTED and proc.stdout != khelp.stdout, f"{args}: rendered help or index")
check(tree(SCRATCH) == snapshot, "knowledge help or rejection changed the scratch tree")
check(not os.path.exists(SENTINEL), "knowledge help launched a program")

# 9. Managed grants: every registry entry has offline verb help that states the
#    registry syntax, and near forms are usage errors before stdin or any file.

snapshot = tree(SCRATCH)
MANAGED_ROWS = [r for r in ROWS if r[0] == MANAGED_GROUP]
check([r[1] for r in MANAGED_ROWS] == SERVICE_PREFIX_IDS[108:113] + ["noko.service.key.list"] + CLIENT_TAIL_IDS,
      "six original managed rows followed by the seven client rows")
for row in MANAGED_ROWS:
    words = row[3].split()[1:]
    stop = next(i for i, word in enumerate(words) if word.startswith("--keys") or word in ("N", "--profile-dir"))
    proc = run([*words[:stop], "--help"])
    check(proc.returncode == 0 and proc.stderr == b"", f"{row[1]} help: exit {proc.returncode}")
    check(proc.stdout.startswith(f"usage: {row[3]}\n".encode()), f"{row[1]} help differs from the registry syntax")
for args in (["service", "key", "--help"], ["workflow", "serve", "--managed", "--help"], ["serve", "client", "--help"]):
    proc = run(args)
    check(proc.returncode == 0 and proc.stderr == b"" and proc.stdout.startswith(b"usage: noko "), f"{args}: help")
ABSENT = os.path.join(SCRATCH, "absent-keys")
ABSENT_OUT = os.path.join(SCRATCH, "absent-out")
IDENT = "0123456789abcdef0123456789abcdef"
LAUNCH = ["--keys", ABSENT, "--instance", IDENT, "--generation", "1", "--scope", "catalog.read"]
ISSUE = ["service", "key", "issue", *LAUNCH, "--ttl", "60", "--out", ABSENT_OUT]
SERVE = ["workflow", "serve", "--managed", "catalog", *LAUNCH]
RUNTIME = ["workflow", "serve", "--managed", "runtime", "1", "--store", WORK, *LAUNCH[:-1], "session.status"]
MANAGED_REFUSED = [
    ["service", "key"], ["service", "key", "bogus"], ["service", "key", "--help", "x"],
    ISSUE[:-1], ISSUE + ["x"], ISSUE[:3] + ISSUE[5:7] + ISSUE[3:5] + ISSUE[7:],
    [*ISSUE[:10], "catalog.source", *ISSUE[11:]],
    [*ISSUE[:10], "catalog.read", "--scope", "catalog.read", *ISSUE[11:]],
    [*ISSUE[:10], "catalog.read", "--scope", "session.status", *ISSUE[11:]],
    [*ISSUE[:12], "0", *ISSUE[13:]], [*ISSUE[:12], "86401", *ISSUE[13:]],
    [*ISSUE[:8], "01", *ISSUE[9:]], [*ISSUE[:6], IDENT.upper(), *ISSUE[7:]],
    ["service", "key", "revoke", "--keys", ABSENT, "--id", IDENT[:-1]],
    ["service", "key", "inspect", "--id", IDENT, "--keys", ABSENT],
    ["service", "key", "list"], ["service", "key", "list", "--keys"],
    ["service", "key", "list", ABSENT, "--keys"],
    ["service", "key", "list", "--keys", "relative"],
    ["service", "key", "list", "--keys", ABSENT, "--keys", ABSENT],
    ["service", "key", "list", "--keys", ABSENT, "--help"],
    SERVE + ["--once"], SERVE + ["--read"], SERVE + ["--catalog"], SERVE[:-2],
    ["workflow", "serve", "--catalog", "--managed", "catalog", *LAUNCH],
    ["workflow", "serve", "--managed", "session-diff", *LAUNCH],
    ["workflow", "serve", "--managed", "catalog", *LAUNCH[:-1], "session.status"],
    RUNTIME[:-1] + ["catalog.read"], RUNTIME + ["--once"],
    # Mixed selectors, in either order, never reach a managed or generation host.
    ["workflow", "serve", "--generation", "1", "--managed", "catalog", *LAUNCH],
    ["workflow", "serve", "--generation", "1", "--runtime", "1", "--store", WORK, "--managed", "catalog"],
    ["workflow", "serve", "--managed", "--generation", "1", "--runtime", "1", "--store", WORK],
    ["workflow", "serve", "--runtime", "1", "--store", WORK, "--once", "--managed", "runtime"],
    ["workflow", "serve", "--session-diff", "1", "2", "--store", WORK, "--once", "--managed"],
    ["workflow", "serve", "--control", "1", "--managed", "catalog", *LAUNCH],
]
CLIENT = ["serve", "client"]
PRIVATE = ["--profile-dir", ABSENT]
DIRECT = ["--endpoint", "http://127.0.0.1:12345/graphql", "--instance", IDENT,
          "--generation", "1", "--ref", IDENT, "--run-id", "7"]
MANAGED_REFUSED += [
    CLIENT, [*CLIENT, "--help", "extra"], [*CLIENT, "unknown"], [*CLIENT, "list", *PRIVATE, "--help"],
    [*CLIENT, "enroll", *PRIVATE, *DIRECT], [*CLIENT, "save", *PRIVATE, "*", *DIRECT],
    [*CLIENT, "use", *PRIVATE, "--", "demo"], [*CLIENT, "show", *PRIVATE, "--selected"],
    [*CLIENT, "remove", *PRIVATE, "demo", "extra"], [*CLIENT, "status", *PRIVATE, *DIRECT, "--selected"],
    [*CLIENT, "status", *PRIVATE, "--remote", "demo", "--remote", "other"],
    [*CLIENT, "status", *PRIVATE, "--remote=demo"], [*CLIENT, "status", *PRIVATE, "--all-remotes"],
]

for args in MANAGED_REFUSED:
    proc = run(args)
    check(proc.returncode == 2 and proc.stdout == b"", f"{args}: expected usage exit 2, got {proc.returncode}")
    check(CANARY.encode() not in proc.stderr, f"{args}: canary in stderr")
check(tree(SCRATCH) == snapshot, "managed help or rejection changed the scratch tree")
check(not os.path.exists(ABSENT) and not os.path.exists(ABSENT_OUT), "managed parsing created a path")
check(not os.path.exists(SENTINEL), "managed parsing launched a program")

# 10. Delegation: help is offline, offers every action the registry syntax names,
#     and near forms are usage errors before stdin or any file.

snapshot = tree(SCRATCH)
DELEGATION_ROWS = [r for r in ROWS if r[0] == DELEGATION_GROUP]
check(len(DELEGATION_ROWS) == 2, "two delegation rows")
for row in DELEGATION_ROWS:
    group = row[3].split()[1]
    actions = row[3].split("(", 1)[1].split(")", 1)[0].split(" | ")
    proc = run([group, "--help"])
    check(proc.returncode == 0 and proc.stderr == b"", f"{row[1]} help: exit {proc.returncode}")
    check(proc.stdout.startswith(
        f"noko {group}: local specialist delegation over one private board and one private topic policy\n".encode()),
        f"{row[1]} help heading")
    for action in actions:
        check(f"\n  noko {group} {action} --store DIR --topics DIR ".encode() in proc.stdout,
              f"{row[1]} help lacks {action}")
    check(run([group, "-h"]).stdout == proc.stdout, f"{row[1]} -h differs from --help")
    check(proc.stdout != EXPECTED, f"{row[1]} help rendered the root index")
    check(CANARY.encode() not in proc.stdout, f"{row[1]} help echoed a secret")
for args in (["specialist"], ["drone"], ["specialist", "bogus"], ["drone", "delegate"], ["specialist", "list"],
             ["specialist", "--help", "x"], ["drone", "list", "--store", CANARY]):
    proc = run(args)
    check(proc.returncode == 2 and proc.stdout == b"", f"{args}: expected usage exit 2, got {proc.returncode}")
    check(CANARY.encode() not in proc.stderr, f"{args}: canary in stderr")
check(tree(SCRATCH) == snapshot, "delegation help or rejection changed the scratch tree")
check(not os.path.exists(SENTINEL), "delegation parsing launched a program")

# 11. Worker placement: help describes the local and lease forms, and every refusal
#     here happens before any root is opened, so nothing is created or launched.

WORKER_USAGE = (b"Usage: noko worker <command>\n"
                b"  classify --root DIR --allow-native   classify 1 to 16 document headers from a JSON array on stdin\n"
                b"  resume   --root DIR --allow-native   recover an interrupted batch and finish it\n"
                b"  cancel   --root DIR                  record a durable cancellation request\n"
                b"  inspect  --root DIR                  read a consistent snapshot, never writes\n"
                b"  resume   --root DIR --controller      run a private controller on an inherited IPv4 loopback listener (fd 4)\n"
                b"  resume   --root DIR --peer ID --allow-native\n"
                b"                                       run one enrolled native peer in a separate private root\n"
                b"  classify --root DIR --remote-only ID --isolation native --allow-native\n"
                b"                                       assign one header to the selected peer under a five-second lease\n"
                b"  resume   --root DIR --remote-only ID --isolation native --allow-native\n"
                b"                                       retry stored work after verified stop of the previous attempt\n"
                b"  cancel   --root DIR --remote-only ID  record a cancellation veto for selected work\n"
                b"  cancel   --root DIR --stop-peer ID   withdraw the peer and request verified shutdown\n"
                b"  inspect  --root DIR --peer ID        read the selected peer and lease from the controller store\n"
                b"  Lease forms take a role-specific bootstrap on fd 3. Inspection uses a read grant.\n"
                b"  Submission, retry, cancel and shutdown use a separate operate grant.\n"
                b"  Two enrolled peers on one host and boot, one job per root, up to two attempts.\n")
snapshot = tree(SCRATCH)
for alias in ("--help", "-h"):
    proc = run(["worker", alias])  # stdin stays open and unwritten
    check(proc.returncode == 0 and proc.stderr == b"" and proc.stdout == WORKER_USAGE, f"worker {alias}: exact help")
    check(b"__child" not in proc.stdout, f"worker {alias}: lists the private child")
for row in [r for r in ROWS if r[0] == WORKER_GROUP]:
    form = row[3].removeprefix("noko worker ")
    verb, options = form.split(" ", 1)
    check(f"\n  {verb:<8} {options} ".encode() in WORKER_USAGE, f"worker help lacks {row[1]}")


def rejected(op, reason):
    return f'{{"v":1,"op":"{op}","outcome":"rejected","reason":"{reason}"}}\n'.encode()


ABSENT_ROOT = os.path.join(SCRATCH, "absent worker root")
ROOT_ARGS = ["--root", ABSENT_ROOT]
WORKER_REFUSED = [
    ([], "worker", "usage"),
    (["frobnicate", *ROOT_ARGS], "worker", "usage"),
    (["CLASSIFY", *ROOT_ARGS], "worker", "usage"),
    (["--help", CANARY], "worker", "usage"),
    (["-h", "-h"], "worker", "usage"),
    (["classify", *ROOT_ARGS], "classify", "missing-native-authorization"),
    (["resume", *ROOT_ARGS], "resume", "missing-native-authorization"),
    # Argument parsing is checked before consent.
    (["classify"], "classify", "usage"),
    (["resume"], "resume", "usage"),
    (["classify", *ROOT_ARGS, *ROOT_ARGS], "classify", "usage"),
    (["resume", *ROOT_ARGS, "--allow-native", "--allow-native"], "resume", "usage"),
    (["classify", *ROOT_ARGS, "--allow-native", "--fast"], "classify", "usage"),
    (["resume", *ROOT_ARGS, CANARY], "resume", "usage"),
    (["cancel"], "cancel", "usage"),
    (["inspect"], "inspect", "usage"),
    (["cancel", *ROOT_ARGS, *ROOT_ARGS], "cancel", "usage"),
    (["inspect", *ROOT_ARGS, CANARY], "inspect", "usage"),
]
for verb in ("cancel", "inspect"):
    for flags in (["--allow-native"], ["--authorize-launch"], ["--claude", FAKE]):
        WORKER_REFUSED.append(([verb, *ROOT_ARGS, *flags], verb, "usage"))
for args, op, reason in WORKER_REFUSED:
    proc = run(["worker", *args])
    label = f"worker {op} {args[1:]}"
    check(proc.returncode == 2 and proc.stdout == rejected(op, reason) and proc.stderr == b"",
          f"{label}: expected {reason}, got {proc.returncode} {proc.stdout[:120]!r}")
    check(CANARY.encode() not in proc.stdout + proc.stderr, f"{label}: echoed a secret")
    check(tree(SCRATCH) == snapshot and not os.path.exists(ABSENT_ROOT) and not os.path.exists(SENTINEL),
          f"{label}: refusal changed the scratch tree or launched")
# A bare child invocation has no controller and is refused.
child = run_eof(["worker", "__child"])
check(child.returncode == 2 and child.stdout == b"", f"bare worker child: exit {child.returncode}")
check(tree(SCRATCH) == snapshot and not os.path.exists(SENTINEL), "bare worker child changed the scratch tree or launched")
check(os.listdir(HOME) == [] and os.listdir(CWD) == [], "worker checks wrote HOME or the working directory")


# --------------------------------------------------------------------------
# 12. Storage discovery: the index and `noko storage` help agree on every argv, and
#    refusals dispatch nothing. No valid operation runs here: the verbs need two
#    inherited descriptors and a sibling worker, which belong to the storage checks.

USAGE_LINE = b"noko: error: invalid storage arguments, see noko storage --help\n"
ST_ROOT_HELP = ("Usage: noko storage <command> [options]\n"
                "One local object operation per process on a private directory, through Soko.\n"
                "For a bucket on an S3 service see noko storage s3 --help. The caller must hand over two open descriptors.\n"
                "Commands\n"
                + "".join(f"  {v:<9}{ST_SYNTAX[v]}\n" for v in STORAGE_VERBS)
                + "Use --help after a command for its notes.\n").encode()
ST_COMMON_TAIL = (b"Exit 0 is success, 1 is any failure and 2 is a usage error. Failures print one stable slug.\n")
snapshot = tree(SCRATCH)
sroot = run(["storage", "--help"])
check(sroot.returncode == 0 and sroot.stderr == b"" and sroot.stdout == ST_ROOT_HELP, "storage --help bytes")
check(run(["storage", "-h"]).stdout == sroot.stdout, "storage -h equals --help")
check(sroot.stdout != EXPECTED and b"noko.storage" not in sroot.stdout, "storage help is not the root index")
for verb in STORAGE_VERBS:
    # The index syntax of each verb is the exact first line of that verb's own help.
    row = next(r for r in ROWS if r[1] == f"noko.storage.{verb}")
    vhelp = run(["storage", verb, "--help"])
    check(vhelp.returncode == 0 and vhelp.stderr == b"", f"storage {verb} --help: exit {vhelp.returncode}")
    check(vhelp.stdout.startswith(f"Usage: {row[3]}\n".encode()), f"storage {verb} help does not start with the index syntax")
    check(vhelp.stdout.endswith(ST_COMMON_TAIL), f"storage {verb} help lacks the exit-code note")
    check(run(["storage", verb, "-h"]).stdout == vhelp.stdout, f"storage {verb} -h equals --help")
    check(vhelp.stdout != sroot.stdout, f"storage {verb} help is the root help")
    check(row[3].encode() in sroot.stdout, f"index syntax of {verb} absent from storage --help")
    # Every example of the index parses under the same flags: option names only come from the syntax.
    syntax_flags = set(re.findall(r"--[a-z-]+", row[3]))
    for example in row[4]:
        check(set(re.findall(r"--[a-z-]+", example)) <= syntax_flags, f"{verb} example uses a flag its syntax lacks")
        check(example.startswith(f"noko storage {verb} --dir-fd "), f"{verb} example does not start with the verb and descriptors")
OVERRIDES = [["--endpoint", "http://127.0.0.1:1"], ["--access-key", "k"], ["--secret-key", "k"], ["--credential-fd", "5"],
             ["--region", "r"], ["--proxy", "http://127.0.0.1:1"], ["--s3", "1"], ["--url", "x"], ["--store", "x"]]
ST_COMMON = ["--dir-fd", "3", "--grant-fd", "4", "--attempt", "1", "--owner", "7", "--generation", "1", "--bucket", "demo"]
ST_REFUSED = [
    ["storage"], ["storage", "bogus"], ["storage", "PUT"], ["storage", "put "],
    ["storage", "--help", "extra"], ["storage", "-h", "-h"], ["storage", "put", "--help", "x"], ["storage", "get", "-h", "--key", "k"],
    ["storage", "put"], ["storage", "get", *ST_COMMON], ["storage", "put", *ST_COMMON[:-2], "--key", "a/x"],
    ["storage", "get", *ST_COMMON, "--key", "a/x", "--key", "a/y"],
    ["storage", "get", *ST_COMMON, "--key", "a/x", "--limit", "5"],
    ["storage", "get", *ST_COMMON, "--key", "a/x", "--prefix", "a/"],
    ["storage", "head", *ST_COMMON, "--key", "a/x", "--cursor", "c"],
    ["storage", "delete", *ST_COMMON, "--key"],
    ["storage", "list", *ST_COMMON, "--key", "a/x"], ["storage", "list", *ST_COMMON],
    ["storage", "list", *ST_COMMON, "--prefix", "a/", "--limit", "0"],
    ["storage", "list", *ST_COMMON, "--prefix", "a/", "--limit", "101"],
    ["storage", "list", *ST_COMMON, "--prefix", "a/", "--limit", "010"],
    ["storage", "list", *ST_COMMON, "--prefix", "a/", "--limit", "-1"],
    ["storage", "get", "--dir-fd", "2", *ST_COMMON[2:], "--key", "a/x"],
    ["storage", "get", "--dir-fd", "256", *ST_COMMON[2:], "--key", "a/x"],
    ["storage", "get", "--dir-fd", "03", *ST_COMMON[2:], "--key", "a/x"],
    ["storage", "get", "--dir-fd", "3", "--grant-fd", "3", *ST_COMMON[4:], "--key", "a/x"],
    ["storage", "get", *ST_COMMON[:-1], "", "--key", "a/x"],
    ["storage", "get", *ST_COMMON, "--key", ""],
    ["storage", "get", *ST_COMMON, "--key", "a b"],
    ["storage", "get", *ST_COMMON, "--key", "a/é"],
    ["storage", "get", *ST_COMMON, "--key", "k" * 1025],
    ["storage", "get", *ST_COMMON, "--attempt", "2", "--key", "a/x"],
    ["storage", "get", *ST_COMMON[:2], "--grant-fd", "4", "--attempt", "-1", *ST_COMMON[6:], "--key", "a/x"],
]
for verb in ("get", "put", "head", "delete"):
    for flag in OVERRIDES:
        ST_REFUSED.append(["storage", verb, *ST_COMMON, "--key", "a/x", *flag])
for flag in OVERRIDES:
    ST_REFUSED.append(["storage", "list", *ST_COMMON, "--prefix", "a/", *flag])
for args in ST_REFUSED:
    check(args[0] == "storage", f"{args[:2]}: refusal list holds only the exact command")
    proc = run(args)
    check(proc.returncode == 2 and proc.stdout == b"" and proc.stderr == USAGE_LINE, f"{args[:4]}: storage refusal exit {proc.returncode}")
    check(tree(SCRATCH) == snapshot, f"{args[:4]}: storage refusal changed the scratch tree")
    check(not os.path.exists(SENTINEL), f"{args[:4]}: storage refusal launched a program")
    check(proc.stdout != EXPECTED and proc.stdout != sroot.stdout, f"{args[:4]}: refusal rendered help")
    check(CANARY.encode() not in proc.stdout + proc.stderr, f"{args[:4]}: refusal echoed a secret")
for args in (["Storage", "get"], [" storage", "get"]):
    proc = run(args)
    check(proc.returncode == 2 and proc.stdout == b"", f"{args}: near spelling exit {proc.returncode}")
    check(b"invalid storage arguments" not in proc.stderr, f"{args}: near spelling reached the storage parser")
# `noko storage s3` is a command of its own (docs/migration/noko-s3-live.md, "Command
# line"): no arguments, --help and -h print the usage, exit 0 and touch nothing.
# The rows are copied by hand from that section, indented by two more spaces.
S3_COMMANDS = (
    b"  noko storage s3 login    --account NAME --endpoint URL --region REGION --bucket BUCKET\n"
    b"                           [--prefix PREFIX/] [--allow read,write,delete] [--max-bytes N] [--replace] < KEY.json\n"
    b"  noko storage s3 accounts\n"
    b"  noko storage s3 logout   --account NAME\n"
    b"  noko storage s3 check    --account NAME\n"
    b"  noko storage s3 put      --account NAME --key KEY [--if-match ETAG] [--if-none-match ETAG] < BODY\n"
    b"  noko storage s3 get      --account NAME --key KEY [--range FIRST-LAST] [--if-match ETAG] [--if-none-match ETAG]\n"
    b"  noko storage s3 head     --account NAME --key KEY\n"
    b"  noko storage s3 list     --account NAME [--prefix PREFIX] [--delimiter TEXT] [--limit N] [--cursor CURSOR]\n"
    b"  noko storage s3 delete   --account NAME --key KEY\n")
# Exit code names of the design's exit table; INPUT is the later Input_Failed status.
S3_CODES = ("NOT_FOUND", "NO_BUCKET", "PRECONDITION", "NOT_MODIFIED", "RANGE", "LIMIT", "REJECTED", "BAD_RESPONSE",
            "INPUT", "STORE", "OUTPUT", "USAGE", "CONFIG", "ACCESS", "TEMPORARY", "UNKNOWN_RESULT", "CANCELLED")
s3_help = run(["storage", "s3"])
for args in (["storage", "s3"], ["storage", "s3", "--help"], ["storage", "s3", "-h"]):
    proc = run(args)
    check(proc.returncode == 0 and proc.stderr == b"", f"{args}: s3 help exit {proc.returncode}")
    check(proc.stdout == s3_help.stdout, f"{args}: the three s3 help forms print the same bytes")
    check(proc.stdout.startswith(b"usage:\n" + S3_COMMANDS), f"{args}: the command rows of noko-s3-live.md")
    check(b"chmod 600" in proc.stdout, f"{args}: the key file needs chmod 600")
    missing = [name for name in S3_CODES if not re.search(rb"\b" + name.encode() + rb"\b", proc.stdout)]
    check(not missing, f"{args}: exit code names absent: {missing}")
    check(tree(SCRATCH) == snapshot, f"{args}: s3 help changed the scratch tree")
    check(not os.path.exists(SENTINEL), f"{args}: s3 help launched a program")
    check(CANARY.encode() not in proc.stdout + proc.stderr, f"{args}: s3 help echoed a secret")
    check(proc.stdout != EXPECTED and proc.stdout != sroot.stdout, f"{args}: s3 help is the root or storage help")
S3_USAGE_ERROR = b'{"error":{"code":"USAGE","message":"Bad arguments. Run: noko storage s3 --help"}}\n'
for args in (["storage", "s3", "copy"], ["storage", "s3", "--help", "extra"]):
    proc = run(args)
    check(proc.returncode == 2 and proc.stdout == b"" and proc.stderr == S3_USAGE_ERROR,
          f"{args}: s3 usage refusal exit {proc.returncode} {proc.stderr!r}")
    check(tree(SCRATCH) == snapshot, f"{args}: s3 refusal changed the scratch tree")
    check(not os.path.exists(SENTINEL), f"{args}: s3 refusal launched a program")
check(tree(SCRATCH) == snapshot, "storage help or refusal changed the scratch tree")
check(os.listdir(HOME) == [] and os.listdir(CWD) == [], "storage help or refusal wrote HOME or the working directory")
check(not os.path.exists(STORE), "storage help or refusal created a store")

# --------------------------------------------------------------------------
# 13. The HTTP route of noko ai run is listed in the index exactly once, with its five
#     providers, and every flag of its index usage line is in the narrow help.

HTTP_ROW = next(r for r in ROWS if r[1] == "noko.ai.run")
HTTP_ALT = HTTP_ROW[3].split(" | ")[-1]
check(len(HTTP_ROW[3].split(" | ")) == 3 and HTTP_ALT.startswith("noko ai run --authorize-launch --http PROVIDER "),
      "ai run index syntax lists the claude, protocol and HTTP forms in that order")
for flag in re.findall(r"--[a-z-]+", HTTP_ALT):
    check(flag.encode() in narrow.stdout, f"index HTTP flag {flag} absent from noko ai run --help")
check(b"cursor-api, openai, anthropic, gemini or openrouter" in narrow.stdout, "ai run --help lacks the five HTTP providers")
check(EXPECTED.count(HTTP_ALT.encode()) == 1, "index must carry the HTTP usage once")
for provider in ("cursor-api", "openai", "anthropic", "gemini", "openrouter"):
    check(HTTP_ROW[6].count(provider) == 1, f"index auth line does not list provider {provider} once")
check(b"(a public base sends over the internet)" in EXPECTED, "index must say public HTTP sends use the internet")

# --------------------------------------------------------------------------
# 14. Event and hook help render the same blocks as the index. The events family
#     lists reconcile before occurrence.

snapshot = tree(SCRATCH)


def row_of(ident):
    return next(r for r in ROWS if r[1] == ident)


EVENT_HELP_ORDER = ["init", "receive", "replay", "deliver", "ack", "reconcile", "occurrence"]
EVENTS_HELP = ("Usage: noko events <command>\nAn offline local event ledger in one explicit private store.\n"
               + "".join(block(row_of(f"noko.events.{leaf}")) for leaf in EVENT_HELP_ORDER)).encode()
HOOK_BLOCK = block(row_of("noko.hook.intake")).encode()
HOOK_HELP = (b"Usage: noko hook intake --once [options]\nOne verified local hook request on 127.0.0.1, then exit.\n"
             + HOOK_BLOCK)
HELP_CASES = []
for alias in ("--help", "-h"):
    HELP_CASES.append((["events", alias], EVENTS_HELP))
    HELP_CASES.append((["hook", alias], HOOK_HELP))
    HELP_CASES.append((["hook", "intake", alias], HOOK_BLOCK))
    for leaf in EVENT_HELP_ORDER[:-1]:
        HELP_CASES.append((["events", leaf, alias], block(row_of(f"noko.events.{leaf}")).encode()))
for args, want in HELP_CASES:
    proc = run(args)  # stdin stays open and unwritten
    check(proc.returncode == 0 and proc.stderr == b"" and proc.stdout == want,
          f"{args}: exact help, " + first_difference(proc.stdout, want))

#     `hook` has two owners. Only `intake` and a lone help alias reach local intake.
#     Every other tail keeps the agent hook receipt diagnostics and previews.

HOOK_MISSING = b"hook error: expected hook vendor claude, codex, cursor or gemini\n"
HOOK_UNKNOWN = b"hook error: unknown hook vendor\n"
HOOK_INVALID = b"hook error: invalid hook arguments\n"
HOOK_USAGE = b"noko: error: usage\n" + HOOK_BLOCK
HOOK_REFUSED = [(tail, HOOK_MISSING) for tail in ([], ["--dry-run"], ["-x"], ["--help", "extra"], ["-h", "intake"])]
HOOK_REFUSED += [(tail, HOOK_UNKNOWN) for tail in (["bogus"], ["Intake"], ["intake-x"], ["help"], [""])]
HOOK_REFUSED += [(tail, HOOK_INVALID) for tail in (["codex", "--other"], ["codex", "--dry-run", "intake"])]
HOOK_REFUSED += [(tail, HOOK_USAGE) for tail in (["intake"], ["intake", "--once"], ["intake", "bogus"],
                                                 ["intake", "--help", "extra"])]
for tail, want in HOOK_REFUSED:
    proc = run(["hook", *tail])
    check(proc.returncode == 2 and proc.stdout == b"" and proc.stderr == want,
          f"hook {tail}: exit {proc.returncode}, " + first_difference(proc.stderr, want))
# Without workflow context a preview is skipped and records nothing.
for vendor in ("claude", "codex", "cursor", "gemini"):
    proc = run(["hook", vendor, "--dry-run"])
    want = f'{{"command":"{vendor}","records":[],"scope":"hook","status":"skipped","target":"dry-run"}}\n'.encode()
    check(proc.returncode == 0 and proc.stderr == b"" and proc.stdout == want,
          f"hook {vendor} preview: exit {proc.returncode}, " + first_difference(proc.stdout, want))
check(tree(SCRATCH) == snapshot and not os.path.exists(SENTINEL), "hook routing had an effect")

# --------------------------------------------------------------------------
# 15. Routine registry and its GraphQL host: exact offline help.

ROUTINE_HELP = b"""usage: noko routine create --routine-store ROOT --name NAME --task TEXT --workflow ID --catalog-token SNAPSHOT --request-id R (--every Nm | --schedule "*/N * * * *") [--criteria TEXT] [--policy P] [--queue-cap N] [--concurrency-cap N]
       noko routine inspect ID --routine-store ROOT [--active A --queued Q]
       noko routine list --routine-store ROOT [--status active|disabled|completed] [--workflow ID] [--limit N]
       noko routine disable ID --routine-store ROOT --request-id R --expected-revision N
       noko routine set-status ID active|disabled --routine-store ROOT --request-id R --expected-revision N
       noko routine set-overlap-policy ID --routine-store ROOT --request-id R --expected-revision N (--policy P [--queue-cap N | --concurrency-cap N] | --clear)
       noko routine complete ID --routine-store ROOT --request-id R --expected-revision N [--note TEXT]
       noko routine delete ID --routine-store ROOT --request-id R --expected-revision N
       noko routine serve --routine-store ROOT --once --read
       noko routine serve --routine-store ROOT --once --mutate ACTION GRANTS
A local registry. Active routines fire while noko events serve runs with
--routine-store ROOT. No other command starts them. ROOT is an absolute private
(0700) directory. R is 32 lowercase hex and repeats an exact retry. N is a
divisor of 60. P is skip, cancelRunning, queue or concurrent. SNAPSHOT is the
AUTHORITY/ID/N token of the live catalog definition of ID. Completion is
terminal. See noko routine serve --help for the loopback form.
"""
ROUTINE_SERVE_HELP = b"""usage: noko routine serve --routine-store ROOT --once --read [--target ID]
       noko routine serve --routine-store ROOT --once --mutate create --workflow ID --catalog-token SNAPSHOT --request-id R
       noko routine serve --routine-store ROOT --once --mutate disable|set-status|set-overlap-policy|complete|delete --target ID --request-id R --expected-revision N
Serve exactly one request on 127.0.0.1 over GraphQL. stdin carries either 64
lowercase hex characters and one LF (the local owner, Operate scope) or the
launcher record "noko-routine-credential-v1", the 64 hex token, the owner ID
and read, operate or admin, one per line, then EOF. The request sends the token
as "Authorization: Bearer <secret>". stdout receives the URL. The server stops
after 60 seconds (hard alarm at 61) and the response is at most 64 KiB.
Query:    routine(routineId, active, queued)  routines(filter)
Mutation: createRoutine setRoutineStatus setRoutineOverlapPolicy
          completeRoutine deleteRoutine (each takes input)
--read mounts only the two queries. --mutate mounts only the one mutation.
"""
for args, want in ((["routine", "--help"], ROUTINE_HELP), (["routine", "serve", "--help"], ROUTINE_SERVE_HELP)):
    proc = run(args)
    check(proc.returncode == 0 and proc.stderr == b"" and proc.stdout == want,
          f"{args}: exact help, " + first_difference(proc.stdout, want))
for row in [r for r in ROWS if r[0] == ROUTINE_GROUP]:
    verb = row[1].rsplit(".", 1)[1]
    check(f"noko routine {verb} ".encode() in ROUTINE_HELP, f"routine help lacks {verb}")
check(tree(SCRATCH) == snapshot and not os.path.exists(SENTINEL), "event, hook or routine help had an effect")

# --------------------------------------------------------------------------
# 16. Search index: the offline route the four rows name prints exact help, and
#     usage refusals happen before any index or store path is opened or created.

INDEX_USAGE = (b"usage: noko search-index (rebuild|sync|status) --index DIR [--board DIR --board-topic SLUG] "
               b"[--knowledge DIR (--note-scope LIB BOOK TOPIC | --note-scope-none LIB BOOK)] [--output text|json]\n"
               b"       noko search-index query --index DIR [the noko search options] [--] QUERY...\n")
INDEX_HELP = (b"noko search-index: explicit local persistent index of the committed Noko stores you name\n\n"
              + INDEX_USAGE +
              b"\nPlain noko search never reads or writes an index. rebuild writes a new generation from the complete committed stores.\n"
              b"sync applies the exact difference to the published generation and refuses a regression, a changed image or another binding.\n"
              b"status reports the generation, the applied and current versions and freshness, never document data. query ranks like noko search\n"
              b"but needs a fresh matching generation, never syncs and never falls back to disposable search. --index names a private (0700)\n"
              b"directory that is never one of the store directories. Writes happen only for rebuild and sync, inside that directory.\n"
              b"Exit 0 success, 1 operational failure with no partial output, 2 usage.\n"
              b"Example: noko search-index rebuild --index ./index --board ./board --board-topic ops\n")
ABSENT_INDEX = os.path.join(SCRATCH, "absent search index")
ABSENT_BOARD = os.path.join(SCRATCH, "absent search board")
snapshot = tree(SCRATCH)
for alias in ("--help", "-h"):
    proc = run(["search-index", alias])
    check(proc.returncode == 0 and proc.stderr == b"" and proc.stdout == INDEX_HELP, f"search-index {alias}: exact help")
for row in [r for r in ROWS if r[0] == SEARCH_INDEX_GROUP]:
    check(row[7] == INDEX_OFFLINE, f"{row[1]}: offline help route")
BOUND = ["--index", ABSENT_INDEX, "--board", ABSENT_BOARD, "--board-topic", "ops"]
INDEX_REFUSED = [
    [], ["bogus", *BOUND], ["REBUILD", *BOUND], ["--help", CANARY], ["-h", "-h"],
    ["rebuild"], ["sync", "--board", ABSENT_BOARD, "--board-topic", "ops"], ["status", "--index", ABSENT_INDEX],
    ["query", "--board", ABSENT_BOARD, "--board-topic", "ops", CANARY], ["query", *BOUND],
    ["rebuild", *BOUND, CANARY], ["sync", *BOUND, "--limit", "5"], ["status", *BOUND, "--mode", "word"],
    ["rebuild", *BOUND, "--index", ABSENT_INDEX], ["rebuild", *BOUND, "--help"],
    ["query", *BOUND, "--limit", "0", CANARY], ["query", *BOUND, "--limit", "51", CANARY],
    ["query", *BOUND, "x" * 4097],
]
for args in INDEX_REFUSED:
    proc = run(["search-index", *args])
    label = f"search-index {args[:1]} with {len(args)} words"
    check(proc.returncode == 2 and proc.stdout == b""
          and proc.stderr == b"noko search-index: error: invalid usage\n" + INDEX_USAGE,
          f"{label}: expected usage exit 2, got {proc.returncode} {proc.stderr[:80]!r}")
    check(CANARY.encode() not in proc.stderr, f"{label}: echoed a secret")
    check(tree(SCRATCH) == snapshot, f"{label}: refusal changed the scratch tree")
check(not os.path.exists(ABSENT_INDEX) and not os.path.exists(ABSENT_BOARD), "search-index parsing created a path")
check(not os.path.exists(SENTINEL), "search-index parsing launched a program")
check(os.listdir(HOME) == [] and os.listdir(CWD) == [], "added help checks wrote HOME or the working directory")

# --------------------------------------------------------------------------
# 17. Deliverables and hierarchy actions: registry help is offline and exact, and
#     incomplete or out-of-bound forms are refused without creating the store.
snapshot = tree(SCRATCH)
LATER_ROWS = ROWS[139:148]
check(len(LATER_ROWS) == 9, "nine later rows")
for row in LATER_ROWS:
    action = row[1].removeprefix("noko.work.")
    proc = run(["work", action, "--help"])
    check(proc.returncode == 0 and proc.stderr == b"", f"{row[1]} help: exit {proc.returncode}")
    check((block(row) + "    limit:   ").encode() in proc.stdout, f"{row[1]} help differs from the registry row")
    check(CANARY.encode() not in proc.stdout, f"{row[1]} help echoed a secret")
    proc = run(["work", action, "--store", STORE, "--topic", "topic:demo"])
    check(proc.returncode == 2, f"{row[1]} without operands: exit {proc.returncode}")
group_help = run(["work", "--help"])
check(group_help.returncode == 0 and group_help.stderr == b"", "work --help")
for row in LATER_ROWS:
    check(f"  {row[1]}  {row[2]}\n    syntax:  {row[3]}\n".encode() in group_help.stdout, f"work --help lacks {row[1]}")
for args in (["tree", "--store", STORE, "--topic", "topic:demo", "2", "4096"],
             ["tree", "--store", STORE, "--topic", "topic:demo", "2", CANARY]):
    proc = run(["work", *args])
    check(proc.returncode == 2, f"work {args[0]} depth refusal: exit {proc.returncode}")
    check(CANARY.encode() not in proc.stdout + proc.stderr, "tree refusal echoed a secret")
for action in ("unlink", "depend", "undepend", "unblock"):
    proc = run(["work", action, "--store", STORE, "--topic", "topic:demo", "3", "2"])
    check(proc.returncode in (1, 2), f"work {action} without a grant: exit {proc.returncode}")
check(tree(SCRATCH) == snapshot and not os.path.exists(STORE) and not os.path.exists(SENTINEL),
      "work help or refusals changed the scratch tree or launched")

# --------------------------------------------------------------------------
# 18. Service discovery and loopback service host: discovery without a root is a
#     pure read; usage errors and refusals precede stdin, paths, sockets and launches.
SERVICE_DISCOVER_USAGE = (b"usage: noko service discover [--root DIR] --profile inspect|reader "
                          b"[--scope discover|read ...] [--id ID] [--executable-only]\n")
SERVICE_SERVE_USAGE = b"usage: noko service serve --once --root DIR --profile inspect|reader\n"
SERVICE_USAGE = SERVICE_DISCOVER_USAGE + SERVICE_SERVE_USAGE
ABSENT_SERVICE_ROOT = os.path.join(SCRATCH, "absent service root")
snapshot = tree(SCRATCH)


def service_untouched(label, proc):
    check(CANARY.encode() not in proc.stdout + proc.stderr, f"{label}: echoed a secret")
    check(tree(SCRATCH) == snapshot and not os.path.exists(ABSENT_SERVICE_ROOT) and not os.path.exists(STORE)
          and not os.path.exists(SENTINEL), f"{label}: changed the scratch tree, created a path or launched")
    check(os.listdir(HOME) == [] and os.listdir(CWD) == [], f"{label}: wrote HOME or the working directory")


for args, profile, scopes in (
        (["--profile", "inspect"], "inspect", ["discover"]),
        (["--profile", "reader", "--scope", "discover", "--scope", "read", "--executable-only"], "reader",
         ["discover", "read"])):
    proc = run(["service", "discover", *args])
    label = f"service discover {profile}"
    check(proc.returncode == 0 and proc.stderr == b"", f"{label}: exit {proc.returncode} {proc.stderr[:80]!r}")
    try:
        body = json.loads(proc.stdout)
    except ValueError:
        body = None
    check(isinstance(body, dict) and body.get("profile") == profile and body.get("scopes") == scopes,
          f"{label}: JSON profile and scopes, got {proc.stdout[:160]!r}")
    service_untouched(label, proc)

DISCOVER = ["service", "discover"]
SERVE_ONCE = ["service", "serve", "--once", "--root", ABSENT_SERVICE_ROOT]
SERVE_FULL = [*SERVE_ONCE, "--profile", "inspect"]
for args, usage in (
        (["service"], SERVICE_USAGE),
        (["service", "--help"], SERVICE_USAGE),
        (DISCOVER, SERVICE_USAGE),
        ([*DISCOVER, "--help"], SERVICE_USAGE),
        ([*DISCOVER, "--profile", "bogus"], SERVICE_USAGE),
        ([*DISCOVER, "--profile", "inspect", "--root", "relative/path"], SERVICE_USAGE),
        ([*DISCOVER, "--profile", "inspect", "--root", "/tmp/a/../b"], SERVICE_USAGE),
        ([*DISCOVER, "--profile", "inspect", "--profile", "reader"], SERVICE_USAGE),
        ([*DISCOVER, "--profile", "inspect", "--executable-only", "--executable-only"], SERVICE_USAGE),
        (["service", "serve"], SERVICE_SERVE_USAGE),
        (["service", "serve", "--help"], SERVICE_SERVE_USAGE),
        (SERVE_ONCE, SERVICE_SERVE_USAGE),
        (["service", "serve", "--root", ABSENT_SERVICE_ROOT, "--profile", "inspect"], SERVICE_SERVE_USAGE),
        (["service", "serve", "--once", "--root", "relative", "--profile", "inspect"], SERVICE_SERVE_USAGE),
        ([*SERVE_ONCE, "--profile", "bogus"], SERVICE_SERVE_USAGE),
        (["service", "serve", "--once", *SERVE_FULL[2:]], SERVICE_SERVE_USAGE),
        ([*SERVE_FULL, "--extra"], SERVICE_SERVE_USAGE)):
    proc = run(args)
    label = f"{args[:3]} with {len(args)} words"
    check(proc.returncode == 2 and proc.stdout == b"" and proc.stderr == usage,
          f"{label}: expected usage exit 2, got {proc.returncode} {proc.stderr[:80]!r}")
    service_untouched(label, proc)
for args, code in (
        ([*DISCOVER, "--profile", "inspect", "--scope", "read"], b"scope_not_granted"),
        ([*DISCOVER, "--profile", "inspect", "--root", ABSENT_SERVICE_ROOT], b"root"),
        (SERVE_FULL, b"root")):
    proc = run(args)
    label = f"{args[:2]} refusal {code.decode()}"
    check(proc.returncode == 1 and proc.stdout == b"" and proc.stderr == b"noko: refused: " + code + b"\n",
          f"{label}: got {proc.returncode} {proc.stderr[:80]!r}")
    service_untouched(label, proc)
for args in (["Service", "discover", "--profile", "inspect"], [" service", "discover", "--profile", "inspect"]):
    proc = run(args)
    check(proc.returncode == 2 and b"usage: noko service discover" not in proc.stderr,
          f"{args[0]!r}: near spelling routed to service, exit {proc.returncode}")
    service_untouched(f"near spelling {args[0]!r}", proc)

if FAILS:
    print(f"{len(FAILS)} discovery check(s) failed", file=sys.stderr)
    sys.exit(1)
print("discovery checks ok")
