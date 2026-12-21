// Store fixture writer for the search CLI checks. It builds committed workboard
// and knowledge stores only through their public store APIs, from a line spec
// authored by the independent Python generator (never by odin/searchcli).
//
// usage: fixture BOARD_DIR KNOWLEDGE_DIR SPEC_FILE
//
// BOARD_DIR and KNOWLEDGE_DIR are existing private (0700) directories. Spec
// lines, fields separated by one TAB, text with \n and \\ escapes:
//   task    TOPIC TITLE            -> task number n = 1, 2, ... in order
//   comment N BODY                 -> comment on task number N
//   retitle N TITLE
//   note    ID TOPIC|- TAGS MARKDOWN     (TAGS: - or class:value[,class:value])
//   edit    ID REVISION TOPIC|- MARKDOWN
//   delete  ID REVISION TOPIC|-
// Prints one line per command ("ok" or the failing reason) and exits 1 on any
// failure.
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import kn "../../../odin/knowledge"
import kstore "../../../odin/knowledge/store"
import wb "../../../odin/workboard"
import board "../../../odin/workboard/store"

failed := false

unescape :: proc(s: string) -> string {
	b := strings.builder_make()
	i := 0
	for i < len(s) {
		if s[i] == '\\' && i + 1 < len(s) {
			switch s[i + 1] {
			case 'n': strings.write_byte(&b, '\n')
			case 't': strings.write_byte(&b, '\t')
			case '\\': strings.write_byte(&b, '\\')
			case: strings.write_byte(&b, s[i + 1])
			}
			i += 2
			continue
		}
		strings.write_byte(&b, s[i])
		i += 1
	}
	return strings.to_string(b)
}

open_dir :: proc(path: string) -> i32 {
	fd := i32(posix.open(strings.clone_to_cstring(path), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if fd < 0 {
		fmt.eprintln("fixture: cannot open", path)
		os.exit(1)
	}
	return fd
}

topic_of :: proc(s: string) -> Maybe(string) {
	if s == "-" {return nil}
	return s
}

tags_of :: proc(s: string) -> []kn.Tag {
	if s == "-" {return nil}
	parts := strings.split(s, ",")
	out := make([]kn.Tag, len(parts))
	for p, i in parts {
		kv := strings.split(p, ":")
		cls: kn.Tag_Class
		custom := ""
		switch kv[0] {
		case "topic": cls = .Topic
		case "category": cls = .Category
		case "decision": cls = .Decision
		case "person": cls = .Person
		case "event": cls = .Event
		case:
			cls = .Custom
			custom = kv[0]
		}
		out[i] = kn.Tag{class = cls, custom = custom, value = kv[1]}
	}
	return out
}

grant_for :: proc(topic: Maybe(string), scopes: []kn.Scope) -> kn.Grant {
	_ = topic
	return kn.Grant{actor = .User, ops = {.List, .Read, .Read_Content, .Create, .Edit, .Delete}, scopes = scopes}
}

main :: proc() {
	if len(os.args) != 4 {
		fmt.eprintln("usage: fixture BOARD_DIR KNOWLEDGE_DIR SPEC_FILE")
		os.exit(2)
	}
	bfd, kfd := open_dir(os.args[1]), open_dir(os.args[2])
	bs, bwhy := board.open(bfd)
	ks, kwhy := kstore.open(kfd)
	if bwhy != .None || kwhy != .None {
		fmt.eprintln("fixture: stores refused", bwhy, kwhy)
		os.exit(1)
	}
	data, rerr := os.read_entire_file(os.args[3], context.allocator)
	if rerr != nil {
		fmt.eprintln("fixture: cannot read spec")
		os.exit(1)
	}
	tasks: [dynamic]wb.Task_ID
	existing, _ := board.snapshot(bs)
	for &t in existing.tasks {
		if t.kind == .Task {append(&tasks, t.id)}
	}
	wb.state_release(&existing)
	for line in strings.split_lines(string(data)) {
		if len(line) == 0 {continue}
		f := strings.split(line, "\t")
		defer delete(f)
		switch f[0] {
		case "task":
			topic, tok := wb.topic_make(f[1])
			if !tok {
				fmt.println("bad topic")
				failed = true
				continue
			}
			snap, _ := board.snapshot(bs)
			r := board.apply(bs, snap.version, wb.Create{topic = topic, kind = .Task, title = unescape(f[2])})
			wb.state_release(&snap)
			append(&tasks, r.task)
			report(r.reason == .None, fmt.tprint(r.reason), u64(r.task))
		case "comment":
			n, _ := strconv.parse_int(f[1])
			if n < 1 || n > len(tasks) {
				fmt.println("task ordinal out of range")
				failed = true
				continue
			}
			snap, _ := board.snapshot(bs)
			r := board.apply(bs, snap.version, wb.Add_Comment{task = tasks[n - 1], body = unescape(f[2])})
			wb.state_release(&snap)
			report(r.reason == .None, fmt.tprint(r.reason), u64(r.comment))
		case "retitle":
			n, _ := strconv.parse_int(f[1])
			snap, _ := board.snapshot(bs)
			r := board.apply(bs, snap.version, wb.Retitle{id = tasks[n - 1], title = unescape(f[2])})
			wb.state_release(&snap)
			report(r.reason == .None, fmt.tprint(r.reason))
		case "note", "edit", "delete":
			note_command(ks, f)
		case:
			fmt.println("unknown command")
			failed = true
		}
	}
	board.close(bs)
	kstore.close(ks)
	if failed {os.exit(1)}
}

report :: proc(ok: bool, reason: string, id: u64 = 0) {
	if ok {
		fmt.println("ok", id)
	} else {
		fmt.println(reason)
		failed = true
	}
}

note_command :: proc(ks: ^kstore.Store, f: []string) {
	snap, _ := kstore.snapshot(ks)
	version := snap.version
	kn.state_release(&snap)
	id64, _ := strconv.parse_u64(f[1])
	switch f[0] {
	case "note":
		topic := topic_of(f[2])
		scopes := [1]kn.Scope{{library = "lib", notebook = "book", topic = topic}}
		r := kstore.apply(ks, version, grant_for(topic, scopes[:]), kn.Create{id = kn.Note_ID(id64), library = "lib", notebook = "book", topic = topic, category = .Knowledge, tags = tags_of(f[3]), markdown = unescape(f[4])})
		report(r.reason == .None, fmt.tprint(r.reason))
	case "edit":
		rev, _ := strconv.parse_u64(f[2])
		topic := topic_of(f[3])
		scopes := [1]kn.Scope{{library = "lib", notebook = "book", topic = topic}}
		r := kstore.apply(ks, version, grant_for(topic, scopes[:]), kn.Edit{id = kn.Note_ID(id64), expected_revision = rev, topic = topic, markdown = unescape(f[4])})
		report(r.reason == .None, fmt.tprint(r.reason))
	case "delete":
		rev, _ := strconv.parse_u64(f[2])
		topic := topic_of(f[3])
		scopes := [1]kn.Scope{{library = "lib", notebook = "book", topic = topic}}
		r := kstore.apply(ks, version, grant_for(topic, scopes[:]), kn.Delete{id = kn.Note_ID(id64), expected_revision = rev})
		report(r.reason == .None, fmt.tprint(r.reason))
	}
}
