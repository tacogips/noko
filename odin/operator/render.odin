package operator

// Pure root index renderer. Caller supplies storage; the result is a borrowed
// range of it. The whole text is sized first: when storage is short nothing
// publishable is returned.

@(private)
Writer :: struct {
	buf:   []u8,
	total: int,
	invalid: bool,
}

@(private)
put :: proc "contextless" (w: ^Writer, s: string) {
	if w.total + len(s) <= len(w.buf) {
		copy(w.buf[w.total:], s)
	}
	w.total += len(s)
}

@(private)
field :: proc "contextless" (w: ^Writer, name, value: string) {
	put(w, "    ")
	put(w, name)
	put(w, value)
	put(w, "\n")
}

HEADER :: "noko: shipped operations (noko --help | noko -h)\n" +
	"Every command also has its own help where listed; help never reads files, starts agents or writes.\n" +
	"noko help prints a short guide per command for agents: noko help COMMAND.\n" +
	"Listing a command grants nothing: launches and writes need the explicit options shown.\n\n" +
	"key:\n" +
	"  GRANT  --authorize-launch --claude ABS --workdir ABS --home ABS [--model NAME]\n" +
	"         (use --codex ABS in place of --claude; see the second noko.ai.run example)\n" +
	"  ROOT   private store directory; N is the run id, a positive decimal\n" +
	"  ABS    absolute path; $FILE, $ROOT, $WORK are your own local paths\n" +
	"  PROFILES  existing private (0700) absolute directory of profiles; NAME is [a-z][a-z0-9_-]{0,31}\n" +
	"  DIR    private work board directory (absolute, mode 0700); TOPIC is topic:SLUG\n" +
	"  READ   --store DIR --topic TOPIC [--json]\n" +
	"  EDIT   READ options plus --profile local --target local --operation noko.work.ACTION --write --expected VERSION\n" +
	"  PGRANT --authorize-launch --workdir ABS --default-profile ID --profile ID EXECUTABLE PRIVATE_ROOT\n" +
	"         (repeat --profile for 1-3 distinct IDs from claude, codex, agy; never combined with GRANT)\n" +
	"  CAT    NOKO_CATALOG_CONFIG and NOKO_CATALOG_STORE: absolute private (0700) directories or paired _FD descriptors;\n" +
	"         FILE operands need NOKO_CATALOG_PROJECT or its _FD in the same mode; $KEY is 32 hex, $HEAD and $OLD are AUTHORITY/ID/N\n" +
	"  SCOPE  --store ABS --library L --notebook B (--topic T | --topicless); ABS is a private (0700) store directory, no links\n" +
	"  CONSENT  --confirm VERB user ID L B (topic T|topicless) V R [PEER P] equal to the command; V the store version, R the note revision\n" +
	"  RUNTIME  N is the run id, ROOT a private store; token and bearer as for --catalog\n" +
	"  Durable runs may seal one distinct --allow-model with an explicit base model;\n" +
	"  repeat the matching GRANT on resume to launch. Model set needs the current\n" +
	"  revision and a sealed model, and never authorizes launch or redirects running work.\n" +
	"  Launch --profile ID (PGRANT, model set --profile) picks a provider, model and effort for durable steps;\n" +
	"  config --profile NAME only picks local settings under --profile-dir. Neither supplies the other's authority.\n" +
	"  A profile switch starts a fresh provider session at the next dispatch with the recorded predecessor outputs as\n" +
	"  context; no provider session is transferred, and resume needs the whole PGRANT again.\n" +
	"  Catalog verbs pass only their own right; run launches nothing and refuses agent steps. noko workflow serve --catalog\n" +
	"  is the loopback catalog host; noko workflow serve FILE stays the read-only file server.\n"

@(private)
render_entry :: proc "contextless" (w: ^Writer, e: Entry) {
	put(w, "  ")
	put(w, e.id)
	put(w, "  ")
	put(w, e.label)
	put(w, "\n")
	field(w, "syntax:  ", e.syntax)
	field(w, "example: ", e.example)
	if len(e.example2) > 0 {
		field(w, "example: ", e.example2)
	}
	field(w, "effect:  ", e.effect_in)
	field(w, "auth:    ", e.condition)
	field(w, "offline: ", e.offline)
	if e.op == .Connector {
		field(w, "limit:   ", e.limit)
	}
}

@(private)
render_all :: proc "contextless" (w: ^Writer) {
	put(w, HEADER)
	last := Group.Pdf
	first := true
	for i in 0 ..< count() {
		e, ok := at(i)
		if !ok {
			w.invalid = true
			return
		}
		if first || e.group != last {
			put(w, "\n")
			put(w, group_title(e.group))
			put(w, ":\n")
			last = e.group
			first = false
		}
		render_entry(w, e)
	}
	put(w, "\nmore: noko ai run --help, noko pdf --help, noko tui --help,\n      noko config --help, noko environment --help, noko doctor --help, noko work --help, noko work serve --help,\n      noko workflow catalog --help, noko workflow serve --catalog --help, noko workflow serve --runtime --help,\n      noko knowledge --help, noko search --help, noko document --help, noko ai quota --help,\n      noko service key --help, noko workflow serve --managed --help, noko storage --help\n")
}

// Renders one operation block, the same text as its block in the root index, into
// storage. ok is false, with an empty range, for an unknown ID or short storage.
render_operation :: proc "contextless" (qualified_id: string, storage: []u8) -> (out: []u8, ok: bool) {
	e, found := lookup(qualified_id)
	if !found {
		return nil, false
	}
	w := Writer{buf = storage}
	render_entry(&w, e)
	if w.total > len(storage) {
		return nil, false
	}
	return storage[:w.total], true
}

// Exact size in bytes of the rendered index.
root_size :: proc "contextless" () -> int {
	w := Writer{}
	render_all(&w)
	if w.invalid {return 0}
	return w.total
}

// Renders into storage. ok is false, with an empty range, when the text does
// not fit; storage contents are then unspecified and must not be published.
render_root :: proc "contextless" (storage: []u8) -> (out: []u8, ok: bool) {
	w := Writer{buf = storage}
	render_all(&w)
	if w.invalid || w.total > len(storage) {
		return nil, false
	}
	return storage[:w.total], true
}
