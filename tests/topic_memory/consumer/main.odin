// External adapter consumer. No actual credentials, provider or UI.
package main

import "core:os"
import "core:strings"
import "core:sys/posix"
import sc "../../../odin/searchcli"
import tm "../../../odin/topicmemory"
import tp "../../../odin/topics"
import wb "../../../odin/workboard"

Control :: struct {
	mode: string,
	active: bool,
	index_path: string,
}

literal :: "sample-registered-secret"
literals := [1]string{literal}

allowed :: proc(data: rawptr, key: tp.Key, _: tm.Action, _: tm.Origin) -> bool {
	c := (^Control)(data)
	topic := key.topic
	return c.active && (c.mode != "narrow" || wb.topic_string(&topic) == "topic:a")
}

phase :: proc(data: rawptr, p: sc.Phase) {
	c := (^Control)(data)
	if c.mode == "revoke" && p == .Before_Publish {c.active = false}
	if c.mode == "unname" && p == .Built {
		path := c.index_path
		from, a := strings.concatenate({path, "/topic-memory-index-v1/gen-1"})
		if a != nil {os.exit(3)}
		defer delete(from)
		to, b := strings.concatenate({path, "/topic-memory-index-v1/moved"})
		if b != nil {os.exit(3)}
		defer delete(to)
		src, s := strings.clone_to_cstring(from)
		if s != nil {os.exit(3)}
		defer delete(src)
		dst, d := strings.clone_to_cstring(to)
		if d != nil {os.exit(3)}
		defer delete(dst)
		if posix.rename(src, dst) != 0 {os.exit(3)}
	}
}

cut :: proc(data: rawptr, p: tm.Publish_Phase) -> bool {
	c := (^Control)(data)
	if (c.mode == "precut" && p == .Before_Rename) ||
	   (c.mode == "postcut" && p == .After_Rename) {posix._exit(87)}
	return c.mode == "sync" && p == .Sync
}

main :: proc() {
	if len(os.args) < 3 {os.exit(2)}
	mode := os.args[1]
	c := Control{mode = mode, active = true}
	redactor := tm.Redactor{literals[:]}
	opts := tm.Run_Options{redactor, {&c, allowed}, {&c, cut}}
	args := os.args[2:]
	result: int
	switch mode {
	case "review":
		result = tm.run_review(args, 0, 1, 2, opts, context.allocator)
	case "revoke", "narrow", "search", "missing-authority", "unname":
		for word, i in args {
			if word == "--index" && i+1 < len(args) {c.index_path = args[i+1]; break}
		}
		host := sc.Host{data = &c, phase = phase, topic_memory_allows = allowed, topic_memory_redactor = redactor}
		if mode == "missing-authority" {host.topic_memory_allows = nil}
		result = sc.run_index(args, 1, 2, context.allocator, &host)
	case "memory", "precut", "postcut", "sync":
		result = tm.run_local(args, 0, 1, 2, opts, context.allocator)
	case: result = 2
	}
	os.exit(result)
}
