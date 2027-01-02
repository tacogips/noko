#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:sys/posix"
import "core:unicode/utf8"
import dd "../../../odin/desktopdelivery"

@(private = "file")
MEASURE_SCAN_ATTEMPTS :: 8
@(private = "file")
MEASURE_SCAN_ROUTE_LIMIT :: 250000

// The caller retains fd and its offset. The empty output is published only
// after the complete census, both directory stat checks and checked close.
// The caller compares the census with its independently expected names.
@(private)
measure_fixture_scan :: proc(fd: posix.FD, out: ^FNames, status: ^FStatus) -> dd.Error {
	if status == nil {
		return .Invalid
	}
	if out != nil && measure_scan_overlap(out, status) {
		return .Invalid
	}
	if err := measure_scan_pending(status); err != .None {
		return err
	}
	if fd < 0 || out == nil || out^ != {} {
		return measure_scan_stop(status, {.Inputs, -1, .Invalid, .NONE})
	}

	listing: FNames
	if err := measure_scan_run(fd, &listing, "", 0, .Listing, status); err != .None {
		return err
	}
	out^ = listing
	return .None
}

// Prove a component's exact raw spelling and no-follow inode. The caller
// separately checks the component's type, device, held stat and path.
@(private)
measure_fixture_spelling :: proc(fd: posix.FD, name: string, inode: u64, status: ^FStatus) -> dd.Error {
	if status == nil {
		return .Invalid
	}
	if err := measure_scan_pending(status); err != .None {
		return err
	}
	if fd < 0 || inode == 0 || !measure_scan_leaf(name) ||
	   name == "." || name == ".." || !utf8.valid_string(name) {
		return measure_scan_stop(status, {.Inputs, -1, .Invalid, .NONE})
	}
	for r in name {
		if r < 0x20 || (r >= 0x7f && r <= 0x9f) {
			return measure_scan_stop(status, {.Inputs, -1, .Invalid, .NONE})
		}
	}
	return measure_scan_run(fd, nil, name, inode, .Route, status)
}

@(private = "file")
measure_scan_overlap :: proc(out: ^FNames, status: ^FStatus) -> bool {
	a, b := uintptr(out), uintptr(status)
	if a <= b {
		return b - a < size_of(FNames)
	}
	return a - b < size_of(FStatus)
}

@(private = "file")
measure_scan_pending :: proc(status: ^FStatus) -> dd.Error {
	if status.first.error != .None {
		return status.first.error
	}
	if status.recheck.error != .None {
		return status.recheck.error
	}
	return status.cleanup.error
}

@(private = "file")
measure_scan_stop :: proc(status: ^FStatus, issue: FIssue) -> dd.Error {
	if issue.error != .None && status.first.error == .None {
		status.first = issue
	}
	return issue.error
}

@(private = "file")
measure_scan_run :: proc(fd: posix.FD, listing: ^FNames, name: string, inode: u64, site: FSite,
                        status: ^FStatus) -> dd.Error {
	before, stat_error := retained_stat(fd)
	if stat_error != .None {
		return measure_scan_stop(status, {site, -1, stat_error, posix.errno()})
	}
	if !posix.S_ISDIR(before.mode) || before.ino == 0 {
		return measure_scan_stop(status, {site, -1, .Identity, .NONE})
	}

	scan: posix.FD = -1
	why: posix.Errno
	for _ in 0 ..< MEASURE_SCAN_ATTEMPTS {
		scan = posix.openat(fd, ".", {.DIRECTORY, .NOFOLLOW, .NONBLOCK, .CLOEXEC})
		if scan >= 0 {
			break
		}
		why = posix.errno()
		if why != .EINTR {
			break
		}
	}
	if scan < 0 {
		err := dd.Error.Identity if why == .ENOENT || why == .ENOTDIR || why == .ELOOP else dd.Error.IO
		return measure_scan_stop(status, {site, -1, err, why})
	}

	issue := measure_scan_stable(scan, before, site)
	stream: posix.DIR
	if issue.error == .None {
		for _ in 0 ..< MEASURE_SCAN_ATTEMPTS {
			stream = posix.fdopendir(scan)
			if stream != nil {
				break
			}
			why = posix.errno()
			if why != .EINTR {
				break
			}
		}
		if stream == nil {
			issue = {site, -1, .Allocation if why == .ENOMEM else .IO, why}
		}
	}

	closed: posix.result
	if stream != nil {
		// fdopendir owns scan. Only closedir may release it from here.
		issue = measure_scan_entries(scan, stream, listing, name, inode, site)
		if issue.error == .None {
			issue = measure_scan_stable(scan, before, site)
		}
		closed = posix.closedir(stream)
	} else {
		closed = posix.close(scan)
	}
	if closed != .OK {
		status.cleanup = {.Close, -1, .IO, posix.errno()}
	}
	if issue.error != .None {
		return measure_scan_stop(status, issue)
	}
	if closed != .OK {
		return status.cleanup.error
	}
	return measure_scan_stop(status, measure_scan_stable(fd, before, site))
}

@(private = "file")
measure_scan_stable :: proc(fd: posix.FD, before: Retained_Stamp, site: FSite) -> FIssue {
	now, err := retained_stat(fd)
	if err != .None {
		return {site, -1, err, posix.errno()}
	}
	if now != before {
		return {site, -1, .Identity, .NONE}
	}
	return {}
}

@(private = "file")
measure_scan_entries :: proc(fd: posix.FD, stream: posix.DIR, listing: ^FNames, target: string, inode: u64,
                            site: FSite) -> FIssue {
	limit := MEASURE_SCAN_ROUTE_LIMIT
	if listing != nil {
		limit = len(listing.names)
	}
	dots: [2]bool
	count := 0
	matched := false
	target_stat: Retained_Stamp
	target_index := -1
	// Each progress point can use at most eight readdir attempts. A full
	// scan observes at most limit children, two dots, and a final EOF.
	for _ in 0 ..< limit + 3 {
		entry, why := measure_scan_readdir(stream)
		if entry == nil {
			if why != .NONE {
				return {site, -1, .IO, why}
			}
			if listing != nil {
				return {}
			}
			if !matched {
				return {site, -1, .Membership, .NONE}
			}
			// Use the requested bytes for the last no-follow lookup.
			leaf: [256]u8
			copy(leaf[:], target)
			now, err := retained_stat(fd, cstring(raw_data(leaf[:])))
			if err != .None {
				return {site, target_index, err, posix.errno()}
			}
			if now != target_stat {
				return {site, target_index, .Identity, .NONE}
			}
			return {}
		}

		name, err := measure_scan_decode_entry(entry, &dots)
		if err != .None {
			return {site, -1, err, .NONE}
		}
		if name == "" { // A single valid dot or dot-dot record.
			continue
		}
		if count == limit {
			return {site, count, .Membership if listing != nil else .Bounds, .NONE}
		}

		// Index is the zero-based non-dot stream ordinal.
		if listing != nil {
			if put_error := measure_scan_insert(listing, name); put_error != .None {
				return {site, count, put_error, .NONE}
			}
		} else if name == target && matched {
			return {site, count, .Membership, .NONE}
		}
		// An anchor scan observes unrelated names for framing and the bound.
		// Only its exact target participates in the named identity proof.
		if listing != nil || name == target {
			named, stat_error := retained_stat(fd, cstring(raw_data(entry.d_name[:])))
			if stat_error != .None {
				return {site, count, stat_error, posix.errno()}
			}
			if named.ino != entry.d_ino {
				return {site, count, .Identity, .NONE}
			}
			if listing == nil {
				if u64(named.ino) != inode {
					return {site, count, .Identity, .NONE}
				}
				matched, target_stat, target_index = true, named, count
			}
		}
		count += 1
	}
	return {site, -1, .Membership, .NONE}
}

@(private = "file")
measure_scan_readdir :: proc(stream: posix.DIR) -> (^posix.dirent, posix.Errno) {
	for _ in 0 ..< MEASURE_SCAN_ATTEMPTS {
		posix.set_errno(.NONE)
		item := posix.readdir(stream)
		why := posix.errno()
		if item != nil || why != .EINTR {
			return item, why
		}
	}
	return nil, .EINTR
}

@(private = "file")
measure_scan_leaf :: proc(name: string) -> bool {
	if len(name) < 1 || len(name) > 255 || raw_data(name) == nil {
		return false
	}
	for i in 0 ..< len(name) {
		if name[i] == 0 || name[i] == '/' {
			return false
		}
	}
	return true
}

// lifetime: the raw name borrows the record until the next readdir. An
// empty result with no error denotes a dot entry. Kept pure for controls.
@(private)
measure_scan_decode_entry :: proc(entry: ^posix.dirent, dots: ^[2]bool) -> (string, dd.Error) {
	if entry == nil || dots == nil {
		return "", .Invalid
	}
	n := int(entry.d_namelen)
	record_bytes := int(entry.d_reclen)
	// Darwin pads each name and terminator to a four-byte record boundary.
	if n < 1 || n > 255 || record_bytes > size_of(posix.dirent) || record_bytes % 4 != 0 ||
	   record_bytes <= int(offset_of(posix.dirent, d_name)) + n || entry.d_name[n] != 0 {
		return "", .Membership
	}
	name := string(entry.d_name[:n])
	if !measure_scan_leaf(name) {
		return "", .Membership
	}
	if entry.d_ino == 0 {
		return "", .Identity
	}
	if name == "." || name == ".." {
		i := n - 1
		if dots[i] {
			return "", .Membership
		}
		dots[i] = true
		return "", .None
	}
	return name, .None
}

// The caller supplies a validated raw leaf. Check capacity and duplicates
// before moving storage. String byte indexing compares unsigned bytes.
@(private)
measure_scan_insert :: proc(listing: ^FNames, name: string) -> dd.Error {
	if listing.count == len(listing.names) {
		return .Membership
	}
	at := listing.count
	for i in 0 ..< listing.count {
		existing := string(listing.names[i][:listing.lengths[i]])
		if existing == name {
			return .Membership
		}
		if name < existing {
			at = i
			break
		}
	}
	for i := listing.count; i > at; i -= 1 {
		listing.names[i], listing.lengths[i] = listing.names[i-1], listing.lengths[i-1]
	}
	listing.names[at] = {}
	copy(listing.names[at][:], name)
	listing.lengths[at] = len(name)
	listing.count += 1
	return .None
}
