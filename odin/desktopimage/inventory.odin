package desktopimage

import dd "../desktopdelivery"

// Final paths are relative to Noko.app. The empty path denotes the app root.
APP_SEAL_PATH :: "Contents/_CodeSignature/CodeResources"
APP_TICKET_FILE :: "Contents/CodeResources"
MAX_FINAL_MEMBERS :: dd.BUNDLE_MEMBER_COUNT + 4
MAX_INVENTORY_PATH :: 255
MAX_TICKET_ATTRIBUTE_NAME :: 127

// A toolchain policy selects exactly one app ticket representation. For an
// attribute, it also selects the exact host member and attribute name.
App_Ticket_Layout :: enum u8 { Invalid, Separate_File, Attribute }
Inventory_Layout :: struct {
	ticket: App_Ticket_Layout,
	attribute_path, attribute_name: string,
}
Inventory_Kind :: enum u8 { Invalid, Directory, Executable, Plist, Icon, Seal, Ticket }
Inventory_Member :: struct {
	path: string,
	kind: Inventory_Kind,
	role: dd.Role, // App is the neutral value for all non-executables.
	mode: u16,
	length: u64,
	digest: dd.Digest,
}
Inventory_Attribute :: struct {
	path, name: string,
	length: u64,
	digest: dd.Digest,
}
Final_Inventory :: struct {
	count: u32,
	members: [MAX_FINAL_MEMBERS]Inventory_Member,
	attribute: Inventory_Attribute, // Zero when the ticket is a regular file.
}

// Explicitly byte-sorted. The Darwin build and stage wire are separate formats.
@(private)
FINAL_LAYOUT :: [MAX_FINAL_MEMBERS]Inventory_Member{
	{path = "", kind = .Directory, mode = 0o755},
	{path = "Contents", kind = .Directory, mode = 0o755},
	{path = APP_TICKET_FILE, kind = .Ticket, mode = 0o644},
	{path = "Contents/Info.plist", kind = .Plist, mode = 0o644},
	{path = "Contents/MacOS", kind = .Directory, mode = 0o755},
	{path = "Contents/MacOS/noko", kind = .Executable, role = .CLI, mode = 0o755},
	{path = "Contents/MacOS/noko-app", kind = .Executable, role = .App, mode = 0o755},
	{path = "Contents/MacOS/noko-storage", kind = .Executable, role = .Storage, mode = 0o755},
	{path = "Contents/Resources", kind = .Directory, mode = 0o755},
	{path = "Contents/Resources/NokoAppIcon.icns", kind = .Icon, mode = 0o644},
	{path = "Contents/_CodeSignature", kind = .Directory, mode = 0o755},
	{path = APP_SEAL_PATH, kind = .Seal, mode = 0o644},
}

@(private)
inventory_layout_valid :: proc(layout: Inventory_Layout) -> bool {
	switch layout.ticket {
	case .Separate_File:
		return layout.attribute_path == "" && layout.attribute_name == ""
	case .Attribute:
		if !manifest_token(layout.attribute_name, MAX_TICKET_ATTRIBUTE_NAME) do return false
		for member in FINAL_LAYOUT {
			if member.kind != .Ticket && member.path == layout.attribute_path do return true
		}
	case .Invalid:
	}
	return false
}

@(private)
inventory_shape :: proc(m, expected: Inventory_Member) -> bool {
	if m.path != expected.path || m.kind != expected.kind || m.role != expected.role ||
	   m.mode != expected.mode {
		return false
	}
	if m.kind == .Directory do return m.length == 0 && m.digest == {}
	limit: u64 = dd.MAX_RECORD_BYTES
	switch m.kind {
	case .Icon: limit = dd.MAX_ICON_BYTES
	case .Executable: limit = dd.MAX_IMAGE_BYTES
	case .Plist, .Seal, .Ticket:
	case .Invalid, .Directory: return false
	}
	return m.length > 0 && m.length <= limit && m.digest != {}
}

@(private)
inventory_stage_member :: proc(m: Inventory_Member) -> (kind: dd.Member_Kind, present: bool) {
	switch m.kind {
	case .Directory:
		if m.path == "" || m.path == "Contents/_CodeSignature" do return {}, false
		return .Directory, true
	case .Executable: return .Executable, true
	case .Plist: return .Plist, true
	case .Icon: return .Icon, true
	case .Seal, .Ticket, .Invalid: return {}, false
	}
	return {}, false
}

// Canonicalize a complete, independently walked app. Pass every node (including
// root) and every xattr. The walker owns regular-file checks, link and ACL
// rejection, fresh measurements and device/inode custody. Stage comes from the
// admitted Darwin source. This operation borrows attribute text from layout.
freeze_inventory :: proc(
	stage: ^dd.Bundle, layout: Inventory_Layout, members: []Inventory_Member,
	attributes: []Inventory_Attribute,
) -> (Final_Inventory, dd.Error) {
	if !inventory_layout_valid(layout) do return {}, .Unsupported
	if stage == nil do return {}, .Pin
	count := MAX_FINAL_MEMBERS
	if layout.ticket == .Attribute do count -= 1
	if len(members) != count do return {}, .Membership
	result := Final_Inventory{count = u32(count)}
	switch layout.ticket {
	case .Separate_File:
		if len(attributes) != 0 do return {}, .Metadata
	case .Attribute:
		if len(attributes) != 1 do return {}, .Metadata
		a := attributes[0]
		if a.path != layout.attribute_path || a.name != layout.attribute_name ||
		   a.length == 0 || a.length > dd.MAX_RECORD_BYTES || a.digest == {} {
			return {}, .Metadata
		}
		result.attribute = {layout.attribute_path, layout.attribute_name, a.length, a.digest}
	case .Invalid: return {}, .Unsupported
	}
	at, source_at := 0, 0
	for expected in FINAL_LAYOUT {
		if expected.kind == .Ticket && layout.ticket == .Attribute do continue
		observed: Inventory_Member
		for m in members {
			if m.path != expected.path do continue
			if observed.kind != .Invalid || !inventory_shape(m, expected) do return {}, .Membership
			observed = m
		}
		if observed.kind == .Invalid do return {}, .Membership
		if kind, present := inventory_stage_member(expected); present {
			source := stage.members[source_at]
			source_at += 1
			if source.kind != kind ||
			   !inventory_shape({source.name, expected.kind, source.role, source.mode, source.length, source.digest}, expected) {
				return {}, .Pin
			}
			if kind != .Executable && (source.length != observed.length || source.digest != observed.digest) {
				return {}, .Pin
			}
		}
		observed.path = expected.path
		result.members[at] = observed
		at += 1
	}
	return result, .None
}

@(private)
inventory_canonical :: proc(stage: ^dd.Bundle, layout: Inventory_Layout, inventory: ^Final_Inventory) -> dd.Error {
	if inventory.count > MAX_FINAL_MEMBERS do return .Membership
	attribute := [1]Inventory_Attribute{inventory.attribute}
	attrs := attribute[:] if inventory.attribute != (Inventory_Attribute{}) else nil
	normalized, err := freeze_inventory(stage, layout, inventory.members[:int(inventory.count)], attrs)
	if err != .None do return err
	return .None if normalized == inventory^ else .Record
}

// Canonical app inventory identity for signature, stapler and Gatekeeper
// observations. Uses the manifest's bounded inventory wire with a separate
// domain prefix. The independently selected layout is part of that wire.
inventory_subject :: proc(
	stage: ^dd.Bundle, layout: Inventory_Layout, inventory: ^Final_Inventory,
) -> (dd.Digest, dd.Error) {
	if inventory == nil do return {}, .Invalid
	if err := inventory_canonical(stage, layout, inventory); err != .None do return {}, err
	return hash_inventory(layout, inventory)
}
