#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:encoding/hex"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import dd "../../../odin/desktopdelivery"

// Same inert payload literals as the writer's file-private fixture.
@(private = "file")
MEASURE_FIXTURE_RECORD_CHECK_TEST_HEX :: [5]string{
	"cffaedfe0c00000100000000020000000600000000010000000000000000000032000000200000000100000000000e00" +
	"00000f000100000003000000000001000e000000200000000c0000002f7573722f6c69622f64796c6400000000000000" +
	"0c00000038000000180000000000000000000000000000002f7573722f6c69622f6c696253797374656d2e422e64796c" +
	"69620000000000001800008060000000180000000000000000000000000000002f53797374656d2f4c6962726172792f" +
	"4672616d65776f726b732f436f7265466f756e646174696f6e2e6672616d65776f726b2f436f7265466f756e64617469" +
	"6f6e0000000000002800008018000000000000000000000000000000000000001d000000100000002001000010000000" +
	"01010101010101010101010101010101",
	"cffaedfe0c00000100000000020000000600000000010000000000000000000032000000200000000100000000000e00" +
	"00000f000100000003000000000001000e000000200000000c0000002f7573722f6c69622f64796c6400000000000000" +
	"0c00000038000000180000000000000000000000000000002f7573722f6c69622f6c696253797374656d2e422e64796c" +
	"69620000000000001800008060000000180000000000000000000000000000002f53797374656d2f4c6962726172792f" +
	"4672616d65776f726b732f436f7265466f756e646174696f6e2e6672616d65776f726b2f436f7265466f756e64617469" +
	"6f6e0000000000002800008018000000000000000000000000000000000000001d000000100000002001000010000000" +
	"02020202020202020202020202020202",
	"cffaedfe0c00000100000000020000000600000000010000000000000000000032000000200000000100000000000e00" +
	"00000f000100000003000000000001000e000000200000000c0000002f7573722f6c69622f64796c6400000000000000" +
	"0c00000038000000180000000000000000000000000000002f7573722f6c69622f6c696253797374656d2e422e64796c" +
	"69620000000000001800008060000000180000000000000000000000000000002f53797374656d2f4c6962726172792f" +
	"4672616d65776f726b732f436f7265466f756e646174696f6e2e6672616d65776f726b2f436f7265466f756e64617469" +
	"6f6e0000000000002800008018000000000000000000000000000000000000001d000000100000002001000010000000" +
	"03030303030303030303030303030303",
	"3c3f786d6c2076657273696f6e3d22312e302220656e636f64696e673d225554462d38223f3e0a3c21444f4354595045" +
	"20706c697374205055424c494320222d2f2f4170706c652f2f44544420504c49535420312e302f2f454e222022687474" +
	"703a2f2f7777772e6170706c652e636f6d2f445444732f50726f70657274794c6973742d312e302e647464223e0a3c70" +
	"6c6973742076657273696f6e3d22312e30223e3c646963743e0a3c6b65793e434642756e646c655061636b6167655479" +
	"70653c2f6b65793e3c737472696e673e4150504c3c2f737472696e673e0a3c6b65793e434642756e646c654578656375" +
	"7461626c653c2f6b65793e3c737472696e673e6e6f6b6f2d6170703c2f737472696e673e0a3c6b65793e434642756e64" +
	"6c654964656e7469666965723c2f6b65793e3c737472696e673e636f6d2e7461636f676970732e6e6f6b6f2e6170703c" +
	"2f737472696e673e0a3c6b65793e434642756e646c654e616d653c2f6b65793e3c737472696e673e4e6f6b6f3c2f7374" +
	"72696e673e0a3c6b65793e434642756e646c65446973706c61794e616d653c2f6b65793e3c737472696e673e4e6f6b6f" +
	"3c2f737472696e673e0a3c6b65793e434642756e646c6549636f6e46696c653c2f6b65793e3c737472696e673e4e6f6b" +
	"6f41707049636f6e3c2f737472696e673e0a3c6b65793e434642756e646c6553686f727456657273696f6e537472696e" +
	"673c2f6b65793e3c737472696e673e322e342e373c2f737472696e673e0a3c6b65793e434642756e646c655665727369" +
	"6f6e3c2f6b65793e3c737472696e673e39333c2f737472696e673e0a3c6b65793e4c534d696e696d756d53797374656d" +
	"56657273696f6e3c2f6b65793e3c737472696e673e31342e303c2f737472696e673e0a3c6b65793e4c535549456c656d" +
	"656e743c2f6b65793e3c747275652f3e0a3c6b65793e4e53486967685265736f6c7574696f6e43617061626c653c2f6b" +
	"65793e3c747275652f3e0a3c6b65793e4e534170706c654576656e747355736167654465736372697074696f6e3c2f6b" +
	"65793e3c737472696e673e4e6f6b6f2073656e6473204170706c65206576656e7473207768656e20796f752061757468" +
	"6f72697a65206120776f726b666c6f7720746f20636f6e74726f6c20616e6f74686572206170702e3c2f737472696e67" +
	"3e0a3c6b65793e4e53436f6e746163747355736167654465736372697074696f6e3c2f6b65793e3c737472696e673e4e" +
	"6f6b6f20726561647320636f6e7461637473207768656e20796f7520617574686f72697a65206120776f726b666c6f77" +
	"20746f206c6f6f6b207570206120706572736f6e2e3c2f737472696e673e0a3c6b65793e4e5343616c656e6461727355" +
	"736167654465736372697074696f6e3c2f6b65793e3c737472696e673e4e6f6b6f20726561647320796f75722063616c" +
	"656e64617220666f722063616c656e64617220616374696f6e7320796f7520617574686f72697a652e3c2f737472696e" +
	"673e0a3c6b65793e4e5343616c656e6461727346756c6c41636365737355736167654465736372697074696f6e3c2f6b" +
	"65793e3c737472696e673e4e6f6b6f206368616e6765732063616c656e646172206576656e7473207768656e20796f75" +
	"20617574686f72697a65206120776f726b666c6f7720746f206d616e616765207468656d2e3c2f737472696e673e0a3c" +
	"6b65793e4e5352656d696e6465727355736167654465736372697074696f6e3c2f6b65793e3c737472696e673e4e6f6b" +
	"6f20726561647320796f75722072656d696e6465727320666f722072656d696e64657220616374696f6e7320796f7520" +
	"617574686f72697a652e3c2f737472696e673e0a3c6b65793e4e5352656d696e6465727346756c6c4163636573735573" +
	"6167654465736372697074696f6e3c2f6b65793e3c737472696e673e4e6f6b6f206d616e616765732072656d696e6465" +
	"7273207768656e20796f7520617574686f72697a65206120776f726b666c6f7720746f20637265617465206f72206368" +
	"616e6765207468656d2e3c2f737472696e673e0a3c6b65793e4e534d6963726f70686f6e655573616765446573637269" +
	"7074696f6e3c2f6b65793e3c737472696e673e4e6f6b6f207573657320796f7572206d6963726f70686f6e6520666f72" +
	"20617564696f206361707475726520796f752073746172742e3c2f737472696e673e0a3c6b65793e4e53537065656368" +
	"5265636f676e6974696f6e55736167654465736372697074696f6e3c2f6b65793e3c737472696e673e4e6f6b6f207472" +
	"616e7363726962657320737065656368207768656e20796f7520726571756573742061207472616e736372697074696f" +
	"6e2e3c2f737472696e673e0a3c2f646963743e3c2f706c6973743e0a",
	"69636e73000009e6696370340000004e89504e470d0a1a0a0000000d49484452000000100000001008000000003a98a0" +
	"bd0000000d49444154789c63601805c8000001100001a09311a50000000049454e44ae42608269637035000000538950" +
	"4e470d0a1a0a0000000d4948445200000020000000200800000000561125280000001249444154789c63601805a36014" +
	"8c02ec00000420000186b33d440000000049454e44ae426082696330370000006789504e470d0a1a0a0000000d494844" +
	"5200000080000000800800000000e6553e170000002649444154789cedc101010000008220ffaf6e4840010000000000" +
	"00000000000000000000ef0640800001f9c7ad660000000049454e44ae426082696330380000009589504e470d0a1a0a" +
	"0000000d49484452000001000000010008000000007919f7ba0000005449444154789cedc101010000008090feafee08" +
	"0a0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"0000000000000000000000000000000018010f00014df6ca060000000049454e44ae426082696330390000015689504e" +
	"470d0a1a0a0000000d4948445200000200000002000800000000d1138b260000011549444154789cedc13101000000c2" +
	"a0f54fed6909a00000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000e006023c00012d51b0580000000049454e44ae4260826963313000" +
	"00045189504e470d0a1a0a0000000d49484452000004000000040008000000005a76745f0000041049444154789cedc1" +
	"3101000000c2a0f54f6d076fa00000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000003e0304f00001faabaef60000000049454e44ae42608269633131" +
	"0000005389504e470d0a1a0a0000000d4948445200000020000000200800000000561125280000001249444154789c63" +
	"601805a360148c02ec00000420000186b33d440000000049454e44ae426082696331320000005c89504e470d0a1a0a00" +
	"00000d49484452000000400000004008000000008f022e020000001b49444154789cedc18100000000c3a0f953dfe004" +
	"55010000007c031040000146380d1d0000000049454e44ae426082696331330000009589504e470d0a1a0a0000000d49" +
	"484452000001000000010008000000007919f7ba0000005449444154789cedc101010000008090feafee080a00000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000018010f00014df6ca060000000049454e44ae426082696331340000015689504e470d0a1a0a" +
	"0000000d4948445200000200000002000800000000d1138b260000011549444154789cedc13101000000c2a0f54fed69" +
	"09a000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
	"00000000000000000000000000000000e006023c00012d51b0580000000049454e44ae426082",
}

@(private = "file")
Measure_Fixture_Record_Check_Test_Seeds :: [5][2534]u8

@(private = "file")
Measure_Fixture_Record_Check_Test_Vector :: struct {
	build_size: int,
	build, bundle: string,
}

// Full-record known answers from the earlier literals and the independent
// Python authorities recorded in wref85.py and wref85.log.
@(private = "file")
MEASURE_FIXTURE_RECORD_CHECK_TEST_VECTORS :: [2]Measure_Fixture_Record_Check_Test_Vector{
	{2014, "02a3341409498ace19ed30542f976955a09adf5bb83cc54e2680dac245fe49d5",
		"7ed8ee5fc8591858ea762e7dce1928ebcdb95864e8bf7b6d6fb3230d1d29026a"},
	{7702, "1f7615dccb6d4f1c2ca871ac1c3a6ff9bd31b345f4f3eb081c96cccd469c518f",
		"f1b792bdf59dac907ab185ce36a0a2a71c1a08aac135866aeb89ad12dffffa60"},
}
@(private = "file")
MEASURE_FIXTURE_RECORD_CHECK_TEST_TREE :: "b7a36d97a9ac46651bedcaa77d8b82b8cd3250d6c4c6415e2b72171bd461d174"

@(private = "file")
measure_fixture_record_check_test_digest :: proc(t: ^testing.T, spelling: string) -> (digest: dd.Digest) {
	decoded, ok := hex.decode_into_buffer(transmute([]u8)spelling, digest[:])
	testing.expect(t, ok && len(decoded) == len(digest))
	return
}

@(private = "file")
measure_fixture_record_check_test_path :: proc(path: ^Measure_Root_Path, spelling: string) {
	path^ = {}
	copy(path.bytes[:], spelling)
	path.length = len(spelling)
}

@(private = "file")
measure_fixture_record_check_test_plan :: proc(t: ^testing.T, plan: ^FPlan,
	storage: ^Measure_Fixture_Record_Check_Test_Seeds, vector: int,
) -> bool {
	seed := Measure_Seed{active = true, ready = true}
	for encoded, i in MEASURE_FIXTURE_RECORD_CHECK_TEST_HEX {
		bytes, ok := hex.decode_into_buffer(transmute([]u8)encoded, storage[i][:])
		if !testing.expect(t, ok) {
			return false
		}
		// lifetime: both the transient writer input and plan payload borrow
		// caller-owned storage. The synthetic FDs only satisfy writer shape.
		plan.payload[i] = string(bytes)
		seed.slots[i].storage = string(bytes)
		seed.slots[i].stamp.size = posix.off_t(len(bytes))
		seed.slots[i].fd, seed.slots[i].opened = posix.FD(i + 100), true
		seed.slots[i].digest = dd.digest_bytes(bytes)
	}

	for root in FRoot {
		plan.roots[root].id = {0x01020304, u64(root) + 1}
	}
	ws := &plan.roots[.Workspace].path
	tools := &plan.roots[.Tools].path
	if vector == 0 {
		measure_fixture_record_check_test_path(ws, "/fixture run/run owner/workspace")
		measure_fixture_record_check_test_path(tools, "/fixture run/toolchain export")
	} else {
		ws.length, tools.length = 939, 1018
		for &byte, i in ws.bytes[:ws.length] {
			byte = '/' if i % 200 == 0 else 'w'
		}
		for &byte, i in tools.bytes[:tools.length] {
			byte = '/' if i % 200 == 0 else 't'
		}
	}
	workspace, toolchain := measure_root_route(ws), measure_root_route(tools)
	store_end := strings.last_index_byte(workspace, '/')
	measure_fixture_record_check_test_path(&plan.roots[.Store].path, workspace[:store_end])
	measure_fixture_record_check_test_path(&plan.roots[.Source].path, "/fixture run/source export")

	plan.source = measure_fixture_record_check_test_digest(t, MEASURE_SEED.snapshot)
	plan.tool = measure_fixture_record_check_test_digest(t, MEASURE_SEED.tool)
	for dep, i in MEASURE_SEED.dependencies {
		plan.deps[i] = {dep.name, measure_fixture_record_check_test_digest(t, dep.sha256)}
	}

	result, status := measure_records(workspace, toolchain, &seed, plan.build[:], plan.bundle[:])
	if !testing.expect(t, status == {.Complete, .None, 0}) {
		return false
	}
	vectors := MEASURE_FIXTURE_RECORD_CHECK_TEST_VECTORS
	expected := vectors[vector]
	want := Measure_Records{
		build = {MEASURE_BUILD_ID, measure_fixture_record_check_test_digest(t, expected.build)},
		bundle = {MEASURE_STAGE_ID, measure_fixture_record_check_test_digest(t, expected.bundle)},
		tree = measure_fixture_record_check_test_digest(t, MEASURE_FIXTURE_RECORD_CHECK_TEST_TREE),
		build_bytes = expected.build_size,
		bundle_bytes = 751,
	}
	// Supply the independently pinned records after verifying both full writer
	// outputs against them, including the boundary-length vector.
	if !testing.expect_value(t, result, want) {
		return false
	}
	plan.records = want
	return true
}

@(private = "file")
measure_fixture_record_check_test_unbound :: proc(t: ^testing.T, plan: ^FPlan) {
	testing.expect_value(t, plan.argc, {})
	testing.expect_value(t, plan.argv, {})
	testing.expect_value(t, plan.members, {})
	for role in dd.Role {
		for word in plan.argv[role] {
			testing.expect(t, raw_data(word) == nil)
		}
	}
	for member in plan.members {
		testing.expect(t, raw_data(member.name) == nil)
	}
}

@(test)
work_measure_fixture_record_check_known_answers :: proc(t: ^testing.T) {
	for vector in 0 ..< 2 {
		plan, alloc_error := new(FPlan, context.allocator)
		if !testing.expect(t, alloc_error == .None) {
			return
		}
		defer free(plan, context.allocator)
		storage: Measure_Fixture_Record_Check_Test_Seeds
		if !measure_fixture_record_check_test_plan(t, plan, &storage, vector) {
			return
		}

		// Use separate observed storage even on the known-answer path.
		observed_build: [8192]u8
		observed_bundle: [1024]u8
		build := observed_build[:plan.records.build_bytes]
		bundle := observed_bundle[:plan.records.bundle_bytes]
		copy(build, plan.build[:])
		copy(bundle, plan.bundle[:])
		testing.expect_value(t, measure_fixture_check_records(plan, string(build), string(bundle)), dd.Error.None)
		measure_fixture_record_check_test_unbound(t, plan)
		if !testing.expect_value(t, measure_fixture_bind_records(plan), dd.Error.None) {
			return
		}
		testing.expect_value(t, plan.argc, [dd.Role]int{.App = 15, .CLI = 16, .Storage = 15})
		testing.expect_value(t, plan.argv[.CLI][15], "-define:NOKO_VERSION=2.4.7-rc.3+offline")
		testing.expect_value(t, plan.argv[.App][15], "")
		testing.expect_value(t, plan.argv[.Storage][15], "")
		testing.expect_value(t, plan.argv[.App][13], "-o:speed")
		testing.expect(t, strings.has_suffix(plan.argv[.Storage][14], "/.build-112233445566778899abcdef01234567/noko-storage"))
		if vector == 0 {
			testing.expect(t, raw_data(plan.argv[.App][0]) == &plan.build[383])
			testing.expect_value(t, plan.argv[.App][0], "/fixture run/toolchain export/odin")
			testing.expect_value(t, plan.argv[.CLI][14],
				"-out:/fixture run/run owner/workspace/.build-112233445566778899abcdef01234567/noko")
		} else {
			testing.expect_value(t, len(plan.argv[.Storage][0]), 1023)
			testing.expect_value(t, len(plan.argv[.Storage][14]), 997)
			// Each long route is valid at its own suffix limit. One more
			// byte must fail before parsing compiler words.
			ws := &plan.roots[.Workspace].path
			tools := &plan.roots[.Tools].path
			for path in ([2]^Measure_Root_Path{ws, tools}) {
				path.bytes[path.length] = 'x'
				path.length += 1
				testing.expect_value(t, measure_fixture_check_records(plan, string(build), string(bundle)), dd.Error.Bounds)
				path.length -= 1
				path.bytes[path.length] = 0
			}
		}
		testing.expect_value(t, plan.members[0], dd.Member{name = "Contents", kind = .Directory, mode = 0o755})
		testing.expect_value(t, plan.members[3], dd.Member{
			"Contents/MacOS/noko", .Executable, .CLI, 0o755, 304, dd.digest_bytes(transmute([]u8)plan.payload[1]),
		})
		testing.expect_value(t, plan.members[7].length, 2534)
		argv, argc, members := plan.argv, plan.argc, plan.members
		testing.expect_value(t, measure_fixture_bind_records(plan), dd.Error.Invalid)
		testing.expect_value(t, measure_fixture_check_records(plan, string(build), string(bundle)), dd.Error.None)
		build[383], bundle[112] = 0, 0
		testing.expect_value(t, measure_fixture_check_records(plan, string(build), string(bundle)), dd.Error.Pin)
		testing.expect(t, plan.argv == argv && plan.argc == argc && plan.members == members)
		testing.expect_value(t, string(plan.build[:len(build)])[383], u8('/'))
		testing.expect_value(t, plan.members[0].name, "Contents")
		for role in dd.Role {
			for word, i in plan.argv[role] {
				testing.expect(t, raw_data(word) == raw_data(argv[role][i]))
			}
		}
	}
}

// Repin the outer records and their link before asserting an inner failure.
// Test bytes at these offsets come from the independently known short wire.
@(private = "file")
measure_fixture_record_check_test_repin :: proc(plan: ^FPlan, build, bundle: []u8) {
	digest := dd.digest_bytes(build)
	copy(bundle[42:74], digest[:])
	plan.records.build = {MEASURE_BUILD_ID, digest}
	plan.records.bundle = {MEASURE_STAGE_ID, dd.digest_bytes(bundle)}
	plan.records.build_bytes, plan.records.bundle_bytes = len(build), len(bundle)
}

@(test)
work_measure_fixture_record_check_rejects_repinned_fields :: proc(t: ^testing.T) {
	plan, alloc_error := new(FPlan, context.allocator)
	if !testing.expect(t, alloc_error == .None) {
		return
	}
	defer free(plan, context.allocator)
	storage: Measure_Fixture_Record_Check_Test_Seeds
	if !measure_fixture_record_check_test_plan(t, plan, &storage, 0) {
		return
	}
	known := plan.records
	// Each replacement changes one field. Several still spell legal
	// compiler words, valid membership fields or well-formed digests.
	Mutation :: struct { bundle: bool, at: int, value: u8, want: dd.Error }
	for m in ([?]Mutation{
		{false, 4, 'p', .Record},       // magic
		{false, 25, 0x12, .Record},     // generation
		{false, 45, '3', .Record},      // version
		{false, 70, 90, .Record},       // build floor
		{false, 75, '1', .Record},      // revision
		{false, 115, 0x62, .Pin},       // source snapshot
		{false, 147, 0x06, .Pin},       // compiler snapshot
		{false, 182, 1, .Record},       // check mode
		{false, 190, 'X', .Record},     // target
		{false, 202, 5, .Record},       // dependency count
		{false, 207, 'f', .Record},     // dependency name
		{false, 259, 0x79, .Pin},       // Hako identity
		{false, 378, 16, .Record},      // app argc
		{false, 379, 0xff, .Authority}, // oversized word prefix
		{false, 395, 'R', .Authority},  // compiler path
		{false, 583, 0, .Record},       // NUL inside a word
		{false, 652, 'V', .Record},     // vet list
		{false, 782, 'x', .Record},     // release optimization
		{false, 825, '-', .Authority},  // output suffix
		{false, 906, 0x31, .Membership}, // executable length
		{false, 907, 0x28, .Membership}, // image identity at same length
		{false, 942, 15, .Record},      // CLI argc
		{false, 1456, '3', .Record},    // CLI-only define value
		{false, 1537, 14, .Record},     // storage argc
		{true, 4, 'p', .Record},        // bundle magic
		{true, 26, 0x98, .Record},      // bundle generation
		{true, 78, '3', .Record},       // bundle version
		{true, 103, 90, .Record},       // bundle number
		{true, 107, 7, .Record},        // member count
		{true, 112, 'c', .Membership},  // member name
		{true, 123, 2, .Membership},    // kind
		{true, 139, 1, .Membership},    // directory length
		{true, 140, 1, .Membership},    // directory digest
		{true, 206, 0xa5, .Membership}, // plist permissions
		{true, 215, 0x79, .Membership}, // plist digest
		{true, 347, 2, .Membership},    // role
		{true, 687, 0xd2, .Membership}, // icon digest
		{true, 719, 0xb6, .Pin},        // final tree
	}) {
		build_storage: [2014]u8
		bundle_storage: [751]u8
		build, bundle := build_storage[:], bundle_storage[:]
		copy(build, plan.build[:known.build_bytes])
		copy(bundle, plan.bundle[:known.bundle_bytes])
		target := bundle if m.bundle else build
		testing.expect(t, target[m.at] != m.value)
		target[m.at] = m.value
		measure_fixture_record_check_test_repin(plan, build, bundle)
		actual := measure_fixture_check_records(plan, string(build), string(bundle))
		testing.expectf(t, actual == m.want,
			"repinned field at %d (bundle=%v) returned %v, expected %v", m.at, m.bundle, actual, m.want)
		measure_fixture_record_check_test_unbound(t, plan)
	}
}

@(test)
work_measure_fixture_record_check_rejects_swaps_and_tails :: proc(t: ^testing.T) {
	plan, alloc_error := new(FPlan, context.allocator)
	if !testing.expect(t, alloc_error == .None) {
		return
	}
	defer free(plan, context.allocator)
	storage: Measure_Fixture_Record_Check_Test_Seeds
	if !measure_fixture_record_check_test_plan(t, plan, &storage, 0) {
		return
	}
	known := plan.records
	// Swap whole dependency rows, whole interior argv blobs, or whole
	// bundle member rows. Preserve record size and framing in each case.
	for swap in ([3][4]int{{0, 203, 244, 291}, {0, 577, 585, 603}, {1, 317, 392, 471}}) {
		build_storage: [2014]u8
		bundle_storage: [751]u8
		build, bundle := build_storage[:], bundle_storage[:]
		copy(build, plan.build[:known.build_bytes])
		copy(bundle, plan.bundle[:known.bundle_bytes])
		target, original, want := build, plan.build[:], dd.Error.Record
		if swap[0] == 1 {
			target, original, want = bundle, plan.bundle[:], .Membership
		}
		first, middle, end := swap[1], swap[2], swap[3]
		cut := first + end - middle
		copy(target[first:cut], original[middle:end])
		copy(target[cut:end], original[first:middle])
		measure_fixture_record_check_test_repin(plan, build, bundle)
		testing.expect_value(t, measure_fixture_check_records(plan, string(build), string(bundle)), want)
	}
	for delta in ([2]int{-1, 1}) {
		build_storage: [2015]u8
		bundle_storage: [752]u8
		copy(build_storage[:], plan.build[:known.build_bytes])
		copy(bundle_storage[:], plan.bundle[:known.bundle_bytes])
		for change_bundle in ([2]bool{false, true}) {
			build_end, bundle_end := known.build_bytes, known.bundle_bytes
			if change_bundle {
				bundle_end += delta
			} else {
				build_end += delta
			}
			build, bundle := build_storage[:build_end], bundle_storage[:bundle_end]
			measure_fixture_record_check_test_repin(plan, build, bundle)
			want := dd.Error.Record
			if delta < 0 {
				want = .Pin if change_bundle else .Membership
			}
			testing.expect_value(t, measure_fixture_check_records(plan, string(build), string(bundle)), want)
		}
	}
	plan.records = known
	build, bundle := string(plan.build[:known.build_bytes]), string(plan.bundle[:known.bundle_bytes])
	testing.expect_value(t, measure_fixture_check_records(plan, bundle, build), dd.Error.Bounds)
	plan.bundle[42] ~= 1
	plan.records.bundle.digest = dd.digest_bytes(plan.bundle[:known.bundle_bytes])
	testing.expect_value(t, measure_fixture_check_records(plan, build, bundle), dd.Error.Pin)
	measure_fixture_record_check_test_unbound(t, plan)
}

@(test)
work_measure_fixture_record_check_binding_is_atomic :: proc(t: ^testing.T) {
	testing.expect_value(t, measure_fixture_bind_records(nil), dd.Error.Invalid)
	testing.expect_value(t, measure_fixture_check_records(nil, "", ""), dd.Error.Invalid)
	plan, alloc_error := new(FPlan, context.allocator)
	if !testing.expect(t, alloc_error == .None) {
		return
	}
	defer free(plan, context.allocator)
	testing.expect_value(t, measure_fixture_bind_records(plan), dd.Error.Bounds)
	storage: Measure_Fixture_Record_Check_Test_Seeds
	if !measure_fixture_record_check_test_plan(t, plan, &storage, 0) {
		return
	}

	known := plan.records
	// A matching plan and outer bundle pin still cannot substitute a tree.
	plan.bundle[719] ~= 1
	plan.records.tree[0] ~= 1
	plan.records.bundle.digest = dd.digest_bytes(plan.bundle[:known.bundle_bytes])
	testing.expect_value(t, measure_fixture_bind_records(plan), dd.Error.Pin)
	measure_fixture_record_check_test_unbound(t, plan)

	plan.bundle[719] ~= 1
	plan.records = known
	plan.argv[.Storage][15] = "already occupied"
	testing.expect_value(t, measure_fixture_bind_records(plan), dd.Error.Invalid)
	testing.expect_value(t, plan.argv[.Storage][15], "already occupied")
	testing.expect_value(t, plan.argc, {})
	testing.expect_value(t, plan.members, {})
	plan.argv = {}
	if !testing.expect_value(t, measure_fixture_bind_records(plan), dd.Error.None) {
		return
	}

	// Equal word bytes from unrelated storage must not count as plan views.
	plan.argv[.App][1] = "build"
	build := string(plan.build[:known.build_bytes])
	bundle := string(plan.bundle[:known.bundle_bytes])
	testing.expect_value(t, measure_fixture_check_records(plan, build, bundle), dd.Error.Record)
	testing.expect(t, raw_data(plan.argv[.App][1]) == raw_data(string("build")))
}

@(test)
work_measure_fixture_record_check_requires_independent_authority :: proc(t: ^testing.T) {
	plan, alloc_error := new(FPlan, context.allocator)
	if !testing.expect(t, alloc_error == .None) {
		return
	}
	defer free(plan, context.allocator)
	storage: Measure_Fixture_Record_Check_Test_Seeds
	if !measure_fixture_record_check_test_plan(t, plan, &storage, 0) {
		return
	}
	build, bundle := plan.build[:plan.records.build_bytes], plan.bundle[:plan.records.bundle_bytes]
	check := measure_fixture_check_records

	anchor := &plan.roots[.Tools]
	saved := anchor^
	for path in ([?]string{"/fixture run//toolchain export", "/fixture run/../toolchain export",
		"/fixture run/toolchain export/", "/fixture run/\x00toolchain export",
	}) {
		measure_fixture_record_check_test_path(&anchor.path, path)
		testing.expect_value(t, check(plan, string(build), string(bundle)), dd.Error.Invalid)
	}
	measure_fixture_record_check_test_path(&anchor.path, "/fixture run/toolchain expOrt")
	testing.expect_value(t, check(plan, string(build), string(bundle)), dd.Error.Authority)
	anchor^ = saved
	anchor.path.bytes[anchor.path.length] = 1
	testing.expect_value(t, check(plan, string(build), string(bundle)), dd.Error.Invalid)
	anchor.path.length = len(anchor.path.bytes)
	testing.expect_value(t, check(plan, string(build), string(bundle)), dd.Error.Bounds)
	anchor^ = saved
	anchor.id = plan.roots[.Source].id
	testing.expect_value(t, check(plan, string(build), string(bundle)), dd.Error.Identity)
	anchor^ = saved
	store := &plan.roots[.Store].path
	saved_store := store^
	measure_fixture_record_check_test_path(store, "/fixture run")
	testing.expect_value(t, check(plan, string(build), string(bundle)), dd.Error.Authority)
	store^ = saved_store
	measure_fixture_record_check_test_path(&anchor.path, "/fixture run/source export/toolchain")
	testing.expect_value(t, check(plan, string(build), string(bundle)), dd.Error.Authority)
	anchor^ = saved

	// Changing a wire digest and the supplied plan digest together cannot
	// bypass the reviewed fixture pins, even with valid outer hashes.
	known := plan.records
	plan.source[0] ~= 1
	build[115] ~= 1
	measure_fixture_record_check_test_repin(plan, build, bundle)
	testing.expect_value(t, check(plan, string(build), string(bundle)), dd.Error.Pin)
	plan.source[0] ~= 1
	build[115] ~= 1
	measure_fixture_record_check_test_repin(plan, build, bundle)
	testing.expect_value(t, plan.records, known)

	plan.deps[1].identity[0] ~= 1
	testing.expect_value(t, check(plan, string(build), string(bundle)), dd.Error.Pin)
	plan.deps[1].identity[0] ~= 1
	plan.payload[0], plan.payload[1] = plan.payload[1], plan.payload[0]
	testing.expect_value(t, check(plan, string(build), string(bundle)), dd.Error.Pin)
	plan.payload[0], plan.payload[1] = plan.payload[1], plan.payload[0]
	original := plan.payload[3]
	plan.payload[3] = original[:len(original) - 1]
	testing.expect_value(t, check(plan, string(build), string(bundle)), dd.Error.Membership)
	plan.payload[3] = ""
	testing.expect_value(t, check(plan, string(build), string(bundle)), dd.Error.Bounds)
	plan.payload[3] = original
	for i in 0 ..< len(storage) {
		storage[i][0] ~= 1
		testing.expect_value(t, check(plan, string(build), string(bundle)), dd.Error.Pin)
		storage[i][0] ~= 1
	}
	measure_fixture_record_check_test_unbound(t, plan)
	testing.expect_value(t, check(plan, string(build), string(bundle)), dd.Error.None)
}
