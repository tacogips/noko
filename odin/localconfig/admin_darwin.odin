#+build darwin
package localconfig

// Checked snapshot and conditional update for the administrative extension
// record. Descriptor admission, locking and publication stay private here.

import ca "../configadmin"

// The generation a candidate was staged from.
Admin_Base :: struct {
	settings:      Settings,
	device, inode: u64,
}

// A private directory admitted by path, pinned by identity.
Dir_Pin :: struct {
	path:          string, // borrowed from the caller
	device, inode: u64,
}

// Admit an existing owner-private directory by exact spelling without
// following links. Nothing is created or listed.
pin_dir :: proc(path: string) -> (pin: Dir_Pin, r: Reason) {
	fd, dev, wr := walk_private_dir(path)
	if wr != .None {return {}, wr}
	defer close_fd(fd)
	m, ok := fd_meta(fd)
	if !ok {return {}, .IO}
	return Dir_Pin{path = path, device = dev, inode = m.inode}, .None
}

@(private)
read_base :: proc(p: ^Profile) -> (base: Admin_Base, r: Reason) {
	if base.settings, r = read_settings(p); r != .None {return {}, r}
	c := cname(SETTINGS_NAME)
	m, ok, found := named_meta(p.dir, cptr(&c))
	if !ok || !found {return {}, .IO}
	base.device, base.inode = m.device, m.inode
	return base, .None
}

admin_snapshot :: proc(loc: ^Locator) -> (base: Admin_Base, r: Reason) {
	if loc.valid {
		if owner_bypass(loc) {return {}, .Unsafe}
		if root_adopted(locator_root(loc)) {
			if base.settings, r = owner_inspect(loc); r != .None {return {}, r}
			return base, .None
		}
	}
	p: Profile
	if r = open_profile(loc, &p); r != .None {return {}, r}
	defer profile_close(&p)
	if r = lock_profile(&p); r != .None {return {}, r}
	return read_base(&p)
}

// Publish record at revision+1 if the generation is still exactly base and
// every pinned directory is unchanged. One attempt, no refreshed expectation.
admin_publish :: proc(loc: ^Locator, base: ^Admin_Base, record: string, pins: []Dir_Pin) -> (s: Settings, r: Reason) {
	if loc.valid {
		if owner_bypass(loc) {return {}, .Unsafe}
		if root_adopted(locator_root(loc)) {return admin_publish_shared(loc, base, record, pins)}
	}
	p: Profile
	if r = open_profile(loc, &p); r != .None {return {}, r}
	defer profile_close(&p)
	if r = lock_profile(&p); r != .None {return {}, r}
	if owner_bypass(loc) || root_adopted(locator_root(loc)) {return {}, .Stale}
	cur: Admin_Base
	if cur, r = read_base(&p); r != .None {return {}, r}
	if cur != base^ {return {}, .Stale}
	if cur.settings.revision >= ca.REVISION_CAPACITY {return {}, .Exhausted}
	next := cur.settings
	if !set_admin(&next.admin, record) {return {}, .Bad_Value}
	next.revision += 1
	if !pins_unchanged(pins) {return {}, .Unsafe}
	if r = publish(&p, &next, false); r != .None {
		if r == .Uncertain {return next, r}
		return {}, r
	}
	return next, .None
}

// Every pinned directory is still the admitted one.
pins_unchanged :: proc(pins: []Dir_Pin) -> bool {
	for pin in pins {
		again, r := pin_dir(pin.path)
		if r != .None || again.device != pin.device || again.inode != pin.inode {return false}
	}
	return true
}

@(private)
admin_publish_shared :: proc(loc: ^Locator, base: ^Admin_Base, record: string, pins: []Dir_Pin) -> (s: Settings, r: Reason) {
	txn: Owner_Txn
	if o := owner_begin(locator_root(loc), &txn); o != .Admit {return {}, owner_reason(o)}
	defer owner_end(&txn)
	index, found := shared_find(txn.state, locator_name(loc))
	if !found {return {}, .Missing}
	next, ok := shared_project(txn.state, index)
	if !ok {return {}, .Invalid}
	if next != base.settings {return {}, .Stale}
	if txn.state.revision >= SHARED_MAX_REVISION {return {}, .Exhausted}
	if !set_admin(&next.admin, record) {return {}, .Bad_Value}
	if o := shared_store(txn.state, index, &next); o != .Admit {return {}, owner_reason(o)}
	if !pins_unchanged(pins) {return {}, .Unsafe}
	o := owner_commit(&txn)
	if o != .Admit && o != .Uncertain {return {}, owner_reason(o)}
	next.revision = u64(txn.state.revision)
	return next, owner_reason(o)
}
