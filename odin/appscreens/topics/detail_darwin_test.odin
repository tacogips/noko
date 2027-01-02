#+test
#+build darwin
package topics_screen

import "core:mem/virtual"
import "core:strings"
import "core:testing"

import evs "../../eventsserve"
import jobs "../../topicjobs"
import wb "../../workboard"

@(private)
history_page_keeps_exact_event_receipt_and_run :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)
	image, err := new(jobs.Image, allocator)
	if !testing.expect(t, err == nil && image != nil) {return}
	topic, valid := wb.topic_make("topic:side")
	if !testing.expect(t, valid) {return}
	subject := jobs.Subject{1, 2, BOT, topic, .Upkeep}
	receipt := evs.receipt_id("source", "event", "rule")
	image.binding_count, image.occurrence_count, image.entry_count, image.last_id = 1, 1, 1, 5
	image.bindings[0].subject = subject
	image.occurrences[0] = {subject = subject, id = 1, second = 20, fired_at = 21, stage = .Dispatched}
	image.entries[0] = {subject = subject, sequence = 5, occurrence = 1, stage = .Dispatched,
		attempt = 4, event_receipt = string(receipt[:]), run_number = 12}

	read := Detail_Read{allocator = allocator, request = {subject = {
		directory = {1, 2}, key = {BOT, topic, 1}, tab = .History, kind = .Upkeep,
	}}}
	read.rows.allocator = allocator
	result := job_detail(image, allocator, &read)
	testing.expect_value(t, result.failure, jobs.Failure.None)
	label, allocation := strings.concatenate({"Event receipt  ", string(receipt[:])}, allocator)
	if !testing.expect(t, allocation == nil) {return}
	expected := [?]string{
		"Sequence 5, occurrence 1",
		"Scheduled 20, fired 21 (Unix seconds)",
		"Dispatched, outcome None, attempt 4",
		label,
		"Run  12",
		"Terminal result unconfirmed",
	}
	if !testing.expect_value(t, len(read.rows), len(expected)) {return}
	for row, i in read.rows {testing.expect_value(t, row.text, expected[i])}

	// A malformed reference refuses the page before its text or cursor can escape.
	malformed_ids := [?]string{
		"evt-9F79ceea1d565dd36c71c02476470706",
		"evt-9f79ceea1d565dd36c71c0247647070\n",
		"evt-9f79ceea1d565dd36c71c0247647070",
		"raw-9f79ceea1d565dd36c71c02476470706",
	}
	for malformed in malformed_ids {
		clear(&read.rows)
		image.entries[0].event_receipt = malformed
		testing.expect_value(t, job_detail(image, allocator, &read).failure, jobs.Failure.IO)
		testing.expect_value(t, len(read.rows), 3)
		testing.expect_value(t, read.next, jobs.Cursor{})
	}
}
