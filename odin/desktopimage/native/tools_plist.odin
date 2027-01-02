package imagenative

import "core:slice"
import "core:strings"
import "core:unicode/utf8"

APPLE_XML_DECLARATION :: "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
APPLE_PLIST_DOCTYPE :: "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">"

Attach_Plist :: struct {
	device, volume_device: string,
}

@(private)
read_disk_number :: proc(text: string, allow_zero: bool) -> (u32, bool) {
	if len(text) == 0 || len(text) > 10 || (len(text) > 1 && text[0] == '0') do return 0, false
	n: u32
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' do return 0, false
		digit := u32(c - '0')
		if n > (max(u32)-digit)/10 do return 0, false
		n = 10*n + digit
	}
	return n, allow_zero || n != 0
}

@(private)
parse_disk_device :: proc(path: string) -> (disk, partition: u32, ok: bool) {
	prefix :: "/dev/disk"
	if !strings.has_prefix(path, prefix) do return 0, 0, false
	tail := path[len(prefix):]
	split := strings.index_byte(tail, 's')
	if split == -1 {
		disk, ok = read_disk_number(tail, true)
		return
	}
	disk, ok = read_disk_number(tail[:split], true)
	if !ok do return 0, 0, false
	partition, ok = read_disk_number(tail[split+1:], false)
	return
}

@(private)
plist_text :: proc(c: ^Tool_Cursor, open, close: string) -> (string, bool) {
	if !tool_take(c, open) do return "", false
	end := strings.index_byte(c.rest, '<')
	if end < 0 || !strings.has_prefix(c.rest[end:], close) do return "", false
	text := c.rest[:end]
	c.rest = c.rest[end+len(close):]
	return text, true
}

@(private)
plist_path_matches :: proc(text, path: string) -> bool {
	s := text
	pos := 0
	entities := [?]struct { encoded: string, decoded: u8 }{
		{"&amp;", '&'}, {"&lt;", '<'}, {"&gt;", '>'}, {"&quot;", '"'}, {"&apos;", '\''},
	}
	for s != "" {
		ch := s[0]
		if ch == '&' {
			n := 0
			for entity in entities {
				if strings.has_prefix(s, entity.encoded) {
					n, ch = len(entity.encoded), entity.decoded
					break
				}
			}
			if n == 0 do return false
			s = s[n:]
		} else {
			if strings.has_prefix(s, "]]>") do return false
			s = s[1:]
		}
		if pos == len(path) || path[pos] != ch do return false
		pos += 1
	}
	return pos == len(path)
}

@(private)
Plist_Entity :: struct {
	device, mount, hint, unmapped, volume: string,
	fields: bit_set[Plist_Field],
}

@(private)
Plist_Field :: enum { Device, Mount, Hint, Unmapped, Volume }

@(private)
read_plist_entity :: proc(c: ^Tool_Cursor) -> (Plist_Entity, bool) {
	entity: Plist_Entity
	for !tool_take(c, "</dict>") {
		key, key_ok := plist_text(c, "<key>", "</key>")
		if !key_ok do return {}, false
		value, value_ok := plist_text(c, "<string>", "</string>")
		if !value_ok || value == "" do return {}, false
		field: Plist_Field
		switch key {
		case "dev-entry":             field, entity.device = .Device, value
		case "mount-point":           field, entity.mount = .Mount, value
		case "content-hint":          field, entity.hint = .Hint, value
		case "unmapped-content-hint": field, entity.unmapped = .Unmapped, value
		case "volume-kind":           field, entity.volume = .Volume, value
		case: return {}, false
		}
		if field in entity.fields do return {}, false
		entity.fields += {field}
	}
	return entity, .Device in entity.fields
}

@(private)
Partition_Kind :: enum { Unspecified, Scheme, Map, EFI, Free, HFS, Foreign }

@(private)
partition_hint :: proc(hint: string) -> Partition_Kind {
	switch hint {
	case "": return .Unspecified
	case "GUID_partition_scheme", "Apple_partition_scheme", "FDisk_partition_scheme": return .Scheme
	case "Apple_partition_map": return .Map
	case "EFI", "C12A7328-F81F-11D2-BA4B-00A0C93EC93B": return .EFI
	case "Apple_Free": return .Free
	case "Apple_HFS", "Apple_HFSX", "48465300-0000-11AA-AA11-00306543ECAC": return .HFS
	case: return .Foreign
	}
}

@(private)
plist_entity_shape :: proc(entity: Plist_Entity, partition: u32) -> bool {
	hints := [2]string{entity.hint, entity.unmapped}
	if entity.mount != "" {
		// Content descriptions on the mounted row are advisory. The owner
		// independently identifies the mounted filesystem and its backing disk.
		for hint in hints {
			kind := partition_hint(hint)
			if kind == .Scheme || kind == .Map || kind == .EFI || kind == .Free ||
			   (kind == .Foreign && !identifier_word(hint)) {
				return false
			}
		}
		return entity.volume == "" || identifier_word(entity.volume)
	}
	mapped := partition_hint(entity.hint)
	unmapped := partition_hint(entity.unmapped)
	if mapped == .Foreign || unmapped == .Foreign || entity.volume != "" ||
	   (mapped != .Unspecified && unmapped != .Unspecified && mapped != unmapped) {
		return false
	}
	kind := mapped if mapped != .Unspecified else unmapped
	if partition == 0 do return kind == .Unspecified || kind == .Scheme
	// A non-mounted partition is acceptable only when typed as disk metadata.
	return kind == .Map || kind == .EFI || kind == .Free
}

// Closed Apple XML plist shape for a whole disk plus its single mounted
// filesystem. Device names borrow stdout. No device from stdout alone permits
// detach, and an association spanning multiple disks is refused.
parse_attach_plist :: proc(stdout: []u8, mountpoint: string) -> (Attach_Plist, Tool_Error) {
	if len(stdout) > MAX_TOOL_STREAM do return {}, .Bounds
	c := Tool_Cursor{string(stdout)}
	if !tool_path_valid(mountpoint) || !utf8.valid_string(c.rest) ||
	   strings.contains(c.rest, "\ufffe") || strings.contains(c.rest, "\uffff") {
		return {}, .Malformed
	}
	_ = tool_take(&c, APPLE_XML_DECLARATION)
	_ = tool_take(&c, APPLE_PLIST_DOCTYPE)
	if !tool_take(&c, "<plist version=\"1.0\">") || !tool_take(&c, "<dict>") ||
	   !tool_take(&c, "<key>system-entities</key>") || !tool_take(&c, "<array>") {
		return {}, .Malformed
	}

	// The stream bound provides an upper bound on the number of complete
	// entities. Sorting their partition numbers detects duplicates in any order.
	shortest :: len("<dict><key>dev-entry</key><string>/dev/disk0</string></dict>")
	partitions: [MAX_TOOL_STREAM / shortest]u32
	count := 0
	disk_number: u32
	parsed: Attach_Plist
	for tool_take(&c, "<dict>") {
		entity, entity_ok := read_plist_entity(&c)
		if !entity_ok do return {}, .Malformed
		disk, partition, ok := parse_disk_device(entity.device)
		if !ok || (count != 0 && disk != disk_number) || !plist_entity_shape(entity, partition) {
			return {}, .Malformed
		}
		disk_number = disk
		if count == len(partitions) do return {}, .Bounds
		partitions[count] = partition
		count += 1
		if partition == 0 do parsed.device = entity.device
		if entity.mount != "" {
			if parsed.volume_device != "" || !plist_path_matches(entity.mount, mountpoint) do return {}, .Malformed
			parsed.volume_device = entity.device
		}
	}
	if !tool_take(&c, "</array>") || !tool_take(&c, "</dict>") || !tool_take(&c, "</plist>") {
		return {}, .Malformed
	}
	tool_space(&c)
	if c.rest != "" || parsed.device == "" || parsed.volume_device == "" do return {}, .Malformed
	slice.sort(partitions[:count])
	for i in 1 ..< count {
		if partitions[i-1] == partitions[i] do return {}, .Malformed
	}
	return parsed, .None
}

@(private)
interpret_attachment :: proc(invocation: ^Tool_Invocation, stdout: []u8,
                             observation: Mount_Observation) -> (Attachment, Tool_Error) {
	parsed, err := parse_attach_plist(stdout, invocation.mountpoint)
	if err != .None do return {}, err
	if observation.device != parsed.device || observation.volume_device != parsed.volume_device do return {}, .Identity
	mount := Attachment{
		attempt = invocation.authority.attempt, invocation = invocation.id,
		request_digest = invocation.authority.request_digest, scope = invocation.authority.scope,
		image = invocation.subject, mountpoint = invocation.mountpoint, mountpoint_id = invocation.mountpoint_id,
		device = observation.device, volume_device = observation.volume_device, device_id = observation.device_id,
		volume_device_id = observation.volume_device_id, mounted_root = observation.mounted_root,
	}
	if !attachment_for(mount, invocation.authority) || !mount_current(mount, observation) do return {}, .Identity
	return mount, .None
}
