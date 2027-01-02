#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:encoding/hex"
import "core:sys/posix"
import "core:testing"
import dd "../../../odin/desktopdelivery"

// Same reviewed inert bytes as the independent record vectors. The record
// tests keep their input buffers file-private. The icon uses zlib 1.2.12.
@(private = "file")
MEASURE_FIXTURE_PLAN_TEST_SEEDS :: [5]string{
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
Measure_Fixture_Plan_Test_Storage :: struct {
	fixture: Fixture,
	data: [5][2534]u8,
}

@(private = "file")
measure_fixture_plan_test_path :: proc(path: ^Measure_Root_Path, base, suffix: string) {
	path^ = {}
	path.length = copy(path.bytes[:], base)
	path.length += copy(path.bytes[path.length:], suffix)
}

@(private = "file")
measure_fixture_plan_test_digest :: proc(t: ^testing.T, spelling: string) -> (out: dd.Digest) {
	bytes, ok := hex.decode_into_buffer(transmute([]u8)spelling, out[:])
	testing.expect(t, ok && len(bytes) == len(out))
	return
}

@(private = "file")
measure_fixture_plan_test_observe :: proc(value: ^FValue, handle: ^Measure_Root_Handle, names: [2]string) {
	value^ = {present = true, path = handle.path, stat = handle.stamp, meta = {tag = 1}}
	for name, index in names {
		if name != "" {
			value.names.count += 1
			value.names.lengths[index] = copy(value.names.names[index][:], name)
		}
	}
}

// Only stored input observations are faked. These descriptor tokens never
// reach a filesystem call, and both records use the real pinned seed bytes.
@(private = "file")
measure_fixture_plan_test_setup :: proc(t: ^testing.T, storage: ^Measure_Fixture_Plan_Test_Storage,
	base: string = "/fixture run",
) -> bool {
	f := &storage.fixture
	f^ = {}
	f.active, f.allocator, f.handles = true, context.allocator, {5, 6}
	f.seed = {allocator = f.allocator, active = true, ready = true}
	f.roots = {allocator = f.allocator, active = true, ready = true, seeds = &f.seed}
	f.roots.workspace_lock = {fd = 30, owned = true}
	f.roots.seed_parent = {fd = 31, owned = true, id = {2, 1},
		stamp = {dev = 2, ino = 1, mode = transmute(posix.mode_t)u16(0o040700), uid = posix.geteuid(), links = 2}}
	f.seed.parent_stamp = f.roots.seed_parent.stamp
	measure_fixture_plan_test_path(&f.roots.seed_parent.path, "/fixture seeds", "")
	for encoded, i in MEASURE_FIXTURE_PLAN_TEST_SEEDS {
		bytes, ok := hex.decode_into_buffer(transmute([]u8)encoded, storage.data[i][:])
		if !testing.expect(t, ok) {
			return false
		}
		f.seed.slots[i] = {
			fd = posix.FD(40 + i), opened = true, digest = dd.digest_bytes(bytes), storage = string(bytes),
			stamp = {dev = 2, ino = posix.ino_t(2 + i), size = posix.off_t(len(bytes)),
				mode = transmute(posix.mode_t)u16(0o100600), uid = posix.geteuid(), links = 1},
		}
	}
	rel := [len(Measure_Root_Node)]string{
		"", "/run owner", "/source export", "/toolchain export", "/release parent", "/run owner/workspace",
		"/source export/VERSION", "/source export/vendor", "/source export/vendor/emaki",
		"/source export/vendor/emaki/input", "/source export/vendor/hako", "/source export/vendor/hako/.raven",
		"/source export/vendor/hako/.raven/libhako_sqlite.a", "/source export/vendor/odin-http-client",
		"/source export/vendor/odin-http-client/.raven", "/source export/vendor/odin-http-client/.raven/tls",
		"/source export/vendor/odin-http-client/.raven/tls/input", "/source export/vendor/soko",
		"/source export/vendor/soko/input", "/toolchain export/odin", "/release parent/sentinel",
	}
	for &node, i in f.roots.nodes {
		directory := i == .Fixture || i == .Store || i == .Source || i == .Tools ||
			i == .Release || i == .Workspace || i == .Vendor || i == .Emaki ||
			i == .Hako || i == .Hako_Raven || i == .HTTP || i == .HTTP_Raven || i == .TLS || i == .Soko
		mode: u16 = 0o040700 if directory else 0o100644
		node = {
			fd = posix.FD(7 + int(i)), owned = i != .Fixture, id = {1, u64(1 + int(i))},
			stamp = {dev = 1, ino = posix.ino_t(1 + int(i)), uid = posix.geteuid(),
				mode = transmute(posix.mode_t)mode, links = 2 if directory else 1},
		}
		measure_fixture_plan_test_path(&node.path, base, rel[int(i)])
	}
	f.roots.nodes[.Fixture].fd = f.handles.root
	f.roots.nodes[.Sentinel].stamp.mode = transmute(posix.mode_t)u16(0o100600)
	f.roots.nodes[.Sentinel].stamp.size = 4
	measure_fixture_plan_test_observe(&f.initial[.Workspace], &f.roots.nodes[.Workspace], {})
	measure_fixture_plan_test_observe(&f.initial[.Store], &f.roots.nodes[.Store], {"workspace", ""})
	measure_fixture_plan_test_observe(&f.initial[.Source], &f.roots.nodes[.Source], {"VERSION", "vendor"})
	measure_fixture_plan_test_observe(&f.initial[.Tools], &f.roots.nodes[.Tools], {"odin", ""})
	measure_fixture_plan_test_observe(&f.release, &f.roots.nodes[.Release], {"sentinel", ""})
	measure_fixture_plan_test_observe(&f.sentinel, &f.roots.nodes[.Sentinel], {})
	f.sentinel.bytes = "keep"
	f.sentinel.digest = dd.digest_bytes(transmute([]u8)f.sentinel.bytes)
	f.current = f.initial
	f.roots.source_pin = measure_fixture_plan_test_digest(t, MEASURE_SEED.snapshot)
	f.roots.tool_pin = measure_fixture_plan_test_digest(t, MEASURE_SEED.tool)
	for pin, i in MEASURE_SEED.dependencies {
		f.roots.dependencies[i] = {pin.name, measure_fixture_plan_test_digest(t, pin.sha256)}
	}
	return true
}

@(test)
measure_fixture_plan_known_answer :: proc(t: ^testing.T) {
	storage, allocation := new(Measure_Fixture_Plan_Test_Storage, context.allocator)
	if !testing.expect(t, allocation == nil && storage != nil) {
		return
	}
	defer free(storage, context.allocator)
	if !measure_fixture_plan_test_setup(t, storage) {
		return
	}
	f := &storage.fixture
	if !testing.expect_value(t, measure_fixture_plan(f), dd.Error.None) {
		return
	}
	p := &f.originals.plan
	testing.expect_value(t, f.status.record, Measure_Record_Status{.Complete, .None, 0})
	testing.expect(t, f.status.first == {} && f.status.recheck == {} && f.status.cleanup == {})
	testing.expect(t, !f.ready && !f.originals.ready && f.used == 0 && f.roots.workspace_lock.owned)
	testing.expect_value(t, p.records.build_bytes, 2014)
	testing.expect_value(t, p.records.bundle_bytes, 751)
	testing.expect_value(t, p.records.build.digest, measure_fixture_plan_test_digest(t,
		"02a3341409498ace19ed30542f976955a09adf5bb83cc54e2680dac245fe49d5"))
	testing.expect_value(t, p.records.bundle.digest, measure_fixture_plan_test_digest(t,
		"7ed8ee5fc8591858ea762e7dce1928ebcdb95864e8bf7b6d6fb3230d1d29026a"))
	testing.expect_value(t, p.records.tree, measure_fixture_plan_test_digest(t,
		"b7a36d97a9ac46651bedcaa77d8b82b8cd3250d6c4c6415e2b72171bd461d174"))
	want_paths := [FRoot]string{.Workspace = "/fixture run/run owner/workspace", .Store = "/fixture run/run owner",
		.Source = "/fixture run/source export", .Tools = "/fixture run/toolchain export"}
	want_ids := [FRoot]u64{.Workspace = 6, .Store = 2, .Source = 3, .Tools = 4}
	for root in FRoot {
		testing.expect_value(t, p.roots[root].id, dd.Root_ID{1, want_ids[root]})
		testing.expect_value(t, measure_root_route(&p.roots[root].path), want_paths[root])
	}
	testing.expect_value(t, p.argc, [dd.Role]int{.App = 15, .CLI = 16, .Storage = 15})
	testing.expect_value(t, p.argv[.CLI][0], "/fixture run/toolchain export/odin")
	testing.expect_value(t, p.argv[.CLI][14],
		"-out:/fixture run/run owner/workspace/.build-112233445566778899abcdef01234567/noko")
	testing.expect_value(t, p.argv[.CLI][15], "-define:NOKO_VERSION=2.4.7-rc.3+offline")
	testing.expect_value(t, p.members[4].name, "Contents/MacOS/noko-app")
	testing.expect_value(t, p.members[4].length, u64(304))
	for payload, i in p.payload {
		testing.expect(t, raw_data(payload) == &storage.data[i][0] &&
			len(payload) == len(f.seed.slots[i].storage))
	}
	for role in dd.Role {
		for index in 0 ..< p.argc[role] {
			ptr, start := uintptr(raw_data(p.argv[role][index])), uintptr(&p.build[0])
			testing.expect(t, ptr >= start && ptr - start < uintptr(p.records.build_bytes))
		}
	}
	build, bundle := string(p.build[:2014]), string(p.bundle[:751])
	testing.expect_value(t, measure_fixture_plan(f), dd.Error.Invalid)
	testing.expect_value(t, measure_fixture_check_records(p, build, bundle), dd.Error.None)
}

@(test)
measure_fixture_plan_refuses_invalid_inputs :: proc(t: ^testing.T) {
	testing.expect_value(t, measure_fixture_plan(nil), dd.Error.Invalid)
	storage, allocation := new(Measure_Fixture_Plan_Test_Storage, context.allocator)
	if !testing.expect(t, allocation == nil && storage != nil) {
		return
	}
	defer free(storage, context.allocator)
	if !testing.expect_value(t, measure_fixture_plan(&storage.fixture), dd.Error.Invalid) {
		return
	}
	Control :: enum {
		Wrong_Seed_Owner, Lost_Lock, Root_Cleanup, Bad_Length, Bad_Terminator, Bad_Component,
		Wrong_Edge, Wrong_ID, Missing_Initial, Extra_Member, Bad_Seed, Bad_Dependency,
		Bad_Tool_Pin, Bad_Source_Pin, Long_Generated_Route, Latched_Recheck,
	}
	for control in Control {
		long: [920]u8
		for &b, index in long {
			b = '/' if index % 200 == 0 else 'x'
		}
		// Both retained exports fit. The prospective staged icon requires
		// the full suffix and would exceed the 1023-byte route maximum.
		base := string(long[:]) if control == .Long_Generated_Route else "/fixture run"
		if !measure_fixture_plan_test_setup(t, storage, base) {
			return
		}
		f := &storage.fixture
		err := dd.Error.Invalid
		site := FSite.Inputs
		record: Measure_Record_Status
		switch control {
		case .Wrong_Seed_Owner:
			f.roots.seeds = nil
		case .Lost_Lock:
			f.roots.workspace_lock.owned = false
		case .Root_Cleanup:
			f.roots.cleanup, err = .IO, .IO
		case .Bad_Length:
			f.roots.nodes[.Workspace].path.length = 1024
			err, site = .Bounds, .Route
		case .Bad_Terminator:
			path := &f.roots.nodes[.Tools].path
			path.bytes[path.length] = 'x'
			site = .Route
		case .Bad_Component:
			measure_fixture_plan_test_path(&f.roots.nodes[.Source].path, base, "/../other")
			site = .Route
		case .Wrong_Edge:
			measure_fixture_plan_test_path(&f.roots.nodes[.Odin].path, base, "/toolchain export/Odin")
			err, site = .Identity, .Route
		case .Wrong_ID:
			f.roots.nodes[.Tools].id = f.roots.nodes[.Source].id
			err, site = .Identity, .Route
		case .Missing_Initial:
			f.initial[.Workspace].present = false
			err = .Identity
		case .Extra_Member:
			f.initial[.Store].names.count += 1
			f.current[.Store] = f.initial[.Store]
			err, site = .Membership, .Listing
		case .Bad_Seed:
			storage.data[2][0] ~= 1
			err, site, record = .Pin, .Records, {.Seed, .Pin, 3}
		case .Bad_Dependency:
			f.roots.dependencies[1].name = "hako"
			err, site, record = .Pin, .Records, {.Complete, .None, 0}
		case .Bad_Tool_Pin:
			f.roots.tool_pin[0] ~= 1
			err, site, record = .Pin, .Records, {.Complete, .None, 0}
		case .Bad_Source_Pin:
			f.roots.source_pin[0] ~= 1
			err, site, record = .Pin, .Records, {.Complete, .None, 0}
		case .Long_Generated_Route:
			err, site = .Bounds, .Route
		case .Latched_Recheck:
			f.status.recheck = {.Route, 3, .Stale, .ENOENT}
			err = .Stale
		}
		testing.expectf(t, measure_fixture_plan(f) == err, "wrong result for %v", control)
		if control == .Latched_Recheck {
			testing.expect(t, f.status.first == {} && f.status.recheck == (FIssue{.Route, 3, .Stale, .ENOENT}))
		} else {
			testing.expectf(t, f.status.first.site == site && f.status.first.error == err,
				"wrong issue for %v: %v", control, f.status.first)
		}
		testing.expect_value(t, f.status.record, record)
		if control == .Bad_Seed {
			testing.expect_value(t, f.status.first.index, 2)
		}
		testing.expect(t, f.originals.plan == {} && f.used == 0 && !f.ready && !f.originals.ready)
		testing.expect_value(t, measure_fixture_plan(f), err)
	}
}
