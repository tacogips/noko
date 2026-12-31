#+test
#+build darwin
package main

@(require) import "core:c"
@(require) import "core:fmt"
@(require) import "core:mem"
@(require) import "core:mem/virtual"
@(require) import "core:os"
@(require) import "core:strings"
@(require) import "core:sys/posix"
@(require) import "core:testing"
@(require) import q "../../../vendor/raven/quint-odin"

NOKO_INBOXPROOF :: #config(NOKO_INBOXPROOF, false)

when NOKO_INBOXPROOF {
	@(private = "file")
	Inboxproof_Trace :: struct {
		model, relative: string,
	}

	@(private = "file")
	INBOXPROOF_NAMED := [2][]string{
		{"race_run", "repair_run", "cancel_run", "lost_run", "prefix_run", "prune_run"},
		{"fragment_run", "pending_run", "promotion_run", "collision_run", "room_run"},
	}

	@(private)
	inboxproof_path :: proc(path: string, a: mem.Allocator) -> (cstring, bool) {
		if !ees_absolute(path) do return nil, false
		name, err := strings.clone_to_cstring(path, a)
		if err != nil do return nil, false
		resolved: [posix.PATH_MAX]u8
		canonical := posix.realpath(name, &resolved[0])
		if canonical == nil || string(canonical) != path do return nil, false
		return name, true
	}

	@(private = "file")
	inboxproof_directory :: proc(t: ^testing.T, path: string, entries: []string, kind: os.File_Type, a: mem.Allocator) -> bool {
		name, valid := inboxproof_path(path, a)
		if !testing.expectf(t, valid, "unreadable or noncanonical inboxproof directory %s", path) do return false
		st: posix.stat_t
		if !testing.expectf(t, posix.lstat(name, &st) == .OK && u32(st.st_uid) == u32(posix.geteuid()) &&
			u32(transmute(posix._mode_t)st.st_mode) & 0o170000 == 0o040000, "invalid inboxproof directory %s", path) {
			return false
		}
		dir, open_error := os.open(path)
		if !testing.expectf(t, open_error == nil, "open inboxproof directory %s", path) do return false
		defer testing.expect(t, os.close(dir) == nil)
		items, list_error := os.read_directory(dir, len(entries) + 1, a)
		if !testing.expectf(t, list_error == nil && len(items) == len(entries), "wrong inboxproof inventory in %s", path) do return false
		matched: [100]bool
		for item in items {
			index := -1
			for want, i in entries {
				if item.name == want {
					index = i
					break
				}
			}
			if !testing.expectf(t, index >= 0 && !matched[index] && item.type == kind,
				"unexpected entry %s/%s", path, item.name) {
				return false
			}
			matched[index] = true
		}
		return true
	}

	@(private = "file")
	inboxproof_inventory :: proc(t: ^testing.T, root: string, paths: ^[211]Inboxproof_Trace, a: mem.Allocator) -> bool {
		models := [2]string{"reply", "relay"}
		kinds := [2]string{"named", "sim"}
		if !inboxproof_directory(t, root, models[:], .Directory, a) do return false
		next := 0
		for model, m in models {
			folder, folder_err := strings.concatenate({root, "/", model}, a)
			if !testing.expect(t, folder_err == nil) || !inboxproof_directory(t, folder, kinds[:], .Directory, a) do return false
			for kind in kinds {
				dir, dir_err := strings.concatenate({folder, "/", kind}, a)
				if !testing.expect(t, dir_err == nil) do return false
				names: [100]string
				n := 100 if kind == "sim" else len(INBOXPROOF_NAMED[m])
				for i in 0..<n {
					stem := INBOXPROOF_NAMED[m][i] if kind == "named" else fmt.tprintf("%d", i)
					name, name_err := strings.concatenate({stem, ".itf.json"}, a)
					if !testing.expect(t, name_err == nil) do return false
					names[i] = name
					rel, rel_err := strings.concatenate({model, "/", kind, "/", name}, a)
					if !testing.expect(t, rel_err == nil) do return false
					paths[next] = {model, rel}
					next += 1
				}
				if !inboxproof_directory(t, dir, names[:n], .Regular, a) do return false
			}
		}
		return next == len(paths)
	}

	@(private = "file")
	inboxproof_itf_fault :: proc(name: string) -> q.Decode_Error {
		return q.Decode_Fault{.Type_Mismatch, name, 0}
	}

	@(private = "file")
	inboxproof_itf_alternative :: proc(values, value: string) -> bool {
		remainder := values
		for {
			cut := strings.index_byte(remainder, '|')
			if cut < 0 do return remainder == value
			if remainder[:cut] == value do return true
			remainder = remainder[cut+1:]
		}
	}

	@(private = "file")
	Inboxproof_Action_Shape :: struct {
		op, result: string,
		args: []string,
	}

	@(private = "file")
	INBOXPROOF_REPLY_ACTIONS := [?]Inboxproof_Action_Shape{
		{"init", "", nil}, {"arm", "Ok", nil},
		{"witness", "Ok|Uncertain", {"Exact|Conflict"}},
		{"reserve", "Stopped|Unrecorded|Duplicate|Conflict|Full|Busy|Uncertain|Committed", {"A|B", "Exact|Conflict|Stale", "Commit|Old|New|Quota|Busy"}},
		{"lookup", "Duplicate|Unrecorded|No_Effect", {"Exact|Conflict"}},
		{"project", "Log_Failed|Uncertain|Ok", {"Append|Torn|Sync|SyncUnknown|Reuse"}},
		{"activate", "Stopped|Uncertain|Committed", {"Exact|Conflict|Stale", "Commit|Old|New"}},
		{"fence", "Conflict|Stopped|Uncertain|Committed", {"Valid|StepsOver|ValueOver|TextOver|DiscordOver|Stale", "Commit|Old|New"}},
		{"issue", "Entered|Cancelled", {"Current|Cancelled"}},
		{"transport", "Posted|Cancelled", {"Current|Cancelled"}},
		{"settle", "Ok|Uncertain", {"Confirmed|Refused|Lost", "Exact|Conflict", "Commit|Old|New"}},
		{"abandon", "Stopped|Ok|Uncertain", {"Exact|Conflict", "Commit|Old|New"}},
		{"recover", "Unrecorded|No_Effect|Log_Failed|Busy|Ok|Uncertain", {"Exact|Conflict", "Commit|Old|New"}},
		{"crash", "Closed", {"Keep|LoseUnsynced"}},
		{"reopen", "LookupRequired|Log_Failed|Unrecorded|Delivered|Rejected|No_Effect|Uncertain|Reserved|Active|Idle", nil},
		{"seen", "Unrecorded|Uncertain|Reused|Published", {"Exact|Conflict", "Commit|Old|New"}},
		{"save", "Unrecorded|Ok|Uncertain", {"Exact|Conflict|Marker|Remaining", "Commit|Old|New"}},
		{"prune", "Full|Committed|Uncertain", {"Below|Equal|Above", "Room|Full", "Commit|Old|New"}},
	}

	@(private = "file")
	INBOXPROOF_RELAY_ACTIONS := [?]Inboxproof_Action_Shape{
		{"init", "", nil}, {"seedQuota", "Ok", {"Full|OneFree"}},
		{"connect", "Open", nil}, {"disconnect", "Closed", nil},
		{"fragment", "Partial", {"Header|Length|Payload"}}, {"lost", "Transient", nil},
		{"exchange", "Page|Invalid", {"Original|Room|Early|TooEarly|TooLate|IncompleteFrame|BodyConflict|SignedConflict|CanonicalConflict", "Base|BeforeExpiry|AtExpiry|AfterExpiry"}},
		{"prepare", "Publish|Duplicate|Denied|Hold|Unknown", {"Exact|Registration|Ticket|Predecessor|Digest|Authority", "Base|BeforeExpiry|AtExpiry|AfterExpiry|Zero|Overflow", "Commit|Old|New"}},
		{"reopen", "Idle|Invalid|Page", {"Prior|Successor|Wrong", "Base|AfterExpiry"}},
		{"verifyBatch", "Ok|Suspended", {"Exact|Ticket|Page|Routes|Candidate"}},
		{"saveCandidate", "Ok|Suspended|Unknown", {"Exact|Ticket|Page|Routes|Candidate", "Commit|Old|New"}},
		{"receipt", "Invalid|Ok|Unknown", {"Exact|Wrong", "Commit|Old|New"}},
		{"seen", "Invalid|Ok|Unknown", {"Exact|Wrong", "Commit|Old|New"}},
		{"promote", "Invalid|Ok|Unknown", {"Exact|Marker|Remaining|Wrong", "Commit|Old|New"}},
		{"settled", "False|Unwitnessed|True|Unknown", {"Prior|Successor|Wrong", "Exact|Log|SeenIndex", "Commit|Old|New"}},
	}

	@(private = "file")
	Inboxproof_Field_Kind :: enum { Boolean, Record }

	@(private = "file")
	Inboxproof_Field :: struct {
		name: string,
		shape: union {Inboxproof_Field_Kind, string, i64},
	}

	@(private = "file")
	INBOXPROOF_REPLY_FIELDS := [?]Inboxproof_Field{
		{"open", Inboxproof_Field_Kind.Boolean}, {"blocked", "|Admission|Storage"}, {"armed", Inboxproof_Field_Kind.Boolean}, {"witness", "Absent|Exact|Conflict"},
		{"claim", "Absent|Reserved|Active|Released"}, {"session", i64(2)}, {"generation", i64(1)}, {"owner", i64(2)},
		{"log", "Absent|Unsynced|Durable|Torn"}, {"logId", i64(2)}, {"attempt", i64(2)}, {"attemptGeneration", i64(1)},
		{"outcome", "Absent|Delivered|Rejected|No_Effect|Uncertain"}, {"proof", "Absent|Unsettled|Settled"},
		{"journalSettled", Inboxproof_Field_Kind.Boolean}, {"terminalSnapshot", Inboxproof_Field_Kind.Boolean}, {"issuePhase", "Absent|Fenced|Entered|Silent|Posted"},
		{"seen", "Absent|Exact|Conflict"}, {"seenChecked", Inboxproof_Field_Kind.Boolean}, {"cursor", "Prior|Candidate"}, {"otherReceipt", Inboxproof_Field_Kind.Boolean},
		{"admittedId", i64(2)}, {"projections", i64(2)}, {"callbacks", i64(2)}, {"posts", i64(2)}, {"promotions", i64(2)},
		{"rival", "|Duplicate|Busy"}, {"repaired", Inboxproof_Field_Kind.Boolean}, {"issueAuthorized", Inboxproof_Field_Kind.Boolean}, {"handoffProven", Inboxproof_Field_Kind.Boolean},
	}

	@(private = "file")
	INBOXPROOF_RELAY_FIELDS := [?]Inboxproof_Field{
		{"link", "Closed|Open|Header|Length|Payload"},
		{"draft", "|Original|Room|Early|BodyConflict|SignedConflict|CanonicalConflict"},
		{"stamp", i64(2_000_000_600)}, {"needsReopen", Inboxproof_Field_Kind.Boolean}, {"page", Inboxproof_Field_Kind.Boolean}, {"flagged", Inboxproof_Field_Kind.Boolean},
		{"pending", Inboxproof_Field_Kind.Record}, {"replay", Inboxproof_Field_Kind.Record}, {"quotaRows", i64(100_000)}, {"held", Inboxproof_Field_Kind.Boolean},
		{"candidate", Inboxproof_Field_Kind.Boolean}, {"batchChecked", Inboxproof_Field_Kind.Boolean}, {"receipt", Inboxproof_Field_Kind.Boolean}, {"seen", Inboxproof_Field_Kind.Boolean},
		{"cursor", "Prior|Successor"}, {"cleaned", Inboxproof_Field_Kind.Boolean}, {"accepts", i64(2)}, {"promotions", i64(2)}, {"promotionProven", Inboxproof_Field_Kind.Boolean},
	}

	@(private = "file")
	INBOXPROOF_PENDING_FIELDS := [?]Inboxproof_Field{
		{"key", "|Key"}, {"binding", "|Binding"}, {"prior", "|Prior|Successor"},
		{"token", "|Token"}, {"wire", "|Wire|ChangedWire"}, {"checksum", "|Checksum|ChangedChecksum"},
	}

	@(private = "file")
	INBOXPROOF_REPLAY_FIELDS := [?]Inboxproof_Field{
		{"key", "|Key"}, {"signed", "|Signed|ChangedSigned"}, {"canonical", "|Canonical|ChangedCanonical"},
		{"expires", i64(2_000_001_201)},
	}

	@(private = "file")
	inboxproof_itf_fields :: proc(rec: q.Record, fields: []Inboxproof_Field) -> q.Decode_Error {
		if len(rec) != len(fields) do return inboxproof_itf_fault("record length")
		for field in fields {
			value := q.require_field(rec, field.name) or_return
			switch shape in field.shape {
			case string:
				s := q.expect_string(value) or_return
				if !inboxproof_itf_alternative(shape, s) do return inboxproof_itf_fault(field.name)
			case i64:
				n := q.expect_int(value, i64) or_return
				if n < 0 || n > shape do return inboxproof_itf_fault(field.name)
			case Inboxproof_Field_Kind:
				switch shape {
				case .Boolean: _ = q.expect_bool(value) or_return
				case .Record: _ = q.expect_record(value) or_return
				}
			}
		}
		return nil
	}

	@(private = "file")
	inboxproof_itf_action :: proc(row: q.Record, actions: []Inboxproof_Action_Shape, index: int) -> q.Decode_Error {
		op := q.expect_string(q.field_value(row, "op")) or_return
		result := q.expect_string(q.field_value(row, "result")) or_return
		args := q.expect_list(q.field_value(row, "args")) or_return
		if (op == "init") != (index == 0) do return inboxproof_itf_fault("init")
		for shape in actions {
			if op != shape.op do continue
			if len(args) != len(shape.args) || !inboxproof_itf_alternative(shape.result, result) do return inboxproof_itf_fault("result or arity")
			for argument, i in args {
				text := q.expect_string(argument) or_return
				if !inboxproof_itf_alternative(shape.args[i], text) do return inboxproof_itf_fault("args")
			}
			return nil
		}
		return inboxproof_itf_fault("op")
	}

	@(private = "file")
	inboxproof_itf_row :: proc(value: q.Value, model: string, index: int) -> q.Decode_Error {
		state := q.expect_record(value) or_return
		q.require_exact_fields(state, {"row", "s"}) or_return
		row := q.expect_record(q.field_value(state, "row")) or_return
		image := q.expect_record(q.field_value(state, "s")) or_return
		if model == "reply" {
			q.require_exact_fields(row, {"op", "args", "result", "id"}) or_return
			id := q.expect_int(q.field_value(row, "id"), i64) or_return
			if id < 0 || id > 2 do return inboxproof_itf_fault("id")
			inboxproof_itf_action(row, INBOXPROOF_REPLY_ACTIONS[:], index) or_return
			return inboxproof_itf_fields(image, INBOXPROOF_REPLY_FIELDS[:])
		}
		q.require_exact_fields(row, {"op", "args", "result", "token", "wire"}) or_return
		token := q.expect_string(q.field_value(row, "token")) or_return
		wire := q.expect_string(q.field_value(row, "wire")) or_return
		if !inboxproof_itf_alternative("|Token", token) || !inboxproof_itf_alternative("|Wire|ChangedWire", wire) do return inboxproof_itf_fault("token or wire")
		inboxproof_itf_action(row, INBOXPROOF_RELAY_ACTIONS[:], index) or_return
		inboxproof_itf_fields(image, INBOXPROOF_RELAY_FIELDS[:]) or_return
		pending := q.expect_record(q.field_value(image, "pending")) or_return
		inboxproof_itf_fields(pending, INBOXPROOF_PENDING_FIELDS[:]) or_return
		replay := q.expect_record(q.field_value(image, "replay")) or_return
		return inboxproof_itf_fields(replay, INBOXPROOF_REPLAY_FIELDS[:])
	}

	@(test)
	inboxproof_itf_rejects_invalid_actions :: proc(t: ^testing.T) {
		for check in ([?]struct{ op, result: string, args: []q.Value, index: int, valid: bool }{
			{"init", "", nil, 0, true},
			{"init", "", nil, 1, false},
			{"settle", "Uncertain", {q.Value(string("Lost")), q.Value(string("Exact")), q.Value(string("Old"))}, 9, true},
			{"settle", "Uncertain", {q.Value(string("Lost")), q.Value(string("Exact"))}, 9, false},
			{"settle", "Uncertain", {q.Value(string("Lost")), q.Value(false), q.Value(string("Old"))}, 9, false},
			{"settle", "Uncertain", {q.Value(string("Lost")), q.Value(string("Exact")), q.Value(string("Missing"))}, 9, false},
			{"settle", "Done", {q.Value(string("Lost")), q.Value(string("Exact")), q.Value(string("Old"))}, 9, false},
			{"unrecognized", "", nil, 9, false},
		}) {
			row := [?]q.Record_Field{{"op", check.op}, {"result", check.result}, {"args", q.List(check.args)}}
			actual := inboxproof_itf_action(q.Record(row[:]), INBOXPROOF_REPLY_ACTIONS[:], check.index)
			testing.expectf(t, (actual == nil) == check.valid, "%s at %d: %v", check.op, check.index, actual)
		}
	}

	@(private = "file")
	inboxproof_load_itf :: proc(t: ^testing.T, root: string, spec: Inboxproof_Trace, a: mem.Allocator, replay := false) -> (int, bool) {
		path, err := strings.concatenate({root, "/", spec.relative}, a)
		if !testing.expect(t, err == nil) do return 0, false
		name, valid := inboxproof_path(path, a)
		if !testing.expectf(t, valid, "unsafe inboxproof trace %s", spec.relative) do return 0, false
		fd := posix.open(name, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
		if !testing.expectf(t, fd >= 0, "cannot open inboxproof trace %s", spec.relative) do return 0, false
		defer testing.expect(t, posix.close(fd) == .OK)
		st: posix.stat_t
		if !testing.expectf(t, posix.fstat(fd, &st) == .OK && st.st_nlink == 1 &&
			u32(transmute(posix._mode_t)st.st_mode) & 0o170000 == 0o100000 && st.st_size > 0 &&
			st.st_size <= 1024*1024, "invalid inboxproof product %s", spec.relative) {
			return 0, false
		}
		bytes, alloc_error := make([]u8, int(st.st_size), a)
		if !testing.expect(t, alloc_error == nil) do return 0, false
		for got := 0; got < len(bytes); {
			n := posix.read(fd, raw_data(bytes[got:]), c.size_t(int(len(bytes))-got))
			if n < 0 && posix.errno() == .EINTR do continue
			if !testing.expectf(t, n > 0, "incomplete inboxproof product %s", spec.relative) do return 0, false
			got += int(n)
		}
		if !testing.expectf(t, ees_file_eof(i32(fd)), "changed inboxproof product %s", spec.relative) do return 0, false
		trace: q.Trace
		if decode := q.parse_trace(&trace, bytes, a); !testing.expectf(t, decode == nil, "%s: %v", spec.relative, decode) do return 0, false
		defer q.destroy_trace(&trace)
		if !testing.expectf(t, len(trace.states) > 0 && len(trace.vars) == 2 &&
			trace.vars[0] == "row" && trace.vars[1] == "s" && trace.loop == nil, "%s: invalid trace schema", spec.relative) {
			return 0, false
		}
		meta, found := trace.meta.?
		if !testing.expectf(t, found, "%s: missing ITF metadata", spec.relative) do return 0, false
		format, format_err := q.expect_string(q.field_value(meta, "format"))
		source, source_err := q.expect_string(q.field_value(meta, "source"))
		status, status_err := q.expect_string(q.field_value(meta, "status"))
		if !testing.expectf(t, format_err == nil && format == "ITF" && status_err == nil && status == "ok" &&
			source_err == nil && source == fmt.tprintf("tests/inboxproof/%s.qnt", spec.model),
			"%s: wrong ITF origin or status", spec.relative) {
			return 0, false
		}
		for state, i in trace.states {
			index, index_err := q.expect_int(q.field_value(trace.state_meta[i], "index"), int)
			if !testing.expectf(t, index_err == nil && index == i, "%s row %d: invalid ITF index", spec.relative, i) do return 0, false
			if decode := inboxproof_itf_row(state, spec.model, i); !testing.expectf(t, decode == nil, "%s row %d: %v", spec.relative, i, decode) do return 0, false
		}
		if replay {
			switch spec.model {
			case "reply":
				if !inboxproof_replay_reply(t, spec.relative, &trace, a) do return 0, false
			case "relay":
				if !inboxproof_replay_relay(t, spec.relative, &trace, a) do return 0, false
			case:
				return 0, false
			}
		}
		return len(trace.states), true
	}

	@(test)
	inboxproof_replay :: proc(t: ^testing.T) {
		root := ees_env("NOKO_INBOXPROOF_ITF")
		mutant := ees_env("NOKO_INBOXPROOF_MUTANT")
		target: string
		switch mutant {
		case "":
		case "duplicate_send":  target = "reply/named/lost_run.itf.json"
		case "early_promotion": target = "reply/named/prefix_run.itf.json"
		case "dropped_pending": target = "relay/named/pending_run.itf.json"
		case:
			testing.expect(t, false, "unknown inboxproof mutant")
			return
		}
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
		defer virtual.arena_destroy(&arena)
		paths: [211]Inboxproof_Trace
		if !inboxproof_inventory(t, root, &paths, virtual.arena_allocator(&arena)) do return
		completed, rows := 0, 0
		for spec in paths {
			if target != "" && spec.relative != target do continue
			scratch: virtual.Arena
			if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) do return
			defer virtual.arena_destroy(&scratch)
			n, ok := inboxproof_load_itf(t, root, spec, virtual.arena_allocator(&scratch), true)
			if !testing.expectf(t, ok, "inboxproof replay failed at %s", spec.relative) do return
			completed += 1
			rows += n
			fmt.println("inboxproof replay", spec.relative, n)
		}
		if !testing.expectf(t, target == "", "inboxproof control survived: %s", mutant) do return
		if !testing.expect_value(t, completed, len(paths)) do return
		fmt.println("inboxproof replay complete", completed, rows)
	}

	// Preflight only. Its accounting is separate from any production replay.
	@(test)
	inboxproof_itf_inventory :: proc(t: ^testing.T) {
		root := ees_env("NOKO_INBOXPROOF_ITF")
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
		defer virtual.arena_destroy(&arena)
		paths: [211]Inboxproof_Trace
		if !inboxproof_inventory(t, root, &paths, virtual.arena_allocator(&arena)) do return
		rows := 0
		for spec in paths {
			scratch: virtual.Arena
			if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) do return
			defer virtual.arena_destroy(&scratch)
			count, ok := inboxproof_load_itf(t, root, spec, virtual.arena_allocator(&scratch))
			if !ok do return
			rows += count
			fmt.println("inboxproof inventory", spec.relative, count)
		}
		fmt.println("inboxproof inventory complete", len(paths), rows)
	}
}
