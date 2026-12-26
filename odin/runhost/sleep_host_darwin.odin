#+build darwin
package runhost

// The sleep effect: waits on the clock of the run deadline and stays
// cancellable.

import "core:mem"
import "core:time"
import fpl "../flowplan"
import fr "../flowrun"

@(private)
SLEEP_POLL_MS :: 20

@(private)
Sleep_Slot :: struct {
	duration_ms: u32,
}

@(private)
sleep_prepare :: proc(s: ^Session, slot_idx: int, step: u32) -> bool {
	if !s.admitted.has {return false}
	handle := &s.admitted.handle
	sv, found := fpl.step(handle, fpl.Step_Index(step))
	if !found {return false}
	view, is_sleep := fpl.sleep(handle, sv.node)
	if !is_sleep {return false}
	slot := s.steps.sleeps[slot_idx]
	if slot == nil {
		err: mem.Allocator_Error
		slot, err = new(Sleep_Slot, s.a)
		if err != nil {return false}
		s.steps.sleeps[slot_idx] = slot
	}
	slot.duration_ms = view.duration_ms
	return true
}

// Runs on the job's worker thread. The stop is tested before the clock, so a
// cancel wins even when the time is already over or the clock is lost.
// No usable clock. A stop that arrived with the loss still wins.
@(private = "file")
sleep_lost :: proc(job: ^fr.Job) {
	if fr.job_cancelled(job) {
		fr.job_command_stopped(job)
		return
	}
	fr.job_command_lost(job, true)
}

@(private)
sleep_work :: proc(ctx: rawptr, job: ^fr.Job) {
	slot := (^Sleep_Slot)(ctx)
	start, known := fr.job_now_ms(job)
	if !known || start > max(u64) - u64(slot.duration_ms) {
		sleep_lost(job)
		return
	}
	due := start + u64(slot.duration_ms)
	for {
		if fr.job_cancelled(job) {
			fr.job_command_stopped(job)
			return
		}
		now, ok := fr.job_now_ms(job)
		if !ok {
			sleep_lost(job)
			return
		}
		if now >= due {break}
		time.sleep(time.Duration(min(due - now, SLEEP_POLL_MS)) * time.Millisecond)
	}
	result := [2]u8{'{', '}'}
	fr.job_command_done(job, result[:], false)
}
