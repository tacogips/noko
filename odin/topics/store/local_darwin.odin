#+build darwin
package topicstore

// Edits of the local default store. Unlike explicit selectors, the order and the
// observed revision are read under the same exclusive lock that publishes, so
// nothing stale is ever retried. A pristine default store starts with General,
// published atomically with the first accepted change.

import tp ".."
import wb "../../workboard"

// Add General to a pristine candidate. An existing image is never seeded.
@(private)
seed_general :: proc(st: ^tp.State, bot: tp.MainBot_ID) -> tp.Reason {
	if st.bot != 0 {return .None}
	id, ok := wb.topic_make(tp.GENERAL_ID)
	if !ok {return .Invalid}
	create := tp.Create{title = tp.GENERAL_TITLE, repository = {kind = .General}}
	return tp.apply(st, tp.Command{bot = bot, target = id, key = tp.Key{bot, id, 0}, order = st.order, op = create}).reason
}

// Publish General when the default store has no image yet. A bound store is
// left untouched.
seed_default :: proc(dir_fd: i32, bot: tp.MainBot_ID, allocator := context.allocator, opts := Options{}) -> tp.Reason {
	sess, why := begin(dir_fd, true)
	if why != .None {return why}
	defer finish(&sess)
	st, lwhy := load(&sess, allocator)
	if lwhy != .None {return lwhy}
	defer tp.state_free(st)
	if st.bot != 0 {return .None}
	if swhy := seed_general(st, bot); swhy != .None {return swhy}
	return commit(&sess, st, allocator, opts)
}

// Submit one local create or replacement. A refusal publishes nothing, not
// even the General seed of the candidate.
apply_default :: proc(dir_fd: i32, bot: tp.MainBot_ID, target: tp.Topic_ID, op: tp.Op, allocator := context.allocator, opts := Options{}) -> (r: tp.Result) {
	sess, why := begin(dir_fd, true)
	if why != .None {r.reason = why;return}
	defer finish(&sess)
	st, lwhy := load(&sess, allocator)
	if lwhy != .None {r.reason = lwhy;return}
	defer tp.state_free(st)
	key := tp.Key{bot, target, 0}
	if _, creating := op.(tp.Create); creating {
		if swhy := seed_general(st, bot); swhy != .None {r.reason = swhy;return}
	} else {
		view, gwhy := tp.get(st, bot, target)
		if gwhy != .None {r.reason = gwhy;return}
		key.revision = view.revision
	}
	r = tp.apply(st, tp.Command{bot = bot, target = target, key = key, order = st.order, op = op})
	if r.reason != .None {return}
	if cwhy := commit(&sess, st, allocator, opts); cwhy != .None {
		r.reason = cwhy
		if cwhy != .Indeterminate {r.view = {}}
	}
	return
}
