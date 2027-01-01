#+test
#+build darwin

package main

import "core:encoding/hex"
import "core:testing"
import dd "../../../odin/desktopdelivery"
import di "../../../odin/desktopimage"
import n "../../../odin/desktopimage/native"

// Expected data for one partial Darwin arm64 experiment. There is no entry
// point here. A match carries no inventory verdict, lease or permission.
@(private)
MEASURE_DIRECTED :: Inventory_Request{.Directed, "directed.tsv", "directed"}

@(private)
MEASURE_DIRECTED_PIN :: Inventory_Pin{
	"1c4e075940a173a3877ad75864e100de9da2820cff39cbbe276abe5c42fc9c4b",
	"540cf29687cb9cb1c3092a7d76f895446493b1b458597e620f84f2bdd392d514",
	128996, {1062, 12095, 16469, 35, 5880113},
}

@(private)
MEASURE_SEEDED_PIN :: Inventory_Pin{
	"526eac969d24101438d94d3aa20c59c0ff87cd8de584846dd2d70105a1f226bc",
	"8d8120b559a1abf98422c849277f5a0d12c6b1ab1d9ef5bdc808342246a5b031",
	89890, {1000, 346681, 1025000, 1025, 346524099},
}

@(private)
MEASURE_W_REVISION :: "0031f15b169ada2d912124c310607a71f65e4475"
@(private)
MEASURE_RAVEN_REVISION :: "9fb5bc05a5e8e5299daec843e15e59b1f72c0258"
@(private)
MEASURE_W_INDEX :: 292
@(private)
MEASURE_W_ENTRY :: Entry{
	"iwc_produce_0_appended_cancel_0293_run.itf.json", 12, 4353,
	{0x41, 0x06, 0x44, 0x40, 0x84, 0x90, 0xa7, 0xc1, 0xa1, 0xb0, 0x37, 0x4b, 0x3d, 0x68, 0xcd, 0x7a,
	 0xf9, 0x9a, 0x60, 0x19, 0x47, 0x4e, 0x6c, 0xbe, 0x41, 0x99, 0x9d, 0x49, 0xd5, 0xa6, 0x9a, 0x4c},
}

@(private)
Measure_Row_Coverage :: enum u8 {
	Wire_Only, Fixture_Produce, Open, Physical_New, No_Presented_Delta, Cancellation, Unissued,
}

@(private)
Measure_Row_Plan :: struct {
	row: Row,
	coverage: Measure_Row_Coverage,
}

// cleanCut(1, 1, 0), then directed edges 42, 12, 47 and 48.
@(private)
MEASURE_ROWS :: [12]Measure_Row_Plan{
	{{{}, {.Init, 0}, {}, {}}, .Wire_Only},
	{{{}, {.Bind, 0}, {1, 0, 0, false}, {1, 1}}, .Fixture_Produce},
	{{{1, 0, 0, false}, {.Pre, 0}, {1, 0, 1, false}, {1, 2}}, .Open},
	{{{1, 0, 1, false}, {.Start, 0}, {1, 0, 2, false}, {1, 4}}, .Open},
	{{{1, 0, 2, false}, {.Physical, 1}, {1, 0, 4, false}, {1, 6}}, .Physical_New},
	{{{1, 0, 4, false}, {.Observe, 0}, {1, 0, 6, false}, {1, 8}}, .No_Presented_Delta},
	{{{1, 0, 6, false}, {.Sync, 0}, {1, 0, 7, false}, {1, 9}}, .Open},
	{{{1, 0, 7, false}, {.Post, 0}, {1, 1, 0, false}, {1, 10}}, .Open},
	{{{1, 1, 0, false}, {.Stop, 1}, {1, 1, 0, true}, {5, 0}}, .Cancellation},
	{{{1, 1, 0, true}, {.Start, 0}, {1, 1, 0, true}, {2, 0}}, .Unissued},
	{{{1, 1, 0, true}, {.Inspect, 0}, {1, 1, 0, true}, {6, 0}}, .Unissued},
	{{{1, 1, 0, true}, {.Foreign, 0}, {1, 1, 0, true}, {2, 0}}, .Unissued},
}

@(private)
Measure_Row_Presence :: bit_set[0..=11]

@(private)
MEASURE_ALL_ROWS :: Measure_Row_Presence{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11}

// Compare already-decoded values. Presence is independent of contents so an
// omitted init row cannot hide behind the zero value. Wire field presence
// belongs to decode_work, before a caller records the row as present.
@(private)
measure_plan_rows_match :: proc(selection: Selection, present: Measure_Row_Presence) -> bool {
	if !selection.present || present != MEASURE_ALL_ROWS || selection.digest != MEASURE_W_ENTRY.sha256 {
		return false
	}
	for expected, index in MEASURE_ROWS {
		if selection.rows[index] != expected.row do return false
	}
	return true
}

// Pure pin comparison for the expected side. The seeded pin is mandatory
// inventory metadata, with no selected seeded case. The caller still owns
// both complete inventory checks and must verify original bytes separately.
@(private)
measure_plan_pins_match :: proc(
	request: Inventory_Request, directed, seeded: Inventory_Pin,
	w_revision, raven_revision: string, index: int, entry: Entry,
) -> bool {
	return request == MEASURE_DIRECTED &&
	       directed == MEASURE_DIRECTED_PIN && seeded == MEASURE_SEEDED_PIN &&
	       w_revision == MEASURE_W_REVISION && raven_revision == MEASURE_RAVEN_REVISION &&
	       index == MEASURE_W_INDEX && entry == MEASURE_W_ENTRY
}

@(private)
Measure_Digest_Pin :: struct { name, sha256: string }

@(private)
Measure_File_Pin :: struct {
	name: string,
	bytes: u64,
	sha256: string,
}

@(private)
Measure_Seed_Pins :: struct {
	revision, provisioner_revision, generator_sha256, evidence_sha256: string,
	template: Measure_File_Pin,
	sources: [7]Measure_Digest_Pin,
	snapshot, tool: string,
	dependencies: [4]Measure_Digest_Pin,
	slots: [5]Measure_File_Pin,
	zlib: string,
}

// Independently reviewed wseeds81.json and seed provisioning revision.
@(private)
MEASURE_SEED :: Measure_Seed_Pins{
	revision = "9a3072a4b471795f9fddd29ac992555173fd4770",
	provisioner_revision = "1028767fa6ad38292ad8e3f9a750180868ee5ee8",
	generator_sha256 = "88aca091ed56253c0208c1d66dc6806edd126594b661709b8b85273ff27edcc9",
	evidence_sha256 = "fc22f5bd4be1c0cbb9736433cb2e5508ef7a155c77f7ae64d8221c821de423f7",
	template = {"packaging/desktop/stage-info.plist.in", 1753, "42af56dfddce7798ce8a394abfbc209f829da056e6fa05343c03913b77ce455c"},
	sources = {
		{"packaging/desktop/stage-info.plist.in", "42af56dfddce7798ce8a394abfbc209f829da056e6fa05343c03913b77ce455c"},
		{"tests/desktop_image/check.py", "f9d1033e2eab03badcac3b73a058d510374204766f69d57e2ce1ad5d7a9d7927"},
		{"tests/desktop_image/offline_final_records.py", "5bd984c71828079e365b5a8e289fb4a175751f0259862e077e493d66d84ec96f"},
		{"tests/desktop_image/offline_reader_files.py", "ebece1aa2fd7bc8c74f1b0ead0c5deab8a5f173c249ca67df991de38ee19f9d5"},
		{"tests/desktop_image/private_copy_fixture.py", "483e793964f3a50b62085486bddf285edd9a7a6502bdd5a819f940f4209b3e1e"},
		{"tests/desktop_image/test_offline_source_readers.py", "8f994ab0ec8d67ad66875585ecb492995da24ef3753d1b8ad025e9b723d879be"},
		{"tests/desktop_image/work-measure.md", "d39adb2aae31166e0f64fd3ab812340f4e21cf1e21be755ef62537dbafc67430"},
	},
	snapshot = "61e637f82eb7f4198f49da1455bb7176dd1305e900f5022314b4ad94d04cce47",
	tool = "05d779d422b2170ad37718a2353b4c9cf2bdc2a73e12d20815e2b26d1937d276",
	dependencies = {
		{"emaki", "84134c1dff7468e08c6e6cd62dc1c143fa8aefbe959ac1f2d525b4ff3f18971b"},
		{"hako-sqlite", "78bb8590d0ca9e16c69b3acfa821edc476cdbd92b861e5c377998f247260284f"},
		{"http-tls", "91532ca16b97971bd122a5e439ccc9260d5c002160522e6478ee422473ff55b1"},
		{"soko", "7344c830dac0d0a90027fd5cdfc4b3746c66861a5dfea91026960f1c3a472ff3"},
	},
	slots = {
		{"main.bin", 304, "2997013840974c9f9b6de1a31de0aab51628c1a547322e89063a29ef0986d79c"},
		{"cli.bin", 304, "d4a1cc1f469e1f42dfab1368f7b37952e665a702b2e048a78a3b35d2f8093284"},
		{"storage.bin", 304, "e4eeb0cff311600c8370a8485dbb4b2de3c3091993c8ae9866d884e34b6f11ba"},
		{"Info.plist", 1756, "78ace65beb6f824721ecbc6c2fbb68ec2be08a95610b8a72c322683e4dba992b"},
		{"icon.bin", 2534, "d3fe3564f7fdebecf11f6e898b4504a708065f4d44a002be337253ea5ea23f2d"},
	},
	zlib = "1.2.12",
}

@(private)
Measure_Export_File :: struct { path, bytes: string }
@(private)
Measure_Stage_Member :: struct {
	path: string,
	kind: dd.Member_Kind,
	role: dd.Role,
	mode: u16,
}

// Fixture layouts are independent of the native exporter and bundle readers.
@(private)
MEASURE_BUILD_ID :: dd.ID{0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xab, 0xcd, 0xef, 0x01, 0x23, 0x45, 0x67}
@(private)
MEASURE_STAGE_ID :: dd.ID{0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88}
@(private)
MEASURE_FIXTURE_REVISION :: "0123456789abcdef0123456789abcdef01234567"
@(private)
MEASURE_FIXTURE_SOKO :: "2596ef557673c1391ce557dfe8f5ee01d1c991be"
@(private)
MEASURE_VERSION :: "2.4.7-rc.3+offline"
@(private)
MEASURE_BUILD_NUMBER :: 93
@(private)
MEASURE_BUILD_FLOOR :: 90
@(private)
MEASURE_TARGET :: "darwin_arm64"

@(private)
MEASURE_SOURCE_FILES :: [5]Measure_Export_File{
	{"VERSION", "2.4.7-rc.3+offline\n"},
	{"vendor/emaki/input", "emaki fixture"},
	{"vendor/hako/.raven/libhako_sqlite.a", "sqlite archive fixture"},
	{"vendor/odin-http-client/.raven/tls/input", "TLS fixture"},
	{"vendor/soko/input", "soko fixture"},
}
@(private)
MEASURE_TOOL_FILES :: [1]Measure_Export_File{{"odin", "inert compiler fixture"}}
@(private)
MEASURE_STAGE_MEMBERS :: [8]Measure_Stage_Member{
	{"Contents", .Directory, .App, 0o755},
	{"Contents/Info.plist", .Plist, .App, 0o644},
	{"Contents/MacOS", .Directory, .App, 0o755},
	{"Contents/MacOS/noko", .Executable, .CLI, 0o755},
	{"Contents/MacOS/noko-app", .Executable, .App, 0o755},
	{"Contents/MacOS/noko-storage", .Executable, .Storage, 0o755},
	{"Contents/Resources", .Directory, .App, 0o755},
	{"Contents/Resources/NokoAppIcon.icns", .Icon, .App, 0o644},
}

@(private)
Measure_Call :: enum u8 {
	Invalid, Open, Engine, Consume, Current, Read, Keychain, Copy, Walk, Cleanup, Contain, Permission, Close,
}

// In entry order. A span repeats only a single current site and boundary.
// first/last are inclusive global current numbers, or local containment
// permission numbers. Nested spans run inside the preceding Read/Copy/Walk
// or Contain call. Outcome is the expected return associated with the entry.
@(private)
Measure_Call_Span :: struct {
	call: Measure_Call,
	site: Site,
	effect: di.Effect,
	first, last: u16,
	outcome: n.Engine_Outcome,
}

@(private = "file")
MEASURE_COMPLETE :: n.Engine_Outcome{.Complete, .None, .None}
@(private = "file")
MEASURE_CANCELLED :: n.Engine_Outcome{.Refused, .Cancelled, .None}
@(private = "file")
MEASURE_IDENTITY :: n.Engine_Outcome{.Refused, .Identity, .None}
@(private = "file")
MEASURE_AUTHORITY :: n.Engine_Outcome{.Refused, .Authority, .None}
@(private = "file")
MEASURE_UNPINNED :: n.Engine_Outcome{.Unknown, .Recovery_Required, .None}

// Every case that reaches the engine shares these exact entries through
// Source_Recheck completion. The selected case supplies its own suffix.
@(private)
MEASURE_ENGINE_PREFIX :: [21]Measure_Call_Span{
	{.Open, .Invalid, .None, 0, 0, MEASURE_COMPLETE},
	{.Engine, .Invalid, .None, 0, 0, {}}, // Complete result is stored in the case.
	{.Consume, .Engine, .Produce_Grant, 0, 0, MEASURE_COMPLETE},
	{.Current, .Engine, .Produce_Grant, 1, 1, MEASURE_COMPLETE},
	{.Current, .Engine, .Build_Argv, 2, 2, MEASURE_COMPLETE},
	{.Read, .Read, .Build_Argv, 0, 0, MEASURE_COMPLETE},
	{.Current, .Read, .Build_Argv, 3, 8, MEASURE_COMPLETE},
	{.Current, .Engine, .Build_Argv, 9, 9, MEASURE_COMPLETE},
	{.Current, .Engine, .Darwin_Stage, 10, 10, MEASURE_COMPLETE},
	{.Current, .Engine, .Darwin_Stage, 11, 11, MEASURE_COMPLETE},
	{.Current, .Engine, .Creation_Pins, 12, 12, MEASURE_COMPLETE},
	{.Current, .Engine, .Creation_Pins, 13, 13, MEASURE_COMPLETE},
	{.Current, .Engine, .Source_Custody, 14, 14, MEASURE_COMPLETE},
	{.Current, .Engine, .Source_Custody, 15, 15, MEASURE_COMPLETE},
	{.Current, .Engine, .Explicit_Keychain, 16, 16, MEASURE_COMPLETE},
	{.Keychain, .Engine, .Explicit_Keychain, 0, 0, MEASURE_COMPLETE},
	{.Current, .Engine, .Explicit_Keychain, 17, 17, MEASURE_COMPLETE},
	{.Current, .Engine, .Source_Recheck, 18, 18, MEASURE_COMPLETE},
	{.Read, .Read, .Source_Recheck, 0, 0, MEASURE_COMPLETE},
	{.Current, .Read, .Source_Recheck, 19, 24, MEASURE_COMPLETE},
	{.Current, .Engine, .Source_Recheck, 25, 25, MEASURE_COMPLETE},
}

@(private)
Measure_Case_Plan :: struct {
	fault: Fault,
	has_engine, compares_directed: bool,
	suffix_count: int,
	suffix: [12]Measure_Call_Span,
	engine: n.Engine_Result,
}

// Each engine result literal covers all fields, with the omitted fields zero.
// The baseline controls have no engine result. Only Cancel_9 compares the
// directed trace, and then only its physical and cancellation samples.
@(private = "file")
MEASURE_CASES :: [Case_ID]Measure_Case_Plan{
	.Invalid = {},
	.Cancel_9 = {
		fault = {.Cancel_9, .Engine, .Sign_Storage, 1},
		has_engine = true, compares_directed = true, suffix_count = 12,
		suffix = {
			{.Current, .Engine, .Private_Copy, 26, 26, MEASURE_COMPLETE},
			{.Copy, .Copy, .Private_Copy, 0, 0, MEASURE_COMPLETE},
			{.Current, .Copy, .Private_Copy, 27, 178, MEASURE_COMPLETE},
			{.Current, .Engine, .Private_Copy, 179, 179, MEASURE_COMPLETE},
			{.Walk, .Walk, .Private_Copy, 0, 0, MEASURE_COMPLETE},
			{.Current, .Walk, .Private_Copy, 180, 218, MEASURE_COMPLETE},
			{.Current, .Engine, .Private_Copy, 219, 219, MEASURE_COMPLETE},
			{.Current, .Engine, .Sign_Storage, 220, 220, MEASURE_CANCELLED},
			{.Cleanup, .Engine, .Sign_Storage, 0, 0, MEASURE_COMPLETE},
			{.Contain, .Contain, .Private_Copy, 0, 0, MEASURE_COMPLETE},
			{.Permission, .Contain, .Private_Copy, 1, 33, MEASURE_COMPLETE},
			{.Close, .Invalid, .None, 0, 0, MEASURE_COMPLETE},
		},
		engine = {
			outcome = MEASURE_CANCELLED,
			row = {op = .Cancel, reply = .Failed, s = {
				attempt = .A, orig_stage = .Stage_Bytes, orig_install = .A, phase = .Failed,
				progress = {8, .Private_Copy, .Sign_Storage, 8, true, 1},
				content = {app = .Stage_Bytes},
			}},
		},
	},
	.Nil_Base = {
		fault = {.Nil_Base, .Invalid, .None, 0},
		suffix_count = 2,
		suffix = {
			{.Open, .Invalid, .None, 0, 0, MEASURE_AUTHORITY},
			{.Close, .Invalid, .None, 0, 0, MEASURE_AUTHORITY},
			{}, {}, {}, {}, {}, {}, {}, {}, {}, {},
		},
	},
	.Empty_Base = {
		fault = {.Empty_Base, .Invalid, .None, 0},
		suffix_count = 2,
		suffix = {
			{.Open, .Invalid, .None, 0, 0, MEASURE_IDENTITY},
			{.Close, .Invalid, .None, 0, 0, MEASURE_IDENTITY},
			{}, {}, {}, {}, {}, {}, {}, {}, {}, {},
		},
	},
	.Cancel_8 = {
		fault = {.Cancel_8, .Engine, .Private_Copy, 1},
		has_engine = true, suffix_count = 4,
		suffix = {
			{.Current, .Engine, .Private_Copy, 26, 26, MEASURE_CANCELLED},
			{.Cleanup, .Engine, .Private_Copy, 0, 0, MEASURE_COMPLETE},
			{.Contain, .Contain, .Private_Copy, 0, 0, MEASURE_COMPLETE},
			{.Close, .Invalid, .None, 0, 0, MEASURE_COMPLETE},
			{}, {}, {}, {}, {}, {}, {}, {},
		},
		engine = {
			outcome = MEASURE_CANCELLED,
			row = {op = .Cancel, reply = .Failed, s = {
				attempt = .A, orig_stage = .Stage_Bytes, orig_install = .A, phase = .Failed,
				progress = {7, .Source_Recheck, .Private_Copy, 7, true, 1},
			}},
		},
	},
	.Existing = {
		fault = {.Existing, .Invalid, .None, 0},
		has_engine = true, suffix_count = 6,
		suffix = {
			{.Current, .Engine, .Private_Copy, 26, 26, MEASURE_COMPLETE},
			{.Copy, .Copy, .Private_Copy, 0, 0, MEASURE_IDENTITY},
			{.Current, .Copy, .Private_Copy, 27, 35, MEASURE_COMPLETE},
			{.Cleanup, .Engine, .Private_Copy, 0, 0, MEASURE_COMPLETE},
			{.Contain, .Contain, .Private_Copy, 0, 0, MEASURE_COMPLETE},
			{.Close, .Invalid, .None, 0, 0, MEASURE_COMPLETE},
			{}, {}, {}, {}, {}, {},
		},
		engine = {
			outcome = MEASURE_IDENTITY,
			row = {
				op = .Complete, reply = .Refused,
				input = {{.A, .Private_Copy}, {.Clean, .Absent, .Absent, false}},
				s = {
					attempt = .A, orig_stage = .Stage_Bytes, orig_install = .A, phase = .Refused,
					progress = {7, .Source_Recheck, .Private_Copy, 7, true, 1},
				},
			},
		},
	},
	.Veto_12 = {
		fault = {.Veto_12, .Copy, .Private_Copy, 12},
		has_engine = true, suffix_count = 7,
		suffix = {
			{.Current, .Engine, .Private_Copy, 26, 26, MEASURE_COMPLETE},
			{.Copy, .Copy, .Private_Copy, 0, 0, {.Unknown, .Cancelled, .None}},
			{.Current, .Copy, .Private_Copy, 27, 37, MEASURE_COMPLETE},
			{.Current, .Copy, .Private_Copy, 38, 38, MEASURE_CANCELLED},
			{.Cleanup, .Engine, .Private_Copy, 0, 0, MEASURE_UNPINNED},
			{.Contain, .Contain, .Private_Copy, 0, 0, MEASURE_UNPINNED},
			{.Close, .Invalid, .None, 0, 0, MEASURE_COMPLETE},
			{}, {}, {}, {}, {},
		},
		engine = {
			outcome = {.Unknown, .Cancelled, .Recovery_Required},
			row = {
				op = .Complete, reply = .Unknown,
				input = {{.A, .Private_Copy}, {.Unknown, .Absent, .Absent, false}},
				s = {
					attempt = .A, orig_stage = .Stage_Bytes, orig_install = .A, phase = .Recovery,
					progress = {7, .Source_Recheck, .Private_Copy, 7, true, 1}, cleanup = .Pending,
				},
			},
		},
	},
}

// Pure lookup by the full requested perturbation. A case ID alone cannot
// substitute a different site, effect or occurrence.
@(private)
measure_plan_case :: proc(fault: Fault) -> (Measure_Case_Plan, bool) {
	if fault.id <= .Invalid || fault.id > .Veto_12 do return {}, false
	cases := MEASURE_CASES
	plan := cases[fault.id]
	if plan.fault != fault do return {}, false
	return plan, true
}

// These are current entry numbers, independent of callback return indices.
@(private)
MEASURE_CANDIDATE_BRACKET :: [2]u16{37, 38}
@(private)
MEASURE_SOURCE_BRACKET :: [2]u16{42, 43}
@(private)
MEASURE_STOP_CURRENT :: 220

@(test)
work_measure_plan_pins :: proc(t: ^testing.T) {
	request := Inventory_Request{.Directed, "directed.tsv", "directed"}
	directed, seeded := inventory_pin(.Directed), inventory_pin(.Seeded)
	entry, err := decode_manifest_line("12\tiwc_produce_0_appended_cancel_0293_run.itf.json\t4353\t" +
		"410644408490a7c1a1b0374b3d68cd7af99a6019474e6cbe41999d49d5a69a4c")
	if !testing.expect_value(t, err, dd.Error.None) do return
	testing.expect(t, measure_plan_pins_match(request, directed, seeded,
		INVENTORY_REVISION, INVENTORY_RAVEN_REVISION, 292, entry))
	for probe in ([?]Inventory_Request{
		{.Seeded, "directed.tsv", "directed"}, {.Directed, "Directed.tsv", "directed"},
		{.Directed, "directed.tsv", "Directed"}, {},
	}) {
		testing.expect(t, !measure_plan_pins_match(probe, directed, seeded,
			INVENTORY_REVISION, INVENTORY_RAVEN_REVISION, 292, entry))
	}

	w, raven := INVENTORY_REVISION, INVENTORY_RAVEN_REVISION
	testing.expect(t, !measure_plan_pins_match(request, directed, seeded, w, raven, 293, entry))
	testing.expect(t, !measure_plan_pins_match(request, directed, seeded, "", raven, 292, entry))
	testing.expect(t, !measure_plan_pins_match(request, directed, seeded, w, "", 292, entry))
	testing.expect(t, !measure_plan_pins_match(request, directed, {}, w, raven, 292, entry))

	for i in 0 ..< 4 {
		probe := entry
		switch i {
		case 0: probe.sha256[31] ~= 1
		case 1: probe.rows -= 1
		case 2: probe.bytes -= 1
		case 3: probe.name = "iwc_produce_0_appended_failure_0292_run.itf.json"
		}
		testing.expect(t, !measure_plan_pins_match(request, directed, seeded, w, raven, 292, probe))
	}
	for i in 0 ..< 8 {
		probe := directed
		switch i {
		case 0: probe.digest = seeded.digest
		case 1: probe.key = seeded.key
		case 2: probe.manifest_bytes -= 1
		case 3: probe.limits.count -= 1
		case 4: probe.limits.trace_bytes -= 1
		case 5: probe.limits.rows -= 1
		case 6: probe.limits.trace_rows -= 1
		case 7: probe.limits.bytes -= 1
		}
		testing.expect(t, !measure_plan_pins_match(request, probe, seeded, w, raven, 292, entry))
	}
}

@(test)
work_measure_plan_fixture_literals :: proc(t: ^testing.T) {
	testing.expect_value(t, MEASURE_SEED.revision, "9a3072a4b471795f9fddd29ac992555173fd4770")
	testing.expect_value(t, MEASURE_SEED.provisioner_revision, "1028767fa6ad38292ad8e3f9a750180868ee5ee8")
	testing.expect_value(t, MEASURE_SEED.template.bytes, u64(1753))
	testing.expect_value(t, MEASURE_SEED.zlib, "1.2.12")
	names := [5]string{"main.bin", "cli.bin", "storage.bin", "Info.plist", "icon.bin"}
	sizes := [5]u64{304, 304, 304, 1756, 2534}
	for slot, i in MEASURE_SEED.slots {
		testing.expect_value(t, slot.name, names[i])
		testing.expect_value(t, slot.bytes, sizes[i])
		digest: dd.Digest
		decoded, ok := hex.decode_into_buffer(transmute([]u8)slot.sha256, digest[:])
		testing.expect(t, ok)
		testing.expect_value(t, len(decoded), len(digest))
		testing.expect(t, digest != {})
	}
	testing.expect_value(t, MEASURE_SEED.sources[0].sha256, MEASURE_SEED.template.sha256)
	testing.expect_value(t, MEASURE_SEED.sources[6].name, "tests/desktop_image/work-measure.md")
	testing.expect_value(t, MEASURE_SEED.dependencies[1].name, "hako-sqlite")
	testing.expect_value(t, MEASURE_BUILD_NUMBER, 93)
	testing.expect_value(t, MEASURE_BUILD_FLOOR, 90)
	testing.expect_value(t, MEASURE_SOURCE_FILES[0].bytes, "2.4.7-rc.3+offline\n")
	testing.expect_value(t, MEASURE_STAGE_MEMBERS[5],
		Measure_Stage_Member{"Contents/MacOS/noko-storage", .Executable, .Storage, 0o755})
}

@(test)
work_measure_plan_row_fields :: proc(t: ^testing.T) {
	// Independent columns from the directed declaration and cleanPrefix.
	ops := [12]Op{.Init, .Bind, .Pre, .Start, .Physical, .Observe, .Sync, .Post, .Stop, .Start, .Inspect, .Foreign}
	phases := [12]u8{0, 0, 1, 2, 4, 6, 7, 0, 0, 0, 0, 0}
	replies := [12]u8{0, 1, 1, 1, 1, 1, 1, 1, 5, 2, 6, 2}
	changes := [12]u8{0, 1, 2, 4, 6, 8, 9, 10, 0, 0, 0, 0}
	coverage := [12]Measure_Row_Coverage{
		.Wire_Only, .Fixture_Produce, .Open, .Open, .Physical_New, .No_Presented_Delta,
		.Open, .Open, .Cancellation, .Unissued, .Unissued, .Unissued,
	}

	selected := Selection{digest = MEASURE_W_ENTRY.sha256, present = true}
	audit: Cursor
	expected_rows := MEASURE_ROWS
	for op, i in ops {
		state := Cursor{u8(i > 0), u8(i >= 7), phases[i], i >= 8}
		row := Row{audit, {op, u8(i == 4 || i == 8)}, state, {replies[i], changes[i]}}
		selected.rows[i] = row
		audit = state
		testing.expect_value(t, expected_rows[i].coverage, coverage[i])
	}
	testing.expect(t, measure_plan_rows_match(selected, MEASURE_ALL_ROWS))

	for i in 0 ..< len(selected.rows) {
		testing.expect(t, !measure_plan_rows_match(selected, MEASURE_ALL_ROWS - Measure_Row_Presence{i}))
		for field in 0 ..< 12 {
			probe := selected
			row := &probe.rows[i]
			switch field {
			case 0: row.audit.operation ~= 1
			case 1: row.audit.prefix ~= 1
			case 2: row.audit.phase ~= 1
			case 3: row.audit.stopped = !row.audit.stopped
			case 4: row.input.op = .Poll
			case 5: row.input.sample ~= 1
			case 6: row.state.operation ~= 1
			case 7: row.state.prefix ~= 1
			case 8: row.state.phase ~= 1
			case 9: row.state.stopped = !row.state.stopped
			case 10: row.output.reply ~= 1
			case 11: row.output.change ~= 1
			}
			testing.expect(t, !measure_plan_rows_match(probe, MEASURE_ALL_ROWS))
		}
	}

	wrong_digest := selected
	wrong_digest.digest[0] ~= 1
	testing.expect(t, !measure_plan_rows_match(wrong_digest, MEASURE_ALL_ROWS))
	selected.present = false
	testing.expect(t, !measure_plan_rows_match(selected, MEASURE_ALL_ROWS))
}

@(test)
work_measure_plan_missing_wire_field :: proc(t: ^testing.T) {
	// Even a field expected to be zero must exist before recording presence.
	wire :: `{"#meta":{"index":0},"audit":` + EMPTY_CURSOR_JSON +
		`,"input":{"op":"init","sample":{"#bigint":"0"}},"state":` + EMPTY_CURSOR_JSON +
		`,"output":{"reply":{"#bigint":"0"}}}`
	buffer: [len(wire)]u8
	copy(buffer[:], wire)
	row, err := decode_work(buffer[:], 0)
	testing.expect_value(t, err, dd.Error.Invalid)
	testing.expect_value(t, row, Row{})
}

@(test)
work_measure_plan_case_order :: proc(t: ^testing.T) {
	cases := [?]struct {
		fault: Fault,
		suffix: []Measure_Call,
		engine, nested, permissions: u16,
		terminal: n.Engine_Outcome,
	}{
		{{.Cancel_9, .Engine, .Sign_Storage, 1}, {.Current, .Copy, .Current, .Current, .Walk, .Current,
			 .Current, .Current, .Cleanup, .Contain, .Permission, .Close}, 17, 203, 33, {.Refused, .Cancelled, .None}},
		{{.Nil_Base, .Invalid, .None, 0}, {.Open, .Close}, 0, 0, 0, {.Refused, .Authority, .None}},
		{{.Empty_Base, .Invalid, .None, 0}, {.Open, .Close}, 0, 0, 0, {.Refused, .Identity, .None}},
		{{.Cancel_8, .Engine, .Private_Copy, 1}, {.Current, .Cleanup, .Contain, .Close}, 14, 12, 0, {.Refused, .Cancelled, .None}},
		{{.Existing, .Invalid, .None, 0}, {.Current, .Copy, .Current, .Cleanup, .Contain, .Close}, 14, 21, 0, {.Refused, .Identity, .None}},
		{{.Veto_12, .Copy, .Private_Copy, 12}, {.Current, .Copy, .Current, .Current, .Cleanup, .Contain, .Close}, 14, 24, 0, {.Unknown, .Cancelled, .Recovery_Required}},
	}
	for test in cases {
		plan, found := measure_plan_case(test.fault)
		if !testing.expect(t, found) do continue
		testing.expect_value(t, plan.compares_directed, test.fault.id == .Cancel_9)
		testing.expect_value(t, plan.has_engine, test.engine > 0)
		engine, nested, permissions: u16
		prefix: [21]Measure_Call
		if plan.has_engine {
			for span, index in MEASURE_ENGINE_PREFIX {
				prefix[index] = span.call
				if span.call != .Current do continue
				testing.expect_value(t, span.first, engine + nested + 1)
				if span.site == .Engine {
					engine += span.last - span.first + 1
				} else {
					nested += span.last - span.first + 1
				}
			}
			testing.expect_value(t, prefix, [21]Measure_Call{
				.Open, .Engine, .Consume, .Current, .Current, .Read, .Current,
				.Current, .Current, .Current, .Current, .Current, .Current, .Current,
				.Current, .Keychain, .Current, .Current, .Read, .Current, .Current,
			})
			testing.expect_value(t, plan.engine.outcome, test.terminal)
			testing.expect_value(t, plan.engine.row.s.progress.consumed, u8(1))
			testing.expect_value(t, plan.engine.row.s.progress.cut, u8(8 if plan.compares_directed else 7))
		} else {
			testing.expect_value(t, plan.engine, n.Engine_Result{})
			testing.expect_value(t, plan.suffix[0].outcome, test.terminal)
			testing.expect_value(t, plan.suffix[1].outcome, test.terminal)
		}

		if !testing.expect_value(t, plan.suffix_count, len(test.suffix)) do continue
		for span, index in plan.suffix[:plan.suffix_count] {
			testing.expect_value(t, span.call, test.suffix[index])
			switch span.call {
			case .Current:
				testing.expect_value(t, span.first, engine + nested + 1)
				if span.site == .Engine {
					engine += span.last - span.first + 1
				} else {
					nested += span.last - span.first + 1
				}
			case .Permission:
				testing.expect_value(t, span.first, u16(1))
				permissions += span.last
			case .Invalid, .Open, .Engine, .Consume, .Read, .Keychain, .Copy, .Walk, .Cleanup, .Contain, .Close:
			}
		}
		testing.expect_value(t, engine, test.engine)
		testing.expect_value(t, nested, test.nested)
		testing.expect_value(t, permissions, test.permissions)
		for unused in plan.suffix[plan.suffix_count:] {
			testing.expect_value(t, unused, Measure_Call_Span{})
		}

		for field in 0 ..< 3 {
			wrong := test.fault
			switch field {
			case 0: wrong.site = .Walk
			case 1: wrong.step = .Sign_Cli
			case 2: wrong.ordinal += 1
			}
			absent, matched := measure_plan_case(wrong)
			testing.expect(t, !matched)
			testing.expect_value(t, absent, Measure_Case_Plan{})
		}
	}

	for invalid in ([?]Case_ID{.Invalid, Case_ID(255)}) {
		absent, matched := measure_plan_case({id = invalid})
		testing.expect(t, !matched)
		testing.expect_value(t, absent, Measure_Case_Plan{})
	}
}

@(test)
work_measure_plan_exact_stop_sites :: proc(t: ^testing.T) {
	cancel_9, cancel_9_found := measure_plan_case({.Cancel_9, .Engine, .Sign_Storage, 1})
	cancel_8, cancel_8_found := measure_plan_case({.Cancel_8, .Engine, .Private_Copy, 1})
	existing, existing_found := measure_plan_case({.Existing, .Invalid, .None, 0})
	veto, veto_found := measure_plan_case({.Veto_12, .Copy, .Private_Copy, 12})
	if !testing.expect(t, cancel_9_found && cancel_8_found && existing_found && veto_found) do return

	testing.expect_value(t, MEASURE_CANDIDATE_BRACKET, [2]u16{37, 38})
	testing.expect_value(t, MEASURE_SOURCE_BRACKET, [2]u16{42, 43})
	testing.expect_value(t, MEASURE_STOP_CURRENT, 220)
	testing.expect_value(t, cancel_9.suffix[3],
		Measure_Call_Span{.Current, .Engine, .Private_Copy, 179, 179, {.Complete, .None, .None}})
	testing.expect_value(t, cancel_9.suffix[7],
		Measure_Call_Span{.Current, .Engine, .Sign_Storage, 220, 220, {.Refused, .Cancelled, .None}})
	testing.expect_value(t, cancel_9.suffix[8].effect, di.Effect.Sign_Storage)
	testing.expect_value(t, cancel_9.suffix[10].effect, di.Effect.Private_Copy)
	testing.expect_value(t, cancel_9.engine.row, di.Row{
		op = .Cancel, reply = .Failed, s = {
			attempt = .A, orig_install = .A, orig_stage = .Stage_Bytes, phase = .Failed,
			progress = {8, .Private_Copy, .Sign_Storage, 8, true, 1}, content = {app = .Stage_Bytes},
		},
	})

	testing.expect_value(t, cancel_8.suffix[0],
		Measure_Call_Span{.Current, .Engine, .Private_Copy, 26, 26, {.Refused, .Cancelled, .None}})
	testing.expect_value(t, cancel_8.engine.row.op, di.Operation.Cancel)
	testing.expect_value(t, cancel_8.engine.row.input, di.Input{})
	testing.expect_value(t, cancel_8.engine.row.s.phase, di.Phase.Failed)

	testing.expect_value(t, existing.suffix[1].outcome, n.Engine_Outcome{.Refused, .Identity, .None})
	testing.expect_value(t, existing.suffix[2],
		Measure_Call_Span{.Current, .Copy, .Private_Copy, 27, 35, {.Complete, .None, .None}})
	testing.expect_value(t, existing.engine.row.op, di.Operation.Complete)
	testing.expect_value(t, existing.engine.row.input,
		di.Input{{.A, .Private_Copy}, {.Clean, .Absent, .Absent, false}})
	testing.expect_value(t, existing.engine.row.reply, di.Reply.Refused)
	testing.expect_value(t, existing.engine.row.s.cleanup, di.Cleanup.None)

	testing.expect_value(t, veto.suffix[1].outcome, n.Engine_Outcome{.Unknown, .Cancelled, .None})
	testing.expect_value(t, veto.suffix[3],
		Measure_Call_Span{.Current, .Copy, .Private_Copy, 38, 38, {.Refused, .Cancelled, .None}})
	testing.expect_value(t, veto.suffix[4].outcome, n.Engine_Outcome{.Unknown, .Recovery_Required, .None})
	testing.expect_value(t, veto.suffix[5].outcome, n.Engine_Outcome{.Unknown, .Recovery_Required, .None})
	testing.expect_value(t, veto.suffix[6].outcome, n.Engine_Outcome{.Complete, .None, .None})
	testing.expect_value(t, veto.engine.row.op, di.Operation.Complete)
	testing.expect_value(t, veto.engine.row.input,
		di.Input{{.A, .Private_Copy}, {.Unknown, .Absent, .Absent, false}})
	testing.expect_value(t, veto.engine.row.s.phase, di.Phase.Recovery)
	testing.expect_value(t, veto.engine.row.reply, di.Reply.Unknown)
	testing.expect_value(t, veto.engine.row.s.cleanup, di.Cleanup.Pending)
}
