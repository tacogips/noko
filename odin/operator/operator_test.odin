package operator

import "core:strings"
import "core:testing"

// Independently written reference order. It also pairs with
// proofs/Operator.lean: a distinct reference equal to the table gives
// unique occurrence and unambiguous exact lookup.
@(private, rodata)
REFERENCE := [18]string {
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
}

@(test)
table_matches_reference :: proc(t: ^testing.T) {
	testing.expect_value(t, count(), len(REFERENCE))
	for i in 0 ..< count() {
		e, ok := at(i)
		testing.expect(t, ok)
		testing.expect_value(t, e.id, REFERENCE[i])
		testing.expect_value(t, int(e.op), i)
		testing.expect(t, strings.has_prefix(e.id, ID_PREFIX))
		testing.expect(t, len(e.label) > 0 && len(e.syntax) > 0 && len(e.example) > 0)
		testing.expect(t, len(e.effect_in) > 0 && len(e.condition) > 0 && len(e.offline) > 0)
	}
}

@(test)
reference_is_distinct :: proc(t: ^testing.T) {
	for a in 0 ..< len(REFERENCE) {
		for b in a + 1 ..< len(REFERENCE) {
			testing.expect(t, REFERENCE[a] != REFERENCE[b])
		}
	}
}

@(test)
lookup_is_exact_and_unambiguous :: proc(t: ^testing.T) {
	for id, i in REFERENCE {
		e, ok := lookup(id)
		testing.expect(t, ok)
		testing.expect_value(t, e.id, id)
		testing.expect_value(t, int(e.op), i)
		// Every proper prefix, truncation and case change misses.
		_, hit := lookup(id[:len(id) - 1])
		testing.expect(t, !hit)
		_, hit = lookup(id[len(ID_PREFIX):])
		testing.expect(t, !hit)
	}
	for key in ([]string{"", "noko", "noko.", "noko.workflow", "noko.workflow.", "noko.pdf", "NOKO.PDF.INFO", "noko.ai.run ", " noko.ai.run", "noko.workflow.run.durable.x", "noko.catalog.list", "preview a workflow topology"}) {
		_, hit := lookup(key)
		testing.expectf(t, !hit, "%q must miss", key)
	}
}

@(test)
at_rejects_out_of_range :: proc(t: ^testing.T) {
	for i in ([]int{-1, -1000, count(), count() + 1, 1 << 40}) {
		e, ok := at(i)
		testing.expect(t, !ok)
		testing.expect_value(t, e.id, "")
	}
}

@(test)
grants_match_effects :: proc(t: ^testing.T) {
	for i in 0 ..< count() {
		e, _ := at(i)
		if .Launches in e.effect {
			testing.expect(t, e.grant == .Launch || e.grant == .Store_Launch)
		}
		if .Writes_Store in e.effect && .Launches not_in e.effect {
			testing.expect_value(t, e.grant, Grant.Store_Write)
		}
		if .Listens in e.effect {
			testing.expect_value(t, e.grant, Grant.Loopback)
		}
		if e.grant == .None {
			testing.expect(t, card(e.effect & Effects{.Launches, .Writes_Store, .Listens}) == 0)
		}
	}
}

@(test)
render_fits_exactly_and_fails_one_byte_short :: proc(t: ^testing.T) {
	size := root_size()
	testing.expect(t, size > 0 && size <= 32768)
	buf := make([]u8, size + 8)
	defer delete(buf)
	out, ok := render_root(buf[:size])
	testing.expect(t, ok)
	testing.expect_value(t, len(out), size)
	text := string(out)
	// Table order, one block per ID, each ID listed exactly once.
	at_pos := 0
	for id in REFERENCE {
		line := strings.concatenate({"\n  ", id, "  "}, context.temp_allocator)
		first := strings.index(text[at_pos:], line)
		testing.expectf(t, first >= 0, "%s missing or out of order", id)
		if first < 0 {
			return
		}
		at_pos += first + len(line)
		testing.expect_value(t, strings.count(text, line), 1)
	}
	testing.expect(t, strings.has_suffix(text, "\n"))
	testing.expect(t, strings.contains(text, "--help | noko -h"))
	for i in 0 ..< size {
		short, ok_short := render_root(buf[:i])
		testing.expect(t, !ok_short)
		testing.expect_value(t, len(short), 0)
	}
	short, ok_short := render_root(nil)
	testing.expect(t, !ok_short)
	testing.expect_value(t, len(short), 0)
	// Rendering is deterministic and ignores storage beyond the text.
	again, ok_again := render_root(buf)
	testing.expect(t, ok_again)
	testing.expect_value(t, string(again), text)
}

@(test)
render_has_no_machine_paths :: proc(t: ^testing.T) {
	buf: [32768]u8
	out, ok := render_root(buf[:])
	testing.expect(t, ok)
	text := string(out)
	for bad in ([]string{"/Users", "/Volumes", "/tmp", "/private", "~/"}) {
		testing.expectf(t, !strings.contains(text, bad), "%q leaked", bad)
	}
	for e in ([]string{"workflow.run.durable"}) {
		testing.expect(t, strings.contains(text, e))
	}
}
