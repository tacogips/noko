#+test
package runstore

import "core:testing"
import rs "../runstate"

@(test)
metadata_rejects_unsafe_entries :: proc(t: ^testing.T) {
	lock := Metadata{device = 1, inode = 2, links = 1, uid = 42, mode = 0o100600}
	testing.expect(t, private_metadata(lock, .Lock, 1, 42, true))
	testing.expect(t, !private_metadata(lock, .Lock, 1, 42, false))
	testing.expect(t, !private_metadata(lock, .Lock, 2, 42, true))
	testing.expect(t, !private_metadata(lock, .Lock, 1, 43, true))
	bad := lock; bad.mode = 0o120600
	testing.expect(t, !private_metadata(bad, .Lock, 1, 42, true))
	bad = lock; bad.mode = 0o100640
	testing.expect(t, !private_metadata(bad, .Lock, 1, 42, true))
	bad = lock; bad.links = 2
	testing.expect(t, !private_metadata(bad, .Lock, 1, 42, true))
	bad = lock; bad.size = 1
	testing.expect(t, !private_metadata(bad, .Lock, 1, 42, true))
	bad = lock; bad.inode = 0
	testing.expect(t, !private_metadata(bad, .Lock, 1, 42, true))
	image := lock; image.size = MAX_IMAGE_BYTES
	testing.expect(t, private_metadata(image, .Image, 1, 42, true))
	image.size += 1
	testing.expect(t, !private_metadata(image, .Image, 1, 42, true))
	watch_max, sized := watch_image_size(rs.MAX_REVISION)
	image.size = watch_max
	testing.expect(t, sized && private_metadata(image, .Watch_Image, 1, 42, true))
	testing.expect(t, !private_metadata(image, .Image, 1, 42, true))
	image.size += 1
	testing.expect(t, !private_metadata(image, .Watch_Image, 1, 42, true))
	dir := lock; dir.mode = 0o040700; dir.links = 2
	testing.expect(t, private_metadata(dir, .Directory, 1, 42, true))
	testing.expect(t, same_inode(lock, lock))
	bad = lock; bad.inode += 1
	testing.expect(t, !same_inode(lock, bad))
	bad = lock; bad.device += 1
	testing.expect(t, !same_inode(lock, bad))
}

// Identity alone does not establish privacy of either snapshot.
@(test)
metadata_identity_and_privacy_are_independent :: proc(t: ^testing.T) {
	base := Metadata{device = 7, inode = 9, links = 1, uid = 42, mode = 0o100600}
	changed := base
	changed.mode = 0o120777
	changed.uid = 99
	changed.links = 2
	changed.size = MAX_IMAGE_BYTES + 1
	testing.expect(t, same_inode(base, changed))
	testing.expect(t, !private_metadata(changed, .Image, 7, 42, true))
	zero := base
	zero.inode = 0
	testing.expect(t, !same_inode(zero, zero))
	testing.expect(t, !same_inode(base, zero))
	testing.expect(t, !same_inode(zero, base))
	kinds := [3]Entry_Kind{.Directory, .Lock, .Image}
	for kind in kinds {
		candidate := base
		if kind == .Directory {candidate.mode = 0o040700}
		testing.expect(t, private_metadata(candidate, kind, 7, 42, true))
		testing.expect(t, !private_metadata(candidate, kind, 7, 42, false))
		candidate.mode |= 0o4000
		testing.expect(t, !private_metadata(candidate, kind, 7, 42, true))
	}
	image := base
	image.links = 0
	testing.expect(t, !private_metadata(image, .Image, 7, 42, true))
	testing.expect(t, !private_metadata(image, .Lock, 7, 42, true))
}
