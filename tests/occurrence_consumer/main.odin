#+build darwin
package main

// An independent consumer of the public odin/occurrence and
// odin/eventstore occurrence APIs. It imports only those packages. The store
// root is the single argument and must be a fresh private directory made by the
// caller. It checks the pure calendar decisions with a caller supplied offset
// function, then inspects, accepts and retries one occurrence across separate
// opens. It exits 0 and prints one line on success. Any failure prints the
// reason to stderr and exits 1.

import "core:fmt"
import "core:os"
import es "../../odin/eventstore"
import oc "../../odin/occurrence"

fail :: proc(why: string) {
	fmt.eprintln("occurrence consumer:", why)
	os.exit(1)
}

expect :: proc(ok: bool, why: string) {
	if !ok {fail(why)}
}

// A fixed zone that is two hours behind UTC.
minus_two :: proc(data: rawptr, utc: i64) -> (i32, bool) {
	return -7200, true
}

main :: proc() {
	if len(os.args) != 2 {fail("one argument names the store root")}
	root := os.args[1]

	// Pure calendar and decision surface.
	obs, perr := oc.parse_instant("2024-02-29T12:00:01Z")
	expect(perr == .None, "the observation did not parse")
	sched, serr := oc.parse_schedule("0 0 12 * * *")
	expect(serr == .None, "the schedule did not parse")
	work: oc.Work
	utc_hit, found, uerr := oc.previous_occurrence(&sched, oc.Zone{}, obs, &work)
	expect(uerr == .None && found, "no previous occurrence in UTC")
	zone := oc.Zone{offset = minus_two}
	zone_hit, zfound, zerr := oc.previous_occurrence(&sched, zone, obs, &work)
	expect(zerr == .None && zfound, "no previous occurrence in the fixed zone")
	// Noon two hours behind UTC is 14:00Z, and the previous one is the day before.
	expect(zone_hit == utc_hit - 86400 + 7200, "the zone offset was ignored")
	buf: [20]u8
	expect(oc.format_second(utc_hit, buf[:]) == "2024-02-29T12:00:00Z", "the UTC second is wrong")
	every_buf: [64]u8
	expr, eerr := oc.expression_every("5m", every_buf[:])
	expect(eerr == .None && expr == "0 */5 * * * *", "expression_every")
	_, bad := oc.expression_every("7m", every_buf[:])
	expect(bad == .Invalid_Every, "7m was accepted")
	resolved, rerr := oc.resolve({policy = "queue"}, {})
	expect(rerr == .None && resolved.origin == .Binding && resolved.max_queued == 1, "default queue cap")
	decision, counts := oc.admit(resolved, oc.Counts{active = 1, queued = 1})
	expect(decision == .Reject_Full && counts.queued == 1, "a full queue was admitted")
	key_buf: [oc.KEY_LEN]u8
	key, kok := oc.event_key(utc_hit, key_buf[:])
	expect(kok && key == "at.20240229T120000Z", "the event key")
	verdict := oc.ledger_decide(1, .Start, utc_hit, oc.Ledger_Facts{})
	expect(verdict == .Accept, "a fresh tick was not accepted")
	verdict = oc.ledger_decide(1, .Start, utc_hit, oc.Ledger_Facts{has_last = true, last = utc_hit})
	expect(verdict == .Rollback, "an equal second was accepted again")

	// Ledger surface.
	expect(es.store_init(root, "demo") == .None, "init failed")
	request := es.Occurrence_Request {
		instance = "demo",
		routine  = "report",
		observed = "2024-02-29T12:00:01Z",
		zone     = "UTC",
		every    = "5m",
		position = 1,
	}
	preview, err := es.occurrence_run(root, request)
	expect(err == .None && preview.verdict == .New && !preview.accepted, "the preview did not report a new event")
	expect(es.occurrence_source(&preview) == "routine.report", "the source name")
	expect(es.occurrence_event(&preview) == "at.20240229T120000Z", "the event key")
	es.occurrence_result_destroy(&preview)

	request.accept = true
	accepted, aerr := es.occurrence_run(root, request)
	expect(aerr == .None && accepted.accepted && accepted.snapshot.phase == .Pending, "the occurrence was not accepted")
	token := fmt.aprintf("%s", accepted.snapshot.token)
	defer delete(token)
	es.occurrence_result_destroy(&accepted)

	again, gerr := es.occurrence_run(root, request)
	expect(gerr == .None && again.verdict == .Duplicate && again.snapshot.token == token, "an exact retry was not the same event")
	es.occurrence_result_destroy(&again)

	request.counts = oc.Counts{active = 1}
	changed, cerr := es.occurrence_run(root, request)
	expect(cerr == .Conflict, "a changed request was not a conflict")
	es.occurrence_result_destroy(&changed)

	fmt.println("occurrence consumer ok")
}
