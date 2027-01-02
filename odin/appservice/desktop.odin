package appservice

// Display and admission identity. The owner ID is independent of the private
// rendezvous incarnation and cannot authenticate an Open or a child.
Desktop_Pin :: struct {device, inode: u64}

Desktop_Stamp :: struct {
	owner: [32]u8,
	root: Desktop_Pin,
	profile: [32]u8,
	profile_n: u8,
	catalog_revision: i64,
	member_generation, selection_generation: u64,
}

desktop_stamp_valid :: proc(s: Desktop_Stamp) -> bool {
	if s.owner == {} || s.root.inode == 0 || s.selection_generation == 0 ||
	   s.catalog_revision < 0 || s.profile_n == 0 || int(s.profile_n) > len(s.profile) {return false}
	for c, i in s.profile {
		if i >= int(s.profile_n) {
			if c != 0 {return false}
		} else if !(c >= 'a' && c <= 'z' || i > 0 && (c >= '0' && c <= '9' || c == '_' || c == '-')) {return false}
	}
	return true
}
