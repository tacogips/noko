package hookintake

// Bounded synthetic registration. The host reads one document from stdin
// before it binds. Exactly six string members are accepted. The key is
// standard base64 of 16 to 64 bytes. Duplicate and unknown members are
// refused. The caller wipes its input buffer after the call.

PROFILE_SVIX :: "svix-v1"
PROFILE_TIMESTAMP_BODY :: "timestamp-body-v1"

decode_registration :: proc(data: []u8, want: Binding, allocator := context.allocator) -> (reg: Registration, err: Error) {
	if len(data) == 0 || len(data) > MAX_REGISTRATION_BYTES {
		return {}, .Bad_Registration
	}
	s := Scanner {
		data  = data,
		alloc = allocator,
	}
	if !open_object(&s) {
		return {}, .Bad_Registration
	}
	buf := make([dynamic]u8, 0, KEY_FIELD_MAX, allocator)
	key := make([dynamic]u8, 0, KEY_FIELD_MAX, allocator)
	name := make([dynamic]u8, 0, 16, allocator)
	defer {
		wipe(buf[:])
		wipe(key[:])
		delete(buf)
		delete(key)
		delete(name)
	}
	got: [6]bool
	profile_text: [32]u8
	profile_len := 0
	first := true
	for {
		more, ok := next_member(&s, first)
		if !ok {
			return {}, .Bad_Registration
		}
		if !more {
			break
		}
		first = false
		if e := read_key(&s, &name); e != .None {
			return {}, .Bad_Registration if e == .Bad_Json else e
		}
		clear(&buf)
		if e := scan_string(&s, &buf, KEY_FIELD_MAX); e != .None {
			return {}, .Bad_Registration if e == .Bad_Json else e
		}
		idx := -1
		switch string(name[:]) {
		case "instance":
			idx = 0
			ok = name_set(&reg.instance, buf[:])
		case "source":
			idx = 1
			ok = name_set(&reg.source, buf[:])
		case "scope":
			idx = 2
			ok = name_set(&reg.scope, buf[:])
		case "kind":
			idx = 3
			ok = name_set(&reg.kind, buf[:])
		case "profile":
			idx = 4
			ok = len(buf) <= len(profile_text)
			if ok {
				copy(profile_text[:], buf[:])
				profile_len = len(buf)
			}
		case "key":
			idx = 5
			clear(&key)
			_, aerr := append(&key, ..buf[:])
			ok = aerr == nil
		}
		if idx < 0 || !ok || got[idx] {
			return {}, .Bad_Registration
		}
		got[idx] = true
	}
	if !finish_object(&s) {
		return {}, .Bad_Registration
	}
	for g in got {
		if !g {
			return {}, .Bad_Registration
		}
	}
	switch string(profile_text[:profile_len]) {
	case PROFILE_SVIX:
		reg.profile = .Svix_V1
	case PROFILE_TIMESTAMP_BODY:
		reg.profile = .Timestamp_Body_V1
	case:
		return {}, .Bad_Registration
	}
	n, dok := b64_decode(key[:], reg.key[:])
	if !dok || n < KEY_MIN {
		registration_wipe(&reg)
		return {}, .Bad_Registration
	}
	reg.key_len = n
	if name_view(&reg.instance) != want.instance || name_view(&reg.source) != want.source || name_view(&reg.scope) != want.scope {
		registration_wipe(&reg)
		return {}, .Registration_Mismatch
	}
	reg.fingerprint = key_fingerprint(reg.key[:n])
	return reg, .None
}

registration_wipe :: proc(reg: ^Registration) {
	wipe(reg.key[:])
	reg^ = {}
}
