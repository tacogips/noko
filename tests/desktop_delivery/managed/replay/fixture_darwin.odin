#+build darwin
package main

import jobs "../../../../odin/desktopjobs"

// Fixed synthetic identities. Receipt 3 restores exactly A's bundle and
// image identities while advancing the sequence, Previous and transaction.
ROOTS :: jobs.Generation_Roots{{1, 10}, {1, 11}, {1, 12}, {1, 13}}
APP_PATH :: "/private/replay/install/Noko.app/Contents/MacOS/noko-app"
CLI_PATH :: "/private/replay/install/Noko.app/Contents/MacOS/noko"

owner_for :: proc(label: int) -> jobs.Generation_Owner {
	return {{i32(100 + label), u64(4000 + label)}, {0 = u8(label)}, {0 = u8(label + 2)}, 501}
}

bundle_for :: proc(label: int) -> jobs.Generation_Bundle {
	return {{0 = u8(label)}, {0 = u8(label + 2)}}
}

role_for :: proc(label: int, cli: bool) -> jobs.Generation_Image {
	inode := u64(100 * label + (18 if cli else 17))
	path := CLI_PATH if cli else APP_PATH
	role := jobs.Generation_Image{
		file = {{1, inode}, {size = 20, mode = 0o100755, uid = 501, links = 1}},
		image = {dev = 1, ino = inode, sha = {0 = u8(inode)}},
	}
	role.image.path_len = copy(role.image.path[:], path)
	return role
}

tree_for :: proc(label: int) -> jobs.Generation_Tree {
	base := u64(label * 100)
	tree := jobs.Generation_Tree{
		file = {1, base + 14}, contents = {1, base + 15}, macos = {1, base + 16},
		digest = {0 = u8(label + 4)},
	}
	for &member, i in tree.members {
		member = {kind = jobs.Generation_Member_Kind(i + 1), mode = 0o755}
		switch member.kind {
		case .Plist, .Icon:
			member.mode = 0o644
			member.length = 20
			member.digest = {0 = u8(i)}
		case .Storage:
			member.length = 20
			member.digest = {0 = u8(i)}
		case .CLI, .App:
			role := role_for(label, member.kind == .CLI)
			member.digest, member.length = role.image.sha, u64(role.file.metadata.size)
		case .Invalid, .Contents, .MacOS, .Resources:
		}
	}
	return tree
}

pin_for :: proc(reference: int) -> jobs.Generation_Pin {
	pin := jobs.Generation_Pin{
		roots = ROOTS,
		status = {
			result = .Clean, cleanup_ok = true, sidecars_ok = true,
			receipt = {root = ROOTS.install, sequence = u64(reference)},
		},
	}
	receipt := &pin.status.receipt
	if reference != 0 {receipt.transaction = {0 = u8(reference)}}
	if reference >= 1 && reference <= 3 {
		current := 2 if reference == 2 else 1
		receipt.current = bundle_for(current)
		pin.status.current = tree_for(current)
		pin.app, pin.cli = role_for(current, false), role_for(current, true)
	}
	if reference == 2 || reference == 3 {
		previous := reference - 1
		receipt.previous = bundle_for(previous)
		pin.status.previous = tree_for(previous)
	}
	return pin
}

observation_for :: proc(reference: int, owner: jobs.Generation_Owner) -> jobs.Generation_Observation {
	pin := pin_for(reference)
	return {
		status = pin.status, app = pin.app.image, cli = pin.cli.image,
		names = {
			opened = pin.roots, named = pin.roots, owner = owner,
			lease_contended = true, channel_live = true,
			tree = pin.status.current.file, contents = pin.status.current.contents, macos = pin.status.current.macos,
			app_named = pin.app.file, app_held = pin.app.file,
			cli_named = pin.cli.file, cli_held = pin.cli.file,
		},
	}
}

// This source samples the fixture's physical inventory after the caller's
// simulated collection. Idle evidence has no active channel or peer.
Idle_Source :: proc(physical: ^jobs.Generation_Observation) -> jobs.Generation_Idle

sample_idle :: proc(physical: ^jobs.Generation_Observation) -> jobs.Generation_Idle {
	idle := jobs.Generation_Idle{complete = true, physical = physical^}
	idle.physical.names.owner = {}
	idle.physical.names.channel_live = false
	return idle
}

collect_idle :: proc(source: Idle_Source, physical: ^jobs.Generation_Observation) -> jobs.Generation_Idle {
	if source == nil {return {}}
	return source(physical)
}

// The ITF code selects an observation to inject. This switch constructs its
// evidence only. All equalities and vetoes are evaluated by desktopjobs.
damage :: proc(o: ^jobs.Generation_Observation, code: int) {
	// Use the role walk for unexpected directories when Current is absent.
	// On an installed tree the walked directory ID and slot tree agree.
	empty := o.status.current.file == {}
	switch code {
	case 2: o.status.result = .Interrupted
	case 3: o.status.receipt.current.digest[0] ~= 0x80
	case 4: o.status.receipt.previous = bundle_for(3)
	case 5: o.status.receipt.sequence += 10
	case 6: o.status.receipt.transaction[0] ~= 0x80
	case 7: o.names.named.run.inode += 500
	case 8: o.names.named.workspace.inode += 500
	case 9: o.names.named.install.inode += 500
	case 10: o.names.named.home.inode += 500
	case 18: o.names.lease_contended = false
	case 19: o.names.channel_live = false
	case 20:
		o.names.tree.inode += 500
		if !empty {o.status.current.file = o.names.tree}
	case 21:
		o.names.contents.inode += 500
		if !empty {o.status.current.contents = o.names.contents}
	case 22:
		o.names.macos.inode += 500
		if !empty {o.status.current.macos = o.names.macos}
	case 23: o.names.app_named.id.inode += 500
	case 24: o.app.sha = role_for(2 if o.app.ino == 117 else 1, false).image.sha
	case 25: o.names.app_held.metadata.generation += 1
	case 26: o.names.cli_named.id.inode += 500
	case 27: o.cli.sha = role_for(2 if o.cli.ino == 118 else 1, true).image.sha
	case 28: o.names.cli_held.metadata.generation += 1
	case 29: o.status.current.members[3].digest[0] ~= 0x80
	case 30: o.status.cleanup_ok = false
	case 31:
		if empty {o.app.path_len = copy(o.app.path[:], APP_PATH)}
		o.app.path[1] = 'x'
	case 34: o.names.app_held.id.inode += 500
	case 37: o.names.cli_held.id.inode += 500
	case 40: o.status.sidecars_ok = false
	case 41: o.status.current.members[5].digest[0] ~= 0x80
	case 42: o.status.current.members[7].digest[0] ~= 0x80
	case 43: o.status.current.members[1].digest[0] ~= 0x80
	}
}

challenge_for :: proc(o: ^jobs.Generation_Observation, owner: jobs.Generation_Owner,
	session: jobs.Generation_Session, code: int) -> jobs.Generation_Challenge {
	child := jobs.Generation_Process{300, 4200}
	c := jobs.Generation_Challenge{
		entry = .Managed, handoff = true, exact_frame = true,
		frame_session = session, reply_session = session,
		frame_owner = owner, peer = owner, frame_child = child, spawned = child, self = child,
		frame_issued = 100, frame_deadline = 300, now = 110,
		resolved_app = o.app, names = o.names, full = o,
	}
	switch code {
	case 11: c.peer.uid += 1
	case 12: c.peer.parent.birth += 1
	case 13: c.spawned.birth += 1
	case 14: c.exact_frame = false
	case 15: c.reply_session[0] ~= 0x80
	case 16: c.now = c.frame_deadline
	case 17: c.now = c.frame_issued - 1
	case 31: c.resolved_app.path[1] = 'x'
	case 38: c.entry = .Ambiguous
	case 39: c.handoff = false
	}
	return c
}

// A status-only guard cannot see held/named descriptions, channel/lease or
// independent role bytes. Occupied-slot checks also need an occupied slot.
status_carries :: proc(code, installed: int) -> bool {
	switch code {
	case 0, 2, 3, 4, 5, 6: return true
	case 20, 21, 22, 29, 40, 41, 42, 43: return installed >= 1 && installed <= 3
	}
	return false
}
