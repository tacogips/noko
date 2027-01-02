package companion

MAX_MANIFEST_BYTES :: 65536
// Separate ceiling for manifest.sig. It establishes no signature validity.
MAX_SIGNATURE_BYTES :: 128

Selection :: enum u8 { Invalid, Voice, Apple, Both }
Kind :: enum u8 { Invalid, Dir, File, Exe }
Role :: enum u8 { None, Host, Storage, Voice, Apple }

Member :: struct {
	path: string,
	kind: Kind,
	role: Role,
	mode: u16,
	length: u64,
	sha256, signing_id, cdhash: string,
}

Manifest :: struct {
	raw, version, commit, build_sha256, target, floor, team: string,
	selection: Selection,
	protocol: u8,
	count: int,
	members: [14]Member,
}

Decode_Status :: enum u8 {
	Unset, Too_Large, Encoding, Framing, Magic, Columns,
	Version, Commit, Build, Target, Floor, Team, Set, Protocol,
	Missing, Path, Kind, Mode, Length, Digest, Signing_ID, CDHash,
	Trailing, Decoded,
}

@(private = "file")
Member_Group :: enum { Common, Apple, Voice }

@(private = "file")
Mode_Token :: struct {
	text: string,
	value: u16,
}

@(private = "file")
MODE_0600 :: Mode_Token{"0600", 0o600}
@(private = "file")
MODE_0644 :: Mode_Token{"0644", 0o644}
@(private = "file")
MODE_0700 :: Mode_Token{"0700", 0o700}
@(private = "file")
MODE_0755 :: Mode_Token{"0755", 0o755}

@(private = "file")
Member_Layout :: struct {
	path: string,
	kind: Kind,
	mode: Mode_Token,
	group: Member_Group,
	role: Role,
	signing_id: string,
}

@(private = "file")
LAYOUT :: [14]Member_Layout{
	{path = "bin", kind = .Dir, mode = MODE_0700},
	{path = "bin/NokoAppleNotifier.app", kind = .Dir, mode = MODE_0755, group = .Apple},
	{path = "bin/NokoAppleNotifier.app/Contents", kind = .Dir, mode = MODE_0755, group = .Apple},
	{path = "bin/NokoAppleNotifier.app/Contents/Info.plist", kind = .File, mode = MODE_0644, group = .Apple},
	{path = "bin/NokoAppleNotifier.app/Contents/MacOS", kind = .Dir, mode = MODE_0755, group = .Apple},
	{
		path = "bin/NokoAppleNotifier.app/Contents/MacOS/NokoAppleNotifier",
		kind = .Exe, mode = MODE_0755, group = .Apple, role = .Apple,
		signing_id = "com.tacogips.noko-apple.notifier",
	},
	{path = "bin/NokoAppleNotifier.app/Contents/_CodeSignature", kind = .Dir, mode = MODE_0755, group = .Apple},
	{
		path = "bin/NokoAppleNotifier.app/Contents/_CodeSignature/CodeResources",
		kind = .File, mode = MODE_0644, group = .Apple,
	},
	{path = "bin/noko", kind = .Exe, mode = MODE_0755, role = .Host, signing_id = "com.tacogips.noko"},
	{path = "bin/noko-storage", kind = .Exe, mode = MODE_0755, role = .Storage, signing_id = "com.tacogips.noko.storage"},
	{path = "libexec", kind = .Dir, mode = MODE_0700, group = .Voice},
	{path = "libexec/noko", kind = .Dir, mode = MODE_0700, group = .Voice},
	{
		path = "libexec/noko/noko-voice-capture",
		kind = .Exe, mode = MODE_0755, group = .Voice, role = .Voice,
		signing_id = "dev.noko.voice-capture",
	},
	{path = "libexec/noko/noko-voice-capture.sha256", kind = .File, mode = MODE_0600, group = .Voice},
}

// Decodes the complete manifest.v1 byte view without allocation. Only .Decoded
// means syntactic success and conveys no authority. All failures return a zero
// Manifest. On success only members[0:count] are populated.
//
// All returned strings, including those in copies, borrow the caller's backing
// bytes. Keep those bytes alive and unchanged through the last use. End every
// borrow before buffer reuse, growth, arena reset, release, or mutation through
// any alias. For longer retention, decode from stable owned bytes or copy the
// complete input and decode the copy before the original borrow expires.
decode_manifest :: proc(raw: string) -> (Manifest, Decode_Status) {
	if len(raw) > MAX_MANIFEST_BYTES do return {}, .Too_Large
	if len(raw) == 0 do return {}, .Framing
	for i in 0 ..< len(raw) {
		c := raw[i]
		if c != '\n' && (c < ' ' || c > '~') do return {}, .Encoding
	}
	if raw[len(raw) - 1] != '\n' do return {}, .Framing

	rest := raw
	magic, magic_ok := read_record(&rest)
	if !magic_ok do return {}, .Framing
	if magic != "noko.companions.v1" do return {}, .Magic

	header: [8]string
	header_record, header_ok := read_record(&rest)
	if !header_ok do return {}, .Framing
	if !split_columns(header_record, header[:]) do return {}, .Columns
	if !valid_components(header[0], 3) do return {}, .Version
	if !valid_hex(header[1], 40) do return {}, .Commit
	if !valid_hex(header[2], 64) do return {}, .Build
	if header[3] != "darwin-arm64" do return {}, .Target
	if !valid_components(header[4], 2) do return {}, .Floor
	if !valid_team(header[5]) do return {}, .Team
	selection: Selection
	switch header[6] {
	case "voice": selection = .Voice
	case "apple": selection = .Apple
	case "both": selection = .Both
	case: return {}, .Set
	}
	if header[7] != "1" do return {}, .Protocol

	manifest: Manifest
	manifest.raw = raw
	manifest.version = header[0]
	manifest.commit = header[1]
	manifest.build_sha256 = header[2]
	manifest.target = header[3]
	manifest.floor = header[4]
	manifest.team = header[5]
	manifest.selection = selection
	manifest.protocol = 1

	for row in LAYOUT {
		if (row.group == .Apple && selection == .Voice) ||
		   (row.group == .Voice && selection == .Apple) {
			continue
		}
		if len(rest) == 0 do return {}, .Missing
		member, status := read_member(&rest, row)
		if status != .Decoded do return {}, status
		// The loop can append at most one member per layout row.
		if manifest.count >= len(manifest.members) do return {}, .Trailing
		manifest.members[manifest.count] = member
		manifest.count += 1
	}
	if len(rest) != 0 do return {}, .Trailing
	return manifest, .Decoded
}

// Finish checking the record's framing before interpreting any columns.
@(private = "file")
read_record :: proc(rest: ^string) -> (string, bool) {
	text := rest^
	previous_space := true
	for i in 0 ..< len(text) {
		c := text[i]
		if c == '\n' {
			if previous_space do return "", false
			rest^ = text[i + 1:]
			return text[:i], true
		}
		if c == ' ' && previous_space do return "", false
		previous_space = c == ' '
	}
	return "", false
}

// The body is nonempty and uses single spaces, as checked by read_record.
@(private = "file")
split_columns :: proc(body: string, fields: []string) -> bool {
	start, count := 0, 0
	for i in 0 ..< len(body) {
		if body[i] != ' ' do continue
		if count >= len(fields) do return false
		fields[count] = body[start:i]
		count += 1
		start = i + 1
	}
	if count >= len(fields) do return false
	fields[count] = body[start:]
	return count + 1 == len(fields)
}

// The same decimal component rule applies to the release version and floor.
@(private = "file")
valid_components :: proc(value: string, expected: int) -> bool {
	parts, digits := 1, 0
	for i in 0 ..< len(value) {
		c := value[i]
		switch {
		case c >= '0' && c <= '9':
			if digits == 9 || (digits > 0 && value[i - digits] == '0') do return false
			digits += 1
		case c == '.':
			if digits == 0 || parts == expected do return false
			parts += 1
			digits = 0
		case:
			return false
		}
	}
	return parts == expected && digits > 0
}

@(private = "file")
valid_hex :: proc(value: string, width: int) -> bool {
	if len(value) != width do return false
	for i in 0 ..< len(value) {
		c := value[i]
		if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f') do return false
	}
	return true
}

@(private = "file")
valid_team :: proc(value: string) -> bool {
	if len(value) != 10 do return false
	for i in 0 ..< len(value) {
		c := value[i]
		if !(c >= '0' && c <= '9') && !(c >= 'A' && c <= 'Z') do return false
	}
	return true
}

@(private = "file")
parse_length :: proc(value: string) -> (u64, bool) {
	if len(value) == 0 || len(value) > 20 do return 0, false
	if len(value) > 1 && value[0] == '0' do return 0, false
	length: u64
	for i in 0 ..< len(value) {
		c := value[i]
		if c < '0' || c > '9' do return 0, false
		digit := u64(c - '0')
		if length > (max(u64) - digit) / 10 do return 0, false
		length = length * 10 + digit
	}
	return length, true
}

@(private = "file")
kind_token :: proc(kind: Kind) -> string {
	switch kind {
	case .Dir: return "dir"
	case .File: return "file"
	case .Exe: return "exe"
	case .Invalid: return ""
	}
	return ""
}

@(private = "file")
read_member :: proc(rest: ^string, row: Member_Layout) -> (Member, Decode_Status) {
	fields: [7]string
	body, ok := read_record(rest)
	if !ok do return {}, .Framing
	if !split_columns(body, fields[:]) do return {}, .Columns
	if fields[0] != row.path do return {}, .Path
	if fields[1] != kind_token(row.kind) do return {}, .Kind
	if fields[2] != row.mode.text do return {}, .Mode
	length: u64
	if row.kind == .Dir {
		if fields[3] != "0" do return {}, .Length
		if fields[4] != "-" do return {}, .Digest
	} else {
		number, length_ok := parse_length(fields[3])
		if !length_ok do return {}, .Length
		length = number
		if !valid_hex(fields[4], 64) do return {}, .Digest
	}
	if row.kind == .Exe {
		if fields[5] != row.signing_id do return {}, .Signing_ID
		if !valid_hex(fields[6], 40) do return {}, .CDHash
	} else {
		if fields[5] != "-" do return {}, .Signing_ID
		if fields[6] != "-" do return {}, .CDHash
	}
	return {
		path = fields[0],
		kind = row.kind,
		role = row.role,
		mode = row.mode.value,
		length = length,
		sha256 = fields[4],
		signing_id = fields[5],
		cdhash = fields[6],
	}, .Decoded
}
