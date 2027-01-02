#+test
package connector_gmailwrite

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:testing"
import gmail "../gmail"
import registry "../registry"

@(private = "file")
split :: proc(line: string) -> []string {
	return strings.split(line, " ", context.temp_allocator)
}

@(private = "file")
parsed :: proc(line: string) -> (Request, gmail.Status) {
	return parse(split(line), "google-personal")
}

@(test)
routes_take_their_own_flags :: proc(t: ^testing.T) {
	Case :: struct {
		line:  string,
		op:    Operation,
		wrong: string, // a flag of another command
	}
	cases := [?]Case {
		{"drafts list --first 3 --after n --q x --account work", .Drafts_List, "--id d1"},
		{"draft get --id d1", .Draft_Get, "--mail m.json"},
		{"draft create --mail m.json --thread t1 --attach a --attach b", .Draft_Create, "--allow-send"},
		{"draft update --id d1 --mail m.json --thread t1 --attach a", .Draft_Update, "--as-attachment"},
		{"draft delete --id d1", .Draft_Delete, "--thread t1"},
		{"draft reply --message m1 --mail m.json --attach a", .Draft_Reply, "--thread t1"},
		{"draft forward --message m1 --mail m.json --as-attachment --attach a", .Draft_Forward, "--id d1"},
		{"send message --mail m.json --thread t1 --attach a --allow-send", .Send_Message, "--message m1"},
		{"send reply --message m1 --mail m.json --attach a --allow-send", .Send_Reply, "--thread t1"},
		{"send forward --message m1 --mail m.json --as-attachment --attach a --allow-send", .Send_Forward, "--id d1"},
		{"send draft --id d1 --allow-send", .Send_Draft, "--mail m.json"},
	}
	for c in cases {
		req, st := parsed(c.line)
		testing.expectf(t, st == .Ok && req.op == c.op, "%s: %v %v", c.line, st, req.op)
		_, bad := parsed(strings.concatenate({c.line, " ", c.wrong}, context.temp_allocator))
		testing.expectf(t, bad == .Invalid, "%s with %s: %v", c.line, c.wrong, bad)
	}
	full, _ := parsed("send forward --message m1 --mail m.json --as-attachment --attach a --attach b --allow-send")
	testing.expect_value(t, full.message, "m1")
	testing.expect_value(t, full.mail, "m.json")
	testing.expect(t, full.as_attachment && full.allow_send)
	testing.expect_value(t, full.attach_n, 2)
	testing.expect_value(t, full.attach[1], "b")
	testing.expect_value(t, full.account, "google-personal")
	plain, _ := parsed("drafts list")
	testing.expect_value(t, plain.first, 25)
	// The request of drafts list, also for a page token as it was printed.
	mask := "&fields=drafts%28id%2Cmessage%28id%2CthreadId%29%29%2CnextPageToken%2CresultSizeEstimate"
	target, tst := drafts_target(plain, context.temp_allocator)
	testing.expect_value(t, tst, gmail.Status.Ok)
	testing.expect_value(t, target, strings.concatenate({"/gmail/v1/users/me/drafts?maxResults=25", mask}, context.temp_allocator))
	paged, pst := parse({"drafts", "list", "--account", "acct1", "--first", "3", "--after", "a b%c", "--q", "x&y"}, "google-personal")
	testing.expect_value(t, pst, gmail.Status.Ok)
	target, tst = drafts_target(paged, context.temp_allocator)
	testing.expect_value(t, tst, gmail.Status.Ok)
	testing.expect_value(t, target, strings.concatenate({"/gmail/v1/users/me/drafts?maxResults=3&pageToken=a%20b%25c&q=x%26y", mask}, context.temp_allocator))
	// A printed draft cursor, read back and given as --after, reaches the request
	// whole. The expected bytes are spelled here, not taken from the encoder.
	Token :: struct {
		token, sent: string,
	}
	most := strings.repeat("k", gmail.MAX_TEXT, context.temp_allocator)
	tokens := [?]Token {
		{"a b%c", "a%20b%25c"},
		{" % ", "%20%25%20"},
		{most, most},
		{strings.repeat(" %", gmail.MAX_TEXT / 2, context.temp_allocator), strings.repeat("%20%25", gmail.MAX_TEXT / 2, context.temp_allocator)},
	}
	for row, i in tokens {
		body := strings.concatenate({`{"nextPageToken":"`, row.token, `"}`}, context.temp_allocator)
		out := strings.builder_make(context.temp_allocator)
		testing.expect_value(t, project_drafts(transmute([]u8)body, 25, &out), gmail.Status.Ok)
		value, perr := json.parse(transmute([]u8)strings.to_string(out), .JSON, true, context.temp_allocator)
		testing.expect_value(t, perr, json.Error.None)
		object, _ := value.(json.Object)
		printed, _ := object["nextPageToken"].(json.String)
		again, ast := parse({"drafts", "list", "--account", "acct1", "--after", string(printed)}, "google-personal")
		testing.expect_value(t, ast, gmail.Status.Ok)
		sent, sst := drafts_target(again, context.temp_allocator)
		testing.expect_value(t, sst, gmail.Status.Ok)
		want := strings.concatenate({"/gmail/v1/users/me/drafts?maxResults=25&pageToken=", row.sent, mask}, context.temp_allocator)
		testing.expectf(t, sent == want, "token %d: %d bytes, want %d", i, len(sent), len(want))
	}
	// Without memory there is no target, never a shortened one.
	none, nst := drafts_target(paged, mem.nil_allocator())
	testing.expect_value(t, nst, gmail.Status.Storage)
	testing.expect_value(t, none, "")
	// Without --allow-send the command is read; prepare denies it.
	unasked, st := parsed("send draft --id d1")
	testing.expect_value(t, st, gmail.Status.Ok)
	testing.expect(t, !unasked.allow_send)
	for line in ([]string{"draft", "send", "drafts", "draft publish", "send all", "drafts get", "profile"}) {
		_, got := parsed(line)
		testing.expectf(t, got == .Missing, "%s: %v", line, got)
	}
	for line in ([]string{"draft get", "draft update --mail m.json", "draft create", "draft reply --mail m.json", "send draft --allow-send"}) {
		_, got := parsed(line)
		testing.expectf(t, got == .Invalid, "%s: %v", line, got)
	}
}

@(test)
repeats_and_bad_ids_are_refused :: proc(t: ^testing.T) {
	repeats := [?]string {
		"drafts list --account a --account a",
		"draft get --id d1 --id d1",
		"draft reply --message m1 --message m1 --mail m",
		"draft create --thread t1 --thread t1 --mail m",
		"draft create --mail m --mail m",
		"drafts list --q x --q x",
		"drafts list --after x --after x",
		"drafts list --first 2 --first 2",
		"draft forward --message m1 --mail m --as-attachment --as-attachment",
		"send draft --id d1 --allow-send --allow-send",
	}
	for line in repeats {
		_, st := parsed(line)
		testing.expectf(t, st == .Invalid, "%s: %v", line, st)
	}
	for value in ([]string{"\x80", "ok\xbf", "a\xc3", "\xe2\x82"}) {
		for flag in ([]string{"--q", "--after"}) {
			_, st := parse({"drafts", "list", "--account", "acct1", flag, value}, "google-personal")
			testing.expectf(t, st == .Invalid, "%s of %d bytes: %v", flag, len(value), st)
		}
	}
	// Whole multibyte text is taken as it is.
	accented, ast := parse({"drafts", "list", "--account", "acct1", "--q", "\u00e9\u20ac"}, "google-personal")
	testing.expect(t, ast == .Ok && accented.q == "\u00e9\u20ac")
	ids := [?]string{"", "a/b", "..", "a?b", "a#b", "a%b", "send"}
	for id in ids {
		for args in ([][]string{{"draft", "get", "--id", id}, {"draft", "reply", "--mail", "m", "--message", id}, {"draft", "create", "--mail", "m", "--thread", id}}) {
			_, st := parse(args, "a")
			testing.expectf(t, st == .Invalid, "%q in %v: %v", id, args, st)
		}
	}
	for path in ([]string{"", "a\nb", "a\x7f"}) {
		_, st := parse({"draft", "create", "--mail", path}, "a")
		testing.expectf(t, st == .Invalid, "%q: %v", path, st)
	}
	line := make([dynamic]string, context.temp_allocator)
	append(&line, "draft", "create", "--mail", "-")
	for _ in 0 ..< MAX_ATTACH_ARGS {append(&line, "--attach", "f")}
	req, st := parse(line[:], "a")
	testing.expect_value(t, st, gmail.Status.Ok)
	testing.expect_value(t, req.attach_n, 20)
	append(&line, "--attach", "f")
	_, st = parse(line[:], "a")
	testing.expect_value(t, st, gmail.Status.Invalid)
}

@(test)
only_four_operations_send :: proc(t: ^testing.T) {
	count := 0
	for op in Operation {
		if sends(op) {count += 1}
	}
	testing.expect_value(t, count, 4)
	for op in ([]Operation{.Send_Message, .Send_Reply, .Send_Forward, .Send_Draft}) {
		testing.expect(t, sends(op))
	}
}

@(test)
operations_match_the_registry :: proc(t: ^testing.T) {
	check_mailbox_plans(t)
	family, found := registry.find("gmail-write")
	testing.expect(t, found)
	if !found {return}
	testing.expect_value(t, len(family.operations), 11)
	for op in Operation {
		if op == .None {continue}
		rows := 0
		for row in family.operations {
			if row.id != operation_id(op) {continue}
			rows += 1
			testing.expectf(t, (row.effect == .Send) == sends(op), "%v", op)
			testing.expectf(t, (row.scope == SEND_SCOPE) == sends(op), "%v", op)
		}
		testing.expectf(t, rows == 1, "%v has %d rows", op, rows)
	}
}

@(private = "file")
Mailbox_Refusal :: struct {
	backing: mem.Allocator,
	at, seen: int,
	hit: bool,
}

@(private = "file")
mailbox_refuse_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	r := (^Mailbox_Refusal)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		r.seen += 1
		if r.seen == r.at {
			r.hit = true
			return nil, .Out_Of_Memory
		}
	}
	return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
check_mailbox_plans :: proc(t: ^testing.T) {
	family, found := registry.find(MAILBOX_FAMILY)
	if !testing.expect(t, found) {return}
	testing.expect_value(t, len(family.operations), 13)
	for op in Mailbox_Operation {
		p := Mailbox_Prepared{plan = {op = op}}
		testing.expect_value(t, mailbox_registry_ok(&p), op != .Invalid)
		if op == .Invalid {continue}
		for other in Mailbox_Operation {
			if op == other || other == .Invalid {continue}
			testing.expect(t, MAILBOX_ROWS[op].registry_id != MAILBOX_ROWS[other].registry_id)
		}
	}
	account :: proc "contextless" (_: string) -> bool {return true}
	delta := []string{"mailbox", "batch-modify-message-labels", "--ids", "m1,m2", "--allow-modify", "--confirm", "m1,m2"}
	label := []string{"mailbox", "create-label", "--label", `{"name":"Blue","details":{"color":"green"}}`, "--allow-labels", "--confirm", "Blue"}
	for args in ([][]string{delta, label}) {
		complete := false
		for at in 1 ..= 16 {
			refusal := Mailbox_Refusal{backing = context.allocator, at = at}
			p: Mailbox_Prepared
			st := mailbox_prepare(args, "test", account, &p, {mailbox_refuse_allocation, &refusal})
			defer mailbox_destroy(&p)
			if refusal.hit {
				testing.expect_value(t, st, gmail.Status.Storage)
				testing.expect_value(t, p.plan.url, "")
				testing.expect_value(t, p.plan.body, "")
			} else {
				testing.expect_value(t, st, gmail.Status.Ok)
				testing.expect(t, p.plan.url != "" && p.plan.body != "")
				complete = true
				break
			}
		}
		testing.expect(t, complete)
	}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	for text in ([]string{"{\"name\":\"\xff\"}", "{\"name\":\"x\"}\x00", "\ufeff{\"name\":\"Blue\"}", `{"name":"Blue","value":[0,]}`}) {
		_, st := mailbox_object(text, a)
		testing.expect_value(t, st, gmail.Status.Invalid)
	}
	large, err := strings.repeat(" ", MAX_ANSWER + 1, a)
	if testing.expect_value(t, err, mem.Allocator_Error(nil)) {
		_, st := mailbox_object(large, a)
		testing.expect_value(t, st, gmail.Status.Invalid)
	}
}
