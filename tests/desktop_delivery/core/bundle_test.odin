package desktop_delivery_core_test

import "core:compress/deflate"
import "core:hash"
import "core:mem"
import "core:strings"
import "core:testing"
import delivery "../../../odin/desktopdelivery"

write_be :: proc(bytes: []u8, value: u32) {
	for i in 0 ..< 4 do bytes[i] = u8((value >> uint(8 * (3 - i))) & 255)
}

push :: proc(out: ^[dynamic]u8, data: []u8) {
	_, err := append(out, ..data)
	assert(err == nil)
}

png_chunk :: proc(out: ^[dynamic]u8, name: string, payload: []u8) {
	length, crc: [4]u8
	write_be(length[:], u32(len(payload)))
	push(out, length[:])
	base := len(out)
	push(out, transmute([]u8)name)
	push(out, payload)
	write_be(crc[:], hash.crc32(out[base:]))
	push(out, crc[:])
}

// Synthetic two-resolution PNG fixture. PNG creation here is independent of
// the production ICNS and PNG inspector. This fixture is never staged.
icon_fixture :: proc(damaged_pixels := false) -> [dynamic]u8 {
	out: [dynamic]u8
	push(&out, transmute([]u8)string("icns\x00\x00\x00\x00"))
	pixels := [2]int{512, 1024}
	tags := [2]string{"ic09", "ic10"}
	for width, i in pixels {
		begin := len(out)
		push(&out, transmute([]u8)tags[i])
		push(&out, transmute([]u8)string("\x00\x00\x00\x00"))
		push(&out, transmute([]u8)string("\x89PNG\r\n\x1a\n"))
		header: [13]u8
		write_be(header[:], u32(width))
		write_be(header[4:], u32(width))
		header[8], header[9] = 8, 6
		png_chunk(&out, "IHDR", header[:])
		raw, err := make([]u8, width * (1 + width * 4))
		assert(err == nil)
		if damaged_pixels && i == 1 do raw[0] = 5
		compressed: [dynamic]u8
		assert(deflate.compress_zlib(&compressed, raw) == nil)
		delete(raw)
		// Multiple IDAT chunks still name exactly one zlib stream.
		mid := len(compressed) / 2
		png_chunk(&out, "IDAT", compressed[:mid])
		png_chunk(&out, "IDAT", compressed[mid:])
		delete(compressed)
		png_chunk(&out, "IEND", nil)
		write_be(out[begin + 4:], u32(len(out) - begin))
	}
	write_be(out[4:], u32(len(out)))
	return out
}

// The returned build borrows these arrays after fixture_build returns.
@(rodata)
BUILD_DEPS := [?]delivery.Dependency{
	{"compiler-input", {0 = 1}},
	{"soko", {0 = 2}},
}
@(rodata)
BUILD_APP_ARGS := [?]string{"build", "odin/cmd/noko-app"}
@(rodata)
BUILD_CLI_ARGS := [?]string{"build", "odin/cmd/noko", "-define:NOKO_VERSION=1.2.3-beta.1+fixture"}
@(rodata)
BUILD_STORAGE_ARGS := [?]string{"build", "odin/cmd/noko-storage"}

fixture_build :: proc() -> delivery.Build {
	return {
		version = "1.2.3-beta.1+fixture", build_number = 17,
		revision = "0123456789012345678901234567890123456789",
		source = {0 = 3}, compiler = {0 = 4}, mode = .Check, target = delivery.TARGET,
		dependencies = BUILD_DEPS[:],
		arguments = {.App = BUILD_APP_ARGS[:], .CLI = BUILD_CLI_ARGS[:], .Storage = BUILD_STORAGE_ARGS[:]},
		members = {
			.App = {"noko-app", .Executable, .App, 0o755, 111, {0 = 5}},
			.CLI = {"noko", .Executable, .CLI, 0o755, 222, {0 = 6}},
			.Storage = {"noko-storage", .Executable, .Storage, 0o755, 333, {0 = 7}},
		},
	}
}

@(test)
canonical_bundle_contract :: proc(t: ^testing.T) {
	icon := icon_fixture()
	defer delete(icon)
	metadata := delivery.Metadata{icon[:], delivery.digest_bytes(icon[:])}
	build := fixture_build()
	record, encode_error := delivery.encode_build(&build, context.allocator)
	defer delete(record)
	if !testing.expect_value(t, encode_error, delivery.Error.None) do return
	build_pin, err := delivery.build_digest(&build)
	testing.expect_value(t, err, delivery.Error.None)
	testing.expect_value(t, build_pin, delivery.digest_bytes(record))
	decoded, build_error := delivery.decode_build(record, build_pin, context.allocator)
	if !testing.expect_value(t, build_error, delivery.Error.None) do return
	defer delete(decoded.dependencies)
	defer for role in delivery.Role do delete(decoded.arguments[role])
	testing.expect_value(t, decoded.members, build.members)
	testing.expect_value(t, decoded.arguments[.CLI][2], BUILD_CLI_ARGS[2])
	bundle, describe_error := delivery.describe(&decoded, metadata, context.allocator)
	if !testing.expect_value(t, describe_error, delivery.Error.None) do return
	defer delete(bundle.version)
	testing.expect_value(t, bundle.build_digest, build_pin)
	manifest, manifest_error := delivery.encode_bundle(&bundle, context.allocator)
	defer delete(manifest)
	if !testing.expect_value(t, manifest_error, delivery.Error.None) do return
	bundle_pin, pin_error := delivery.bundle_digest(&bundle)
	testing.expect_value(t, pin_error, delivery.Error.None)
	testing.expect_value(t, bundle_pin, delivery.digest_bytes(manifest))
	decoded_bundle, decode_error := delivery.decode_bundle(manifest, bundle_pin)
	if !testing.expect_value(t, decode_error, delivery.Error.None) do return
	testing.expect_value(t, decoded_bundle, bundle)
	testing.expect_value(t, delivery.match(&decoded_bundle, bundle.members[:]), delivery.Decision.Allow)

	observed := bundle.members
	observed[0], observed[7] = observed[7], observed[0]
	testing.expect_value(t, delivery.match(&decoded_bundle, observed[:]), delivery.Decision.Allow)
	testing.expect_value(t, delivery.match(&decoded_bundle, observed[:7]), delivery.Decision.Mismatch)
	for member, i in bundle.members {
		observed = bundle.members
		observed[i].digest[0] ~= 1
		testing.expect_value(t, delivery.match(&decoded_bundle, observed[:]), delivery.Decision.Mismatch)
		observed[i] = member
		observed[i].mode = 0o777
		testing.expect_value(t, delivery.match(&decoded_bundle, observed[:]), delivery.Decision.Mismatch)
	}
	observed = bundle.members
	observed[7] = observed[0]
	testing.expect_value(t, delivery.match(&decoded_bundle, observed[:]), delivery.Decision.Mismatch)
	observed[7] = bundle.members[7]
	observed[7].name = "Contents/Resources/NokoAppIcon.icns\x00tail"
	testing.expect_value(t, delivery.match(&decoded_bundle, observed[:]), delivery.Decision.Mismatch)

	// Both an independently wrong pin and a correctly hashed malformed record
	// must refuse. Rehashing a record never grants permission.
	_, wrong_pin := delivery.decode_bundle(manifest, build_pin)
	testing.expect_value(t, wrong_pin, delivery.Error.Pin)
	with_trailing, trailing_alloc := make([]u8, len(manifest) + 1)
	assert(trailing_alloc == nil)
	defer delete(with_trailing)
	copy(with_trailing, manifest)
	_, trailing := delivery.decode_bundle(with_trailing, delivery.digest_bytes(with_trailing))
	testing.expect_value(t, trailing, delivery.Error.Record)
	for end in 0 ..< len(record) {
		prefix := record[:end]
		_, truncated := delivery.decode_build(prefix, delivery.digest_bytes(prefix), context.allocator)
		testing.expect_value(t, truncated, delivery.Error.Record)
	}
}

@(test)
versions_and_plist_are_bounded :: proc(t: ^testing.T) {
	for bad in ([]string{"1.2", "1.02.3", "1.2.3-", "1.2.3-01", "1.2.3+",
	                    "1.2.3+tail..tail", "1.2.3+tail+tail", "1.2.3+&", "1.2.3\x00"}) {
		_, err := delivery.short_version(bad)
		testing.expect_value(t, err, delivery.Error.Version)
	}
	limit: [128]u8
	copy(limit[:], transmute([]u8)string("1.2.3+"))
	for i in 6 ..< len(limit) do limit[i] = 'a'
	_, at_limit := delivery.short_version(string(limit[:]))
	testing.expect_value(t, at_limit, delivery.Error.None)
	too_long: [129]u8
	copy(too_long[:], limit[:])
	too_long[128] = 'a'
	_, beyond_limit := delivery.short_version(string(too_long[:]))
	testing.expect_value(t, beyond_limit, delivery.Error.Version)
	number, number_error := delivery.parse_build_number("18446744073709551615")
	testing.expect_value(t, number, max(u64))
	testing.expect_value(t, number_error, delivery.Error.None)
	_, overflow := delivery.parse_build_number("18446744073709551616")
	testing.expect_value(t, overflow, delivery.Error.Bounds)
	for bad in ([]string{"", "0", "01", "-1", " 1"}) {
		_, err := delivery.parse_build_number(bad)
		testing.expect_value(t, err, delivery.Error.Version)
	}
	plist, plist_error := delivery.render_plist("1.2.3-beta.1+fixture", number, context.allocator)
	defer delete(plist)
	testing.expect_value(t, plist_error, delivery.Error.None)
	testing.expect(t, strings.contains(string(plist), "<key>CFBundleShortVersionString</key><string>1.2.3</string>"))
	testing.expect(t, strings.contains(string(plist), "<key>CFBundleVersion</key><string>18446744073709551615</string>"))
	testing.expect(t, strings.contains(string(plist), "<key>LSMinimumSystemVersion</key><string>14.0</string>"))
	testing.expect(t, !strings.contains(string(plist), "associated-domains"))
	testing.expect(t, !strings.contains(string(plist), "fixture"))
}

@(test)
icon_checks_pin_container_and_decoded_scanlines :: proc(t: ^testing.T) {
	icon := icon_fixture()
	defer delete(icon)
	damaged := icon_fixture(true)
	defer delete(damaged)
	pin := delivery.digest_bytes(icon[:])
	testing.expect_value(t, delivery.validate_icon({icon[:], pin}, context.allocator), delivery.Error.None)
	testing.expect_value(t, delivery.validate_icon({damaged[:], pin}, context.allocator), delivery.Error.Icon)
	testing.expect_value(t, delivery.validate_icon({damaged[:], delivery.digest_bytes(damaged[:])}, context.allocator), delivery.Error.Icon)
	testing.expect_value(t, delivery.validate_icon({icon[:len(icon)-1], pin}, context.allocator), delivery.Error.Icon)

	// Expose a structurally complete 1x ICNS with the 2x representation missing.
	end := 8 + (int(icon[12]) << 24 | int(icon[13]) << 16 | int(icon[14]) << 8 | int(icon[15]))
	write_be(icon[4:], u32(end))
	testing.expect_value(t, delivery.validate_icon({icon[:end], delivery.digest_bytes(icon[:end])}, context.allocator), delivery.Error.Icon)
}

write_le :: proc(bytes: []u8, value: u32) {
	for i in 0 ..< 4 do bytes[i] = u8((value >> uint(8 * i)) & 255)
}

@(test)
image_policy_checks_patch_subtype_rpath_and_signature :: proc(t: ^testing.T) {
	image: [128]u8
	write_le(image[:], 0xfeedfacf)
	write_le(image[4:], 0x0100000c)
	write_le(image[12:], 2)
	write_le(image[16:], 3)
	write_le(image[20:], 72)
	write_le(image[32:], 0x32)
	write_le(image[36:], 24)
	write_le(image[40:], 1)
	write_le(image[44:], 0x000e0000)
	write_le(image[56:], 0x8000001c)
	write_le(image[60:], 32)
	write_le(image[64:], 12)
	copy(image[68:], transmute([]u8)string("/usr/lib/swift\x00"))
	write_le(image[88:], 0x1d)
	write_le(image[92:], 16)
	write_le(image[96:], 104)
	write_le(image[100:], 24)
	testing.expect_value(t, delivery.inspect_executable(image[:]), delivery.Error.None)
	build := fixture_build()
	build.members[.CLI].length = u64(len(image))
	build.members[.CLI].digest = delivery.digest_bytes(image[:])
	testing.expect_value(t, delivery.verify_build_image(&build, .CLI, image[:]), delivery.Error.None)
	substitute := image
	substitute[127] = 1
	testing.expect_value(t, delivery.inspect_executable(substitute[:]), delivery.Error.None)
	testing.expect_value(t, delivery.verify_build_image(&build, .CLI, substitute[:]), delivery.Error.Pin)
	testing.expect_value(t, delivery.inspect_executable(image[:127]), delivery.Error.Image)
	for mutation in ([][2]u32{{4, 0x01000007}, {8, 2}, {44, 0x000e0001}, {64, 0}, {96, 32}, {100, 0}}) {
		bad := image
		write_le(bad[int(mutation[0]):], mutation[1])
		testing.expect_value(t, delivery.inspect_executable(bad[:]), delivery.Error.Image)
	}
	copy(image[68:], transmute([]u8)string("/usr/lib/../x\x00"))
	testing.expect_value(t, delivery.inspect_executable(image[:]), delivery.Error.Image)
}

Fail_Allocator :: struct {
	backing: mem.Allocator,
	count, fail_at: int,
}

fail_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	f := (^Fail_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		index := f.count
		f.count += 1
		if index == f.fail_at do return nil, .Out_Of_Memory
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
allocation_failures_publish_empty_results :: proc(t: ^testing.T) {
	icon := icon_fixture()
	defer delete(icon)
	build := fixture_build()
	metadata := delivery.Metadata{icon[:], delivery.digest_bytes(icon[:])}
	record, err := delivery.encode_build(&build, context.allocator)
	if !testing.expect_value(t, err, delivery.Error.None) do return
	defer delete(record)
	pin := delivery.digest_bytes(record)
	for failure in 0 ..< 4 {
		f := Fail_Allocator{context.allocator, 0, failure}
		bad, decode_error := delivery.decode_build(record, pin, {fail_alloc, &f})
		testing.expect_value(t, decode_error, delivery.Error.Allocation)
		testing.expect_value(t, bad.version, "")
		testing.expect(t, bad.dependencies == nil)
	}
	// The allocator allows a success once every allocation point has been
	// exercised. Keep the bound above the number of representation buffers.
	for failure in 0 ..< 16 {
		f := Fail_Allocator{context.allocator, 0, failure}
		bundle, describe_error := delivery.describe(&build, metadata, {fail_alloc, &f})
		if describe_error == .None {
			delete(bundle.version, f.backing)
			testing.expect(t, failure > 0)
			return
		}
		testing.expect_value(t, describe_error, delivery.Error.Allocation)
		testing.expect_value(t, bundle, delivery.Bundle{})
	}
	testing.expect(t, false, "description never passed after all allocation failures")
}

@(test)
resolved_path_preserves_space_and_checks_terminator :: proc(t: ^testing.T) {
	longest_suffix :: "/Contents/MacOS/noko-storage"
	path: [1024 - len(longest_suffix)]u8
	for &byte in path do byte = 'x'
	copy(path[:], transmute([]u8)string("/with spaces/"))
	testing.expect(t, delivery.fits_bundle_path(string(path[:len(path)-1])))
	testing.expect(t, !delivery.fits_bundle_path(string(path[:])))
	path[5] = 0
	testing.expect(t, !delivery.fits_bundle_path(string(path[:len(path)-1])))
	testing.expect(t, !delivery.fits_bundle_path("relative/Noko.app"))
}
