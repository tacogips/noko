#+build darwin
package cli

// Trusted local evidence for `review-run --store`. The scope is the granted
// workdir. The tree digest covers its sorted relative paths, modes, sizes and
// content hashes, the verified contract pins and the bound plan and contract.
// The proof digest attests the exact contract commands run on that tree, each
// with its argv, exit code and output digest. Nothing here reads a flag, an
// environment variable or any file that could select other evidence. The
// verifier runs directly with no shell, a fixed environment, the workdir as its
// current directory, discarded stderr and bounded time and output. A change to
// the tree while it is read, an unsupported link or any bound violation fails
// closed. Trust assumes a local driver and cooperating writers.

import "core:crypto/sha2"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import fr "../../flowrun"
import rp "../../reviewpersist"
import process "../../../vendor/miko/process"

TRUSTED_MAX_ENTRIES :: 16384
TRUSTED_MAX_DEPTH :: 24
TRUSTED_MAX_FILE_BYTES :: 32 << 20
TRUSTED_MAX_TREE_BYTES :: 256 << 20
TRUSTED_COMMAND_MS :: 120_000
TRUSTED_OUTPUT_BYTES :: 16 << 20
TRUSTED_CHUNK :: 65536
TRUSTED_SKIP_ROOT :: ".git"
TRUSTED_TREE_TAG :: "noko-review-tree-1"
TRUSTED_PROOF_TAG :: "noko-review-proof-1"
TRUSTED_PATH_ENV :: "PATH=/usr/bin:/bin"

// Borrowed by the hooks for the whole run. Strings, the contract and the
// cancellation context outlive every hook call.
@(private)
Trusted_State :: struct {
	work, home, store: string,
	contract:          ^rp.Contract,
	bind:              [32]u8,
	cancelled:         proc(ctx: rawptr) -> bool,
	cancel_ctx:        rawptr,
	a:                 mem.Allocator,
}

@(private)
Tree_Record :: struct {
	path: string,
	kind: u8,
	mode: u32,
	size: u64,
	hash: [32]u8,
}

@(private)
Tree_Scan :: struct {
	records: [dynamic]Tree_Record,
	total:   u64,
	a:       mem.Allocator,
}

@(private)
trusted_put_u32 :: proc(c: ^sha2.Context_256, n: int) {
	b := [4]u8{u8(n), u8(n >> 8), u8(n >> 16), u8(n >> 24)}
	sha2.update(c, b[:])
}

@(private)
trusted_put_u64 :: proc(c: ^sha2.Context_256, n: u64) {
	b: [8]u8
	for i in 0 ..< 8 {b[i] = u8(n >> uint(8 * i))}
	sha2.update(c, b[:])
}

@(private)
trusted_put_bytes :: proc(c: ^sha2.Context_256, data: []u8) {
	trusted_put_u32(c, len(data))
	sha2.update(c, data)
}

@(private)
trusted_scan_free :: proc(scan: ^Tree_Scan) {
	for r in scan.records {delete(r.path, scan.a)}
	delete(scan.records)
	scan^ = {}
}

// Hash one regular file. The identity must match the entry that was listed and
// stay the same through the read.
@(private)
trusted_hash_file :: proc(scan: ^Tree_Scan, path: cstring, listed: ^posix.stat_t) -> (rec: Tree_Record, ok: bool) {
	fd := posix.open(path, {.CLOEXEC, .NOFOLLOW})
	if fd < 0 {return}
	defer posix.close(fd)
	before: posix.stat_t
	if posix.fstat(fd, &before) != .OK || !posix.S_ISREG(before.st_mode) || before.st_dev != listed.st_dev ||
	   before.st_ino != listed.st_ino || before.st_size < 0 || before.st_size > TRUSTED_MAX_FILE_BYTES {return}
	size := u64(before.st_size)
	if scan.total + size > TRUSTED_MAX_TREE_BYTES {return}
	buf: [TRUSTED_CHUNK]u8
	sum: sha2.Context_256
	sha2.init_256(&sum)
	got: u64
	for {
		n := int(posix.read(fd, raw_data(buf[:]), uint(len(buf))))
		if n < 0 {return}
		if n == 0 {break}
		got += u64(n)
		if got > size {return}
		sha2.update(&sum, buf[:n])
	}
	after: posix.stat_t
	if got != size || posix.fstat(fd, &after) != .OK || after.st_size != before.st_size ||
	   after.st_mtim != before.st_mtim || after.st_ctim != before.st_ctim {return}
	scan.total += size
	rec = Tree_Record{kind = 'f', mode = u32(transmute(u16)before.st_mode) & 0o7777, size = size}
	sha2.final(&sum, rec.hash[:])
	return rec, true
}

// Walk one directory. Only directories and regular files are admitted.
@(private)
trusted_scan_dir :: proc(scan: ^Tree_Scan, abs, rel: string, depth: int) -> bool {
	if depth > TRUSTED_MAX_DEPTH {return false}
	cdir, derr := strings.clone_to_cstring(abs, scan.a)
	if derr != nil {return false}
	defer delete(cdir, scan.a)
	handle := posix.opendir(cdir)
	if handle == nil {return false}
	names := make([dynamic]string, 0, 16, scan.a)
	defer {
		for n in names {delete(n, scan.a)}
		delete(names)
	}
	for {
		entry := posix.readdir(handle)
		if entry == nil {break}
		name := string(cstring(rawptr(&entry.d_name[0])))
		if name == "." || name == ".." || (rel == "" && name == TRUSTED_SKIP_ROOT) {continue}
		if len(names) >= TRUSTED_MAX_ENTRIES {
			posix.closedir(handle)
			return false
		}
		copy_name, cerr := strings.clone(name, scan.a)
		if cerr != nil {
			posix.closedir(handle)
			return false
		}
		append(&names, copy_name)
	}
	posix.closedir(handle)
	for name in names {
		if len(scan.records) >= TRUSTED_MAX_ENTRIES {return false}
		child_abs := strings.concatenate({abs, "/", name}, scan.a)
		defer delete(child_abs, scan.a)
		child_rel := name
		made_rel := false
		if rel != "" {
			child_rel = strings.concatenate({rel, "/", name}, scan.a)
			made_rel = true
		}
		defer if made_rel {delete(child_rel, scan.a)}
		cchild, cerr := strings.clone_to_cstring(child_abs, scan.a)
		if cerr != nil {return false}
		defer delete(cchild, scan.a)
		info: posix.stat_t
		if posix.lstat(cchild, &info) != .OK {return false}
		rec: Tree_Record
		if posix.S_ISDIR(info.st_mode) {
			rec = Tree_Record{kind = 'd', mode = u32(transmute(u16)info.st_mode) & 0o7777}
		} else if posix.S_ISREG(info.st_mode) {
			hashed, hok := trusted_hash_file(scan, cchild, &info)
			if !hok {return false}
			rec = hashed
		} else {
			return false
		}
		path, perr := strings.clone(child_rel, scan.a)
		if perr != nil {return false}
		rec.path = path
		append(&scan.records, rec)
		if rec.kind == 'd' && !trusted_scan_dir(scan, child_abs, child_rel, depth + 1) {return false}
	}
	return true
}

@(private)
trusted_scan :: proc(s: ^Trusted_State) -> (scan: Tree_Scan, ok: bool) {
	if s == nil || s.contract == nil || len(s.work) == 0 {return}
	scan = Tree_Scan{records = make([dynamic]Tree_Record, 0, 64, s.a), a = s.a}
	if !trusted_scan_dir(&scan, s.work, "", 0) {
		trusted_scan_free(&scan)
		return {}, false
	}
	slice.sort_by(scan.records[:], proc(a, b: Tree_Record) -> bool {return a.path < b.path})
	return scan, true
}

// Every pin names a regular file of the scan with the pinned content hash.
@(private)
trusted_pins_match :: proc(s: ^Trusted_State, scan: ^Tree_Scan) -> bool {
	for pin in s.contract.pins {
		found := false
		for rec in scan.records {
			if rec.path == pin.path {
				found = rec.kind == 'f' && rp.pin_matches(pin, rec.hash)
				break
			}
		}
		if !found {return false}
	}
	return true
}

@(private)
trusted_inside :: proc(work, other: string) -> bool {
	if !strings.has_prefix(other, work) {return false}
	return len(other) == len(work) || work == "/" || other[len(work)] == '/'
}

// Admission before any store effect. Empty means admitted. The answer is a
// fixed cause code and never carries a path or hash.
@(private)
trusted_admit :: proc(s: ^Trusted_State) -> string {
	if trusted_inside(s.work, s.store) || trusted_inside(s.work, s.home) {return "scope-overlap"}
	scan, ok := trusted_scan(s)
	if !ok {return "tree-unreadable"}
	defer trusted_scan_free(&scan)
	if !trusted_pins_match(s, &scan) {return "pin-mismatch"}
	return ""
}

@(private)
trusted_tree :: proc(s: ^Trusted_State) -> (digest: [32]u8, ok: bool) {
	scan, scanned := trusted_scan(s)
	if !scanned {return}
	defer trusted_scan_free(&scan)
	if !trusted_pins_match(s, &scan) {return}
	sum: sha2.Context_256
	sha2.init_256(&sum)
	tag := TRUSTED_TREE_TAG
	trusted_put_bytes(&sum, transmute([]u8)tag)
	bind, contract := s.bind, s.contract.digest
	sha2.update(&sum, bind[:])
	sha2.update(&sum, contract[:])
	trusted_put_u32(&sum, len(scan.records))
	for rec in scan.records {
		path, hash := rec.path, rec.hash
		trusted_put_bytes(&sum, transmute([]u8)path)
		kind := [1]u8{rec.kind}
		sha2.update(&sum, kind[:])
		trusted_put_u32(&sum, int(rec.mode))
		trusted_put_u64(&sum, rec.size)
		sha2.update(&sum, hash[:])
	}
	trusted_put_u32(&sum, len(s.contract.pins))
	for pin in s.contract.pins {
		path, hash := pin.path, pin.hash
		trusted_put_bytes(&sum, transmute([]u8)path)
		sha2.update(&sum, hash[:])
	}
	sha2.final(&sum, digest[:])
	return digest, true
}

// ---- Verifier runner --------------------------------------------------------

@(private)
trusted_cancel_check :: proc(p: rawptr) -> bool {
	s := (^Trusted_State)(p)
	return s.cancelled != nil && s.cancelled(s.cancel_ctx)
}

@(private)
trusted_command_ok :: proc(argv: [][]u8) -> bool {
	if len(argv) == 0 || len(argv[0]) == 0 || argv[0][0] != '/' {return false}
	for tok in argv {
		for b in tok {
			if b == 0 {return false}
		}
	}
	return true
}

// Run one argv. True only for a clean zero exit that was reaped with bounded
// output. The output digest is the SHA-256 of stdout and the length is kept.
@(private)
trusted_run :: proc(s: ^Trusted_State, argv: [][]u8) -> (out_len: u64, out_hash: [32]u8, ok: bool) {
	if !trusted_command_ok(argv) || trusted_cancel_check(s) {return}
	a := s.a
	cargv := make([]cstring, len(argv) + 1, a)
	defer {
		for c in cargv {
			if c != nil {delete(c, a)}
		}
		delete(cargv, a)
	}
	for tok, i in argv {
		made, err := strings.clone_to_cstring(string(tok), a)
		if err != nil {return}
		cargv[i] = made
	}
	home_text := strings.concatenate({"HOME=", s.home}, a)
	defer delete(home_text, a)
	chome, herr := strings.clone_to_cstring(home_text, a)
	if herr != nil {return}
	defer delete(chome, a)
	cwd, werr := strings.clone_to_cstring(s.work, a)
	if werr != nil {return}
	defer delete(cwd, a)
	if posix.access(cargv[0], {.X_OK}) != .OK {return}
	envp := [3]cstring{chome, TRUSTED_PATH_ENV, nil}
	spec := process.Launch_Spec{exe = cargv[0], argv = raw_data(cargv), envp = raw_data(envp[:]), cwd = cwd}
	child: process.Child
	launched := process.launch(&child, spec, trusted_cancel_check, s)
	if launched.stage != .None {return}
	process.close_stdin(&child)

	sum: sha2.Context_256
	sha2.init_256(&sum)
	chunk: [TRUSTED_CHUNK]u8
	start := fr.native_now_ms()
	known := process.Exit_State.Running
	eof, failed := false, false
	for {
		if trusted_cancel_check(s) || fr.native_now_ms() - start >= TRUSTED_COMMAND_MS {
			failed = true
			break
		}
		info := process.inspect_exit(&child)
		known = info.state
		if known == .Lost {
			failed = true
			break
		}
		if eof && known == .Exited {break}
		progress := false
		if !eof {
			moved, status, _ := process.read_some(&child, chunk[:])
			if status == .Failed || status == .Broken_Pipe {
				failed = true
				break
			}
			if status == .Progress {
				out_len += u64(moved)
				if out_len > TRUSTED_OUTPUT_BYTES {
					failed = true
					break
				}
				sha2.update(&sum, chunk[:moved])
				progress = true
			}
			if status == .Eof {
				eof = true
				progress = true
				process.close_stdout(&child)
			}
		}
		if !progress && process.wait_ready(&child, false, !eof, 20).failed {
			failed = true
			break
		}
	}
	cleaned := process.shutdown(&child, known, process.Policy{grace_ms = 100, reap_ms = 1000}, {})
	mem.zero_explicit(&chunk, size_of(chunk))
	if failed || !cleaned.reaped || !cleaned.clean || cleaned.overrun || cleaned.lost || cleaned.reap_failed {return}
	sha2.final(&sum, out_hash[:])
	return out_len, out_hash, true
}

// The proof binds the tree, the contract and every command in file order. An
// argv, a zero exit and an output digest are recorded for each. Any failure
// leaves no proof.
@(private)
trusted_proof :: proc(s: ^Trusted_State, tree: [32]u8) -> (digest: [32]u8, ok: bool) {
	if s == nil || s.contract == nil {return}
	sum: sha2.Context_256
	sha2.init_256(&sum)
	tag := TRUSTED_PROOF_TAG
	trusted_put_bytes(&sum, transmute([]u8)tag)
	t, contract := tree, s.contract.digest
	sha2.update(&sum, t[:])
	sha2.update(&sum, contract[:])
	trusted_put_u32(&sum, len(s.contract.commands))
	for argv, i in s.contract.commands {
		out_len, out_hash, ran := trusted_run(s, argv)
		if !ran {return}
		trusted_put_u32(&sum, i)
		trusted_put_u32(&sum, len(argv))
		for tok in argv {trusted_put_bytes(&sum, tok)}
		trusted_put_u32(&sum, 0)
		trusted_put_u64(&sum, out_len)
		hash := out_hash
		sha2.update(&sum, hash[:])
	}
	sha2.final(&sum, digest[:])
	return digest, true
}

// ---- Findings ---------------------------------------------------------------

@(private)
trusted_word :: proc(rest: ^string) -> (word: string, ok: bool) {
	text := rest^
	at := strings.index_byte(text, ' ')
	if at <= 0 {return}
	word = text[:at]
	rest^ = text[at + 1:]
	return word, true
}

// A rejecting reply lists one finding per line as
//   finding RULE LOCATION SEVERITY DEFECT
// with single spaces. SEVERITY is low, medium, high or critical. Other lines are
// prose and are ignored. A line that starts with the keyword must be exact.
// Strings borrow the reply, which the caller keeps through canonicalization.
@(private)
trusted_findings :: proc(reply: []u8, dst: []rp.Finding) -> (n: int, ok: bool) {
	rest := string(reply)
	for line in strings.split_iterator(&rest, "\n") {
		if !strings.has_prefix(line, "finding ") {continue}
		if n == len(dst) {return 0, false}
		fields := line[len("finding "):]
		rule, rok := trusted_word(&fields)
		location, lok := trusted_word(&fields)
		level, sok := trusted_word(&fields)
		if !rok || !lok || !sok || len(fields) == 0 {return 0, false}
		severity := rp.Severity.Invalid
		switch level {
		case "low": severity = .Low
		case "medium": severity = .Medium
		case "high": severity = .High
		case "critical": severity = .Critical
		case: return 0, false
		}
		dst[n] = rp.Finding{rule = rule, location = location, severity = severity, defect = fields}
		n += 1
	}
	return n, n > 0
}
