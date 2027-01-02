package pdfwrite

// The outline of a page subset. Items that lead to removed pages are left out,
// their surviving children take their place, and the links and counts are
// rebuilt. Items are collected in preorder with an explicit stack.

@(private)
Outline_Item :: struct {
	obj, node: u32, // item 0 is the outline root; obj 0 when it is direct
	number:    u32,
	// indices into the item list, -1 for none
	parent:    i32,
	head, tail: i32, // the surviving children
	prev, next: i32, // the surviving siblings
	visible:   i32,
	removed, has_target, had_children, closed, kept: bool,
	provisional, confirmed: bool,
}

@(private)
Link :: struct {
	node:   u32,
	parent: i32,
	depth:  int,
}

@(private)
new_item :: proc "contextless" (obj, node: u32, parent: i32) -> Outline_Item {
	return Outline_Item{obj = obj, node = node, parent = parent, head = -1, tail = -1, prev = -1, next = -1}
}

// Indirect outline objects must not already belong to another output role.
@(private)
outline_candidate :: proc(j: ^Job, src, obj: u32) -> (node: u32, eligible: bool, f: Failure) {
 e := j.e
 s := &e.sources[src]
 if s.objs[obj].role != .Plain || e.seen[src][obj] == e.serial ||
    e.mark[src][obj] == e.serial || s.tables.owned[obj] {
  return 0, false, nil
 }
 load(s, obj, 0) or_return
 node = s.objs[obj].root
 if s.objs[obj].stream || s.pool.nodes[node].kind != .Dict {return 0, false, nil}
 when ODIN_TEST {e.outline_classifications += 1}
 dropped := subset_drops(j, src, obj) or_return
 e.seen[src][obj] = e.serial
 if dropped {return 0, false, nil}
 return node, true, nil
}

// Reserve every object in a bounded reference chain, returning its final node.
@(private)
reserve_resource_chain :: proc(j: ^Job, src, node: u32) -> (result: u32, f: Failure) {
 s := &j.e.sources[src]
 cur := node
 for _ in 0 ..< 32 {
  if s.pool.nodes[cur].kind != .Ref {return cur, nil}
  obj, valid := ref_target(s, cur)
  if !valid {return NULL_NODE, nil}
  j.e.seen[src][obj] = j.e.serial
  load(s, obj, 0) or_return
  cur = s.objs[obj].root
 }
 return NULL_NODE, nil
}

// A separate set is needed: seen also records form visits and category maps.
@(private)
reserve_page_resources :: proc(j: ^Job, src: u32) -> Failure {
 s := &j.e.sources[src]
 scanned, err := make(map[u32]bool, len(j.plan.picks), s.allocator)
 if err != nil {return no_memory()}
 defer delete(scanned)
 for pick in j.plan.picks {
  dict := reserve_resource_chain(j, src, s.pages[pick.page].inherit[2]) or_return
  if s.pool.nodes[dict].kind != .Dict || scanned[dict] {continue}
  _, insert_err := map_insert(&scanned, dict, true)
  if insert_err != nil {return no_memory()}
  when ODIN_TEST {j.e.resource_scans += 1}
  d := s.pool.nodes[dict]
  for i := 1; i < int(d.count); i += 2 {
   value := s.pool.kids[int(d.first) + i]
   if s.pool.nodes[value].kind == .Ref {
    _, f := reserve_resource_chain(j, src, value)
    if f != nil {return f}
   }
  }
 }
 return nil
}

@(private)
outline_collect :: proc(j: ^Job, src, root: u32) -> Failure {
	e := j.e
	s := &e.sources[src]
	p := &s.pool
	stack, err := make([dynamic]Link, 0, 8, s.allocator)
	if err != nil {
		return no_memory()
	}
	defer delete(stack)
	if !push(&stack, Link{node = dict_find(p, root, "First"), depth = 1}) {
		return no_memory()
	}
	for len(stack) > 0 {
		link := pop(&stack)
		if is_null(p, link.node) {
			continue
		}
		obj, good := ref_target(s, link.node)
        if !good || link.depth > MAX_DEPTH {
            j.warnings += {.Outline}
            continue
        }
        dict, eligible := outline_candidate(j, src, obj) or_return
        if !eligible {
            j.warnings += {.Outline}
            continue
        }
        type_node := lookup(s, dict, "Type") or_return
        if !is_null(p, type_node) && (p.nodes[type_node].kind != .Raw || !name_is(p.nodes[type_node].src, "Outlines")) {
            j.warnings += {.Outline}
            continue
        }
		if len(e.outline) > MAX_TREE_NODES {
			j.warnings += {.Outline}
			break
		}
		item := new_item(obj, dict, link.parent)
		dest := dict_find(p, dict, "Dest")
		action := dict_find(p, dict, "A")
		if !is_null(p, dest) {
			item.has_target = true
			target := destination(j, src, dest) or_return
			item.removed = target == .Removed
		} else if !is_null(p, action) {
			item.has_target = true
			item.removed = goto_removed(j, src, action) or_return
		}
		first := dict_find(p, dict, "First")
		item.had_children = !is_null(p, first)
		// A titleless, untyped grouping node is only an outline if a
		// collected descendant establishes its identity.
		if is_null(p, type_node) && item.had_children && !item.has_target {
			title := lookup(s, dict, "Title") or_return
			item.provisional = !is_string(p, title)
		}
		count := lookup(s, dict, "Count") or_return
		if v, have := node_int(p, count); have {
			item.closed = v < 0
		}
		index := i32(len(e.outline))
		if !push(&e.outline, item) {
			return no_memory()
		}
		// The next sibling is pushed first, so that the subtree is read before it.
		if !push(&stack, Link{node = dict_find(p, dict, "Next"), parent = link.parent, depth = link.depth}) ||
		   !push(&stack, Link{node = first, parent = index, depth = link.depth + 1}) {
			return no_memory()
		}
	}
	return nil
}

// Builds the surviving child lists, sibling links and visible counts.
@(private)
outline_link :: proc "contextless" (items: []Outline_Item) {
	// Children follow their parent, so a backward pass sees them first.
	for i := len(items) - 1; i > 0; i -= 1 {
		item := &items[i]
		if item.provisional && !item.confirmed {
			continue
		}
		// Confirmation precedes pruning: a real removed child still proves
		// ownership of its parent and must not be reachable by another path.
		items[item.parent].confirmed = true
		item.kept = !item.removed && !(!item.has_target && item.had_children && item.head < 0)
		head, tail := i32(i), i32(i)
		if !item.kept {
			head, tail = item.head, item.tail
		}
		if head < 0 {
			continue
		}
		parent := &items[item.parent]
		items[tail].next = parent.head
		parent.head = head
		if parent.tail < 0 {
			parent.tail = tail
		}
	}
	for i := len(items) - 1; i >= 0; i -= 1 {
		item := &items[i]
		if i > 0 && !item.kept {
			continue
		}
		prev := i32(-1)
		for c := item.head; c >= 0; c = items[c].next {
			child := &items[c]
			child.parent = i32(i)
			child.prev = prev
			prev = c
			item.visible += 1 + (child.visible if !child.closed else 0)
		}
	}
}

// The root's declared Type. Looked up once per indirect root and part; the
// count is kept in test builds only.
@(private)
outline_root_type :: proc(j: ^Job, src, root: u32) -> (u32, Failure) {
	when ODIN_TEST {j.e.root_type_lookups += 1}
	return lookup(&j.e.sources[src], root, "Type")
}

// Collects, prunes and numbers the outline. Leaves `outline` empty when
// nothing survives.
@(private)
outline_prepare :: proc(j: ^Job, src: u32) -> Failure {
	e := j.e
	s := &e.sources[src]
	p := &s.pool
	ref := dict_find(p, s.catalog, "Outlines")
	if is_null(p, ref) {
		return nil
	}
	// The form walk has finished using seen; reserve effective resources before
	// either the root or any child can claim their object identity.
	reserve_page_resources(j, src) or_return
	root := ref
 root_obj, indirect := ref_target(s, ref)
 untyped := false
 if indirect {
  candidate, eligible := outline_candidate(j, src, root_obj) or_return
  if !eligible {j.warnings += {.Outline}; return nil}
  root = candidate
  type_node := outline_root_type(j, src, root) or_return
  untyped = is_null(p, type_node)
  if !untyped {
   if p.nodes[type_node].kind != .Raw || !name_is(p.nodes[type_node].src, "Outlines") {
    j.warnings += {.Outline}
    return nil
   }
  } else {
   // An empty untyped dictionary has nothing to emit and must not claim its object.
   if p.nodes[root].count == 0 {return nil}
   _, valid_first := ref_target(s, dict_find(p, root, "First"))
   if !valid_first {j.warnings += {.Outline}; return nil}
  }
 } else {
  root_obj = 0
  if p.nodes[root].kind != .Dict {j.warnings += {.Outline}; return nil}
 }
	root_item := new_item(root_obj, root, -1)
	root_item.provisional = untyped
	if !push(&e.outline, root_item) {
		return no_memory()
	}
	outline_collect(j, src, root) or_return
	outline_link(e.outline[:])
	empty := e.outline[0].head < 0
	for &item, i in e.outline {
		if item.provisional && !item.confirmed {
			continue
		}
		kept := !empty && (i == 0 || item.kept)
		if !kept {
			// Nothing else may bring a left out item back.
			if item.obj != 0 && e.mark[src][item.obj] != e.serial {
				drop(j, src, item.obj)
			}
			continue
		}
		num := take_number(j, src, item.obj, .Outline, false, u32(i)) or_return
		item.number = num
	}
	if empty {
		clear(&e.outline)
	}
	return nil
}

@(private)
emit_outline_item :: proc(j: ^Job, src, index: u32) -> Failure {
	e := j.e
	s := &e.sources[src]
	item := e.outline[index]
	c := Ctx{src = src, owner = item.obj, plain = item.obj == 0 || s.objs[item.obj].kind == .Member}
	puts(&j.out, "<<")
	if index == 0 {
		puts(&j.out, " /Type /Outlines")
		emit_entries(j, c, item.node, "Type", "Parent", "Prev", "Next", "First", "Last", "Count", "SE") or_return
	} else {
		emit_entries(j, c, item.node, "Parent", "Prev", "Next", "First", "Last", "Count", "SE") or_return
		puts(&j.out, " /Parent ")
		put_ref(&j.out, e.outline[item.parent].number)
		if item.prev >= 0 {
			puts(&j.out, " /Prev ")
			put_ref(&j.out, e.outline[item.prev].number)
		}
		if item.next >= 0 {
			puts(&j.out, " /Next ")
			put_ref(&j.out, e.outline[item.next].number)
		}
	}
	if item.head >= 0 {
		puts(&j.out, " /First ")
		put_ref(&j.out, e.outline[item.head].number)
		puts(&j.out, " /Last ")
		put_ref(&j.out, e.outline[item.tail].number)
		puts(&j.out, " /Count ")
		put_int(&j.out, i64(-item.visible if item.closed && index != 0 else item.visible))
	}
	puts(&j.out, " >>")
	return nil
}
