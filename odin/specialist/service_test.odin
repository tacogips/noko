#+test
package specialist

import "core:testing"

@(test)
only_unstarted_cancels_settle :: proc(t: ^testing.T) {
	for state in Task_State {
		for started in ([2]bool{false, true}) {
			want := state == .Cancel_Requested && !started
			testing.expect_value(t, cancel_settle_admit(state, started), want)
		}
	}
}

@(test)
service_passes_follow_the_mark :: proc(t: ^testing.T) {
	s: Service
	testing.expect_value(t, service_step(&s, 5, 7), Service_Action.Begin)
	testing.expect(t, s.retrying)
	testing.expect_value(t, service_step(&s, 5, 8), Service_Action.Continue)
	service_pass_end(&s)
	// The pass began at mark 7, so mark 8 starts another one.
	testing.expect_value(t, service_step(&s, 6, 8), Service_Action.Begin)
	testing.expect(t, !s.retrying)
	service_pass_end(&s)
	testing.expect_value(t, service_step(&s, 7, 8), Service_Action.Wait)
}

@(test)
service_retries_on_its_own_clock :: proc(t: ^testing.T) {
	s: Service
	testing.expect_value(t, service_step(&s, 1000, 1), Service_Action.Begin)
	service_pass_end(&s)
	testing.expect_value(t, service_step(&s, 0, 1), Service_Action.Wait)
	testing.expect_value(t, service_step(&s, 30_999, 1), Service_Action.Wait)
	testing.expect_value(t, service_step(&s, 31_000, 1), Service_Action.Begin)
	testing.expect(t, s.retrying)

	// A store that changes every second does not postpone the retry.
	busy: Service
	testing.expect_value(t, service_step(&busy, 1000, 1), Service_Action.Begin)
	service_pass_end(&busy)
	first_retry: u64
	for second in u64(2) ..= 40 {
		now := second * 1000
		testing.expect_value(t, service_step(&busy, now, i64(second)), Service_Action.Begin)
		if busy.retrying && first_retry == 0 {first_retry = now}
		service_pass_end(&busy)
	}
	testing.expect_value(t, first_retry, u64(31_000))
}

@(test)
settle_is_due_once_per_mark :: proc(t: ^testing.T) {
	s: Service
	testing.expect(t, service_settle_due(&s, 0))
	testing.expect(t, !service_settle_due(&s, 0))
	testing.expect(t, service_settle_due(&s, 1))
	testing.expect_value(t, service_step(&s, 0, 1), Service_Action.Begin)
	testing.expect(t, service_settle_due(&s, 2))
}

@(private = "file")
held_key :: proc(n: int) -> (key: [32]u8) {
	key[0], key[1] = u8(n), u8(n >> 8)
	return
}

@(test)
held_jobs_are_reported_once :: proc(t: ^testing.T) {
	h: Holds
	testing.expect_value(t, holds_put(&h, held_key(1), 10, 1), Hold_Result.New)
	testing.expect_value(t, holds_put(&h, held_key(1), 10, 1), Hold_Result.Known)
	testing.expect_value(t, holds_put(&h, held_key(1), 11, 1), Hold_Result.New)
	testing.expect(t, holds_skip(&h, held_key(1), 2, false))
	testing.expect(t, !holds_skip(&h, held_key(1), 3, true))
	testing.expect(t, !holds_skip(&h, held_key(2), 3, false))
}

@(test)
held_table_is_bounded_and_swept :: proc(t: ^testing.T) {
	h: Holds
	for n in 0 ..< 256 {
		testing.expect_value(t, holds_put(&h, held_key(n), 1, 1), Hold_Result.New)
	}
	testing.expect_value(t, holds_put(&h, held_key(256), 1, 1), Hold_Result.Full)
	testing.expect_value(t, h.count, 256)
	testing.expect(t, holds_skip(&h, held_key(0), 2, false))
	testing.expect(t, holds_skip(&h, held_key(255), 2, false))
	holds_sweep(&h, 2)
	testing.expect_value(t, h.count, 2)
	testing.expect(t, holds_skip(&h, held_key(0), 3, false))
	testing.expect(t, holds_skip(&h, held_key(255), 3, false))
	testing.expect_value(t, holds_put(&h, held_key(256), 1, 3), Hold_Result.New)
}
