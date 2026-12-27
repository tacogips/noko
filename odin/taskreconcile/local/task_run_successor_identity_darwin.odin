#+build darwin
package reconcilestore

import "core:sys/posix"
import tc "../../taskcommand"

foreign import successor_libc "system:c"

@(default_calling_convention = "c")
foreign successor_libc {
	@(private, link_name = "gethostuuid")
	local_gethostuuid :: proc(id: ^[16]u8, wait: ^posix.timespec) -> i32 ---
}

// This pin survives process replacement but changes if the local host, user
// or store changes. The OS UUID itself stays out of the admission record.
@(private)
run_local_host_pin :: proc(db: ^Db, store: Located) -> (pin: string, ok: bool) {
	uuid: [16]u8
	wait := posix.timespec{tv_sec = 1}
	if local_gethostuuid(&uuid, &wait) != 0 || uuid == ([16]u8{}) {return "", false}
	hex: [32]u8
	encode_run_hex(uuid[:], hex[:])
	encoded := one_text(db, `SELECT printf('noko.work.local-host.v1:%s:%016llx:%016llx:%016llx:%016llx',
		?1,?2,?3,?4,?5)`,
		{string(hex[:]), i64(posix.geteuid()), i64(store.device), i64(store.directory_ino), i64(store.file_ino)}) or_return
	pin = digest_hex(db, encoded)
	return pin, len(pin) == 64
}

@(private)
run_intent_pin :: proc(db: ^Db, id: string) -> (pin: string, ok: bool) {
	payload := one_text(db, "SELECT payload_json FROM work_intents WHERE id=?1 AND json_valid(payload_json)", {id}) or_return
	record := tc.json_parse(payload, db.allocator) or_return
	if record.kind != .Object {return "", false}
	pin = digest_hex(db, payload)
	return pin, len(pin) == 64
}
