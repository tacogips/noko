package main

// An independent consumer, as a future TUI or desktop would be: it imports
// only odin/operator and reads entries by value. Exits 0 and prints one line
// on success; any failure prints the reason to stderr and exits 1.

import "core:fmt"
import "core:os"
import "core:strings"
import operator "../../odin/operator"

WANT :: [27]string {
	"noko.cli.version",
	"noko.workflow.inspect",
	"noko.workflow.validate",
	"noko.workflow.run",
	"noko.workflow.review-run",
	"noko.workflow.serve",
	"noko.workflow.run.durable",
	"noko.workflow.status",
	"noko.session.status",
	"noko.tui.status",
	"noko.workflow.cancel",
	"noko.workflow.resume",
	"noko.workflow.model.inspect",
	"noko.workflow.model.set",
	"noko.ai.run",
	"noko.pdf.info",
	"noko.pdf.pages",
	"noko.pdf.text",
	"noko.config.path",
	"noko.config.init",
	"noko.config.show",
	"noko.config.validate",
	"noko.config.set",
	"noko.environment.status",
	"noko.environment.reload",
	"noko.environment.session",
	"noko.doctor",
}

failed := false

expect :: proc(cond: bool, what: string, args: ..any) {
	if !cond {
		failed = true
		fmt.eprintf("operator consumer: ")
		fmt.eprintfln(what, ..args)
	}
}

main :: proc() {
	want := WANT
	expect(operator.count() == len(want), "count %d", operator.count())
	for id, i in want {
		e, ok := operator.at(i)
		expect(ok && e.id == id, "at(%d) = %q", i, e.id)
		by_id, found := operator.lookup(id)
		expect(found && by_id.op == e.op && by_id.syntax == e.syntax, "lookup %q", id)
		// A prefix that names several entries, a trailing byte and a case change are misses.
		_, hit := operator.lookup(id[:len(id) - 1])
		expect(!hit, "truncated %q matched", id)
		_, hit = operator.lookup(strings.to_upper(id, context.temp_allocator))
		expect(!hit, "upper %q matched", id)
	}
	for key in ([]string{"", "noko", "noko.", "noko.workflow", "noko.workflow.", "noko.pdf", "noko.workflow.run.", "unknown"}) {
		_, hit := operator.lookup(key)
		expect(!hit, "ambiguous or unknown %q matched", key)
	}
	for i in ([]int{-1, operator.count(), operator.count() + 1}) {
		e, ok := operator.at(i)
		expect(!ok && e.id == "", "at(%d) must miss", i)
	}
	// Returned entries are copies: mutating one never changes the registry.
	e, _ := operator.at(0)
	e.id = "changed"
	again, _ := operator.at(0)
	expect(again.id == want[0], "entry copy aliased the table")

	size := operator.root_size()
	buf := make([]u8, size)
	out, ok := operator.render_root(buf)
	expect(ok && len(out) == size, "exact storage must render")
	for id in want {
		expect(strings.count(string(out), id) >= 1, "%q missing from the index", id)
	}
	short, short_ok := operator.render_root(buf[:size - 1])
	expect(!short_ok && len(short) == 0, "one byte short must publish nothing")
	if failed {
		os.exit(1)
	}
	fmt.println("operator consumer ok")
}
