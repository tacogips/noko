// The literal grammar of a GitHub package address. Nothing is normalized or
// decoded, so an address outside the grammar never causes a request.
package pkgregistry

import "core:strings"
import view "../pkgview"

// branch and path are both set or both empty. All fields borrow the address.
Github_Source :: struct {
	owner, repository, branch, path: string,
}

@(private)
GITHUB_PREFIX :: "https://github.com/"
@(private)
GITHUB_PART_LIMIT :: 120

@(private)
github_part :: proc(part: string) -> bool {
	if len(part) == 0 || len(part) > GITHUB_PART_LIMIT || part == "." || part == ".." {return false}
	for i in 0 ..< len(part) {
		switch part[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '_', '-':
		case: return false
		}
	}
	return true
}

// "https://github.com/OWNER/REPO" or ".../OWNER/REPO/tree/REF/PATH".
parse_github :: proc(url: string) -> (s: Github_Source, ok: bool) {
	if !strings.has_prefix(url, GITHUB_PREFIX) {return}
	rest := url[len(GITHUB_PREFIX):]
	found: Github_Source
	count, start := 0, 0
	for i in 0 ..= len(rest) {
		if i < len(rest) && rest[i] != '/' {continue}
		part := rest[start:i]
		if !github_part(part) {return}
		switch count {
		case 0: found.owner = part
		case 1: found.repository = part
		case 2:
			if part != "tree" {return}
		case 3: found.branch = part
		case:
			if strings.equal_fold(part, ".git") {return}
			if count == 4 {found.path = rest[start:]}
		}
		count += 1
		start = i + 1
	}
	if count != 2 && count < 5 {return}
	found.repository = strings.trim_suffix(found.repository, ".git")
	if !github_part(found.repository) || len(found.path) > view.MAX_PATH_BYTES {return}
	return found, true
}

// The canonical address. "" when allocation fails.
github_reference :: proc(s: Github_Source, allocator := context.allocator) -> string {
	parts := [9]string{GITHUB_PREFIX, s.owner, "/", s.repository, ".git", "/tree/", s.branch, "/", s.path}
	used := len(parts) if s.branch != "" else 5
	text, err := strings.concatenate(parts[:used], allocator)
	return text if err == nil else ""
}

// A full lower-case commit ID, SHA-1 or SHA-256.
valid_revision :: proc "contextless" (s: string) -> bool {
	if len(s) != 40 && len(s) != 64 {return false}
	for i in 0 ..< len(s) {
		switch s[i] {
		case '0' ..= '9', 'a' ..= 'f':
		case: return false
		}
	}
	return true
}
