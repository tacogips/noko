package runhost

import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import st "../runstore"
import "core:sys/posix"

@(private)
WATCH_SUFFIX_MAGIC :: "NOKOAWS1"
@(private)
WATCH_SUFFIX_BYTES :: 8 + 32 + 32 + 104 + 8 + 8 + 36 + 32

@(private)
Watch_Suffix :: struct {
	count: int,
	last: st.Digest,
}

@(private)
Watch_Settlement :: struct {
	key: rs.Key,
	cost: rc.Cost,
	evidence: rp.Scalars,
	image: rs.Ref,
}

@(private)
watch_suffix_name :: proc(buf: ^[14]u8, ordinal: int) -> string {
	copy(buf[:], "watch-settle-")
	buf[13] = '0' + u8(ordinal)
	return string(buf[:])
}

@(private)
watch_suffix_encode :: proc(terminal, previous: st.Digest, receipt: Watch_Settlement) -> (out: [WATCH_SUFFIX_BYTES]u8) {
	root, prior := terminal, previous
	copy(out[:8], WATCH_SUFFIX_MAGIC)
	copy(out[8:40], root[:])
	copy(out[40:72], prior[:])
	receipt_write_key(out[72:176], receipt.key)
	out[176], out[177], out[178] = u8(receipt.evidence.reason), u8(receipt.evidence.cleanup), u8(receipt.cost.present)
	out[179], out[180] = u8(receipt.evidence.turn_ran), u8(receipt.evidence.terminal_receipt)
	put_le(out[184:192], receipt.cost.units)
	put_le(out[192:196], u64(receipt.image.size))
	image := receipt.image.hash
	copy(out[196:228], image[:])
	sum := sha256(out[:228])
	copy(out[228:], sum[:])
	return
}

@(private)
watch_suffix_decode :: proc(bytes: []u8, terminal, previous: st.Digest) -> (Watch_Settlement, bool) {
	if len(bytes) != WATCH_SUFFIX_BYTES || string(bytes[:8]) != WATCH_SUFFIX_MAGIC ||
	   bytes[178] > 1 || bytes[179] > 1 || bytes[180] != 1 ||
	   bytes[176] > u8(max(rp.Reason_Class)) || bytes[177] > u8(max(rp.Cleanup_Class)) {
		return {}, false
	}
	row := Watch_Settlement{
		key = receipt_read_key(bytes[72:176]),
		cost = {present = bytes[178] != 0, units = receipt_get_le(bytes[184:192])},
		evidence = {reason = rp.Reason_Class(bytes[176]), cleanup = rp.Cleanup_Class(bytes[177]),
		            turn_ran = bytes[179] != 0, terminal_receipt = true},
		image = {size = u32(receipt_get_le(bytes[192:196]))},
	}
	copy(row.image.hash[:], bytes[196:228])
	if !row.cost.present && row.cost.units != 0 {return {}, false}
	canonical := watch_suffix_encode(terminal, previous, row)
	return row, string(bytes) == string(canonical[:])
}

@(private)
watch_suffix_prepare :: proc(s: ^Session, row: Watch_Settlement) -> ^Watch_Lineage {
	if !is_terminal(s) || rp.map_outcome(row.evidence).effects != .None_Outstanding {return nil}
	f := s.watch.current
	key := row.key
	line := watch_line(f, key.ticket)
	if line == nil || line.key != key || line.suffix_settled {return nil}
	if !watch_frozen_outstanding(s, key) {return nil}
	result := rc.replay_watch_input(&line.engine, &f.next, s.head, {
		request = {id = line.engine.revision + 1, op = .Usage, key = key, cost = row.cost},
		sample = {now_ms = line.engine.last_ms}, route = f.route,
	})
	if !result.committed || result.status != .Applied || result.effect != {} {return nil}
	return line
}

@(private)
watch_suffix_read :: proc(s: ^Session) -> st.Reason {
	suffix := &s.watch.suffix
	f := s.watch.current
	if !is_terminal(s) {return .Invalid}
	gap := false
	for i in 0 ..< fr.MAX_CONCURRENCY {
		name_buf: [14]u8
		name := watch_suffix_name(&name_buf, i)
		bytes: [WATCH_SUFFIX_BYTES]u8
		n, reason := read_private_file(s.host_fd, name, bytes[:], len(bytes), s.device)
		if reason == .Missing {gap = true; continue}
		if reason != .None {return reason}
		if gap {return .Corrupt}
		receipt, valid := watch_suffix_decode(bytes[:n], s.stamp.digest, suffix.last)
		if !valid {return .Corrupt}
		line := watch_suffix_prepare(s, receipt)
		if line == nil || !watch_image_match(f, &f.next, receipt.image) {return .Corrupt}
		line.engine, line.image, line.suffix_settled = f.next, receipt.image, true
		suffix.count, suffix.last = i + 1, sha256(bytes[:])
	}
	return .None
}

@(private)
watch_suffix_select :: proc(s: ^Session, row: Watch_Settlement) -> st.Reason {
	entry := row
	f, suffix := s.watch.current, &s.watch.suffix
	line := watch_suffix_prepare(s, entry)
	if line == nil || suffix.count >= fr.MAX_CONCURRENCY {return .Invalid}
	image, reason := watch_stage_engine(f, &f.next)
	if reason != .None {return reason}
	entry.image = image
	bytes := watch_suffix_encode(s.stamp.digest, suffix.last, entry)
	ref, staged := watch_stage_blob(s.host_fd, s.device, bytes[:], f.scratch[:])
	if staged != .None {return staged}
	if !watch_owner_ok(s) {return .Ownership_Lost}
	stage_buf: [66]u8
	name_buf: [14]u8
	stage, stage_ok := name_buffer(watch_blob_name(&stage_buf, ref.hash))
	name, name_ok := name_buffer(watch_suffix_name(&name_buf, suffix.count))
	if !stage_ok || !name_ok {return .Invalid}
	fd, n, opened := open_private_file(s.host_fd, string(stage_buf[:]), f.scratch[:], len(bytes), s.device)
	if opened != .None {return opened}
	matched := n == len(bytes) && string(f.scratch[:n]) == string(bytes[:])
	if posix.close(posix.FD(fd)) != .OK {return .IO}
	if !matched {return .Corrupt}
	if receipt_renameatx(s.host_fd, cname_of(&stage), s.host_fd, cname_of(&name), RECEIPT_RENAME_EXCL) != 0 {
		return .Unknown_Commit
	}
	if posix.fsync(posix.FD(s.host_fd)) != .OK {return .Unknown_Commit}
	line.engine, line.image, line.suffix_settled = f.next, image, true
	suffix.count += 1
	suffix.last = ref.hash
	return .None
}

@(private)
watch_terminal_drain :: proc(s: ^Session) -> bool {
	if s.pool == nil {return true}
	// Revoke all jobs before joining the first. The terminal head already
	// froze every publication right, independently of physical completion.
	fr.effect_pool_request_stop(s.pool)
	for slot, i in s.slots {
		if !slot.in_use {continue}
		job := slot.job
		joined := watch_join_stamp(s, i)
		live := &s.watch.live[i]
		fr.effect_pool_join(s.pool, job)
		s.slots[i] = {}
		if !watch_frozen_account(s, job, joined, live) {return false}
	}
	return true
}

@(private)
watch_frozen_account :: proc(s: ^Session, job: ^fr.Job, joined: Watch_Joined, live: ^Watch_Live) -> bool {
	key := joined.env.key
	if job == nil || !watch_join_bound(s, joined, live) || !live.started || live.nudge != 0 ||
	   !watch_frozen_outstanding(s, key) {return true}
	line := watch_line(s.watch.current, key.ticket)
	if line == nil || line.key != key || line.epoch != joined.env.dispatch_revision || line.suffix_settled {return true}
	a := mon_attempt(&line.engine, key)
	if a < 0 || line.engine.attempts[a].usage != .Pending {return true}
	mapped := rp.map_job(job.scalars)
	evidence := rp.job_scalars(job.scalars)
	watch_project_interruption(s, job, joined, live, true, &evidence, &mapped)
	if mapped.effects != .None_Outstanding {return true}
	cost, verdict := watch_joined_cost(s, job, key, mapped, false)
	if verdict == .Bad_Cost {set_store_error(s.out, .Corrupt, .Validate); return false}
	if verdict != .Settle {return true}
	row := Watch_Settlement{key = key, cost = cost, evidence = evidence}
	if reason := watch_suffix_select(s, row); reason != .None {
		set_store_error(s.out, reason, .Acknowledge)
		return false
	}
	return true
}
