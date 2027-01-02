// Test-only crash and pause harness for memory retention. Built with
// -define:MEMORY_FAULTS=true, it runs one store operation and either exits
// the whole process at the named barrier, leaving any hot journal on disk, or
// holds the writer lock there until its standard input reaches the end.
// Real noko processes then reopen or contend for the same private store.
//
// usage: harness STORE POINT OP ARGS...
//   POINT is none, after_blob, after_row, after_commit or after_delete,
//   optionally prefixed with hold: to pause instead of exiting. A held run
//   prints one line, held, when it owns the lock.
//   OP is put SCOPE KEY VERB EXPECTED DELIVERY VALUE, stage SCOPE ID VALUE,
//   release SCOPE ID, snapshot SCOPE ID, rebuild or gc-apply TOKEN LIMIT.
package main

import memory "../../../odin/memory"
import store "../../../odin/memory/store"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

point: store.Fault_Point
hold: bool

at_point :: proc(p: store.Fault_Point) -> store.Error {
	if p != point {
		return .None
	}
	if hold {
		msg := "held\n"
		_ = posix.write(1, raw_data(msg), uint(len(msg)))
		buf: [16]u8
		for {
			n := posix.read(0, raw_data(buf[:]), uint(len(buf)))
			if n <= 0 {
				break
			}
		}
		return .None
	}
	posix._exit(77)
}

hex_digest :: proc(s: string) -> (d: memory.Digest, ok: bool) {
	if len(s) != 64 {
		return {}, false
	}
	for i in 0 ..< 32 {
		v, vok := strconv.parse_u64_of_base(s[2 * i:2 * i + 2], 16)
		if !vok {
			return {}, false
		}
		d[i] = u8(v)
	}
	return d, true
}

finish :: proc(err: store.Error) {
	if err != .None {
		fmt.eprintln("harness error", err)
		os.exit(1)
	}
	fmt.println("ok")
}

main :: proc() {
	args := os.args
	if len(args) < 4 {
		fmt.eprintln("usage: harness STORE POINT OP ARGS")
		os.exit(2)
	}
	name := args[2]
	if strings.has_prefix(name, "hold:") {
		hold = true
		name = name[5:]
	}
	switch name {
	case "after_blob":
		point = .After_Blob
	case "after_row":
		point = .After_Row
	case "after_commit":
		point = .After_Commit
	case "after_delete":
		point = .After_Delete
	case "none":
	case:
		os.exit(2)
	}
	if name != "none" {
		store.hook = at_point
	}
	root := args[1]
	switch args[3] {
	case "put":
		if len(args) != 10 {
			os.exit(2)
		}
		verb: memory.Verb
		switch args[6] {
		case "put":
			verb = .Put
		case "update":
			verb = .Update
		case "delete":
			verb = .Delete
		case:
			os.exit(2)
		}
		expected, ok := strconv.parse_u64(args[7])
		if !ok {
			os.exit(2)
		}
		req := memory.Request{scope = args[4], key = args[5], delivery = args[8], verb = verb, expected = expected}
		_, _, err := store.mutate(root, req, transmute([]u8)args[9])
		finish(err)
	case "stage":
		if len(args) != 7 {
			os.exit(2)
		}
		_, err := store.stage(root, args[4], args[5], transmute([]u8)args[6])
		finish(err)
	case "release":
		if len(args) != 6 {
			os.exit(2)
		}
		finish(store.release(root, args[4], args[5]))
	case "snapshot":
		if len(args) != 6 {
			os.exit(2)
		}
		_, _, _, err := store.snapshot(root, args[4], args[5])
		finish(err)
	case "rebuild":
		_, err := store.rebuild(root)
		finish(err)
	case "gc-apply":
		if len(args) != 6 {
			os.exit(2)
		}
		token, tok := hex_digest(args[4])
		limit, lok := strconv.parse_int(args[5])
		if !tok || !lok {
			os.exit(2)
		}
		plan, err := store.gc_apply(root, token, {}, false, limit)
		store.destroy_plan(plan)
		finish(err)
	case:
		os.exit(2)
	}
}
