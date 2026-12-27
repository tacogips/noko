package main

// Supplemental research mesh fixtures. Use the public topic and content APIs
// so the test sees real revisions and valid on-disk images.
import kstore "../../../odin/knowledge/store"
import tp "../../../odin/topics"
import tpstore "../../../odin/topics/store"
import wb "../../../odin/workboard"
import board "../../../odin/workboard/store"
import "core:fmt"
import "core:strings"
import "core:sys/posix"

policy_image :: proc(root: string, owner: tp.MainBot_ID, general: bool) {
	fd := open_dir(root, "topics")
	defer posix.close(posix.FD(fd))
	order: tp.Order_Version
	for name in ([2]string{"ops", "general"}) {
		if name == "general" && !general {continue}
		id := topic_of(name)
		result := tpstore.apply(fd, tp.Command{bot = owner, target = id, key = {owner, id, 0},
			order = order, op = tp.Create{title = name}})
		if result.reason != .None {die("policy fixture create: %v", result.reason)}
		view, why := tpstore.get(fd, owner, id)
		if why != .None || view.life != .Active || view.revision != 1 {die("policy fixture readback: %v", why)}
		order = result.order
	}
}

policy_source :: proc(root, kind: string) {
	if kind == "task" {
		s := open_board(root)
		defer board.close(s)
		r := board_apply(s, wb.Create{topic = topic_of("general"), kind = .Task, title = "taskneedle general"})
		fmt.println(u64(r.task))
		return
	}
	s := open_notes(root)
	defer kstore.close(s)
	switch kind {
	case "note":
		ingest(s, 8, "lib", "nb", "topic:general", .Knowledge, "# noteneedle general")
	case "chat":
		ingest(s, 8, "research", "chat-log", "topic:general", .Chat_Log, "# chatneedle general")
	case "cap":
		body, failure := strings.repeat("budgetedge ", 3200, context.allocator)
		if failure != nil {die("policy fixture allocation: %v", failure)}
		defer delete(body)
		doc, concat_failure := strings.concatenate({"# budgetedge\n\n", body, "end"}, context.allocator)
		if concat_failure != nil {die("policy fixture allocation: %v", concat_failure)}
		defer delete(doc)
		ingest(s, 8, "lib", "nb", "topic:ops", .Knowledge, doc)
		ingest(s, 9, "lib", "nb", "topic:general", .Knowledge, "# Lower ranked\n\nbudgetedge")
	case:
		die("unknown research policy source %s", kind)
	}
}
