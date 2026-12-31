package imagenative

import di ".."
import dd "../../desktopdelivery"
import "core:strings"
import "core:sys/posix"

@(private)
Held_Set_Node :: enum { Parent, Root, Casks, Image, Checksum, Manifest, Cask }

@(private)
HELD_SET_OPEN_ORDER :: [5]Held_Set_Node{.Casks, .Image, .Checksum, .Manifest, .Cask}
@(private)
HELD_SET_FILES :: [4]Held_Set_Node{.Image, .Checksum, .Manifest, .Cask}
@(private)
HELD_SET_IMAGE_LIMIT :: min(u64(max(i64)), HELD_SHA256_MAX_BYTES)
@(private)
held_set_limit :: proc(node: Held_Set_Node) -> u64 {
	#partial switch node {
	case .Image: return HELD_SET_IMAGE_LIMIT
	case .Checksum: return size_of(di.Image_Checksum)
	case .Manifest: return di.IMAGE_MANIFEST_MAX_BYTES
	case .Cask: return dd.MAX_RECORD_BYTES
	}
	return 0
}

@(private)
Held_Set_Slot :: struct {
	name: [256]u8,
	name_len: int,
	parent: Held_Set_Node,
	stat: Held_File_Stamp,
	creation: Held_Metadata_Pin,
	file: Held_File_Pin,
}

@(private)
Held_Set_Plan :: struct {
	nodes: [Held_Set_Node]Held_Set_Slot,
	root_creation: [len("candidate-") + 2 * size_of(dd.ID)]u8,
	root_creation_len: int,
	run, attempt: dd.ID,
	request: dd.Digest,
	uid: posix.uid_t,
	with_cask, candidate: bool,
}

@(private)
held_set_leaf :: proc(slot: ^Held_Set_Slot) -> string {
	return string(slot.name[:slot.name_len])
}

@(private = "file")
held_set_name :: proc(slot: ^Held_Set_Slot, parts: ..string) -> bool {
	for part in parts {
		if len(part) > len(slot.name) - 1 - slot.name_len do return false
		slot.name_len += copy(slot.name[slot.name_len:], part)
	}
	return engine_leaf(held_set_leaf(slot))
}

@(private)
held_set_active :: proc(plan: ^Held_Set_Plan, node: Held_Set_Node) -> bool {
	return plan.with_cask || (node != .Cask && node != .Casks)
}

@(private)
held_set_kind :: proc(node: Held_Set_Node) -> Held_Metadata_Kind {
	return .Directory if node <= .Casks else .File
}

@(private)
held_set_scope :: proc(plan: ^Held_Set_Plan, node: Held_Set_Node) -> Held_Metadata_Scope {
	root := plan.nodes[.Root].stat.id
	slot := held_set_leaf(&plan.nodes[node])
	#partial switch node {
	case .Root:
		root = plan.nodes[.Parent].stat.id
		slot = string(plan.root_creation[:plan.root_creation_len])
	case .Cask:
		slot = ENGINE_CASK_PATH
	case: break
	}
	return {
		plan.run, plan.attempt, plan.request, root,
		plan.nodes[plan.nodes[node].parent].stat.id, slot, held_set_kind(node),
	}
}

@(private)
held_set_identity :: proc(stat: Held_File_Stamp) -> Held_Metadata_Identity {
	return {stat.id, stat.generation, stat.created}
}

@(private)
held_set_profile :: proc(stat: Held_File_Stamp, uid: posix.uid_t, node: Held_Set_Node) -> dd.Error {
	if held_set_kind(node) == .Directory {
		if !posix.S_ISDIR(stat.mode) || stat.links == 0 || stat.length < 0 do return .Identity
		if stat.mode != posix.S_IFDIR | transmute(posix.mode_t)u16(0o700) do return .Metadata
	} else {
		if !posix.S_ISREG(stat.mode) || stat.links != 1 do return .Identity
		if stat.length <= 0 || u64(stat.length) > held_set_limit(node) do return .Bounds
		if stat.mode != posix.S_IFREG | transmute(posix.mode_t)u16(0o600) do return .Metadata
	}
	if stat.uid != uid || stat.flags != 0 do return .Metadata
	return .None
}

@(private = "file")
held_set_creation_valid :: proc(pin: Held_Metadata_Pin, stat: Held_File_Stamp, binding: Held_Metadata_Binding) -> bool {
	return pin.binding == binding && pin.identity == held_set_identity(stat) && (pin.stamp == HELD_METADATA_ABSENT || (pin.stamp.tag == 2 && pin.stamp.digest != {}))
}

@(private = "file")
held_set_binding :: proc(scope: Held_Metadata_Scope) -> Held_Metadata_Binding {
	binding := Held_Metadata_Binding{
		scope.run, scope.attempt, scope.request, scope.root, scope.parent, {}, scope.kind,
	}
	copy(binding.slot[:], scope.slot)
	return binding
}

@(private = "file")
held_set_validate_slot :: proc(plan: ^Held_Set_Plan, node: Held_Set_Node, id: dd.Root_ID, file: Engine_File = {}) -> dd.Error {
	slot := &plan.nodes[node]
	if slot.stat.id != id do return .Pin
	if err := held_set_profile(slot.stat, plan.uid, node); err != .None do return err
	if node == .Parent do return .None

	binding := held_set_binding(held_set_scope(plan, node))
	if node == .Image && plan.candidate {
		if slot.creation != {} || slot.file.provenance != HELD_METADATA_ABSENT do return .Pin
	} else if !held_set_creation_valid(slot.creation, slot.stat, binding) {
		return .Pin
	}
	if held_set_kind(node) == .Directory do return .None
	pin := slot.file
	leaf: [255]u8
	copy(leaf[:], held_set_leaf(slot))
	if pin.parent != binding.parent || pin.id != id || pin.binding != binding || pin.leaf != leaf ||
	   pin.ticket_mode != .No_Ticket || pin.ticket != {} || pin.ticket_name != {} ||
	   pin.content != (Held_File_Content{file.size, file.digest}) || file.size != u64(slot.stat.length) ||
	   (slot.creation != {} && pin.provenance != slot.creation.stamp) {
		return .Pin
	}
	return .None
}

@(private)
held_set_prepare :: proc(material: ^Held_Set_Material, evidence: ^Held_Set_Evidence, plan: ^Held_Set_Plan) -> dd.Error {
	m := material
	if m.at < .Candidate || m.at > .Durable || m.run == {} || m.attempt == {} || m.request == {} ||
	   m.uid != posix.geteuid() || !root_pin_valid(m.parent) ||
	   m.version_len <= 0 || m.version_len > len(m.version) ||
	   m.destination_len < 0 || m.destination_len > len(m.destination) {
		return .Invalid
	}
	if m^ != evidence.material do return .Pin
	version := string(m.version[:m.version_len])
	if strings.index_byte(version, 0) >= 0 do return .Invalid
	if _, err := dd.short_version(version); err != .None do return .Invalid
	for b in m.version[m.version_len:] {
		if b != 0 do return .Invalid
	}
	for b in m.destination[m.destination_len:] {
		if b != 0 do return .Invalid
	}
	destination := string(m.destination[:m.destination_len])
	if m.at == .Durable {
		if !engine_leaf(destination) do return .Invalid
		for prefix in ([3]string{"candidate-", "copy-", "work-"}) {
			if len(destination) >= len(prefix) && strings.equal_fold(destination[:len(prefix)], prefix) do return .Invalid
		}
	} else if destination != "" {
		return .Invalid
	}

	plan.with_cask = m.at >= .Copy_With_Cask
	plan.candidate = m.at == .Candidate
	plan.run, plan.attempt, plan.request, plan.uid = m.run, m.attempt, m.request, m.uid
	prefix := "candidate-" if plan.candidate else "copy-"
	plan.root_creation_len = len(prefix) + 2 * len(m.attempt)
	n := copy(plan.root_creation[:], prefix)
	hex := "0123456789abcdef"
	for b, i in m.attempt {
		plan.root_creation[n + 2*i], plan.root_creation[n + 2*i + 1] = hex[b >> 4], hex[b & 15]
	}
	creation := string(plan.root_creation[:plan.root_creation_len])
	nodes := &plan.nodes
	if !held_set_name(&nodes[.Root], destination if m.at == .Durable else creation) ||
	   !held_set_name(&nodes[.Image], "noko-app-", version, "-darwin-arm64.dmg") ||
	   nodes[.Image].name_len > di.IMAGE_ASSET_MAX_BYTES ||
	   !held_set_name(&nodes[.Checksum], held_set_leaf(&nodes[.Image]), ENGINE_CHECKSUM_SUFFIX) ||
	   !held_set_name(&nodes[.Manifest], ENGINE_MANIFEST_NAME) ||
	   !held_set_name(&nodes[.Casks], "Casks") ||
	   !held_set_name(&nodes[.Cask], "noko-app.rb") {
		return .Invalid
	}

	s := m.expected
	files := #partial [Held_Set_Node]Engine_File{.Image = s.image, .Checksum = s.checksum, .Manifest = s.manifest, .Cask = s.cask}
	for node in HELD_SET_FILES {
		if !held_set_active(plan, node) do continue
		if files[node].size == 0 || files[node].size > held_set_limit(node) do return .Bounds
	}
	if s.parent != m.parent || !engine_set_valid(s, plan.with_cask) do return .Pin
	if !plan.with_cask && (evidence.casks != {} || evidence.cask != {}) do return .Pin

	nodes[.Parent].stat = evidence.parent_stat
	nodes[.Root].stat, nodes[.Root].creation = evidence.root.stat, evidence.root.creation
	nodes[.Casks].stat, nodes[.Casks].creation = evidence.casks.stat, evidence.casks.creation
	nodes[.Root].parent, nodes[.Casks].parent = .Parent, .Root
	directories := #partial [Held_Set_Node]dd.Root_ID{.Parent = s.parent, .Root = s.root, .Casks = s.casks_dir}
	for node in ([3]Held_Set_Node{.Parent, .Root, .Casks}) {
		if !held_set_active(plan, node) do continue
		if err := held_set_validate_slot(plan, node, directories[node]); err != .None do return err
	}

	pins := #partial [Held_Set_Node]Held_Set_File{
		.Image = evidence.image, .Checksum = evidence.checksum, .Manifest = evidence.manifest, .Cask = evidence.cask,
	}
	for node in HELD_SET_FILES {
		if !held_set_active(plan, node) do continue
		slot := &nodes[node]
		slot.parent = .Casks if node == .Cask else .Root
		slot.file, slot.creation, slot.stat = pins[node].local_pin, pins[node].creation, pins[node].local_pin.stamp
		if err := held_set_validate_slot(plan, node, files[node].id, files[node]); err != .None do return err
	}
	return .None
}
