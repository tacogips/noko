#+vet explicit-allocators

package imagenative

import di ".."
import dd "../../desktopdelivery"
import "core:mem"
import "core:slice"
import "core:sys/posix"

@(private)
Held_Set_Material :: struct {
	at: Engine_Files_At,
	run, attempt: dd.ID,
	request: dd.Digest,
	uid: posix.uid_t,
	version: [dd.MAX_VERSION_BYTES]u8,
	version_len: int,
	destination: [255]u8,
	destination_len: int,
	parent: dd.Root_ID,
	expected: Engine_Set,
}

@(private)
Held_Set_Directory :: struct {
	stat: Held_File_Stamp,
	creation: Held_Metadata_Pin,
}

@(private)
Held_Set_File :: struct {
	local_pin: Held_File_Pin,
	creation: Held_Metadata_Pin,
}

@(private)
Held_Set_Evidence :: struct {
	material: Held_Set_Material,
	parent_stat: Held_File_Stamp,
	root, casks: Held_Set_Directory,
	image, checksum, manifest, cask: Held_Set_File,
}

@(private)
Held_Set_Owner :: struct {
	set: Engine_Set,
	checksum, manifest, cask: Held_File_Observation,
}

@(private)
Held_Set_Failure :: struct { primary, cleanup: dd.Error }

// Both directories and the independent inputs are borrowed under uninterrupted
// exclusive custody through return. The allocator outlives a successful owner.
@(private)
observe_held_set :: proc(
	parent_fd, root_fd: posix.FD,
	material: ^Held_Set_Material, evidence: ^Held_Set_Evidence,
	allocator: mem.Allocator,
) -> (Held_Set_Owner, Held_Set_Failure) {
	if material == nil || evidence == nil do return {}, {primary = .Invalid}
	// Compare typed values throughout. Equality covers fields and backing
	// arrays without treating struct padding as material.
	wanted, frozen := material^, evidence^
	if parent_fd < 0 || root_fd < 0 || parent_fd == root_fd || allocator.procedure == nil {
		return {}, {primary = .Invalid}
	}

	plan: Held_Set_Plan
	if err := held_set_prepare(&wanted, &frozen, &plan); err != .None {
		return {}, {primary = err}
	}

	fds := [Held_Set_Node]posix.FD{
		.Parent = parent_fd, .Root = root_fd, .Casks = -1,
		.Image = -1, .Checksum = -1, .Manifest = -1, .Cask = -1,
	}
	working: Held_Set_Owner
	failure := held_set_directory(&plan, &fds, .Root)
	if failure == {} {
		for node in HELD_SET_OPEN_ORDER {
			if !held_set_active(&plan, node) do continue
			failure = held_set_open(&plan, &fds, node)
			if failure != {} do break
		}
	}
	for pass in 0 ..< 2 {
		if failure != {} do break
		if material^ != wanted || evidence^ != frozen {
			failure.primary = .Pin
			break
		}

		// Start each pass with the original directory and edge expectations.
		measured: Engine_Set
		failure = held_set_walk(&plan, &fds, &measured, false)
		if failure != {} do break

		for node in HELD_SET_FILES {
			if !held_set_active(&plan, node) do continue
			out, err := held_set_read_file(&plan, &fds, node, pass == 0 && node != .Image, allocator)
			failure = err
			// The held-file helper may call the supplied allocator for a
			// sidecar, including releasing that allocation on failure.
			if (material^ != wanted || evidence^ != frozen) && failure.primary == .None {
				failure.primary = .Pin
			}
			if failure == {} {
				pin := out.pin
				file := Engine_File{pin.id, pin.content.length, pin.content.digest}
				#partial switch node {
				case .Image: measured.image = file
				case .Checksum: measured.checksum = file
				case .Manifest: measured.manifest = file
				case .Cask: measured.cask = file
				case: break
				}
				if pass == 0 && node != .Image {
					#partial switch node {
					case .Checksum: working.checksum = out
					case .Manifest: working.manifest = out
					case .Cask: working.cask = out
					case: break
					}
					out = {}
				}
			}
			if destroy_held_file(&out) != .None && failure.cleanup == .None do failure.cleanup = .IO
			if failure != {} do break
		}
		if failure != {} do break
		failure = held_set_walk(&plan, &fds, &measured, true)
		if failure != {} do break
		if measured != wanted.expected {
			failure.primary = .Pin
			break
		}
		working.set = measured
		failure.primary = held_set_check_records(&working, &wanted, &plan)
	}

	open_order := HELD_SET_OPEN_ORDER
	for i := len(open_order) - 1; i >= 0; i -= 1 {
		fd := fds[open_order[i]]
		if fd >= 0 && posix.close(fd) != .OK && failure.cleanup == .None do failure.cleanup = .IO
	}
	if failure.primary == .None && (material^ != wanted || evidence^ != frozen) do failure.primary = .Pin
	if failure == {} do failure.primary = held_set_check_records(&working, &wanted, &plan)
	if failure != {} {
		if err := destroy_held_set(&working); err != .None && failure.cleanup == .None do failure.cleanup = err
		if failure.primary == .None && (material^ != wanted || evidence^ != frozen) do failure.primary = .Pin
		return {}, failure
	}
	result := working
	working = {}
	return result, {}
}

@(private = "file")
held_set_check_records :: proc(owner: ^Held_Set_Owner, material: ^Held_Set_Material, plan: ^Held_Set_Plan) -> dd.Error {
	if owner.set != material.expected do return .Pin
	view, err := held_set_records(owner)
	if err != .None do return err
	checksum, rendered := di.image_checksum(
		string(material.version[:material.version_len]), held_set_leaf(&plan.nodes[.Image]),
		engine_measurement(view.set.image),
	)
	if rendered != .None || !slice.equal(view.checksum, checksum.bytes[:checksum.size]) do return .Record
	return .None
}

// The returned records borrow immutable storage until the owner is destroyed.
@(private)
held_set_records :: proc(owner: ^Held_Set_Owner) -> (Engine_Records, dd.Error) {
	if owner == nil || owner.set == {} do return {}, .Invalid
	s := owner.set
	with_cask := s.casks_dir != {} || s.cask != {}
	if s.image.size > HELD_SET_IMAGE_LIMIT ||
	   !held_set_record_slot(&owner.checksum, s.root, s.checksum) ||
	   !held_set_record_slot(&owner.manifest, s.root, s.manifest) {
		return {}, .Pin
	}
	if with_cask {
		if !held_set_record_slot(&owner.cask, s.casks_dir, s.cask) do return {}, .Pin
	} else if owner.cask.pin != {} || owner.cask.bytes != nil || owner.cask.allocator != {} {
		return {}, .Pin
	}
	view := Engine_Records{s, owner.checksum.bytes, owner.manifest.bytes, owner.cask.bytes}
	if engine_bad(engine_records(view, with_cask)) do return {}, .Pin
	return view, .None
}

@(private = "file")
held_set_record_slot :: proc(obs: ^Held_File_Observation, parent: dd.Root_ID, file: Engine_File) -> bool {
	p := obs.pin
	return obs.bytes != nil && obs.allocator.procedure != nil &&
	       p.parent == parent && p.id == file.id && p.stamp.id == file.id &&
	       p.content == (Held_File_Content{file.size, file.digest})
}

@(private)
destroy_held_set :: proc(owner: ^Held_Set_Owner) -> dd.Error {
	if owner == nil do return .None
	first: dd.Error
	for slot in ([3]^Held_File_Observation{&owner.cask, &owner.manifest, &owner.checksum}) {
		if err := destroy_held_file(slot); err != .None && first == .None do first = held_set_file_error(err)
	}
	owner^ = {}
	return first
}
