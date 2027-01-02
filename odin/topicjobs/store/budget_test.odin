#+test
package topicjobs_store

import "core:bytes"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:sys/posix"
import "core:testing"
import jobs ".."
import "../../routine"
import wb "../../workboard"

@(private = "file")
budget_recheck :: proc(_: rawptr) -> bool {return true}

@(private = "file")
budget_pad_string :: proc(n: int, ch: u8, allocator: mem.Allocator) -> string {
	if n <= 0 {return ""}
	buf, err := make([]u8, n, allocator)
	if err != nil {return ""}
	for i in 0 ..< n {buf[i] = ch}
	return string(buf)
}

when ODIN_OS == .Darwin {
	@(private = "file")
	budget_mkdtemp :: proc(t: ^testing.T, buf: ^[1100]u8) -> (dir: cstring, owner: posix.FD, ok: bool) {
		base, canonical: [1024]u8
		n := posix.confstr(posix.CS(65537), raw_data(base[:]), len(base))
		if !testing.expect(t, 1 < n && n <= len(base)) {return nil, -1, false}
		real := posix.realpath(cstring(raw_data(base[:])), raw_data(canonical[:]))
		if !testing.expect(t, real != nil) {return nil, -1, false}
		at := copy(buf[:], string(real))
		copy(buf[at:], "/topic-job-budget.XXXXXXXX")
		d := posix.mkdtemp(raw_data(buf[:]))
		if !testing.expect(t, d != nil) {return nil, -1, false}
		fd := posix.open(cstring(d), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, fd >= 0) {
			_ = posix.rmdir(cstring(d))
			return nil, -1, false
		}
		return cstring(d), fd, true
	}

	@(private = "file")
	budget_cleanup :: proc(t: ^testing.T, dir: cstring, owner: posix.FD) {
		child := posix.openat(owner, CHILD, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if child >= 0 {
			_ = posix.unlinkat(child, IMAGE, {})
			_ = posix.unlinkat(child, LOCK, {})
			_ = posix.close(child)
			_ = posix.unlinkat(owner, CHILD, {.REMOVEDIR})
		}
		testing.expect_value(t, posix.close(owner), .OK)
		testing.expect_value(t, posix.rmdir(dir), .OK)
	}

	@(private = "file")
	budget_read_image :: proc(t: ^testing.T, owner: posix.FD, allocator: mem.Allocator) -> ([]u8, bool) {
		child := posix.openat(owner, CHILD, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, child >= 0) {return nil, false}
		defer _ = posix.close(child)
		fd := posix.openat(child, IMAGE, {.NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, fd >= 0) {return nil, false}
		defer _ = posix.close(fd)
		info: posix.stat_t
		if !testing.expect(t, posix.fstat(fd, &info) == .OK) {return nil, false}
		buf, err := make([]u8, int(info.st_size), allocator)
		if !testing.expect(t, err == nil) {return nil, false}
		if !testing.expect(t, transfer(i32(fd), buf, false)) {return nil, false}
		return buf, true
	}

	@(private = "file")
	budget_seed_near_limit :: proc(
		t: ^testing.T,
		owner: posix.FD,
		target_free_bytes: int,
	) -> (
		auth_a: jobs.Authority,
		auth_b: jobs.Authority,
		claimed_id: u64,
		claimed_attempt: u64,
		ok: bool,
	) {
		owner_id, known := fd_identity(i32(owner))
		if !testing.expect(t, known) {return {}, {}, 0, 0, false}
		topic, made := wb.topic_make("topic:budget")
		if !testing.expect(t, made) {return {}, {}, 0, 0, false}
		auth_a = jobs.Authority{
			subject    = {owner_id.device, owner_id.inode, 1, topic, .Upkeep},
			active     = true,
			policy     = 1,
			generation = 1,
		}
		auth_b = jobs.Authority{
			subject    = {owner_id.device, owner_id.inode, 1, topic, .Look_Around},
			active     = true,
			policy     = 1,
			generation = 1,
		}

		Seed_Ctx :: struct {
			auth_a:          jobs.Authority,
			auth_b:          jobs.Authority,
			owner_id:        Identity,
			target_free:     int,
			claimed_id:      u64,
			claimed_attempt: u64,
		}
		ctx := Seed_Ctx{auth_a = auth_a, auth_b = auth_b, owner_id = owner_id, target_free = target_free_bytes}

		seed_apply :: proc(image: ^jobs.Image, alloc: mem.Allocator, data: rawptr) -> jobs.Result {
			s := (^Seed_Ctx)(data)
			rec_a := routine.Record{
				owner = "local", name = "budget-a", task = "inspect", workflow = "job",
				id = "0123456789abcdef0123456789abcde0", revision = 1, policy = .Queue, cap = 1, step_minutes = 1,
			}
			rec_b := routine.Record{
				owner = "local", name = "budget-b", task = "inspect", workflow = "job",
				id = "0123456789abcdef0123456789abcde1", revision = 1, policy = .Queue, cap = 1, step_minutes = 1,
			}
			add_a := jobs.Authority{subject = s.auth_a.subject, active = true, policy = 1}
			add_b := jobs.Authority{subject = s.auth_b.subject, active = true, policy = 1}
			if r := jobs.binding_add(image, add_a, rec_a, {}); r.failure != .None {return r}
			if r := jobs.binding_add(image, add_b, rec_b, {}); r.failure != .None {return r}

			big_payload := budget_pad_string(60_100, 'x', alloc)
			big_inputs := budget_pad_string(60_100, 'y', alloc)
			big_digest := wb.sha256(transmute([]u8)big_inputs)
			empty_digest := wb.sha256(transmute([]u8)string("{}"))
			// 137 occurrences * ~122.2 KiB = ~16.74 MiB, leaving ~35 KiB to tune inside one payload.
			for i in 1 ..= 137 {
				item := jobs.Occurrence{
					subject = s.auth_a.subject, second = i64(i * 60), fired_at = i64(i * 60),
					pins = {policy = 1, generation = 1, schedule = 1, input_digest = big_digest},
					payload = big_payload, inputs = big_inputs,
				}
				if r := jobs.admit(image, s.auth_a, item, .Collapsed); r.failure != .None {return r}
			}

			probe_item := jobs.Occurrence{
				subject = s.auth_a.subject, second = 1, fired_at = 1,
				pins = {policy = 1, generation = 1, schedule = 1, input_digest = empty_digest},
				payload = "", inputs = "{}",
				manual = {action = .Run, id = 1, base = 1},
			}
			r_adm := jobs.admit(image, s.auth_a, probe_item)
			if r_adm.failure != .None {return r_adm}
			r_clm := jobs.claim(image, s.auth_a, r_adm.id)
			if r_clm.failure != .None {return r_clm}
			s.claimed_id = r_adm.id
			s.claimed_attempt = r_clm.id

			// Measure base size with placeholder directory identity, then tune payload so
			// the real published image is within a few bytes of MAX_IMAGE - target_free.
			hdr := Header{version = VERSION, owner = s.owner_id, directory = s.owner_id}
			base_bytes, bf := encode(image, hdr, alloc)
			if bf != .None {return {bf, 0, false}}
			want_len := MAX_IMAGE - s.target_free
			pad := want_len - len(base_bytes)
			if pad > 0 && pad <= 65536 {
				image.occurrences[image.occurrence_count - 1].payload = budget_pad_string(pad, 'z', alloc)
			}
			return {.None, r_adm.id, true}
		}

		res := with_image(i32(owner), true, true, &ctx, budget_recheck, seed_apply)
		if !testing.expect_value(t, res.failure, jobs.Failure.None) {return {}, {}, 0, 0, false}

		// Fine-tune to the EXACT byte using the actual directory identity now that CHILD exists!
		Tune_Ctx :: struct {
			target_free: int,
			owner_fd:    posix.FD,
		}
		tctx := Tune_Ctx{target_free = target_free_bytes, owner_fd = owner}
		tune_apply :: proc(image: ^jobs.Image, alloc: mem.Allocator, data: rawptr) -> jobs.Result {
			tc := (^Tune_Ctx)(data)
			child := posix.openat(tc.owner_fd, CHILD, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
			if child < 0 {return {.IO, 0, false}}
			defer _ = posix.close(child)
			lock_fd := posix.openat(child, LOCK, {.NOFOLLOW, .CLOEXEC})
			if lock_fd < 0 {return {.IO, 0, false}}
			defer _ = posix.close(lock_fd)
			oid, ok1 := fd_identity(i32(tc.owner_fd))
			did, ok2 := fd_identity(i32(child))
			lid, ok3 := fd_identity(i32(lock_fd))
			if !ok1 || !ok2 || !ok3 {return {.IO, 0, false}}
			hdr := Header{version = VERSION, owner = oid, directory = did, lock = lid}
			cur, ef := encode(image, hdr, alloc)
			if ef != .None {return {ef, 0, false}}
			want := MAX_IMAGE - tc.target_free
			diff := want - len(cur)
			if diff == 0 {return {.None, 0, false}}
			last := &image.occurrences[image.occurrence_count - 1]
			new_len := len(last.payload) + diff
			if new_len < 0 || new_len > 65536 {return {.Exhausted, 0, false}}
			last.payload = budget_pad_string(new_len, 'z', alloc)
			return {.None, last.id, true}
		}
		tres := with_image(i32(owner), true, false, &tctx, budget_recheck, tune_apply)
		if !testing.expect_value(t, tres.failure, jobs.Failure.None) {return {}, {}, 0, 0, false}
		return auth_a, auth_b, ctx.claimed_id, ctx.claimed_attempt, true
	}
}

@(private)
codec_byte_budget :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin {
		return
	}
	when ODIN_OS == .Darwin {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
		defer virtual.arena_destroy(&arena)
		a := virtual.arena_allocator(&arena)

		// 1. Verify header_growth decimal digit boundaries (9->10, 9999->10000, cap 13312).
		testing.expect_value(t, header_growth(9, 1), 1)
		testing.expect_value(t, header_growth(8, 1), 0)
		testing.expect_value(t, header_growth(9999, 1), 1)
		testing.expect_value(t, header_growth(9998, 2), 1)
		testing.expect_value(t, header_growth(13312, 2), 0)
		testing.expect_value(t, header_growth(50, 0), 0)

		// 2. Measure exact reserve on a real image with generous headroom.
		buf0: [1100]u8
		dir0, fd0, ok0 := budget_mkdtemp(t, &buf0)
		if !ok0 {return}
		defer budget_cleanup(t, dir0, fd0)

		auth_a, _, cid, catt, ok_seed0 := budget_seed_near_limit(t, fd0, 8192)
		if !ok_seed0 {return}

		Measure :: struct {
			subject: jobs.Subject,
			id, att: u64,
			reserve: int,
		}
		m := Measure{subject = auth_a.subject, id = cid, att = catt}
		measure_apply :: proc(image: ^jobs.Image, alloc: mem.Allocator, data: rawptr) -> jobs.Result {
			ms := (^Measure)(data)
			r := jobs.offer_mark(image, ms.subject, ms.id, ms.att, true)
			if r.failure != .None {return r}
			res, _, bf := image_budget_reserve(image, alloc)
			if bf != .None {return {bf, 0, false}}
			ms.reserve = res
			return {.None, 0, false}
		}
		testing.expect_value(t, with_image(i32(fd0), false, false, &m, budget_recheck, measure_apply).failure, jobs.Failure.None)
		testing.expect(t, m.reserve > 0 && m.reserve < 4096)

		Mark_Ctx :: struct {
			subject: jobs.Subject,
			id, att: u64,
			opening: bool,
		}
		mark_apply :: proc(image: ^jobs.Image, _: mem.Allocator, data: rawptr) -> jobs.Result {
			c := (^Mark_Ctx)(data)
			return jobs.offer_mark(image, c.subject, c.id, c.att, c.opening)
		}
		Compete_Ctx :: struct {
			auth: jobs.Authority,
		}
		compete_apply :: proc(image: ^jobs.Image, _: mem.Allocator, data: rawptr) -> jobs.Result {
			c := (^Compete_Ctx)(data)
			item := jobs.Occurrence{
				subject = c.auth.subject, second = 60, fired_at = 60,
				pins = {policy = 1, generation = 1, schedule = 1, input_digest = wb.sha256(transmute([]u8)string("{}"))},
				payload = "{}", inputs = "{}",
			}
			return jobs.admit(image, c.auth, item, .Collapsed)
		}
		Reconcile_Ctx :: struct {
			subject: jobs.Subject,
			id, att: u64,
		}

		// 3. Test 1 byte SHORT of reserve: offer_mark(true) shrinks false->true by 1 byte,
		//    so tune to m.reserve - 2 free bytes -> after Mark there are m.reserve - 1 free bytes.
		//    Opening Mark MUST be refused with .Exhausted and leave the image byte-identical.
		buf1: [1100]u8
		dir1, fd1, ok1 := budget_mkdtemp(t, &buf1)
		if !ok1 {return}
		defer budget_cleanup(t, dir1, fd1)

		sa, _, sid, satt, ok_s1 := budget_seed_near_limit(t, fd1, m.reserve - 2)
		if !ok_s1 {return}
		before_short, ok_r1 := budget_read_image(t, fd1, a)
		if !ok_r1 {return}
		testing.expect_value(t, len(before_short), MAX_IMAGE - (m.reserve - 2))

		mctx := Mark_Ctx{subject = sa.subject, id = sid, att = satt, opening = true}
		testing.expect_value(t, with_image(i32(fd1), true, false, &mctx, budget_recheck, mark_apply), jobs.Result{.Exhausted, 0, false})

		after_short, ok_r2 := budget_read_image(t, fd1, a)
		if !ok_r2 {return}
		testing.expect(t, bytes.equal(before_short, after_short))

		// 4. Test EXACT fit: tune to m.reserve - 1 free bytes before Mark -> after Mark (-1 byte)
		//    there are exactly m.reserve free bytes.
		//    Opening Mark MUST succeed, competing write on subject B MUST be refused,
		//    and split Dispatch + Finish with max(u64) run MUST both succeed!
		buf2: [1100]u8
		dir2, fd2, ok2 := budget_mkdtemp(t, &buf2)
		if !ok2 {return}
		defer budget_cleanup(t, dir2, fd2)

		fa, fb, fid, fatt, ok_s2 := budget_seed_near_limit(t, fd2, m.reserve - 1)
		if !ok_s2 {return}

		fctx := Mark_Ctx{subject = fa.subject, id = fid, att = fatt, opening = true}
		testing.expect_value(t, with_image(i32(fd2), true, false, &fctx, budget_recheck, mark_apply), jobs.Result{.None, fid, true})

		cctx := Compete_Ctx{auth = fb}
		testing.expect_value(t, with_image(i32(fd2), true, false, &cctx, budget_recheck, compete_apply), jobs.Result{.Exhausted, 0, false})

		rctx := Reconcile_Ctx{subject = fa.subject, id = fid, att = fatt}
		disp_apply :: proc(image: ^jobs.Image, _: mem.Allocator, data: rawptr) -> jobs.Result {
			c := (^Reconcile_Ctx)(data)
			return jobs.dispatched(image, c.subject, c.id, c.att, REPRESENTATIVE_RECEIPT, max(u64))
		}
		fin_apply :: proc(image: ^jobs.Image, _: mem.Allocator, data: rawptr) -> jobs.Result {
			c := (^Reconcile_Ctx)(data)
			return jobs.finish(image, c.subject, c.id, c.att, REPRESENTATIVE_RECEIPT, max(u64), .Succeeded)
		}
		testing.expect_value(t, with_image(i32(fd2), true, false, &rctx, budget_recheck, disp_apply), jobs.Result{.None, fid, true})
		testing.expect_value(t, with_image(i32(fd2), true, false, &rctx, budget_recheck, fin_apply), jobs.Result{.None, fid, true})

		// 5. Legacy deficit recovery: raw-codec write a marked Claimed image with only 400 bytes free
		//    (< m.reserve). Competing write on B MUST be refused, while refuse_offer (strictly reducing
		//    pending 2 -> 0) MUST succeed!
		buf3: [1100]u8
		dir3, fd3, ok3 := budget_mkdtemp(t, &buf3)
		if !ok3 {return}
		defer budget_cleanup(t, dir3, fd3)

		la, lb, lid, latt, ok_s3 := budget_seed_near_limit(t, fd3, 400)
		if !ok_s3 {return}
		leg_raw, ok_r3 := budget_read_image(t, fd3, a)
		if !ok_r3 {return}
		leg_child := posix.openat(fd3, CHILD, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, leg_child >= 0) {return}
		defer _ = posix.close(leg_child)
		leg_lock := posix.openat(leg_child, LOCK, {.NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, leg_lock >= 0) {return}
		defer _ = posix.close(leg_lock)
		oid3, ok_o3 := fd_identity(i32(fd3))
		did3, ok_d3 := fd_identity(i32(leg_child))
		lid3, ok_l3 := fd_identity(i32(leg_lock))
		if !testing.expect(t, ok_o3 && ok_d3 && ok_l3) {return}
		leg_hdr := Header{version = VERSION, owner = oid3, directory = did3, lock = lid3}
		leg_img, lerr := new(jobs.Image, a)
		if !testing.expect(t, lerr == nil) {return}
		if !testing.expect_value(t, decode(leg_raw, leg_img, leg_hdr, a), jobs.Failure.None) {return}
		if !testing.expect_value(t, jobs.offer_mark(leg_img, la.subject, lid, latt, true), jobs.Result{.None, lid, true}) {return}
		leg_bytes, ef := encode(leg_img, leg_hdr, a)
		if !testing.expect_value(t, ef, jobs.Failure.None) {return}

		// Write legacy image atomically into dir3/CHILD/IMAGE.
		leg_path := string(dir3)
		full_leg_path := os.join_path({leg_path, string(CHILD), string(IMAGE)}, a) or_else ""
		if !testing.expect(t, full_leg_path != "" && os.write_entire_file(full_leg_path, leg_bytes[:]) == nil) {return}

		cctx_leg := Compete_Ctx{auth = lb}
		testing.expect_value(t, with_image(i32(fd3), true, false, &cctx_leg, budget_recheck, compete_apply), jobs.Result{.Exhausted, 0, false})

		rctx_leg := Reconcile_Ctx{subject = la.subject, id = lid, att = latt}
		refuse_apply :: proc(image: ^jobs.Image, _: mem.Allocator, data: rawptr) -> jobs.Result {
			c := (^Reconcile_Ctx)(data)
			return jobs.refuse_offer(image, c.subject, c.id, c.att)
		}
		testing.expect_value(t, with_image(i32(fd3), true, false, &rctx_leg, budget_recheck, refuse_apply), jobs.Result{.None, lid, true})
	}
}
