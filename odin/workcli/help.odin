// Offline help for `noko work`, rendered from the canonical operator
// registry so the syntax and examples have a single source. Help reads no
// file, opens no store and grants nothing.
package workcli

import operator "../operator"
import wp "../workplan"
import "core:strings"

WORK_HEADER :: "noko work: local work board actions (noko work --help | noko work ACTION --help)\n" +
	"Every data action: noko work ACTION --store DIR --topic topic:SLUG [--json] ...\n" +
	"DIR is an existing private directory (mode 0700, yours); nothing is created or repaired.\n" +
	"Reads (list, lanes, show, tree, dependencies) need no grant. Each edit also needs\n" +
	"  --profile local --target local --operation noko.work.ACTION --write --expected VERSION\n" +
	"where VERSION is the store version from a read. Options precede positionals.\n" +
	"The signed handover actions (assign deliver reject retry supersede accept reopen) also take\n" +
	"  --request HEX --signature HEX\n" +
	"made offline with a key you hold. noko work handover-show reads their signing inputs.\n" +
	"The CLI never reads or stores a private key.\n\n"

put_entry :: proc(b: ^Buffer, e: operator.Entry, full: bool) {
	put(b, "  ")
	put(b, e.id)
	put(b, "  ")
	put(b, e.label)
	put_byte(b, '\n')
	put(b, "    syntax:  ")
	put(b, e.syntax)
	put_byte(b, '\n')
	if !full {return}
	put(b, "    example: ")
	put(b, e.example)
	put_byte(b, '\n')
	if len(e.example2) > 0 {
		put(b, "    example: ")
		put(b, e.example2)
		put_byte(b, '\n')
	}
	put(b, "    effect:  ")
	put(b, e.effect_in)
	put_byte(b, '\n')
	put(b, "    auth:    ")
	put(b, e.condition)
	put_byte(b, '\n')
	put(b, "    offline: ")
	put(b, e.offline)
	put_byte(b, '\n')
	put(b, "    limit:   ")
	put(b, e.limit)
	put_byte(b, '\n')
}

render_deliverable_entry :: proc(b: ^Buffer, op: wp.Deliverable_Op) -> bool {
	id := strings.concatenate({wp.DELIVERABLE_PREFIX, wp.deliverable_name(op)}, context.temp_allocator)
	e, ok := operator.lookup(id)
	if !ok {return false}
	put_entry(b, e, true)
	return true
}

// Help for the whole group, or for one action. Returns false when the
// registry lacks an entry, which is a defect caught by the tests.
render_help :: proc(b: ^Buffer, any_help: bool, op: wp.Operation) -> bool {
	if !any_help {
		id := strings.concatenate({wp.OP_PREFIX, wp.op_name(op)}, context.temp_allocator)
		e, ok := operator.lookup(id)
		if !ok {return false}
		put_entry(b, e, true)
		return true
	}
	put(b, WORK_HEADER)
	for each in wp.Operation {
		id := strings.concatenate({wp.OP_PREFIX, wp.op_name(each)}, context.temp_allocator)
		e, ok := operator.lookup(id)
		if !ok {return false}
		put_entry(b, e, false)
	}
	put(b, "\nlocal work deliverables (noko work deliverable-ACTION --help):\n")
	for each in wp.Deliverable_Op {
		id := strings.concatenate({wp.DELIVERABLE_PREFIX, wp.deliverable_name(each)}, context.temp_allocator)
		e, ok := operator.lookup(id)
		if !ok {return false}
		put_entry(b, e, false)
	}
	// The loopback list host is routed by the noko binary, not by this parser,
	// and is not a workplan operation. It is listed here so one help shows it.
	serve, serve_ok := operator.lookup("noko.work.serve")
	if !serve_ok {return false}
	put(b, "\nlocal read-only list over loopback GraphQL (noko work serve --help):\n")
	put_entry(b, serve, false)
	put(b, "\nresults: outcome is one of ok unchanged empty missing_topic no_anchor missing_task denied\n")
	put(b, "  unsupported stale_store stale_task busy unsafe corrupt rejected io indeterminate.\n")
	put(b, "Exit 0 for ok, unchanged and empty; 2 for usage; 1 otherwise. --json prints one object.\n")
	return true
}
