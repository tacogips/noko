package main

// Must not compile. The pool state, its workers and the executor are private.

import "../../../odin/webworkers"

main :: proc() {
	_ = webworkers.apply
	_ = webworkers.spawn_all
	_ = webworkers.worker_main
	state: webworkers.Pool_State
	worker: webworkers.Worker
	_, _ = state, worker
}
