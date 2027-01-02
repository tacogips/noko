#+build darwin
package statestephost

import statestep ".."
import memory "../../memory"
import policy "../../cachepolicy"
import "core:slice"
import "core:strings"
import "core:time"

SNAPSHOT_SLOTS :: memory.SNAPSHOT_MAX_GENERATIONS + 1

@(private)
snapshot_manifest_ok :: proc(generations: []memory.Snapshot_Generation, pins: []memory.Snapshot_Pin) -> bool {
	if len(generations) > memory.SNAPSHOT_MAX_GENERATIONS || len(pins) > memory.SNAPSHOT_MAX_PINS {return false}
	used: [SNAPSHOT_SLOTS]bool
	version: i64
	for generation in generations {
		if generation.version <= version || !tx_value_valid(generation.value, len(used), statestep.SNAPSHOT_PAYLOAD_LIMIT) ||
		   used[generation.value.slot] {return false}
		version = generation.version
		used[generation.value.slot] = true
	}
	for pin, i in pins {
		if !statestep.transaction_label(pin.label) || pin.expires < 0 || snapshot_generation(generations, pin.version).version == 0 {
			return false
		}
		for prior in pins[:i] {
			if prior.label == pin.label {return false}
		}
	}
	for i := 0; i + 1 < len(generations); i += 1 {
		if !snapshot_pinned(pins, generations[i].version) {return false}
	}
	return true
}

@(private)
snapshot_pinned :: proc(pins: []memory.Snapshot_Pin, version: i64) -> bool {
	for pin in pins {
		if pin.version == version {return true}
	}
	return false
}

@(private)
snapshot_generation :: proc(generations: []memory.Snapshot_Generation, version: i64) -> memory.Snapshot_Generation {
	for row in generations {
		if row.version == version {return row}
	}
	return {}
}

@(private)
snapshot_current :: proc(t: ^Transaction) -> memory.Snapshot_Generation {
	rows := t.current.generations
	return rows[len(rows)-1] if len(rows) != 0 else {}
}

@(private)
snapshot_head :: proc(w: ^Work, version: i64) -> memory.Snapshot_Head_Value {
	// Only one record lives in this scope. Scope disambiguates record IDs.
	return {1, version, w.tx.owner}
}

@(private)
snapshot_expected :: proc(w: ^Work) -> memory.Snapshot_Head_Value {
	v := tx_arg(w, "expectedHead")
	id, _ := policy.integer(tx_member(v, "recordId"))
	version, _ := policy.integer(tx_member(v, "version"))
	return {id, version, tx_member(v, "scope").text}
}

@(private)
snapshot_match :: proc(w: ^Work, expected: memory.Snapshot_Head_Value, version: i64) -> bool {
	if version == 0 {return expected == {}}
	return expected == snapshot_head(w, version)
}

@(private)
snapshot_find_pin :: proc(pins: []memory.Snapshot_Pin, label: string) -> (memory.Snapshot_Pin, bool) {
	for pin in pins {
		if pin.label == label {return pin, true}
	}
	return {}, false
}

@(private)
snapshot_filter_generations :: proc(t: ^Transaction, current: memory.Snapshot_Generation) -> bool {
	rows, err := make([]memory.Snapshot_Generation, len(t.current.generations)+1, t.w.a)
	if err != nil {return false}
	n := 0
	for row in t.current.generations {
		if row.version != current.version && snapshot_pinned(t.next.pins, row.version) {
			rows[n] = row
			n += 1
		}
	}
	if current.version != 0 {
		rows[n] = current
		n += 1
	}
	t.next.generations = rows[:n]
	return true
}

@(private)
snapshot_now :: proc(w: ^Work) -> i64 {
	if w.r.now_ms != nil {return w.r.now_ms(w.r.now_data)}
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

@(private)
snapshot_output :: proc(t: ^Transaction, row: memory.Snapshot_Generation, data, ctx: string,
                        frame: int, release, released: bool) -> End {
	w := t.w
	found := row.version != 0
	b := strings.builder_make(w.a)
	flag := "true" if found else "false"
	put(&b, `{"when":{"always":true,"found":`, flag,
	    `,"missing":`, "false" if found else "true",
	    `},"payload":`)
	payload_start := strings.builder_len(b)
	put(&b, `{"found":`, flag, `,"head":`)
	put(&b, tx_json(w, snapshot_head(w, row.version)) if found else "null",
	    `,"value":`, data if found else "null", `,"context":`, ctx)
	if release {put(&b, `,"released":`, "true" if released else "false")}
	put(&b, "}")
	if strings.builder_len(b) - payload_start > frame {return failed(.Limit)}
	put(&b, "}")
	return done(strings.to_string(b))
}

@(private)
tx_snapshot :: proc(t: ^Transaction) -> End {
	w := t.w
	now := snapshot_now(w)
	if w.r.op == .Snapshot_Rotate {return snapshot_rotate(t, now)}
	limit := int(tx_number(w, "maxPayloadBytes", statestep.SNAPSHOT_DEFAULT_BYTES))
	if w.r.op == .Snapshot_Scan {return snapshot_scan(t, now, limit)}
	frame := min(limit + 10_000, 64 * 1024 * 1024)
	ctx := tx_canonical(w, tx_arg(w, "context"))
	current := snapshot_current(t)
	label := tx_arg(w, "label").text
	pin, pinned := snapshot_find_pin(t.current.pins, label)
	row: memory.Snapshot_Generation
	expected := snapshot_expected(w)
	data: string
	released := false
	switch w.tx.action {
	case "load": row = current
	case "load-retained":
		if pinned && memory.snapshot_pin_active(pin, now) {
			row = snapshot_generation(t.current.generations, pin.version)
		}
	case "commit":
		if !snapshot_match(w, expected, current.version) {return failed(.Conflict)}
		if current.value.length > limit {return failed(.Limit)}
		digest := tx_hash(w, w.tx.data)
		version, version_ok := memory.snapshot_next_version(current, digest)
		if !version_ok {return failed(.Limit)}
		row = current
		if current.version != 0 {
			prior, end, ok := tx_read_value(t, current.value)
			if !ok {return end}
			data = prior
		}
		if version != current.version {
			used: [SNAPSHOT_SLOTS]bool
			for generation in t.current.generations {used[generation.value.slot] = true}
			for taken, slot in used {
				if taken {continue}
				t.spare = {slot, len(w.tx.data), digest}
				break
			}
			row = {version, t.spare}
			data = w.tx.data
			if !snapshot_filter_generations(t, row) {return NO_MEMORY}
		}
	case "retain":
		if expected.scope != w.tx.owner || expected.recordId != 1 {return failed(.Conflict)}
		version, can_pin := memory.snapshot_retain_version(current.version, expected.version, pin, now)
		if !can_pin {return failed(.Conflict)}
		row = snapshot_generation(t.current.generations, version)
		limit = min(limit, frame - len(ctx) - 512)
		if row.value.length > limit {return failed(.Limit)}
		if end, ok := snapshot_retain(t, now, label, version); !ok {return end}
	case "release":
		if expected.scope != w.tx.owner || expected.recordId != 1 {return failed(.Conflict)}
		if pinned {
			if !snapshot_match(w, expected, pin.version) {return failed(.Conflict)}
			next, err := make([]memory.Snapshot_Pin, len(t.current.pins)-1, w.a)
			if err != nil {return NO_MEMORY}
			n := 0
			for old in t.current.pins {
				if old.label == label {continue}
				next[n] = old
				n += 1
			}
			t.next.pins = next
			if !snapshot_filter_generations(t, current) {return NO_MEMORY}
			released = true
		}
	case: return failed(.Config)
	}
	if row.version != 0 && data == "" {
		if row.value.length > limit {return failed(.Limit)}
		if w.effect == .Read && row.value.length > w.r.limit {return failed(.Limit)}
		end: End
		ok: bool
		data, end, ok = tx_read_value(t, row.value)
		if !ok {return end}
	}
	return snapshot_output(t, row, data, ctx, frame, w.tx.action == "release", released)
}

@(private)
snapshot_retain :: proc(t: ^Transaction, now: i64, label: string, version: i64) -> (End, bool) {
	w := t.w
	next, err := make([]memory.Snapshot_Pin, len(t.current.pins)+1, w.a)
	if err != nil {return NO_MEMORY, false}
	retained, prune := policy.member(w.config, "retainedLabels")
	count := 0
	for pin in t.current.pins {
		if pin.label == label || !memory.snapshot_pin_active(pin, now) {continue}
		keep := !prune
		for item in retained.items {
			if item.text == pin.label {keep = true; break}
		}
		if keep {
			next[count] = pin
			count += 1
		}
	}
	if count >= memory.SNAPSHOT_MAX_PINS {return failed(.Limit), false}
	ttl := tx_number(w, "expiresInSeconds") * 1000
	expires: i64
	if ttl != 0 {
		if now < 0 || now > max(i64) - ttl {return failed(.Limit), false}
		expires = now + ttl
	}
	next[count] = {label, version, expires}
	t.next.pins = next[:count+1]
	if !snapshot_filter_generations(t, snapshot_current(t)) {return NO_MEMORY, false}
	return {}, true
}

@(private)
snapshot_scan :: proc(t: ^Transaction, now: i64, limit: int) -> End {
	w := t.w
	size := int(tx_number(w, "pageSize", 25))
	max_rows := size * int(tx_number(w, "maxPages", 1))
	active, err := make([]memory.Snapshot_Pin, len(t.current.pins), w.a)
	if err != nil {return NO_MEMORY}
	count := 0
	for pin in t.current.pins {
		if !memory.snapshot_pin_active(pin, now) {continue}
		active[count] = pin
		count += 1
	}
	slice.sort_by(active[:count], proc(a, b: memory.Snapshot_Pin) -> bool {return a.label < b.label})
	budget := limit
	b := strings.builder_make(w.a)
	put(&b, `{"when":{"always":true},"payload":{"pages":[`)
	cache: [SNAPSHOT_SLOTS]string
	for pin, i in active[:min(count, max_rows)] {
		row := snapshot_generation(t.current.generations, pin.version)
		cost := len(pin.label) + row.value.length + 256
		if cost > budget || row.value.length > w.r.limit - strings.builder_len(b) {return failed(.Limit)}
		budget -= cost
		data := cache[row.value.slot]
		if data == "" {
			end: End
			ok: bool
			data, end, ok = tx_read_value(t, row.value)
			if !ok {return end}
			cache[row.value.slot] = data
		}
		if i%size == 0 {
			put(&b, "[" if i == 0 else "],[")
		} else {
			put(&b, ",")
		}
		put(&b, `{"label":`)
		put_quoted(&b, pin.label)
		put(&b, `,"head":`, tx_json(w, snapshot_head(w, row.version)), `,"value":`, data, "}")
	}
	if count > 0 {put(&b, "]")}
	put(&b, `],"hasMore":`, "true" if count > max_rows else "false", "}}")
	text := strings.to_string(b)
	if len(text) - len(`{"when":{"always":true},"payload":`) - 1 > limit {return failed(.Limit)}
	return done(text)
}

@(private)
snapshot_rotate :: proc(t: ^Transaction, now: i64) -> End {
	w := t.w
	active, err := make([]memory.Snapshot_Pin, len(t.current.pins), w.a)
	if err != nil {return NO_MEMORY}
	n := 0
	for pin in t.current.pins {
		if !memory.snapshot_pin_active(pin, now) {continue}
		active[n] = pin
		n += 1
	}
	slice.sort_by(active[:n], memory.snapshot_pin_before)
	keep := min(n, int(tx_number(w, "keep")))
	t.next.pins = active[:keep]
	if !snapshot_filter_generations(t, snapshot_current(t)) {return NO_MEMORY}
	b := strings.builder_make(w.a)
	put(&b, `{"when":{"always":true},"payload":{"expired":`)
	policy.write_int(&b, i64(len(t.current.pins)-n))
	put(&b, `,"removed":`)
	policy.write_int(&b, i64(n-keep))
	put(&b, `,"retained":`)
	policy.write_int(&b, i64(keep))
	put(&b, "}}")
	return done(strings.to_string(b))
}
