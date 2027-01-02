package catalog

import "base:runtime"
import "core:time"
import "base:intrinsics"

// Guard lives on the caller's stack only while SQLite has its callback installed.
@(private)
Operation_Guard :: struct {
 started, last, deadline: time.Tick,
 stop: proc() -> bool,
 cancelled: ^u32,
 failure: Error,
}

@(private)
guard_check :: proc(g: ^Operation_Guard) -> Error {
 if g.failure != .None { return g.failure }
 if (g.stop != nil && g.stop()) || (g.cancelled != nil && intrinsics.atomic_load(g.cancelled) != 0) { g.failure = .Cancelled; return g.failure }
 now := time.tick_now()
 if time.tick_diff(g.last, now) < 0 || time.tick_diff(g.started, now) >= 5*time.Second ||
    (g.deadline != {} && time.tick_diff(now, g.deadline) <= 0) { g.failure = .Deadline }
 g.last = now
 return g.failure
}

@(private)
sql_progress :: proc "c" (arg: rawptr) -> i32 {
 context = runtime.default_context()
 if guard_check((^Operation_Guard)(arg)) != .None { return 1 }
 return 0
}

@(private)
sql_commit_hook :: proc "c" (arg: rawptr) -> i32 {
 context = runtime.default_context()
 if guard_check((^Operation_Guard)(arg)) != .None { return 1 }
 return 0
}
