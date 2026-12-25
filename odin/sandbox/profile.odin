package sandbox

// The Seatbelt profile. The last matching rule wins, so the order of the
// groups is part of the confinement.

import "core:mem"
import "core:slice"

Grants :: struct {
	reads:       []string,
	credentials: []string,
	writes:      []string,
	reserved:    []string,
	egress:      bool,
}

SYSTEM_READS := [7]string {
	"/System/Library",
	"/usr/lib",
	"/usr/share",
	"/usr/bin",
	"/bin",
	"/sbin",
	"/private/var/db/timezone",
}

@(private)
SYSTEM_FILES := [7]string {
	"/dev/null",
	"/private/etc/hosts",
	"/private/etc/protocols",
	"/private/etc/services",
	"/private/etc/ssl/cert.pem",
	// Public library configuration that system curl reads before any request.
	"/private/etc/ssl/openssl.cnf",
	"/private/var/run/resolv.conf",
}

@(private)
HEAD ::
	"(version 1)\n" +
	"(deny default)\n" +
	"(allow process-fork)\n" +
	"(allow process-exec)\n" +
	"(allow signal (target same-sandbox))\n" +
	"(allow sysctl-read)\n" +
	"(allow file-read-metadata)\n"

@(private)
EGRESS ::
	"(allow network-outbound (remote ip))\n" +
	"(allow mach-lookup (global-name \"com.apple.trustd.agent\"))\n" +
	"(allow mach-lookup (global-name \"com.apple.SystemConfiguration.configd\"))\n" +
	"(allow network-outbound (local unix-socket (literal \"/private/var/run/mDNSResponder\")))\n"

// Counts on the first pass (buf == nil) and copies on the second, so the
// profile is one exact allocation.
@(private)
Sink :: struct {
	buf: []u8,
	n:   int,
}

@(private)
put :: proc(s: ^Sink, text: string) {
	if s.buf != nil {copy(s.buf[s.n:], text)}
	s.n += len(text)
}

// The path as a quoted literal with `\` and `"` escaped.
@(private)
put_literal :: proc(s: ^Sink, path: string) {
	put(s, "\"")
	from := 0
	for i in 0 ..< len(path) {
		if path[i] != '\\' && path[i] != '"' {continue}
		put(s, path[from:i])
		put(s, "\\")
		from = i
	}
	put(s, path[from:])
	put(s, "\"")
}

@(private)
rule :: proc(s: ^Sink, open: string, path: string, close: string) {
	put(s, open)
	put_literal(s, path)
	put(s, close)
}

// Sorted bytewise without repeats, in place.
@(private)
sorted_unique :: proc(list: []string) -> []string {
	slice.sort(list)
	n := 0
	for item in list {
		if n > 0 && list[n - 1] == item {continue}
		list[n] = item
		n += 1
	}
	return list[:n]
}

@(private)
Sets :: struct {
	ancestors, reads, credentials, writes, reserved: []string,
	egress:                                          bool,
}

@(private)
emit :: proc(s: ^Sink, sets: Sets) {
	put(s, HEAD)
	for path in sets.ancestors {rule(s, "(allow file-read-data (literal ", path, "))\n")}
	for path in sets.reads {rule(s, "(allow file-read* (subpath ", path, "))\n")}
	for path in sets.writes {
		rule(s, "(allow file-read* (subpath ", path, "))\n")
		rule(s, "(allow file-write* (subpath ", path, "))\n")
		// Writable content is never executable.
		when MUTANT != "exec_writable" {
			rule(s, "(deny process-exec (subpath ", path, "))\n")
		}
	}
	for path in SYSTEM_FILES {rule(s, "(allow file-read* (literal ", path, "))\n")}
	rule(s, "(allow file-write-data (literal ", "/dev/null", "))\n")
	for path in sets.credentials {rule(s, "(deny file-write* (subpath ", path, "))\n")}
	egress := sets.egress
	when MUTANT == "network_open" {
		egress = true
	}
	if egress {put(s, EGRESS)}
	for path in sets.reserved {
		rule(s, "(deny file* (subpath ", path, "))\n")
		rule(s, "(deny network-outbound (local unix-socket (subpath ", path, ")))\n")
	}
}

@(private)
literal_ok :: proc "contextless" (path: string) -> bool {
	if len(path) == 0 || path[0] != '/' {return false}
	for i in 0 ..< len(path) {
		if path[i] < 32 || path[i] == 127 {return false}
	}
	return true
}

// The profile text is owned by the caller and allocated with allocator. The
// paths in g are only read.
render :: proc(g: Grants, allocator: mem.Allocator) -> (profile: string, reason: Reason) {
	groups := [4][]string{g.reads, g.credentials, g.writes, g.reserved}
	for group in groups {
		for path in group {
			if !literal_ok(path) {return "", .Bad_Path}
		}
	}

	// One ancestor per '/' of every path whose parents must be listable.
	levels := 0
	listed := [4][]string{g.reads, g.credentials, g.writes, SYSTEM_READS[:]}
	for group in listed {
		for path in group {
			for i in 0 ..< len(path) {
				if path[i] == '/' {levels += 1}
			}
		}
	}
	read_count := len(g.reads) + len(g.credentials) + len(SYSTEM_READS)
	total := levels + read_count + len(g.writes) + len(g.credentials) + len(g.reserved)

	// lifetime: the pool borrows the caller's path strings and ends here.
	pool, err := make([]string, total, allocator)
	if err != nil {return "", .Out_Of_Memory}
	defer delete(pool, allocator)

	at := 0
	for group in listed {
		for path in group {
			for i := len(path) - 1; i >= 0; i -= 1 {
				if path[i] != '/' {continue}
				pool[at] = i == 0 ? "/" : path[:i]
				at += 1
			}
		}
	}
	sets: Sets
	sets.egress = g.egress
	sets.ancestors = sorted_unique(pool[:at])

	from := levels
	at = from
	for group in ([3][]string{g.reads, g.credentials, SYSTEM_READS[:]}) {
		at += copy(pool[at:], group)
	}
	sets.reads = sorted_unique(pool[from:at])

	from += read_count
	at = from + copy(pool[from:], g.writes)
	sets.writes = sorted_unique(pool[from:at])

	from += len(g.writes)
	at = from + copy(pool[from:], g.credentials)
	sets.credentials = sorted_unique(pool[from:at])

	from += len(g.credentials)
	at = from + copy(pool[from:], g.reserved)
	sets.reserved = sorted_unique(pool[from:at])

	count: Sink
	emit(&count, sets)
	text, text_err := make([]u8, count.n, allocator)
	if text_err != nil {return "", .Out_Of_Memory}
	out := Sink{buf = text}
	emit(&out, sets)
	return string(text), .None
}
