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

import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import kn "../../../odin/knowledge"
import kstore "../../../odin/knowledge/store"
import wb "../../../odin/workboard"
import board "../../../odin/workboard/store"

failed := false

// The caller owns the builder and borrows its text through apply.
unescape :: proc(s: string) -> (strings.Builder, bool) {
	b, err := strings.builder_make(0, len(s))
	if err != .None {return {}, false}
	// Each input byte contributes at most one output byte.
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
	return b, true
}

open_dir :: proc(path: string) -> i32 {
	name, err := strings.clone_to_cstring(path)
	if err != .None {
		fmt.eprintln("fixture: cannot allocate directory path")
		return -1
	}
	defer delete(name)
	fd := i32(posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if fd < 0 {
		fmt.eprintln("fixture: cannot open", path)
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
	controlled := false
	when board.READ_BARRIER {
		controlled = len(os.args) == 7 && os.args[4] == "--snapshot-handshake"
	}
	if len(os.args) != 4 && !controlled {
		fmt.eprintln("usage: fixture BOARD_DIR KNOWLEDGE_DIR SPEC_FILE")
		os.exit(2)
	}
	if !run_fixture(controlled) {os.exit(1)}
}

pipe_byte :: proc(fd: posix.FD, byte: ^u8, events: posix.Poll_Event, started: time.Tick) -> int {
	for {
		left := 120 * time.Second - time.tick_since(started)
		if left <= 0 {return -1}
		p := posix.pollfd{fd = fd, events = events}
		n := posix.poll(&p, 1, c.int(time.duration_milliseconds(left)) + 1)
		if n < 0 && posix.errno() == .EINTR {continue}
		if n != 1 {return -1}
		count := posix.read(fd, byte, 1) if events == {.IN} else posix.write(fd, byte, 1)
		if count < 0 && posix.errno() == .EINTR {continue}
		return int(count)
	}
}

when board.READ_BARRIER {
	Snapshot_Handshake :: struct {
		store: ^board.Store,
		ready, release: posix.FD,
		completed: bool,
	}

	pipe_fd :: proc(arg: string) -> (posix.FD, bool) {
		n, ok := strconv.parse_int(arg)
		if !ok || n < 3 || n > int(max(i32)) {return -1, false}
		fd := posix.FD(n)
		st: posix.stat_t
		return fd, posix.fstat(fd, &st) == .OK && posix.S_ISFIFO(st.st_mode)
	}

	handshake_phase :: proc(h: ^Snapshot_Handshake, ready, release: u8, started: time.Tick) -> bool {
		sent, received := ready, u8(0)
		return pipe_byte(h.ready, &sent, {.OUT}, started) == 1 &&
			pipe_byte(h.release, &received, {.IN}, started) == 1 && received == release
	}

	snapshot_handshake :: proc(ctx: rawptr) {
		h := cast(^Snapshot_Handshake)ctx
		started := time.tick_now()
		if board.lock(h.store) != .None {return}
		locked := handshake_phase(h, 'L', 'U', started)
		board.unlock(h.store)
		if !locked {return}
		ready, release: u8 = 'R', 0
		if pipe_byte(h.ready, &ready, {.OUT}, started) != 1 {return}
		closed := posix.close(h.ready) == .OK
		h.ready = -1
		if !closed || pipe_byte(h.release, &release, {.IN}, started) != 1 || release != 'G' {return}
		// The parent closes its release pipe after G. Anything else is a fault.
		extra: u8
		h.completed = pipe_byte(h.release, &extra, {.IN}, started) == 0
	}
}

run_fixture :: proc(controlled: bool) -> bool {
	when board.READ_BARRIER {
		h: Snapshot_Handshake
		pipes_open := false
		defer if pipes_open {
			if h.ready >= 0 && posix.close(h.ready) != .OK {fmt.eprintln("fixture: cannot close ready pipe")}
			if posix.close(h.release) != .OK {fmt.eprintln("fixture: cannot close release pipe")}
		}
		if controlled {
			ready, ready_ok := pipe_fd(os.args[5])
			release, release_ok := pipe_fd(os.args[6])
			if !ready_ok || !release_ok || ready == release {
				fmt.eprintln("fixture: invalid handshake descriptors")
				return false
			}
			h.ready, h.release = ready, release
			pipes_open = true
			if posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN) == auto_cast posix.SIG_ERR {
				fmt.eprintln("fixture: cannot ignore SIGPIPE")
				return false
			}
		}
	}
	data, rerr := os.read_entire_file(os.args[3], context.allocator)
	if rerr != nil {
		fmt.eprintln("fixture: cannot read spec")
		return false
	}
	defer delete(data)
	lines, lines_err := strings.split_lines(string(data))
	if lines_err != .None {
		fmt.eprintln("fixture: cannot allocate spec lines")
		return false
	}
	defer delete(lines)
	if controlled {
		line_count := 0
		for line in lines {
			if line == "" {continue}
			fields, err := strings.split(line, "\t")
			defer delete(fields)
			if err != .None || len(fields) != 3 || fields[0] != "task" || fields[2] == "" {
				fmt.eprintln("fixture: handshake requires one task")
				return false
			}
			line_count += 1
		}
		if line_count != 1 {
			fmt.eprintln("fixture: handshake requires one task")
			return false
		}
	}
	bfd := open_dir(os.args[1])
	if bfd < 0 {return false}
	defer if posix.close(posix.FD(bfd)) != .OK {fmt.eprintln("fixture: cannot close board directory")}
	kfd := open_dir(os.args[2])
	if kfd < 0 {return false}
	defer if posix.close(posix.FD(kfd)) != .OK {fmt.eprintln("fixture: cannot close knowledge directory")}
	bs, bwhy := board.open(bfd)
	defer board.close(bs)
	ks, kwhy := kstore.open(kfd)
	defer if ks != nil {kstore.close(ks)}
	if bwhy != .None || kwhy != .None {
		fmt.eprintln("fixture: stores refused", bwhy, kwhy)
		return false
	}
	when board.READ_BARRIER {
		if controlled {h.store = bs}
	}
	tasks: [dynamic]wb.Task_ID
	defer delete(tasks)
	existing, existing_why := board.snapshot(bs)
	for &t in existing.tasks {
		if t.kind == .Task {
			if _, err := append(&tasks, t.id); err != .None {
				wb.state_release(&existing)
				fmt.eprintln("fixture: cannot record task ordinal")
				return false
			}
		}
	}
	wb.state_release(&existing)
	if controlled && existing_why != .None {
		fmt.eprintln("fixture: cannot discover task ordinals", existing_why)
		return false
	}
	for line in lines {
		if len(line) == 0 {continue}
		f, fields_err := strings.split(line, "\t")
		if fields_err != .None {
			fmt.eprintln("fixture: cannot allocate spec fields")
			return false
		}
		defer delete(f)
		switch f[0] {
		case "task":
			topic, tok := wb.topic_make(f[1])
			if !tok {
				fmt.println("bad topic")
				failed = true
				continue
			}
			when board.READ_BARRIER {
				// lifetime: the synchronous snapshot uses h only until it returns.
				if controlled {board.set_read_barrier(bs, snapshot_handshake, &h)}
			}
			snap, snap_why := board.snapshot(bs)
			version := snap.version
			wb.state_release(&snap)
			when board.READ_BARRIER {
				if controlled {
					board.set_read_barrier(bs, nil, nil)
					ready_closed := h.ready < 0 || posix.close(h.ready) == .OK
					release_closed := posix.close(h.release) == .OK
					pipes_open = false
					if !h.completed || !ready_closed || !release_closed {
						fmt.eprintln("fixture: snapshot handshake failed")
						return false
					}
				}
			}
			if controlled && snap_why != .None {
				fmt.eprintln("fixture: version snapshot refused", snap_why)
				return false
			}
			title, ok := unescape(f[2])
			if !ok {
				fmt.eprintln("fixture: cannot allocate title")
				return false
			}
			defer strings.builder_destroy(&title)
			r := board.apply(bs, version, wb.Create{topic = topic, kind = .Task, title = strings.to_string(title)})
			if !controlled {
				if _, err := append(&tasks, r.task); err != .None {
					fmt.eprintln("fixture: cannot record task ordinal")
					return false
				}
			}
			report(r.reason == .None, fmt.tprint(r.reason), u64(r.task))
		case "comment":
			n, _ := strconv.parse_int(f[1])
			if n < 1 || n > len(tasks) {
				fmt.println("task ordinal out of range")
				failed = true
				continue
			}
			snap, _ := board.snapshot(bs)
			body, ok := unescape(f[2])
			if !ok {
				wb.state_release(&snap)
				fmt.eprintln("fixture: cannot allocate comment")
				return false
			}
			defer strings.builder_destroy(&body)
			r := board.apply(bs, snap.version, wb.Add_Comment{task = tasks[n - 1], body = strings.to_string(body)})
			wb.state_release(&snap)
			report(r.reason == .None, fmt.tprint(r.reason), u64(r.comment))
		case "retitle":
			n, _ := strconv.parse_int(f[1])
			snap, _ := board.snapshot(bs)
			title, ok := unescape(f[2])
			if !ok {
				wb.state_release(&snap)
				fmt.eprintln("fixture: cannot allocate title")
				return false
			}
			defer strings.builder_destroy(&title)
			r := board.apply(bs, snap.version, wb.Retitle{id = tasks[n - 1], title = strings.to_string(title)})
			wb.state_release(&snap)
			report(r.reason == .None, fmt.tprint(r.reason))
		case "note", "edit", "delete":
			note_command(ks, f)
		case:
			fmt.println("unknown command")
			failed = true
		}
	}
	return !failed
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
		markdown, ok := unescape(f[4])
		if !ok {
			report(false, "cannot allocate markdown")
			return
		}
		defer strings.builder_destroy(&markdown)
		r := kstore.apply(ks, version, grant_for(topic, scopes[:]), kn.Create{id = kn.Note_ID(id64), library = "lib", notebook = "book", topic = topic, category = .Knowledge, tags = tags_of(f[3]), markdown = strings.to_string(markdown)})
		report(r.reason == .None, fmt.tprint(r.reason))
	case "edit":
		rev, _ := strconv.parse_u64(f[2])
		topic := topic_of(f[3])
		scopes := [1]kn.Scope{{library = "lib", notebook = "book", topic = topic}}
		markdown, ok := unescape(f[4])
		if !ok {
			report(false, "cannot allocate markdown")
			return
		}
		defer strings.builder_destroy(&markdown)
		r := kstore.apply(ks, version, grant_for(topic, scopes[:]), kn.Edit{id = kn.Note_ID(id64), expected_revision = rev, topic = topic, markdown = strings.to_string(markdown)})
		report(r.reason == .None, fmt.tprint(r.reason))
	case "delete":
		rev, _ := strconv.parse_u64(f[2])
		topic := topic_of(f[3])
		scopes := [1]kn.Scope{{library = "lib", notebook = "book", topic = topic}}
		r := kstore.apply(ks, version, grant_for(topic, scopes[:]), kn.Delete{id = kn.Note_ID(id64), expected_revision = rev})
		report(r.reason == .None, fmt.tprint(r.reason))
	}
}
