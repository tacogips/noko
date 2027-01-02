package pdfwrite

// Which objects of one part are written, under which number, and how their
// references use them.

// How the written references of one part use an object: as the value of a key
// that omits dropped entries, as any other value, or both. An object that is
// only a reference passes its uses on to `target`. Stale when `serial` differs.
@(private)
Use :: struct {
	serial:        u32,
	kept, omitted: bool,
	alias:         bool,
	target:        u32,
}

// Takes the next number for (source, obj) and queues it.
@(private)
take_number :: proc(j: ^Job, src, obj: u32, kind: Item_Kind, omit: bool, extra: u32) -> (num: u32, f: Failure) {
	j.next += 1
	num = j.next
	j.e.mark[src][obj] = j.e.serial
	j.e.number[src][obj] = num
	if !push(&j.e.queue, Item{source = src, obj = obj, num = num, kind = kind, omit = omit, extra = extra}) {
		return 0, no_memory()
	}
	return num, nil
}

@(private)
drop :: proc "contextless" (j: ^Job, src, obj: u32) {
	j.e.mark[src][obj] = j.e.serial
	j.e.number[src][obj] = 0
}

// Whether a page of this source is part of the output.
@(private)
picked :: proc "contextless" (j: ^Job, src, obj: u32) -> bool {
	return j.e.mark[src][obj] == j.e.serial && j.e.number[src][obj] != 0
}

@(private)
use_of :: proc "contextless" (j: ^Job, src, obj: u32) -> ^Use {
	u := &j.e.uses[src][obj]
	if u.serial != j.e.serial {
		u^ = Use{serial = j.e.serial}
	}
	return u
}

// Records one use, and passes a new one down a chain of objects that are only
// references. Each object takes each kind once, so the work is linear.
@(private)
note_use :: proc "contextless" (j: ^Job, src, obj: u32, omit: bool) {
	next := obj
	for {
		u := use_of(j, src, next)
		if u.omitted if omit else u.kept {
			return
		}
		if omit {
			u.omitted = true
		} else {
			u.kept = true
		}
		if !u.alias {
			return
		}
		next = u.target
	}
}

// An object is written once, so an array that loses an entry cannot be both the
// shortened list of one key and the positional list, with null, of another.
@(private)
check_shared_arrays :: proc(j: ^Job) -> Failure {
	e := j.e
	for item in e.queue {
		if item.kind != .Object {
			continue
		}
		u := use_of(j, item.source, item.obj)
		if !u.kept || !u.omitted {
			continue
		}
		s := &e.sources[item.source]
		o := s.objs[item.obj]
		n := s.pool.nodes[o.root]
		if o.stream || n.kind != .Array {
			continue
		}
		for i in 0 ..< int(n.count) {
			target, good := ref_target(s, s.pool.kids[int(n.first) + i])
			// Marked and without a number: the reference rule dropped it.
			if good && s.objs[target].role == .Plain && e.mark[item.source][target] == e.serial && e.number[item.source][target] == 0 {
				return unsupported("shared-array")
			}
		}
	}
	return nil
}

// The reference rule of design section 8.
@(private)
reference :: proc(j: ^Job, src, node: u32, omit: bool) -> (num: u32, res: Ref_Result, f: Failure) {
	s := &j.e.sources[src]
	obj, good := ref_target(s, node)
	if !good {
		return 0, .Null, nil
	}
	switch s.objs[obj].role {
	case .Tree:
		return 0, .Null, nil
	case .Page:
		if picked(j, src, obj) {
			return j.e.number[src][obj], .Number, nil
		}
		if PDF_WRITE_MUTANT != 3 {
			return 0, .Null, nil
		}
	case .Plain:
	}
	if j.e.mark[src][obj] == j.e.serial {
		n := j.e.number[src][obj]
		if n != 0 {
			note_use(j, src, obj, omit)
		}
		return n, .Number if n != 0 else .Dropped, nil
	}
	if j.plan.mode == .Subset {
		dropped := subset_drops(j, src, obj) or_return
		if dropped {
			drop(j, src, obj)
			return 0, .Dropped, nil
		}
	}
	num = take_number(j, src, obj, .Object, omit, 0) or_return
	note_use(j, src, obj, omit)
	return num, .Number, nil
}
