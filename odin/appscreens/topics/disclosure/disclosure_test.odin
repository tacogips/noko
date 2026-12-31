#+test
package disclosure

import "core:testing"
import jobs "../../../topicjobs"
import wb "../../../workboard"

selected :: proc() -> Request {
	topic, _ := wb.topic_make("topic:side")
	return {
		generation = 1, ticket = 10, row = 8,
		subject = {
			profile = {known = true, revision = 20, generation = 2, uid = 501},
			directory = {4, 5}, policy = {id = {4, 42}},
			key = {1, topic, 7}, tab = .History, kind = .Upkeep,
		},
	}
}

@(test)
exact_selection_required :: proc(t: ^testing.T) {
	want := selected()
	testing.expect(t, visible(want, want, want.subject, want.ticket, want.ticket, 2, 2, true))
	testing.expect(t, !visible(want, want, want.subject, 0, want.ticket, 2, 2, true))
	testing.expect(t, !visible(want, want, want.subject, want.ticket, want.ticket - 1, 2, 2, true))
	for field in 0..<7 {
		other := want.subject
		switch field {
		case 0: other.profile.generation += 1
		case 1: other.directory.inode += 1
		case 2: other.key.bot += 1
		case 3: other.key.topic, _ = wb.topic_make("topic:neighbor")
		case 4: other.key.revision += 1
		case 5: other.tab = .Suggestions
		case 6: other.kind = .Look_Around
		}
		testing.expect(t, !visible(want, want, other, want.ticket, want.ticket, 2, 2, true))
	}
}

@(test)
late_a_b_a_and_revocation :: proc(t: ^testing.T) {
	first := selected()
	last := first
	last.generation, last.ticket = 3, 14
	testing.expect(t, !visible(last, first, first.subject, last.ticket, last.ticket, 0, 0, true))
	testing.expect(t, !visible(last, last, {}, last.ticket, last.ticket, 0, 0, true))
	receipt := first
	receipt.subject.tab = .Receipt
	receipt.subject.drone.database = {4, 21}
	replaced := receipt.subject
	replaced.drone.database.inode += 1
	testing.expect(t, !visible(receipt, receipt, replaced, receipt.ticket, receipt.ticket, 0, 0, true))
}

@(test)
recovered_health_cannot_reveal_unchanged :: proc(t: ^testing.T) {
	want := selected()
	testing.expect(t, !visible(want, want, want.subject, want.ticket, want.ticket, 3, 4, false))
	testing.expect(t, !visible(want, want, want.subject, want.ticket, want.ticket, 3, 4, true))
	testing.expect(t, !visible({}, want, want.subject, want.ticket, want.ticket, 4, 4, true))
}

@(test)
next_belongs_to_one_result_and_cursor :: proc(t: ^testing.T) {
	first := selected()
	cursor := jobs.Cursor{upper = 20, last = 4}
	cursor.scope[0] = 33
	next := first
	next.generation += 1
	next.previous, next.ticket, next.cursor = first.ticket, first.ticket + 1, cursor
	testing.expect(t, next_page(first, next, cursor))
	testing.expect(t, !next_page(first, next, {}))
	for field in 0..<7 {
		other := next
		switch field {
		case 0: other.subject.kind = .Look_Around
		case 1: other.subject.tab = .Suggestions
		case 2: other.previous += 1
		case 3: other.cursor.scope[0] += 1
		case 4: other.cursor.upper += 1
		case 5: other.cursor.last += 1
		case 6: other.generation = first.generation
		}
		testing.expect(t, !next_page(first, other, cursor))
	}
}
