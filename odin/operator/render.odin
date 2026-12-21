package operator

// Pure root index renderer. Caller supplies storage; the result is a borrowed
// range of it. The whole text is sized first: when storage is short nothing
// publishable is returned.

@(private)
Writer :: struct {
	buf:   []u8,
	total: int,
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
	"Listing a command grants nothing: launches and writes need the explicit options shown.\n\n" +
	"key:\n" +
	"  GRANT  --authorize-launch --claude ABS --workdir ABS --home ABS [--model NAME]\n" +
	"         (use --codex ABS in place of --claude; see the second noko.ai.run example)\n" +
	"  ROOT   private store directory; N is the run id, a positive decimal\n" +
	"  ABS    absolute path; $FILE, $ROOT, $WORK are your own local paths\n" +
	"  PROFILES  existing private (0700) absolute directory of profiles; NAME is [a-z][a-z0-9_-]{0,31}\n" +
	"  Durable runs may seal one distinct --allow-model with an explicit base model;\n" +
	"  repeat the matching GRANT on resume to launch. Model set needs the current\n" +
	"  revision and a sealed model, and never authorizes launch or redirects running work.\n"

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
}

@(private)
render_all :: proc "contextless" (w: ^Writer) {
	put(w, HEADER)
	last := Group.Pdf
	first := true
	for i in 0 ..< count() {
		e, _ := at(i)
		if first || e.group != last {
			put(w, "\n")
			put(w, group_title(e.group))
			put(w, ":\n")
			last = e.group
			first = false
		}
		render_entry(w, e)
	}
	put(w, "\nmore: noko ai run --help, noko pdf --help, noko tui --help,\n      noko config --help, noko environment --help, noko doctor --help\n")
}

// Exact size in bytes of the rendered index.
root_size :: proc "contextless" () -> int {
	w := Writer{}
	render_all(&w)
	return w.total
}

// Renders into storage. ok is false, with an empty range, when the text does
// not fit; storage contents are then unspecified and must not be published.
render_root :: proc "contextless" (storage: []u8) -> (out: []u8, ok: bool) {
	w := Writer{buf = storage}
	render_all(&w)
	if w.total > len(storage) {
		return nil, false
	}
	return storage[:w.total], true
}
