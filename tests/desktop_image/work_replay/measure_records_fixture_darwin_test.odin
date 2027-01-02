#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:encoding/hex"
import "core:sys/posix"
import "core:testing"
import dd "../../../odin/desktopdelivery"

@(private = "file")
MEASURE_RECORD_TEST_WORKSPACE :: "/fixture run/run owner/workspace"
@(private = "file")
MEASURE_RECORD_TEST_TOOLS :: "/fixture run/toolchain export"

@(private = "file")
Measure_Record_KAT :: struct {
	build_bytes, bundle_bytes: int,
	build_sha256, bundle_sha256, tree_sha256: string,
}

// Known answers from Python's fixture_vectors, _build_wire and member_wire,
// with _publish_stage's byte layout evaluated without publishing any files.
@(private = "file")
MEASURE_RECORD_KAT_0 :: Measure_Record_KAT{
	2014, 751, "02a3341409498ace19ed30542f976955a09adf5bb83cc54e2680dac245fe49d5",
	"7ed8ee5fc8591858ea762e7dce1928ebcdb95864e8bf7b6d6fb3230d1d29026a",
	"b7a36d97a9ac46651bedcaa77d8b82b8cd3250d6c4c6415e2b72171bd461d174",
}

@(private = "file")
MEASURE_RECORD_KAT_1 :: Measure_Record_KAT{
	// Python fixture_vectors with 939 workspace bytes and 1018 toolchain
	// bytes, each with a slash at zero-based multiples of 200.
	7702, 751, "1f7615dccb6d4f1c2ca871ac1c3a6ff9bd31b345f4f3eb081c96cccd469c518f",
	"f1b792bdf59dac907ab185ce36a0a2a71c1a08aac135866aeb89ad12dffffa60",
	"b7a36d97a9ac46651bedcaa77d8b82b8cd3250d6c4c6415e2b72171bd461d174",
}

// Hex of the five reviewed inert seed files, in pin order. The icon uses zlib 1.2.12.
@(private = "file")
MEASURE_RECORD_FIXTURE_HEX :: [5]string{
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
Measure_Record_Test_Storage :: [5][2534]u8

// Only the retained in-memory representation is exercised here. These
// synthetic FD numbers are never opened, read, rechecked or closed.
@(private = "file")
measure_record_test_seed :: proc(t: ^testing.T, seed: ^Measure_Seed, storage: ^Measure_Record_Test_Storage) -> bool {
	seed.active, seed.ready = true, true
	for encoded, i in MEASURE_RECORD_FIXTURE_HEX {
		bytes, ok := hex.decode_into_buffer(transmute([]u8)encoded, storage[i][:])
		if !testing.expect(t, ok) {
			return false
		}
		slot := &seed.slots[i]
		slot.storage = string(bytes)
		slot.stamp.size = posix.off_t(len(bytes))
		slot.fd, slot.opened = posix.FD(i + 100), true
		slot.digest = dd.digest_bytes(bytes)
	}
	return true
}

@(private = "file")
measure_record_test_path :: proc(bytes: []u8, letter: u8) {
	for &byte, i in bytes {
		byte = '/' if i % 200 == 0 else letter
	}
}

@(private = "file")
measure_record_test_hash :: proc(t: ^testing.T, actual: dd.Digest, expected: string) {
	pin: dd.Digest
	decoded, ok := hex.decode_into_buffer(transmute([]u8)expected, pin[:])
	testing.expect(t, ok && len(decoded) == len(pin))
	testing.expect_value(t, actual, pin)
}

@(test)
work_measure_records_known_answers :: proc(t: ^testing.T) {
	seed: Measure_Seed
	seeds: Measure_Record_Test_Storage
	if !measure_record_test_seed(t, &seed, &seeds) {
		return
	}
	workspace: [939]u8
	toolchain: [1018]u8
	measure_record_test_path(workspace[:], 'w')
	measure_record_test_path(toolchain[:], 't')
	for kat, i in ([2]Measure_Record_KAT{MEASURE_RECORD_KAT_0, MEASURE_RECORD_KAT_1}) {
		ws := MEASURE_RECORD_TEST_WORKSPACE if i == 0 else string(workspace[:])
		tc := MEASURE_RECORD_TEST_TOOLS if i == 0 else string(toolchain[:])
		build: [8192]u8
		bundle: [1024]u8
		build[kat.build_bytes], bundle[kat.bundle_bytes] = 0xa1, 0xb2
		got, status := measure_records(ws, tc, &seed, build[:], bundle[:])
		if !testing.expect_value(t, status, Measure_Record_Status{.Complete, .None, 0}) ||
		   !testing.expect_value(t, got.build_bytes, kat.build_bytes) ||
		   !testing.expect_value(t, got.bundle_bytes, kat.bundle_bytes) {
			continue
		}
		testing.expect_value(t, got.build.generation,
			dd.ID{0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xab, 0xcd, 0xef, 0x01, 0x23, 0x45, 0x67})
		testing.expect_value(t, got.bundle.generation,
			dd.ID{0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88})
		if i == 1 {
			// Python's first argv[0] has 1023 bytes, with its second
			// slash at word offset 200. Pin the word before its digest.
			testing.expect_value(t, string(build[379:384]), "\x00\x00\x03\xff/")
			testing.expect_value(t, string(build[582:585]), "t/t")
			testing.expect_value(t, string(build[1401:1406]), "/odin")
		}
		// The bundle first depends on the build at wire offset 42.
		testing.expect_value(t, string(bundle[42:74]), string(got.build.digest[:]))
		measure_record_test_hash(t, got.build.digest, kat.build_sha256)
		measure_record_test_hash(t, got.bundle.digest, kat.bundle_sha256)
		measure_record_test_hash(t, got.tree, kat.tree_sha256)
		measure_record_test_hash(t, dd.digest_bytes(build[:kat.build_bytes]), kat.build_sha256)
		measure_record_test_hash(t, dd.digest_bytes(bundle[:kat.bundle_bytes]), kat.bundle_sha256)
		testing.expect_value(t, build[kat.build_bytes], u8(0xa1))
		testing.expect_value(t, bundle[kat.bundle_bytes], u8(0xb2))

		// Exact-sized output ranges that meet at a boundary are independent.
		packed: [8192 + 1024]u8
		end := kat.build_bytes + kat.bundle_bytes
		exact, exact_status := measure_records(ws, tc, &seed, packed[:kat.build_bytes], packed[kat.build_bytes:end])
		testing.expect_value(t, exact_status, status)
		testing.expect_value(t, exact, got)
		testing.expect_value(t, string(packed[:kat.build_bytes]), string(build[:kat.build_bytes]))
		testing.expect_value(t, string(packed[kat.build_bytes:end]), string(bundle[:kat.bundle_bytes]))
	}
}

@(test)
work_measure_records_rejects_paths_at_first_site :: proc(t: ^testing.T) {
	seed: Measure_Seed
	seeds: Measure_Record_Test_Storage
	if !measure_record_test_seed(t, &seed, &seeds) {
		return
	}
	too_long_workspace: [940]u8
	too_long_toolchain: [1019]u8
	oversized_leaf: [257]u8
	measure_record_test_path(too_long_workspace[:], 'w')
	measure_record_test_path(too_long_toolchain[:], 't')
	for &byte in oversized_leaf {
		byte = 'a'
	}
	oversized_leaf[0] = '/'
	w :: MEASURE_RECORD_TEST_WORKSPACE
	p :: MEASURE_RECORD_TEST_TOOLS
	Probe :: struct { workspace, toolchain: string, site: Measure_Record_Site, error: dd.Error }
	for probe in ([?]Probe{
		{"", "", .Workspace, .Invalid}, {"/", p, .Workspace, .Invalid},
		{"relative/workspace", p, .Workspace, .Invalid}, {"/a//b", p, .Workspace, .Invalid},
		{"/a/./b", p, .Workspace, .Invalid}, {"/a/../b", p, .Workspace, .Invalid},
		{"/a/", p, .Workspace, .Invalid}, {"/a\x00b", p, .Workspace, .Invalid},
		{"/a\x7fb", p, .Workspace, .Invalid}, {"/a\xc2\x85b", p, .Workspace, .Invalid},
		{"/a\xffb", p, .Workspace, .Invalid}, {string(oversized_leaf[:]), p, .Workspace, .Invalid},
		{string(too_long_workspace[:]), "", .Workspace, .Bounds},
		{w, string(too_long_toolchain[:]), .Toolchain, .Bounds},
		{w, "/tools\ntwo", .Toolchain, .Invalid}, {w, w, .Toolchain, .Identity},
		{w, w + "/tools", .Toolchain, .Identity}, {w, "/fixture run/run owner", .Toolchain, .Identity},
	}) {
		// No output capacity is available either, so these pin the first site.
		got, status := measure_records(probe.workspace, probe.toolchain, &seed, nil, nil)
		testing.expect_value(t, got, Measure_Records{})
		testing.expect_value(t, status, Measure_Record_Status{probe.site, probe.error, 0})
	}
}

@(test)
work_measure_records_rejects_seed_drift :: proc(t: ^testing.T) {
	w :: MEASURE_RECORD_TEST_WORKSPACE
	p :: MEASURE_RECORD_TEST_TOOLS
	got, status := measure_records(w, p, nil, nil, nil)
	testing.expect_value(t, got, Measure_Records{})
	testing.expect_value(t, status, Measure_Record_Status{.Seed, .Invalid, 0})

	seed: Measure_Seed
	seeds: Measure_Record_Test_Storage
	if !measure_record_test_seed(t, &seed, &seeds) {
		return
	}
	seed.ready = false
	got, status = measure_records(w, p, &seed, nil, nil)
	testing.expect_value(t, got, Measure_Records{})
	testing.expect_value(t, status, Measure_Record_Status{.Seed, .Invalid, 0})
	seed.ready = true
	seed.recheck = .Identity
	got, status = measure_records(w, p, &seed, nil, nil)
	testing.expect_value(t, got, Measure_Records{})
	testing.expect_value(t, status, Measure_Record_Status{.Seed, .Invalid, 0})
	seed.recheck = .None

	oversized: [128 * 1024 + 1]u8
	icon := seed.slots[4].storage
	seed.slots[4].storage = string(oversized[:])
	got, status = measure_records(w, p, &seed, nil, nil)
	testing.expect_value(t, got, Measure_Records{})
	testing.expect_value(t, status, Measure_Record_Status{.Seed, .Bounds, 5})
	seed.slots[4].storage = icon

	for index in 0 ..< len(seed.slots) {
		slot := &seed.slots[index]
		original := slot^
		slot.opened = false
		got, status = measure_records(w, p, &seed, nil, nil)
		testing.expect_value(t, got, Measure_Records{})
		testing.expect_value(t, status, Measure_Record_Status{.Seed, .Invalid, index + 1})
		slot^ = original

		slot.storage = ""
		got, status = measure_records(w, p, &seed, nil, nil)
		testing.expect_value(t, got, Measure_Records{})
		testing.expect_value(t, status, Measure_Record_Status{.Seed, .Bounds, index + 1})
		slot.storage = original.storage[:len(original.storage)-1]
		got, status = measure_records(w, p, &seed, nil, nil)
		testing.expect_value(t, got, Measure_Records{})
		testing.expect_value(t, status, Measure_Record_Status{.Seed, .Membership, index + 1})
		slot^ = original

		slot.stamp.size += 1
		got, status = measure_records(w, p, &seed, nil, nil)
		testing.expect_value(t, got, Measure_Records{})
		testing.expect_value(t, status, Measure_Record_Status{.Seed, .Membership, index + 1})
		slot^ = original

		slot.digest[31] ~= 1
		got, status = measure_records(w, p, &seed, nil, nil)
		testing.expect_value(t, got, Measure_Records{})
		testing.expect_value(t, status, Measure_Record_Status{.Seed, .Pin, index + 1})
		slot^ = original

		// A caller digest consistent with changed bytes must still fail.
		bytes := seeds[index][:len(original.storage)]
		bytes[0] ~= 1
		slot.digest = dd.digest_bytes(bytes)
		got, status = measure_records(w, p, &seed, nil, nil)
		testing.expect_value(t, got, Measure_Records{})
		testing.expect_value(t, status, Measure_Record_Status{.Seed, .Pin, index + 1})
		bytes[0] ~= 1
		slot^ = original
	}
}

@(test)
work_measure_records_rejects_storage_without_writes :: proc(t: ^testing.T) {
	w :: MEASURE_RECORD_TEST_WORKSPACE
	p :: MEASURE_RECORD_TEST_TOOLS
	seed: Measure_Seed
	seeds: Measure_Record_Test_Storage
	if !measure_record_test_seed(t, &seed, &seeds) {
		return
	}
	build: [4096]u8
	bundle: [1024]u8
	copy(bundle[:], w)
	for &byte in build {
		byte = 0xa5
	}
	original_build, original_bundle, original_seeds := build, bundle, seeds
	Probe :: struct { build, bundle: []u8, workspace: string, status: Measure_Record_Status }
	for probe in ([?]Probe{
		{nil, nil, w, {.Build_Storage, .Bounds, 0}},
		{build[:2013], bundle[:], w, {.Build_Storage, .Bounds, 0}},
		{build[:], bundle[:750], w, {.Bundle_Storage, .Bounds, 0}},
		{build[:2014], build[2013:], w, {.Storage_Alias, .Invalid, 0}},
		{build[751:], build[:752], w, {.Storage_Alias, .Invalid, 0}},
		{build[:], bundle[:], string(bundle[:len(w)]), {.Storage_Alias, .Invalid, 0}},
		{build[:], seeds[4][:], w, {.Storage_Alias, .Invalid, 5}},
	}) {
		got, status := measure_records(probe.workspace, p, &seed, probe.build, probe.bundle)
		testing.expect_value(t, got, Measure_Records{})
		testing.expect_value(t, status, probe.status)
		testing.expect(t, build == original_build && bundle == original_bundle && seeds == original_seeds)
	}
}
