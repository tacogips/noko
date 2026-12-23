// Single-operation worker used by the process tests in tests/topics/check.py.
// It prints one result line and exits, so Python can race, kill and restart it
// against a private directory. It owns nothing outside the directory it is given.
//
//   worker DIR init TOPIC TITLE ORDER
//   worker DIR get TOPIC
//   worker DIR list
//   worker DIR history TOPIC AFTER
//   worker DIR receipt TOPIC REV REQ
//   worker DIR pause|resume|settle|archive TOPIC REV
//   worker DIR snooze TOPIC REV NOW UNTIL
//   worker DIR admit TOPIC REV REQ [CUT [die]]
//   worker DIR admit-retry TOPIC REV REQ   (retries Busy up to 2000 times)
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:sys/posix"
import "core:time"
import tp "../../../odin/topics"
import store "../../../odin/topics/store"
import wb "../../../odin/workboard"

BOT :: tp.MainBot_ID(42)

num :: proc(s: string) -> u64 {
	v, ok := strconv.parse_u64(s)
	if !ok {
		fmt.eprintln("bad number", s)
		os.exit(2)
	}
	return v
}

topic :: proc(s: string) -> tp.Topic_ID {
	t, ok := wb.topic_make(s)
	if !ok {
		fmt.eprintln("bad topic", s)
		os.exit(2)
	}
	return t
}

main :: proc() {
	args := os.args
	if len(args) < 3 {os.exit(2)}
	fd := i32(posix.open(fmt.ctprintf("%s", args[1]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if fd < 0 {
		fmt.eprintln("open dir failed")
		os.exit(2)
	}
	cmd := args[2]
	switch cmd {
	case "init":
		id := topic(args[3])
		r := store.apply(fd, tp.Command{bot = BOT, target = id, key = tp.Key{BOT, id, 0}, order = tp.Order_Version(num(args[5])), op = tp.Create{title = args[4]}})
		fmt.printfln("reason=%v revision=%d order=%d", r.reason, r.view.revision, r.order)
	case "get":
		v, why := store.get(fd, BOT, topic(args[3]))
		fmt.printfln("reason=%v revision=%d life=%v title=%s", why, v.revision, v.life, tp.view_title(&v))
	case "list":
		out: [tp.MAX_TOPICS]tp.View
		n, why := store.list(fd, BOT, &out)
		fmt.printfln("reason=%v count=%d", why, n)
		for i in 0 ..< n {fmt.printfln("%s %v %d", wb.topic_string(&out[i].id), out[i].life, out[i].revision)}
	case "history":
		id := topic(args[3])
		p := store.history(fd, id, tp.Cursor{BOT, id, tp.Sequence(num(args[4]))}, 32)
		fmt.printfln("reason=%v count=%d cursor=%d oldest=%d", p.reason, p.n, p.cursor, p.oldest)
		for i in 0 ..< int(p.n) {fmt.printfln("%d %v %d %d", p.events[i].seq, p.events[i].kind, p.events[i].revision, p.events[i].arg)}
	case "receipt":
		id := topic(args[3])
		rs, why := store.receipt(fd, BOT, id, tp.Key{BOT, id, tp.Revision(num(args[4]))}, tp.Request_ID(num(args[5])))
		fmt.printfln("reason=%v state=%v", why, rs)
	case "pause", "resume", "settle", "archive", "snooze":
		id := topic(args[3])
		op: tp.Op
		switch cmd {
		case "pause": op = tp.Pause{}
		case "resume": op = tp.Resume{now = 0}
		case "settle": op = tp.Settle{}
		case "archive": op = tp.Archive{}
		case "snooze": op = tp.Snooze{now = tp.Tick(num(args[5])), until = tp.Tick(num(args[6]))}
		}
		r: tp.Result
		for _ in 0 ..< 2000 {
			r = store.apply(fd, tp.Command{bot = BOT, target = id, key = tp.Key{BOT, id, tp.Revision(num(args[4]))}, op = op})
			if r.reason != .Busy {break}
			time.sleep(time.Millisecond)
		}
		fmt.printfln("reason=%v revision=%d", r.reason, r.view.revision)
	case "admit", "admit-retry":
		id := topic(args[3])
		opts: store.Options
		if len(args) > 6 {opts.cut = int(num(args[6]))}
		opts.die = len(args) > 7 && args[7] == "die"
		tries := cmd == "admit-retry" ? 2000 : 1
		r: tp.Admit_Result
		for _ in 0 ..< tries {
			r = store.admit(fd, BOT, id, tp.Key{BOT, id, tp.Revision(num(args[4]))}, tp.Request_ID(num(args[5])), context.allocator, opts)
			if r.reason != .Busy {break}
			time.sleep(time.Millisecond)
		}
		fmt.printfln("reason=%v fresh=%v life=%v", r.reason, r.fresh, r.life)
	case:
		os.exit(2)
	}
}
