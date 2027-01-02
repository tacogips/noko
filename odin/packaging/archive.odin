package packaging

import "core:archive"
import tar "core:archive/tar"
import "core:bytes"
import "core:crypto/sha2"
import "core:mem"
import "core:slice"
import "core:strings"

Member :: struct {
	name: string,
	data: []u8, // borrowed from the caller
}

@(private)
DIRECTORY :: "bin"
@(private)
MEMBER_MODE :: 0o755
@(private)
SHA256_HEX :: 64

archive_name :: proc(u: ^Unit, version: string, t: Target, allocator: mem.Allocator) -> (string, Error) {
	if !valid_version(version) {
		return "", .Bad_Version
	}
	if t not_in u.targets {
		return "", .Unsupported_Target
	}
	out, err := strings.concatenate({u.name, "-", version, "-", target_name(t), ".tar.gz"}, allocator)
	if err != nil {
		return "", .Out_Of_Memory
	}
	return out, .None
}

// The installed files of a unit in archive order. The result borrows the names.
@(private)
unit_files :: proc(u: ^Unit, out: ^[MAX_NAMES]string) -> int {
	count := 0
	for list in ([2][]string{u.binaries, u.companions}) {
		for name in list {
			if count < MAX_NAMES {
				out[count] = name
				count += 1
			}
		}
	}
	return count
}

@(private)
tar_error :: proc(err: tar.Error) -> Error {
	if err == nil {
		return .None
	}
	if _, is_allocation := err.(mem.Allocator_Error); is_allocation {
		return .Out_Of_Memory
	}
	return .Archive_Format
}

// A reproducible gzip ustar archive: the directory `bin`, then the binaries and
// companions of the unit in catalog order. `members` names them in that order.
// The result is read back before it is returned.
write_archive :: proc(u: ^Unit, t: Target, members: []Member, allocator: mem.Allocator) -> ([]u8, Error) {
	if t not_in u.targets {
		return nil, .Unsupported_Target
	}
	names: [MAX_NAMES]string
	count := unit_files(u, &names)
	if len(members) != count {
		return nil, .Archive_Member
	}
	total := 0
	for m, i in members {
		if m.name != names[i] {
			return nil, .Archive_Member
		}
		if _, err := inspect_image(m.data, t); err != .None {
			return nil, err
		}
		total += len(m.data)
		if total > MAX_ARCHIVE_BYTES {
			return nil, .Too_Large
		}
	}

	// lifetime: `buffer` and the writer's state live in `allocator`, the caller's
	// arena; the writer borrows `buffer` until close_writer below.
	buffer: bytes.Buffer
	bytes.buffer_init_allocator(&buffer, 0, 0, allocator)
	writer: tar.Writer
	options := tar.Writer_Options{compression = .Deflate, format = .Ustar, deterministic = true}
	if err := tar.create_from_stream(&writer, bytes.buffer_to_stream(&buffer), options, allocator); err != nil {
		return nil, tar_error(err)
	}
	defer tar.close_writer(&writer)

	directory := archive.File_Info{path = DIRECTORY, type = .Directory, unix_mode = MEMBER_MODE}
	if err := tar.write_entry_with_info(&writer, directory); err != nil {
		return nil, tar_error(err)
	}
	for m in members {
		path, path_err := strings.concatenate({DIRECTORY, "/", m.name}, allocator)
		if path_err != nil {
			return nil, .Out_Of_Memory
		}
		info := archive.File_Info{path = path, type = .Regular, unix_mode = MEMBER_MODE, size = i64(len(m.data))}
		if err := tar.write_entry_with_info(&writer, info, m.data); err != nil {
			return nil, tar_error(err)
		}
	}
	if err := tar.commit(&writer); err != nil {
		return nil, tar_error(err)
	}
	written := bytes.buffer_to_bytes(&buffer)
	if len(written) > MAX_ARCHIVE_BYTES {
		return nil, .Too_Large
	}
	out, clone_err := slice.clone(written, allocator)
	if clone_err != nil {
		return nil, .Out_Of_Memory
	}
	// safety: `out` belongs to the caller's arena, as does everything read_archive takes.
	if _, err := read_archive(u, t, out, allocator); err != .None {
		return nil, err
	}
	return out, .None
}

// Requires exactly the members write_archive produces and checks every program.
// Returns the highest oldest-macOS version of the programs.
read_archive :: proc(u: ^Unit, t: Target, data: []u8, allocator: mem.Allocator) -> (min_os: Os_Version, err: Error) {
	if t not_in u.targets {
		return {}, .Unsupported_Target
	}
	if len(data) > MAX_ARCHIVE_BYTES {
		return {}, .Too_Large
	}
	names: [MAX_NAMES]string
	count := unit_files(u, &names)

	reader: tar.Reader
	if open_err := tar.open_from_bytes(&reader, data, allocator = allocator); open_err != nil {
		return {}, tar_error(open_err)
	}
	defer tar.close_reader(&reader)
	if tar.info(&reader).compression != .Deflate {
		return {}, .Archive_Format
	}
	iterator := tar.iterator_create(&reader)
	defer tar.iterator_destroy(&iterator)
	program := make([dynamic]u8, allocator)
	defer delete(program)

	// Entry 0 is the directory, entries 1 to count are the files.
	seen := 0
	for {
		info, _, ok := tar.iterate(&iterator)
		if !ok {
			break
		}
		// The strings of `info` end at the next iterate, so compare them now.
		if seen > count || info.extended_metadata || info.link_target != "" ||
		   info.unix_mode & 0o7777 != MEMBER_MODE {
			return {}, .Archive_Member
		}
		raw := string(info.raw_path)
		if seen == 0 {
			if raw != DIRECTORY + "/" || info.type != .Directory {
				return {}, .Archive_Member
			}
		} else {
			if info.type != .Regular || !strings.has_prefix(raw, DIRECTORY + "/") ||
			   raw[len(DIRECTORY) + 1:] != names[seen - 1] {
				return {}, .Archive_Member
			}
			if info.size < 0 || info.size > MAX_IMAGE_BYTES {
				return {}, .Too_Large
			}
			if extract_err := tar.extract_current_to_dynamic(&iterator, &program); extract_err != nil {
				return {}, tar_error(extract_err)
			}
			version, image_err := inspect_image(program[:], t)
			if image_err != .None {
				return {}, image_err
			}
			if version.major > min_os.major || (version.major == min_os.major && version.minor > min_os.minor) {
				min_os = version
			}
		}
		seen += 1
	}
	if _, iterate_err := tar.iterator_error(&iterator); iterate_err != nil {
		return {}, tar_error(iterate_err)
	}
	if seen != count + 1 {
		return {}, .Archive_Member
	}
	return min_os, .None
}

@(private)
sha256_hex :: proc(data: []u8) -> (out: [SHA256_HEX]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	digits := "0123456789abcdef"
	for value, i in digest {
		out[2 * i] = digits[value >> 4]
		out[2 * i + 1] = digits[value & 15]
	}
	return
}

// The line `shasum -a 256 -c` accepts: "<hex>  <name>" and LF.
checksum_text :: proc(data: []u8, name: string, allocator: mem.Allocator) -> (string, Error) {
	hex := sha256_hex(data)
	out, err := strings.concatenate({string(hex[:]), "  ", name, "\n"}, allocator)
	if err != nil {
		return "", .Out_Of_Memory
	}
	return out, .None
}

@(private)
is_checksum :: proc(s: string) -> bool {
	if len(s) != SHA256_HEX {
		return false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}

// Accepts only the exact line checksum_text writes for `name`, for `data`.
// The returned digest borrows from `text`.
check_checksum :: proc(text, name: string, data: []u8) -> (sha256: string, err: Error) {
	if len(text) != SHA256_HEX + 2 + len(name) + 1 || !is_checksum(text[:SHA256_HEX]) {
		return "", .Checksum_Format
	}
	if text[SHA256_HEX:SHA256_HEX + 2] != "  " || text[SHA256_HEX + 2:len(text) - 1] != name ||
	   text[len(text) - 1] != '\n' {
		return "", .Checksum_Format
	}
	hex := sha256_hex(data)
	if text[:SHA256_HEX] != string(hex[:]) {
		return "", .Checksum_Mismatch
	}
	return text[:SHA256_HEX], .None
}
