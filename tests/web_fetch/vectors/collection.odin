package main

import "core:fmt"
import adapter "../transition"

collection_rows :: proc(label: string, ops: []string, repeat := 1) {
	fmt.printfln("case %s", label)
	r: adapter.Runner
	adapter.print_row(&r, adapter.apply(&r, "init", 0, 0))
	for _ in 0..<repeat {
		for name in ops {
			op := name
			ticket := int(r.value.revision)
			shape := 0
			switch op {
			case "overflow": op = "commit"; shape = 1
			case "large": op = "commit"; shape = 2
			case "stale": op = "publish"; ticket -= 1
			}
			if op == "commit" || op == "retry" || op == "redirect" {
				adapter.apply(&r, "dispatch", ticket, 0)
			}
			decision := adapter.apply(&r, op, ticket, shape)
			adapter.print_row(&r, decision)
		}
	}
}

collection_vectors :: proc() {
	collection_rows("cycle", {"reserve", "commit"}, 4)
	collection_rows("queue-overflow", {"reserve", "overflow"})
	collection_rows("byte-exhaustion", {"reserve", "large", "reserve", "large", "reserve", "large", "reserve"})
	collection_rows("stopped-stale", {"reserve", "stale", "stop", "stale", "commit", "reserve"})
	collection_rows("request-slot-sixteen",
	                {"reserve", "retry", "reserve", "redirect", "reserve", "retry", "reserve", "commit"}, 4)
}
