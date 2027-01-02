// Test only: cancels a driver's requests from a second thread, once a marker
// file exists and a delay has passed. Every driver joins it before teardown.
package canceller

import "core:os"
import "core:sync"
import "core:thread"
import "core:time"
import transport "../../../odin/connectors/transport"

SLICE :: time.Millisecond // how often the watcher looks at its stop flag
MARKER_WAIT :: 5 * time.Minute // for a driver whose marker never appears

Job :: struct {
	marker:       string, // empty starts the delay at once
	delay, wait:  time.Duration, // wait bounds the time for the marker
	// lifetime: owned by the driver, which calls stop before any of them ends.
	cancel:       ^transport.Cancel,
	cancelled_at: ^i64, // nil records nothing; atomic, monotonic nanoseconds
	delaying:     ^u32, // nil signals nothing; atomic, 1 once the delay is waited for
}

// lifetime: the thread reads stop_flag, so a Watcher does not move from start to
// stop.
Watcher :: struct {
	thread:    ^thread.Thread,
	stop_flag: u32, // atomic
	joins:     int, // for the controls
}

Spawn :: proc(job: Job, stop_flag: ^u32) -> ^thread.Thread

spawn_thread :: proc(job: Job, stop_flag: ^u32) -> ^thread.Thread {
	return thread.create_and_start_with_poly_data2(job, stop_flag, watch)
}

// False when no thread could be made; stop is then allowed and does nothing.
start :: proc(w: ^Watcher, job: Job, spawn: Spawn = spawn_thread) -> bool {
	assert(w.thread == nil, "a watcher is started once")
	sync.atomic_store(&w.stop_flag, 0)
	w.thread = spawn(job, &w.stop_flag)
	return w.thread != nil
}

// Ends the watcher and joins it. No cancellation happens after this returns.
stop :: proc(w: ^Watcher) {
	if w.thread == nil {return}
	sync.atomic_store(&w.stop_flag, 1)
	thread.destroy(w.thread)
	w.thread = nil
	w.joins += 1
}

@(private)
watch :: proc(job: Job, stop_flag: ^u32) {
	if job.marker != "" {
		from := time.tick_now()
		for !os.exists(job.marker) {
			if sync.atomic_load(stop_flag) != 0 || time.tick_since(from) >= job.wait {return}
			free_all(context.temp_allocator) // this thread's own
			time.sleep(SLICE)
		}
	}
	from := time.tick_now()
	for {
		if sync.atomic_load(stop_flag) != 0 {return}
		left := job.delay - time.tick_since(from)
		if left <= 0 {break}
		if job.delaying != nil {sync.atomic_store(job.delaying, 1)}
		time.sleep(min(left, SLICE))
	}
	if job.cancelled_at != nil {sync.atomic_store(job.cancelled_at, time.tick_now()._nsec)}
	transport.cancel(job.cancel)
}
