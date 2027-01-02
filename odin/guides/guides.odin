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
	{"ai", "Run one agent turn or inspect a quota response.", #load("text/ai.md", string)},
	{"apple", "Read and change apps on this Mac.", #load("text/apple.md", string)},
	{"auth", "Invite and revoke local web users.", #load("text/auth.md", string)},
	{"board", "Edit and read the default local work board.", #load("text/board.md", string)},
	{"cache", "Store, read and prune cached workflow data.", #load("text/cache.md", string)},
	{"calendar", "Read and change Google calendars.", #load("text/calendar.md", string)},
	{"call-step", "Run one step of a registered workflow.", #load("text/call-step.md", string)},
	{"config", "Read and change configuration and profile settings.", #load("text/config.md", string)},
	{"connector", "Install and call versioned local connectors.", #load("text/connector.md", string)},
	{"doctor", "Report offline readiness of a profile and its storage.", #load("text/doctor.md", string)},
	{"document", "Detect and convert local documents.", #load("text/document.md", string)},
	{"drone", "Follow and control delegated agents.", #load("text/drone.md", string)},
	{"environment", "Report and reload the settings a process uses.", #load("text/environment.md", string)},
	{"events", "Receive, replay and serve local events.", #load("text/events.md", string)},
	{"gc", "Preview expired local storage, or delete it with --yes.", #load("text/gc.md", string)},
	{"gdocs", "Read and change Google Docs, Sheets and Drive.", #load("text/gdocs.md", string)},
	{"gmail", "Read mail, once an account is connected.", #load("text/gmail.md", string)},
	{"google", "Sign in to Google accounts.", #load("text/google.md", string)},
	{"gql", "Use the short name of noko graphql.", #load("text/gql.md", string)},
	{"graphql", "Run local GraphQL documents and session operations.", #load("text/graphql.md", string)},
	{"hook", "Record agent hook events and accept one hook request.", #load("text/hook.md", string)},
	{"instance", "Create, run and stop named workflow instances.", #load("text/instance.md", string)},
	{"knowledge", "Keep notes and attachments in notebooks.", #load("text/knowledge.md", string)},
	{"loop", "Read, compare and start review loops.", #load("text/loop.md", string)},
	{"memory", "Keep versioned records and raw values.", #load("text/memory.md", string)},
	{"mesh", "Administer the local mesh identity and peers.", #load("text/mesh.md", string)},
	{"model", "List models and choose the default model of each route.", #load("text/model.md", string)},
	{"node", "Search, install and run single nodes.", #load("text/node.md", string)},
	{"notion", "Read and write Notion with an integration token.", #load("text/notion.md", string)},
	{"package", "Create, install, run and publish workflow packages.", #load("text/package.md", string)},
	{"pdf", "Inspect local PDFs, extract files and write new PDFs.", #load("text/pdf.md", string)},
	{"plugin", "Install, trust, configure and run plugins.", #load("text/plugin.md", string)},
	{"provider", "Manage local provider entries.", #load("text/provider.md", string)},
	{"research", "Ask research questions and keep the threads.", #load("text/research.md", string)},
	{"routine", "Keep a registry of recurring work.", #load("text/routine.md", string)},
	{"rrun", "Run one node, the short name of noko node run.", #load("text/rrun.md", string)},
	{"run", "Run a registered workflow or a workflow file.", #load("text/run.md", string)},
	{"sandbox", "Register container profiles for sandboxed work.", #load("text/sandbox.md", string)},
	{"search", "Search committed local stores.", #load("text/search.md", string)},
	{"search-index", "Build and query a persistent search index.", #load("text/search-index.md", string)},
	{"send", "Hand one instruction to a host or a local agent.", #load("text/send.md", string)},
	{"serve", "Run or probe the loopback web console.", #load("text/serve.md", string)},
	{"service", "Discover local services and issue access keys.", #load("text/service.md", string)},
	{"session", "Inspect, continue and maintain saved runs.", #load("text/session.md", string)},
	{"setup", "Prepare a container runtime.", #load("text/setup.md", string)},
	{"specialist", "Delegate tasks and run specialist jobs.", #load("text/specialist.md", string)},
	{"storage", "Move objects and compact local storage.", #load("text/storage.md", string)},
	{"task", "Answer, run and hand over runtime tasks.", #load("text/task.md", string)},
	{"topic", "Manage topics and their policy.", #load("text/topic.md", string)},
	{"tui", "View and control a saved run in the terminal.", #load("text/tui.md", string)},
	{"version", "Print the build version.", #load("text/version.md", string)},
	{"voice", "Capture speech to an inbox.", #load("text/voice.md", string)},
	{"web", "Read public web pages and feeds.", #load("text/web.md", string)},
	{"work", "Edit a work board with explicit grants.", #load("text/work.md", string)},
	{"worker", "Classify documents in isolated local processes.", #load("text/worker.md", string)},
	{"workflow", "Register, version, run and serve workflows.", #load("text/workflow.md", string)},
	{"workflow-call", "Call one workflow from another.", #load("text/workflow-call.md", string)},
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
