#+test
// Controls of the watcher that the connector drivers share. Waits are for
// events; the hour long limits are only reached by a watcher that ignores stop.
package canceller

import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import transport "../../../odin/connectors/transport"

@(private = "file")
cancelled :: proc(c: ^transport.Cancel) -> bool {
	return sync.atomic_load(&c.flag) != 0
}

@(private = "file")
refuse :: proc(job: Job, stop_flag: ^u32) -> ^thread.Thread {
	return nil
}

// One join for one start, however often stop is called.
@(private = "file")
stop_once :: proc(t: ^testing.T, w: ^Watcher, joins: int, loc := #caller_location) {
	stop(w)
	stop(w)
	testing.expect_value(t, w.joins, joins, loc = loc)
	testing.expect(t, w.thread == nil, "handle kept", loc = loc)
}

@(test)
watcher_controls :: proc(t: ^testing.T) {
	directory, err := os.make_directory_temp("", "canceller-*", context.temp_allocator)
	if !testing.expect(t, err == nil, "directory") {return}
	defer os.remove_all(directory)
	marker, join_err := os.join_path({directory, "marker"}, context.temp_allocator)
	if !testing.expect(t, join_err == nil, "marker path") {return}
	c: transport.Cancel
	at: i64
	job := Job{marker = marker, wait = time.Hour, cancel = &c, cancelled_at = &at}

	// No marker: stop ends the wait.
	w: Watcher
	if !testing.expect(t, start(&w, job), "start") {return}
	stop_once(t, &w, 1)
	testing.expect(t, !cancelled(&c) && at == 0, "cancelled without a marker")

	// No marker: the limit ends the wait, and nothing is cancelled.
	short := job
	short.wait = 5 * time.Millisecond
	if !testing.expect(t, start(&w, short), "start") {return}
	thread.join(w.thread)
	stop_once(t, &w, 2)
	testing.expect(t, !cancelled(&c), "cancelled after the wait")

	// A thread that was not made has nothing to join.
	testing.expect(t, !start(&w, job, refuse), "a failed start")
	stop_once(t, &w, 2)

	// Stopped during the delay: the command ended early.
	if !testing.expect(t, os.write_entire_file(marker, "") == nil, "marker") {return}
	// lifetime: of the test, which joins the watcher before it returns.
	delaying: u32
	slow := job
	slow.delay = time.Hour
	slow.delaying = &delaying
	if !testing.expect(t, start(&w, slow), "start") {return}
	// Only a stop inside the delay is a control of it. A timeout still stops.
	waited := time.tick_now()
	for sync.atomic_load(&delaying) == 0 && time.tick_since(waited) < time.Minute {time.sleep(SLICE)}
	testing.expect(t, sync.atomic_load(&delaying) != 0, "the delay was never reached")
	stop_once(t, &w, 3)
	testing.expect(t, !cancelled(&c) && at == 0, "cancelled after stop")

	// Delivered once the marker is there and the delay has passed.
	prompt := job
	prompt.delay = 2 * time.Millisecond
	before := time.tick_now()._nsec
	if !testing.expect(t, start(&w, prompt), "start") {return}
	thread.join(w.thread)
	testing.expect(t, cancelled(&c), "not delivered")
	testing.expect(t, sync.atomic_load(&at) - before >= i64(prompt.delay), "too early")
	stop_once(t, &w, 4)
}
