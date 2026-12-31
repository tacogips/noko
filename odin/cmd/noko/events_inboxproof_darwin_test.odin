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
	inboxproof_directory :: proc(t: ^testing.T, path: string, entries: []string, kind: os.File_Type, a: mem.Allocator, private_root := false) -> bool {
		name, valid := inboxproof_path(path, a)
		if !testing.expectf(t, valid, "unreadable or noncanonical inboxproof directory %s", path) do return false
		st: posix.stat_t
		if !testing.expectf(t, posix.lstat(name, &st) == .OK && u32(st.st_uid) == u32(posix.geteuid()) &&
			u32(transmute(posix._mode_t)st.st_mode) & 0o170000 == 0o040000, "invalid inboxproof directory %s", path) {
			return false
		}
		if private_root && !testing.expectf(t, u32(transmute(posix._mode_t)st.st_mode) & 0o077 == 0,
			"inboxproof history root is not private: %s", path) {
			return false
		}
		dir, open_error := os.open(path)
		if !testing.expectf(t, open_error == nil, "open inboxproof directory %s", path) do return false
		items, list_error := os.read_directory(dir, len(entries) + 1, a)
		if !testing.expectf(t, os.close(dir) == nil, "close inboxproof directory %s", path) do return false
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
		{"project", "Log_Failed|Uncertain|Ok|Torn", {"Append|Torn|Sync|SyncUnknown|Reuse"}},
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
		{"draftPrior", "|Prior|Successor"},
		{"stamp", i64(2_000_000_600)}, {"needsReopen", Inboxproof_Field_Kind.Boolean}, {"page", Inboxproof_Field_Kind.Boolean}, {"flagged", Inboxproof_Field_Kind.Boolean},
		{"pending", Inboxproof_Field_Kind.Record}, {"replay", Inboxproof_Field_Kind.Record}, {"quotaRows", i64(100_000)}, {"held", Inboxproof_Field_Kind.Boolean},
		{"candidate", Inboxproof_Field_Kind.Boolean}, {"batchChecked", Inboxproof_Field_Kind.Boolean}, {"receipt", Inboxproof_Field_Kind.Boolean}, {"seen", Inboxproof_Field_Kind.Boolean},
		{"indexed", Inboxproof_Field_Kind.Boolean},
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
				if op == "project" && (text == "Torn") != (result == "Torn") do return inboxproof_itf_fault("result")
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
		if model != "relay" do return inboxproof_itf_fault("model")
		q.require_exact_fields(row, {"op", "args", "result", "token", "wire"}) or_return
		inboxproof_itf_action(row, INBOXPROOF_RELAY_ACTIONS[:], index) or_return
		token := q.expect_string(q.field_value(row, "token")) or_return
		wire := q.expect_string(q.field_value(row, "wire")) or_return
		result := q.field_value(row, "result").(string)
		want_token, want_wire := "", ""
		if result == "Page" {
			want_token, want_wire = "Token", "Wire"
			if q.field_value(row, "op").(string) == "exchange" {
				args := q.field_value(row, "args").(q.List)
				if args[0].(string) == "BodyConflict" do want_token, want_wire = "ChangedToken", "ChangedWire"
			}
		}
		if token != want_token do return inboxproof_itf_fault("token")
		if wire != want_wire do return inboxproof_itf_fault("wire")
		inboxproof_itf_fields(image, INBOXPROOF_RELAY_FIELDS[:]) or_return
		draft := q.field_value(image, "draft").(string)
		draft_prior := q.field_value(image, "draftPrior").(string)
		if (draft == "") != (draft_prior == "") do return inboxproof_itf_fault("draftPrior")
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
			{"project", "Torn", {q.Value(string("Torn"))}, 20, true},
			{"project", "Uncertain", {q.Value(string("Torn"))}, 20, false},
			{"project", "Torn", {q.Value(string("Append"))}, 20, false},
			{"project", "Torn", {q.Value(string("Reuse"))}, 20, false},
			{"project", "Log_Failed", {q.Value(string("Reuse"))}, 20, true},
			{"recover", "Torn", {q.Value(string("Exact")), q.Value(string("Commit"))}, 21, false},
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

	@(test)
	inboxproof_itf_relay_schema :: proc(t: ^testing.T) {
		// Spell out the frozen image independently of the decoder's field table.
		empty := string("")
		pending := [?]q.Record_Field{{"key", empty}, {"binding", empty}, {"prior", empty}, {"token", empty}, {"wire", empty}, {"checksum", empty}}
		replay := [?]q.Record_Field{{"key", empty}, {"signed", empty}, {"canonical", empty}, {"expires", q.Big_Int("0")}}
		image := [?]q.Record_Field{
			{"link", string("Closed")}, {"draft", empty}, {"draftPrior", empty}, {"stamp", q.Big_Int("0")},
			{"needsReopen", false}, {"page", false}, {"flagged", false}, {"pending", q.Record(pending[:])},
			{"replay", q.Record(replay[:])}, {"quotaRows", q.Big_Int("0")}, {"held", false},
			{"candidate", false}, {"batchChecked", false}, {"receipt", false}, {"seen", false}, {"indexed", false},
			{"cursor", string("Prior")}, {"cleaned", false}, {"accepts", q.Big_Int("0")}, {"promotions", q.Big_Int("0")}, {"promotionProven", false},
		}
		row := [?]q.Record_Field{{"op", string("init")}, {"args", q.List(nil)}, {"result", empty}, {"token", empty}, {"wire", empty}}
		state := [?]q.Record_Field{{"row", q.Record(row[:])}, {"s", q.Record(image[:])}}
		if !testing.expect(t, inboxproof_itf_row(q.Record(state[:]), "relay", 0) == nil) do return

		for check in ([?]struct {field: string, value: q.Value}{
			{"draftPrior", true}, {"draftPrior", string("Wrong")}, {"draftPrior", string("Prior")},
			{"draft", string("Original")}, {"indexed", string("false")}, {"indexed", q.Big_Int("0")},
		}) {
			for &field in image {
				if field.name != check.field do continue
				prior := field.value
				field.value = check.value
				testing.expectf(t, inboxproof_itf_row(q.Record(state[:]), "relay", 0) != nil, "accepted %s = %v", check.field, check.value)
				field.value = prior
				break
			}
		}
		for name in ([2]string{"draftPrior", "indexed"}) {
			short: [20]q.Record_Field
			n := 0
			for field in image {
				if field.name == name do continue
				short[n] = field
				n += 1
			}
			state[1].value = q.Record(short[:])
			testing.expectf(t, inboxproof_itf_row(q.Record(state[:]), "relay", 0) != nil, "accepted missing %s", name)
			state[1].value = q.Record(image[:])
		}
		extra: [22]q.Record_Field
		copy(extra[:], image[:])
		extra[21] = {"additional", false}
		state[1].value = q.Record(extra[:])
		testing.expect(t, inboxproof_itf_row(q.Record(state[:]), "relay", 0) != nil, "accepted 22-field image")
		state[1].value = q.Record(image[:])

		// A Prior draft may survive a promotion to the Successor cursor.
		image[0].value, image[1].value, image[2].value, image[3].value = string("Open"), string("Original"), string("Prior"), q.Big_Int("2000000300")
		image[13].value, image[14].value, image[15].value, image[16].value = true, true, true, string("Successor")
		image[18].value, image[19].value, image[20].value = q.Big_Int("1"), q.Big_Int("1"), true
		args := [?]q.Value{string("Exact"), string("AtExpiry"), string("Commit")}
		row[0].value, row[1].value, row[2].value = string("prepare"), q.List(args[:]), string("Denied")
		testing.expect(t, inboxproof_itf_row(q.Record(state[:]), "relay", 7) == nil, "rejected stale Prior at Successor")
		image[2].value = empty
		testing.expect(t, inboxproof_itf_row(q.Record(state[:]), "relay", 7) != nil, "accepted nonempty draft without predecessor")
		image[2].value = string("Prior")
		image[15] = {"unexpected", true}
		testing.expect(t, inboxproof_itf_row(q.Record(state[:]), "relay", 7) != nil, "accepted replacement for indexed")
		image[15] = {"indexed", true}
		saved := pending[3].value
		pending[3].value = string("ChangedToken")
		testing.expect(t, inboxproof_itf_row(q.Record(state[:]), "relay", 7) != nil, "accepted ChangedToken in pending")
		pending[3].value = saved

		for check in ([?]struct {op, arg, result, token, wire: string, valid: bool}{
			{"exchange", "BodyConflict", "Page", "ChangedToken", "ChangedWire", true},
			{"exchange", "BodyConflict", "Page", "Token", "Wire", false},
			{"exchange", "BodyConflict", "Page", "ChangedToken", "Wire", false},
			{"exchange", "BodyConflict", "Page", "Token", "ChangedWire", false},
			{"exchange", "BodyConflict", "Page", "", "", false},
			{"exchange", "Original", "Page", "Token", "Wire", true},
			{"exchange", "SignedConflict", "Page", "ChangedToken", "ChangedWire", false},
			{"exchange", "CanonicalConflict", "Page", "Token", "Wire", true},
			{"exchange", "IncompleteFrame", "Invalid", "", "", true},
			{"exchange", "IncompleteFrame", "Invalid", "", "Wire", false},
			{"reopen", "Prior", "Page", "Token", "Wire", true},
			{"reopen", "Prior", "Page", "ChangedToken", "ChangedWire", false},
			{"reopen", "Successor", "Idle", "Token", "", false},
			{"reopen", "Successor", "Idle", "", "", true},
		}) {
			args[0], args[1] = check.arg, string("Base")
			row[0].value, row[1].value, row[2].value = check.op, q.List(args[:2]), check.result
			row[3].value, row[4].value = check.token, check.wire
			decoded := inboxproof_itf_row(q.Record(state[:]), "relay", 7)
			testing.expectf(t, (decoded == nil) == check.valid, "%s(%s) %s (%s, %s): %v",
				check.op, check.arg, check.result, check.token, check.wire, decoded)
		}
	}

	// Returned bytes belong to the caller's scratch arena.
	@(private = "file")
	inboxproof_read_itf :: proc(t: ^testing.T, root: string, spec: Inboxproof_Trace, a: mem.Allocator) -> ([]u8, bool) {
		path, err := strings.concatenate({root, "/", spec.relative}, a)
		if !testing.expect(t, err == nil) do return nil, false
		name, valid := inboxproof_path(path, a)
		if !testing.expectf(t, valid, "unsafe inboxproof trace %s", spec.relative) do return nil, false
		fd := posix.open(name, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
		if !testing.expectf(t, fd >= 0, "cannot open inboxproof trace %s", spec.relative) do return nil, false
		closed := false
		defer if !closed do testing.expectf(t, posix.close(fd) == .OK, "close inboxproof trace %s", spec.relative)
		st: posix.stat_t
		if !testing.expectf(t, posix.fstat(fd, &st) == .OK && st.st_nlink == 1 &&
			u32(transmute(posix._mode_t)st.st_mode) & 0o170000 == 0o100000 && st.st_size > 0 &&
			st.st_size <= 1024*1024, "invalid inboxproof product %s", spec.relative) {
			return nil, false
		}
		bytes, alloc_error := make([]u8, int(st.st_size), a)
		if !testing.expect(t, alloc_error == nil) do return nil, false
		for got := 0; got < len(bytes); {
			n := posix.read(fd, raw_data(bytes[got:]), c.size_t(int(len(bytes))-got))
			if n < 0 && posix.errno() == .EINTR do continue
			if !testing.expectf(t, n > 0, "incomplete inboxproof product %s", spec.relative) do return nil, false
			got += int(n)
		}
		if !testing.expectf(t, ees_file_eof(i32(fd)), "changed inboxproof product %s", spec.relative) do return nil, false
		close_result := posix.close(fd)
		closed = true
		if !testing.expectf(t, close_result == .OK, "close inboxproof trace %s", spec.relative) do return nil, false
		return bytes, true
	}

	@(private = "file")
	inboxproof_load_itf :: proc(t: ^testing.T, root: string, spec: Inboxproof_Trace, a: mem.Allocator, replay := false) -> (int, bool) {
		bytes, ok := inboxproof_read_itf(t, root, spec, a)
		if !ok do return 0, false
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

	@(test)
	inboxproof_history :: proc(t: ^testing.T) {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
		defer virtual.arena_destroy(&arena)
		a := virtual.arena_allocator(&arena)
		_, standard := os.lookup_env_alloc("NOKO_INBOXPROOF_ITF", a)
		_, mutant := os.lookup_env_alloc("NOKO_INBOXPROOF_MUTANT", a)
		if !testing.expect(t, !standard && !mutant, "inboxproof history requires unset standard replay and mutant selectors") do return

		history := ees_env("NOKO_INBOXPROOF_HISTORY")
		prefixes := ees_env("NOKO_INBOXPROOF_PREFIXES")
		if !testing.expect(t, history != prefixes, "inboxproof history requires separate roots") do return
		names := [?]string{"torn_archived_inputs_test.itf.json", "prune-12.itf.json", "prune-11.itf.json", "torn-21.itf.json", "torn-20.itf.json"}
		counts := [len(names)]int{61, 12, 11, 21, 20}
		if !inboxproof_directory(t, history, names[:1], .Regular, a, private_root = true) do return
		if !inboxproof_directory(t, prefixes, names[1:], .Regular, a, private_root = true) do return

		rows := 0
		for name, i in names {
			root := history if i == 0 else prefixes
			scratch: virtual.Arena
			if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) do return
			defer virtual.arena_destroy(&scratch)
			n, ok := inboxproof_load_itf(t, root, {"reply", name}, virtual.arena_allocator(&scratch), replay = true)
			// The reply fixture reports deferred cleanup failures through t.
			if !ok || testing.failed(t) do return
			if !testing.expectf(t, n == counts[i], "%s: expected %d history rows, got %d", name, counts[i], n) do return
			rows += n
			fmt.println("inboxproof history", name, n)
		}
		fmt.println("inboxproof history complete", len(names), rows)
	}
}
