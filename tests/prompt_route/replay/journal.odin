package main

// A read only view of the selected journal and the file faults of the cut
// points. Receipts are decoded with the public runstore codec.

import rc "../../../odin/recovery"
import host "../../../odin/runhost"
import st "../../../odin/runstore"
import "core:crypto/sha2"
import "core:fmt"
import "core:sys/posix"

foreign import libc "system:System.framework"

foreign libc {
	chflags :: proc(path: cstring, flags: u32) -> i32 ---
	@(link_name = "rename")
	c_rename :: proc(old, new: cstring) -> i32 ---
}

UF_IMMUTABLE :: u32(2)

HEADER :: 144
SEAL :: 80
FRAME :: st.PROMPT_FRAME_BYTES
RECEIPT_AT :: st.PROMPT_ENVELOPE_BYTES + st.PROMPT_BODY_BYTES
JOURNAL_MAX :: HEADER + 64 * FRAME + SEAL

RUN_DIR :: "/0000000000000007"
JOURNAL :: "/0000000000000007/journal"

path_of :: proc(s: ^State, buf: []u8, tail: string) -> cstring {
	n := copy(buf, string(s.root[:s.root_len]))
	n += copy(buf[n:], tail)
	buf[n] = 0
	return cstring(raw_data(buf))
}

set_immutable :: proc(s: ^State, tail: string, on: bool) -> bool {
	buf: [1200]u8
	return chflags(path_of(s, buf[:], tail), on ? UF_IMMUTABLE : 0) == 0
}

read_journal :: proc(s: ^State, dst: []u8) -> (n: int, ok: bool) {
	buf: [1200]u8
	fd := posix.open(path_of(s, buf[:], JOURNAL), {})
	if fd < 0 {return 0, false}
	defer posix.close(fd)
	size := posix.lseek(fd, 0, .END)
	if size < HEADER + SEAL || int(size) > len(dst) {return 0, false}
	if posix.pread(fd, raw_data(dst), uint(size), 0) != int(size) {return 0, false}
	return int(size), true
}

// What the selected receipts say. Every value was written by production.
History :: struct {
	recovery: string, // status and reason of the latest recovery request
	engine: u64,
	body, succ_body: st.Digest,
	assembly: st.Digest, // of the latest claim or retry
	intent: bool,
	launch: bool, // the latest receipt holds a launch effect
	identity_ok: bool,
}

history_of :: proc(data: []u8) -> (h: History, ok: bool) {
	h.recovery = "None"
	h.identity_ok = true
	frames := (len(data) - HEADER - SEAL) / FRAME
	if len(data) != HEADER + frames * FRAME + SEAL {return h, false}
	first: st.Prompt_Receipt
	for i in 0 ..< frames {
		at := HEADER + i * FRAME + RECEIPT_AT
		r := st.prompt_receipt_decode(data[at:at + st.PROMPT_RECEIPT_BYTES]) or_return
		if i == 0 {first = r}
		if r.identity != first.identity || r.revision != u64(i) + 2 {h.identity_ok = false}
		h.engine = r.engine_after
		h.launch = r.effect.kind == u8(rc.Effect_Kind.Launch)
		if r.request.op != u8(rc.Op.None) {
			h.recovery = fmt.tprintf("%v/%v", rc.Status(r.status), rc.Reason(r.reason))
		}
		if r.request.op == u8(rc.Op.Claim) {h.body, h.assembly = r.body, r.assembly}
		if r.request.op == u8(rc.Op.Retry) {h.assembly = r.assembly}
		if r.kind == .Repair {
			h.succ_body = r.body
			h.intent = r.intent != (st.Digest{}) && r.grant_ref != 0 && r.charge_ref != 0 &&
			           r.grant_ref != r.charge_ref
		}
	}
	return h, true
}

// The body commitment, computed here from the corpus bytes.
body_commit :: proc(text: string) -> (out: st.Digest) {
	domain: st.Digest
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)string(host.PROMPT_BODY_DOMAIN))
	sha2.final(&ctx, domain[:])
	sha2.init_256(&ctx)
	sha2.update(&ctx, domain[:])
	sha2.update(&ctx, transmute([]u8)text)
	sha2.final(&ctx, out[:])
	return
}

// The corpus index whose bytes the commitment names. Zero means none.
body_code :: proc(digest: st.Digest) -> int {
	if digest == (st.Digest{}) {return 0}
	for code in 1 ..= CORPUS_N {
		if body_commit(corpus(code)) == digest {return code}
	}
	return -1
}

// The seal at the end of the journal names the viewed history.
sealed :: proc(data: []u8, v: host.Prompt_View) -> bool {
	seal := data[len(data) - SEAL:]
	revision: u64
	for i in 0 ..< 8 {revision |= u64(seal[8 + i]) << uint(8 * i)}
	digest := v.digest
	return revision == v.revision && string(seal[16:48]) == string(digest[:])
}
