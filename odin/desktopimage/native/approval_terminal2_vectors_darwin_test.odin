#+test

#+build darwin
package imagenative

// Independent offline wire fixtures. The offsets and values below come
// from the reviewed grammar. No production codec writes the fixture bytes.

@(private)
Terminal2_Test_Asset :: "noko-app-1.2.3-darwin-arm64.dmg"

@(private)
Terminal2_Test_Long_Version :: "1.2.3+" +
	"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" +
	"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

@(private)
Terminal2_Test_Long_Destination :: "d" +
	"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" +
	"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" +
	"ccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc" +
	"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"

#assert(len(Terminal2_Test_Long_Version) == 128)
#assert(len(Terminal2_Test_Long_Destination) == 255)

@(private = "file")
terminal2_vector_u32 :: proc(w: []u8, n: int) {
	w[0], w[1], w[2], w[3] = u8(n >> 24), u8(n >> 16), u8(n >> 8), u8(n)
}

@(private = "file")
terminal2_vector_id :: proc(w: []u8, inode: u8) {
	w[7], w[15] = 1, inode
}

@(private = "file")
terminal2_vector_grant :: proc(w: []u8, op: u8, destination: string) -> int {
	w[0], w[1], w[2], w[18], w[34], w[50], w[82], w[114] = op, 1, op, 4, 4+op, 8, 9, 10
	terminal2_vector_id(w[210:], 1)
	d := 0
	if op == 1 {
		terminal2_vector_id(w[178:], 20)
		terminal2_vector_id(w[194:], 21)
		w[246] = 31
	} else {
		w[146] = 35
	}
	if op == 3 {
		w[66] = 12
		d = len(destination)
		terminal2_vector_id(w[226:], 1)
		terminal2_vector_u32(w[242:], d)
		copy(w[246:], destination)
		w[246+d] = 96
	}
	w[254+d] = 100 + op
	return 255 + d
}

@(private = "file")
terminal2_vector_measurement :: proc(w: []u8, size, digest: u8) {
	w[7], w[8] = size, digest
}

@(private = "file")
terminal2_vector_set :: proc(w: []u8, moved: bool) {
	terminal2_vector_id(w, 1)
	root := u8(9) if moved else 2
	terminal2_vector_id(w[16:], root)
	for i in 0..<3 {
		at := 48 + i*56
		terminal2_vector_id(w[at:], root+1+u8(i))
		terminal2_vector_measurement(w[at+16:], 13+u8(i), 33+u8(i))
	}
	if moved {
		terminal2_vector_id(w[32:], 13)
		terminal2_vector_id(w[216:], 14)
		terminal2_vector_measurement(w[232:], 16, 36)
	}
}

@(private = "file")
terminal2_vector_stamp :: proc(w: []u8, tag: u8) {
	w[0] = tag
	if tag == 2 do w[1] = 90
}

@(private = "file")
terminal2_vector_accepted :: proc(w: []u8, kind: u8) {
	w[0], w[16] = 60+kind, kind
	terminal2_vector_measurement(w[17:], 10+kind, 40+kind)
	w[57], w[73] = 70+kind, 1
}

@(private = "file")
terminal2_vector_slot :: proc(w: []u8, kind, flags: u8) -> int {
	accepted: [74]u8
	terminal2_vector_accepted(accepted[:], kind)
	at := 1
	if flags >= 1 {
		w[0] = 1
		copy(w[at:], accepted[:57])
		at += 57
		w[at] = accepted[57]
	}
	at += 16
	if flags == 2 {
		w[at] = 1
		copy(w[at+1:], accepted[:])
		return at + 75
	}
	return at + 1
}

@(private = "file")
terminal2_vector_produced :: proc(w: []u8) {
	terminal2_vector_grant(w, 1, "")
	terminal2_vector_set(w[255:], false)
	terminal2_vector_accepted(w[527:], 1)
	terminal2_vector_accepted(w[601:], 2)
	for tag, i in ([4]u8{2, 1, 2, 1}) do terminal2_vector_stamp(w[675+33*i:], tag)
}

@(private = "file")
terminal2_vector_verified :: proc(w: []u8) {
	terminal2_vector_grant(w, 2, "")
	terminal2_vector_produced(w[255:])
	terminal2_vector_set(w[1062:], false)
}

@(private = "file")
terminal2_vector_approval :: proc(w: []u8, version, destination: string) -> int {
	w[0], w[32], w[64] = 9, 35, 8
	a := len("noko-app-") + len(version) + len("-darwin-arm64.dmg")
	terminal2_vector_u32(w[80:], a)
	at := 84
	at += copy(w[at:], "noko-app-")
	at += copy(w[at:], version)
	at += copy(w[at:], "-darwin-arm64.dmg")
	terminal2_vector_measurement(w[at:], 13, 33)
	terminal2_vector_id(w[at+40:], 1)
	terminal2_vector_u32(w[at+56:], len(destination))
	at += 60
	at += copy(w[at:], destination)
	w[at], w[at+16], w[at+32] = 15, 12, 6
	return at + 48
}

@(private = "file")
terminal2_vector_moved :: proc(w: []u8, version, destination: string, image_tag: u8) -> int {
	at := terminal2_vector_grant(w, 3, destination)
	terminal2_vector_verified(w[at:])
	at += 1334
	at += terminal2_vector_approval(w[at:], version, destination)
	terminal2_vector_set(w[at:], true)
	at += 272
	for tag, i in ([6]u8{2, image_tag, 2, 1, 1, 1}) do terminal2_vector_stamp(w[at+33*i:], tag)
	return at + 198
}

@(private = "file")
terminal2_vector_stat :: proc(w: []u8, inode, size, links, change: u8, directory: bool) {
	terminal2_vector_id(w, inode)
	copy(w[16:], "\x41\xc0" if directory else "\x81\x80")
	w[21], w[25], w[33], w[41], w[65] = 7, 8, size, links, change
	copy(w[42:], "\xff\xff\xff\xff\xff\xff\xff\xff")
	copy(w[74:], "\xff\xff\xff\xff\xff\xff\xff\xfd\x00\x00\x00\x00\x3b\x9a\xc9\xff")
	if directory do w[97] = inode
}

@(private = "file")
terminal2_vector_binding :: proc(w: []u8, root, parent: u8, slot: string, kind: u8) {
	w[0], w[16], w[32], w[351] = 4, 8, 9, kind
	terminal2_vector_id(w[64:], root)
	terminal2_vector_id(w[80:], parent)
	copy(w[96:], slot)
}

@(private = "file")
terminal2_vector_creation :: proc(w: []u8, inode, root, parent: u8, slot: string, directory: bool, tag: u8) {
	terminal2_vector_binding(w, root, parent, slot, 2 if directory else 1)
	terminal2_vector_id(w[352:], inode)
	if directory do w[371] = inode
	copy(w[372:], "\xff\xff\xff\xff\xff\xff\xff\xfd\x00\x00\x00\x00\x3b\x9a\xc9\xff")
	terminal2_vector_stamp(w[388:], tag)
}

@(private = "file")
Terminal2_Vector_Candidate :: "candidate-08000000000000000000000000000000"
@(private = "file")
Terminal2_Vector_Copy :: "copy-08000000000000000000000000000000"

@(private = "file")
terminal2_vector_parents :: proc(w: []u8, op: u8) -> int {
	count := 2
	effects, actions: [4]u8
	work := "work-06000000000000000000000000000000"
	links := u8(3)
	change := u8(3)
	switch op {
	case 1:
		count, links, change = 3, 2, 0
		effects, actions = {8, 9, 35, 0}, {1, 2, 3, 0}
		work = "work-05000000000000000000000000000000"
	case 2:
		effects, actions = {42, 45, 0, 0}, {2, 3, 0, 0}
	case 3:
		count, change = 4, 5
		effects, actions = {49, 50, 53, 57}, {4, 2, 3, 5}
		work = "work-07000000000000000000000000000000"
	}
	terminal2_vector_stat(w, 1, 7, links, change, true)
	w[98] = u8(count)
	at := 99
	for i in 0..<count {
		action := actions[i]
		w[at], w[at+1] = effects[i], action
		switch action {
		case 1: terminal2_vector_creation(w[at+2:], 2, 1, 1, Terminal2_Vector_Candidate, true, 2)
		case 2, 3: terminal2_vector_creation(w[at+2:], 30, 1, 1, work, true, 1)
		case 4, 5: terminal2_vector_creation(w[at+2:], 9, 1, 1, Terminal2_Vector_Copy, true, 2)
		}
		terminal2_vector_stat(w[at+423:], 1, 7, links, change, true)
		if action == 3 do links -= 1
		if action == 1 || action == 2 || action == 4 do links += 1
		change += 1
		terminal2_vector_stat(w[at+521:], 1, 7, links, change, true)
		at += 619
	}
	terminal2_vector_stat(w[at:], 1, 7, links, change, true)
	return at + 98
}

@(private = "file")
terminal2_vector_pin :: proc(w: []u8, root, parent, inode, size, digest, tag: u8, leaf, slot: string) {
	terminal2_vector_id(w, parent)
	terminal2_vector_id(w[16:], inode)
	terminal2_vector_measurement(w[32:], size, digest)
	copy(w[112:], leaf)
	terminal2_vector_stat(w[494:], inode, size, 1, digest, false)
	terminal2_vector_stamp(w[592:], tag)
	terminal2_vector_binding(w[625:], root, parent, slot, 1)
	w[977] = 1
}

@(private = "file")
terminal2_vector_snapshot :: proc(w: []u8, tag: u8, version, destination: string, image_tag: u8) -> int {
	asset_storage: [154]u8
	a := copy(asset_storage[:], "noko-app-")
	a += copy(asset_storage[a:], version)
	a += copy(asset_storage[a:], "-darwin-arm64.dmg")
	asset := string(asset_storage[:a])
	checksum_storage: [161]u8
	copy(checksum_storage[:], asset)
	copy(checksum_storage[a:], ".sha256")
	checksum := string(checksum_storage[:a+7])

	candidate := tag == 1
	g := terminal2_vector_grant(w, 1 if candidate else 3, destination)
	w[g] = 39 if candidate else (56 if tag == 4 else 59)
	s := w[g+1:]
	s[0], s[1], s[17], s[33], s[68] = tag, 4, 8, 9, 7
	terminal2_vector_u32(s[69:], len(version))
	copy(s[73:], version)
	if tag == 5 {
		terminal2_vector_u32(s[201:], len(destination))
		copy(s[205:], destination)
	}
	terminal2_vector_id(s[460:], 1)
	terminal2_vector_set(s[476:], !candidate)

	change := u8(3) if candidate else (8 if tag == 4 else 9)
	terminal2_vector_stat(s[748:], 1, 7, 3 if candidate else 4, change, true)
	root := u8(2) if candidate else 9
	root_slot := Terminal2_Vector_Candidate if candidate else Terminal2_Vector_Copy
	terminal2_vector_stat(s[846:], root, 7, 2 if candidate else 3, 1 if tag == 5 else 0, true)
	terminal2_vector_creation(s[944:], root, 1, 1, root_slot, true, 2)
	for leaf, i in ([3]string{asset, checksum, "image.record"}) {
		at := 1365 + 1399*i
		inode := root+1+u8(i)
		stamp := image_tag if i == 0 else (2 if i == 1 else 1)
		terminal2_vector_pin(s[at:], root, root, inode, 13+u8(i), 33+u8(i), stamp, leaf, leaf)
		if !candidate || i != 0 do terminal2_vector_creation(s[at+978:], inode, root, root, leaf, false, stamp)
	}
	if !candidate {
		terminal2_vector_stat(s[5562:], 13, 7, 2, 0, true)
		terminal2_vector_creation(s[5660:], 13, root, root, "Casks", true, 1)
		terminal2_vector_pin(s[6081:], root, 13, 14, 16, 36, 1, "noko-app.rb", "Casks/noko-app.rb")
		terminal2_vector_creation(s[7059:], 14, root, 13, "Casks/noko-app.rb", false, 1)
	}
	return g + 7481
}

@(private)
terminal2_vector :: proc(completion: u8, version := "1.2.3", destination := "Approved",
                         app_flags := u8(0), dmg_flags := u8(0), copied_image_tag := u8(1),
                         inplace := false) -> (wire: [21688]u8, size, inner: int) {
	copy(wire[:], "NOKOIMT2")
	body := wire[12:]
	copy(body, "NOKOIMA1")
	body[8], body[9], body[25], body[41], body[60], body[68] = 9, 91, 92, 4+completion, 1, completion
	at := 69
	if completion == 0 {
		body[62], body[63] = 2, 14
		at += terminal2_vector_slot(body[at:], 1, app_flags)
		at += terminal2_vector_slot(body[at:], 2, dmg_flags)
	} else {
		effects := [4]u8{0, 39, 46, 59}
		body[61] = effects[completion]
		body[62], body[66] = 1, 2
		publications := [4]u8{0, 1, 0, 2}
		body[67] = publications[completion]
		if completion == 1 {
			at += terminal2_vector_slot(body[at:], 1, 2)
			at += terminal2_vector_slot(body[at:], 2, 2)
		} else {
			at += 36
		}
		switch completion {
		case 1:
			terminal2_vector_produced(body[at:])
			at += 807
		case 2:
			terminal2_vector_verified(body[at:])
			at += 1334
		case 3:
			at += terminal2_vector_moved(body[at:], version, destination, copied_image_tag)
		}
	}
	inner = at
	terminal2_vector_u32(wire[8:], inner)
	if completion != 0 do at += terminal2_vector_parents(body[at:], completion)
	switch completion {
	case 1:
		at += terminal2_vector_snapshot(body[at:], 1, version, "", 1)
		digests := [3]u8{41, 42, 33}
		for effect, i in ([3]u8{24, 25, 28}) {
			body[at], body[at+1] = effect, 80+u8(i)
			inode := u8(8) if i == 0 && !inplace else 3
			terminal2_vector_pin(body[at+17:], 2, 2, inode, 11+u8(i),
			                     digests[i], 1, Terminal2_Test_Asset, Terminal2_Test_Asset)
			at += 995
		}
	case 3:
		at += terminal2_vector_snapshot(body[at:], 4, version, destination, copied_image_tag)
		at += terminal2_vector_snapshot(body[at:], 5, version, destination, copied_image_tag)
	}
	size = at + 12
	return
}
