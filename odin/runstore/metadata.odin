package runstore

import rs "../runstate"

// A snapshot obtained from a no-follow stat or a pinned descriptor. The host
// must separately verify the ACL and exact on-disk name before using an inode.
@(private)
Metadata :: struct {
	device, inode, links, size: u64,
	uid, mode: u32,
}

@(private)
Entry_Kind :: enum {Directory, Lock, Image, Family_Image, Watch_Image}

// This decision cannot by itself authorize access: in particular an unknown
// ACL must never be represented as a verified absence of extended grants.
@(private)
private_metadata :: proc "contextless" (m: Metadata, kind: Entry_Kind, device: u64, uid: u32, acl_private: bool) -> bool {
	if !acl_private || m.device != device || m.uid != uid || m.inode == 0 {return false}
	switch kind {
	case .Directory:
		return m.mode == 0o040700
	case .Lock:
		return m.mode == 0o100600 && m.links == 1 && m.size == 0
	case .Image:
		return m.mode == 0o100600 && m.links == 1 && m.size <= MAX_IMAGE_BYTES
	case .Watch_Image:
		max_bytes, _ := watch_image_size(rs.MAX_REVISION)
		return m.mode == 0o100600 && m.links == 1 && m.size <= max_bytes
	case .Family_Image:
		return m.mode == 0o100600 && m.links == 1 && m.size <= FAMILY_MAX_IMAGE_BYTES
	}
	return false
}

// Compare the name's no-follow snapshot with the opened file and repeat this
// after locking or before publication. Metadata privacy is checked separately.
@(private)
same_inode :: proc "contextless" (named, opened: Metadata) -> bool {
	return named.inode != 0 && named.device == opened.device && named.inode == opened.inode
}
