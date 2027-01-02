package main

// Independent public consumer: one full run of the pool without test hooks.

import "core:fmt"
import "core:os"
import "core:time"
import ww "../../../odin/webworkers"

check :: proc(ok: bool, what: string) {
	if !ok {
		fmt.eprintln("consumer failed:", what)
		os.exit(1)
	}
}

wait :: proc(pool: ww.Pool, phase: ww.Phase, completed: u8) -> ww.Snapshot {
	began := time.tick_now()
	for time.tick_since(began) < 10 * time.Second {
		ww.poll(pool)
		view := ww.snapshot(pool)
		if view.phase == phase && view.completed == completed {return view}
		time.sleep(time.Millisecond)
	}
	check(false, "pool did not progress")
	return {}
}

main :: proc() {
	pool, made := ww.create({owner = 7})
	check(made, "create")
	_, written := ww.call(pool, {op = .Write, owner = 7, grant = true, enabled = true, count = 4})
	check(written == .Ok, "write")
	_, started := ww.call(pool, {op = .Start, owner = 7, grant = true})
	check(started == .Pending, "start")
	view := wait(pool, .Running, 1)
	check(view.live == 4 && view.result == 10, "self-check")
	ww.call(pool, {op = .Stop, owner = 7, grant = true})
	view = wait(pool, .Stopped, 1)
	check(view.owned == 0, "stop")
	counts := ww.counts(pool)
	check(counts.spawned == 4 && counts.joined == 4, "joins")
	ww.destroy(&pool)
	fmt.println("webworkers consumer ok")
}
