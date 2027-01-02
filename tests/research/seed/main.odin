// Fixture seeding and independent readback through public package APIs only.
// Every path comes from the command line and names a private fixture directory.
package main

import kn "../../../odin/knowledge"
import kstore "../../../odin/knowledge/store"
import rs "../../../odin/research"
import store "../../../odin/research/store"
import tp "../../../odin/topics"
import tpstore "../../../odin/topics/store"
import wb "../../../odin/workboard"
import board "../../../odin/workboard/store"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

OWNER :: 7

die :: proc(message: string, args: ..any) -> ! {
	fmt.eprintf(message, ..args)
	fmt.eprintln()
	os.exit(1)
}

open_dir :: proc(root, name: string) -> i32 {
	path := strings.clone_to_cstring(fmt.tprintf("%s/%s", root, name))
	fd := i32(posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if fd < 0 {die("cannot open %s", name)}
	return fd
}

topic_of :: proc(text: string) -> wb.Topic_ID {
	id, ok := rs.topic_normalize(text)
	if !ok {die("bad topic %s", text)}
	return id
}

number :: proc(text: string) -> u64 {
	value, ok := strconv.parse_u64_of_base(text, 10)
	if !ok {die("bad number %s", text)}
	return value
}

board_apply :: proc(s: ^board.Store, cmd: wb.Command) -> wb.Result {
	state, why := board.snapshot(s)
	if why != .None {die("board snapshot %v", why)}
	version := state.version
	wb.state_release(&state)
	r := board.apply(s, version, cmd)
	if r.reason != .None {die("board apply %v", r.reason)}
	return r
}

open_board :: proc(root: string) -> ^board.Store {
	s, why := board.open(open_dir(root, "board"))
	if why != .None {die("board open %v", why)}
	return s
}

open_notes :: proc(root: string) -> ^kstore.Store {
	s, why := kstore.open(open_dir(root, "knowledge"))
	if why != .None {die("knowledge open %v", why)}
	return s
}

ingest :: proc(s: ^kstore.Store, id: u64, library, notebook, topic: string, category: kn.Category, markdown: string) {
	state, why := kstore.snapshot(s)
	if why != .None {die("notes snapshot %v", why)}
	version := state.version
	kn.state_release(&state)
	r := kstore.ingest(s, version, kn.System_Grant{trusted = true}, kn.Ingest{
		id = kn.Note_ID(id), library = library, notebook = notebook, topic = topic, category = category, markdown = markdown,
	})
	if r.reason != .None {die("ingest %v", r.reason)}
}

// Topics one, ops, foreign and bare belong to owner 7. bare has no board item.
// Notes are 1 general, 2 ops, 3 foreign and 4 ops chat log. Tasks are 2, 4, 6.
setup :: proc(root: string) {
	topics := open_dir(root, "topics")
	order: tp.Order_Version
	for name in ([4]string{"general", "ops", "foreign", "bare"}) {
		id := topic_of(name)
		r := tpstore.apply(topics, tp.Command{bot = OWNER, target = id, key = {OWNER, id, 0}, order = order, op = tp.Create{title = name}})
		if r.reason != .None {die("topic create %v", r.reason)}
		order = r.order
	}
	b := open_board(root)
	_ = board_apply(b, wb.Create{topic = topic_of("general"), kind = .Task, title = "general evidence task"})
	_ = board_apply(b, wb.Create{topic = topic_of("ops"), kind = .Task, title = "ops evidence task"})
	_ = board_apply(b, wb.Create{topic = topic_of("foreign"), kind = .Task, title = "foreign evidence task"})
	n := open_notes(root)
	ingest(n, 1, "lib", "nb", "topic:general", .Knowledge, "# general evidence note")
	ingest(n, 2, "lib", "nb", "topic:ops", .Knowledge, "# ops evidence note")
	ingest(n, 3, "lib", "nb", "topic:foreign", .Knowledge, "# foreign evidence note")
	ingest(n, 4, "research", "chat-log", "topic:ops", .Chat_Log, "# ops evidence chat")
}

print_notes :: proc(root: string) {
	n := open_notes(root)
	state, why := kstore.snapshot(n)
	if why != .None {die("notes snapshot %v", why)}
	for note in state.notes {
		fmt.printf("%d\t%s\t%s\t%s\t%v\t%q\n", u64(note.id), note.library, note.notebook, note.topic, note.category, note.markdown)
	}
}

// Independent scoped export of protected System material using the public
// knowledge-store read API and one exact read grant.
export_handover :: proc(root, lib, book, topic: string, id: kn.Note_ID) {
	dir := open_dir(root, "knowledge")
	s, why := kstore.open(dir)
	if posix.close(posix.FD(dir)) != .OK || why != .None {die("handover store open")}
	grant := kn.Grant{actor = .User, ops = {.Read, .Read_Content}, scopes = {{lib, book, topic}}}
	note, detail := kstore.detail(s, grant, id)
	if detail != .None {die("handover detail %v", detail)}
	defer kn.summary_release(&note, context.allocator)
	if note.category != .Chat_Log || note.provenance != .System || !note.read_only ||
	   note.revision != 1 || len(note.tags) != 1 || note.tags[0].class != .Custom {
		die("handover has unexpected metadata")
	}
	body, read := kstore.read_markdown(s, grant, id, note.revision)
	if !kstore.close_checked(s) || read != .None {die("handover read %v", read)}
	defer delete(body)
	fmt.printf("%s\t%s\n%s", note.tags[0].custom, note.tags[0].value, body)
}

main :: proc() {
	args := os.args
	if len(args) < 3 {die("usage: seed COMMAND ROOT ...")}
	command, root := args[1], args[2]
	research := fmt.aprintf("%s/store", root)
	switch command {
	case "setup":
		setup(root)
	case "policy-image":
		if len(args) != 5 {die("usage: seed policy-image ROOT OWNER present|absent")}
		policy_image(root, tp.MainBot_ID(number(args[3])), args[4] == "present")
	case "policy":
		if len(args) != 4 {die("usage: seed policy ROOT note|task|chat|cap")}
		policy_source(root, args[3])
	case "notes":
		print_notes(root)
	case "export-handover":
		if len(args) != 7 {die("usage: seed export-handover ROOT LIB BOOK TOPIC ID")}
		export_handover(root, args[3], args[4], args[5], kn.Note_ID(number(args[6])))
	case "foreign-handover":
		if len(args) != 8 {die("usage: seed foreign-handover ROOT ID LIB BOOK TOPIC MARKDOWN")}
		ingest(open_notes(root), number(args[3]), args[4], args[5], args[6], .Chat_Log, args[7])
	case "note":
		// note ROOT ID MARKDOWN: another writer takes a knowledge ID.
		ingest(open_notes(root), number(args[3]), "lib", "nb", "topic:ops", .Knowledge, args[4])
	case "card":
		// card ROOT TOPIC TITLE: an unrelated card through the public board store.
		r := board_apply(open_board(root), wb.Create{topic = topic_of(args[3]), kind = .Task, title = args[4]})
		fmt.println(u64(r.task))
	case "retitle":
		_ = board_apply(open_board(root), wb.Retitle{id = wb.Task_ID(number(args[3])), title = args[4]})
	case "handoff", "fail":
		ref, ok := rs.thread_ref_parse(args[3])
		if !ok {die("bad ref")}
		err: store.Error
		if command == "fail" {
			err = store.mark_failed(research, OWNER, ref)
		} else {
			err = store.create_handoff(research, OWNER, ref, args[4], args[5], 1)
		}
		if err != .None {die("store %v", err)}
	case "link":
		// link ROOT REF TITLE: the recorded publication and hand-back.
		ref, ok := rs.thread_ref_parse(args[3])
		if !ok {die("bad ref")}
		link, found, err := store.link_get(research, OWNER, ref, args[4])
		if err != .None || !found {die("link not found")}
		fmt.printf("%d\t%d\t%s\t%s\t%s\n", link.note_id, link.task_id, link.handback_key, link.handback_text, link.handback_topic)
	case "tomb":
		// tomb ROOT ID: a note that existed under this ID and was deleted.
		n := open_notes(root)
		state, why := kstore.snapshot(n)
		if why != .None {die("notes snapshot %v", why)}
		version := state.version
		kn.state_release(&state)
		id := kn.Note_ID(number(args[3]))
		scopes := []kn.Scope{{library = "lib", notebook = "nb", topic = "topic:ops"}}
		grant := kn.Grant{actor = .User, ops = {.Read, .Create, .Delete}, scopes = scopes}
		made := kstore.apply(n, version, grant, kn.Create{id = id, library = "lib", notebook = "nb", topic = "topic:ops", category = .Knowledge, markdown = "# removed"})
		if made.reason != .None {die("create %v", made.reason)}
		gone := kstore.apply(n, made.version, grant, kn.Delete{id = id, expected_revision = made.revision})
		if gone.reason != .None {die("delete %v", gone.reason)}
	case:
		die("unknown command %s", command)
	}
}
