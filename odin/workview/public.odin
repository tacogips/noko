// The public board reads: every item by public identifier, or the direct
// children of one item ordered by position, then latest update, then public
// identifier. Lane grouping keeps that order. Pure and read only. Text borrows
// from the state.
package workview

import wb "../workboard"
import "core:slice"

Public_Item :: struct {
	row:     wb.Row,
	public:  wb.Public_ID,
	created: i64,
	updated: i64,
}

@(private)
public_text_less :: proc(a, b: wb.Public_ID) -> bool {
	x, y := a, b
	return wb.public_text(&x) < wb.public_text(&y)
}

@(private)
by_public :: proc(a, b: Public_Item) -> bool {
	return public_text_less(a.public, b.public)
}

@(private)
by_placement :: proc(a, b: Public_Item) -> bool {
	if a.row.position != b.row.position {return a.row.position < b.row.position}
	if a.updated != b.updated {return a.updated > b.updated}
	return public_text_less(a.public, b.public)
}

@(private)
public_item :: proc(reg: ^wb.Registry, row: wb.Row) -> (Public_Item, bool) {
	at := wb.item_record(reg, row.id)
	if at < 0 {return {}, false}
	rec := reg.items[at]
	return Public_Item{row, rec.public, rec.created, rec.updated}, true
}

// The caller owns the returned slice. False is a failed or inconsistent read.
public_select :: proc(s: ^wb.State, reg: ^wb.Registry, sel: wb.Public_Selection, allocator := context.allocator) -> (out: []Public_Item, reason: wb.Reason) {
	rows: wb.Rows
	why: wb.Reason
	whole := sel.all || sel.one != 0
	if whole {
		rows, why = wb.list(s, nil, nil, allocator)
	} else {
		rows, why = wb.children(s, sel.parent, allocator)
	}
	if why != .None {return nil, why}
	defer wb.rows_release(&rows)
	items, err := make([dynamic]Public_Item, 0, len(rows.rows), allocator)
	if err != .None {return nil, .Out_Of_Memory}
	for row in rows.rows {
		if sel.one != 0 && row.id != sel.one {continue}
		if f, ok := sel.filter.?; ok && row.status != f {continue}
		item, ok := public_item(reg, row)
		if !ok {
			delete(items)
			return nil, .Corrupt
		}
		if _, aerr := append(&items, item); aerr != .None {
			delete(items)
			return nil, .Out_Of_Memory
		}
	}
	// Separate calls: -o:speed cannot bind a comparator chosen by a ternary.
	if whole {
		slice.sort_by(items[:], by_public)
	} else {
		slice.sort_by(items[:], by_placement)
	}
	return items[:], .None
}

// The stored external targets of one item and kind, in their stored order.
public_links :: proc(s: ^wb.State, task: wb.Task_ID, kind: wb.Target_Kind, allocator := context.allocator) -> []string {
	out := make([dynamic]string, allocator)
	for e in s.externals {
		if e.task == task && e.kind == kind {append(&out, e.target)}
	}
	slice.sort(out[:])
	return out[:]
}

PUBLIC_TIME_BYTES :: len("2000-01-01T00:00:00.000000000+00:00")

// RFC 3339 in UTC with nanoseconds, for a nonnegative Unix time.
public_time :: proc(nanos: i64, buf: ^[PUBLIC_TIME_BYTES]u8) -> string {
	SECOND :: 1_000_000_000
	DAY :: 86_400
	seconds := nanos / SECOND
	fraction := nanos % SECOND
	days := seconds / DAY
	clock := seconds % DAY
	// Proleptic Gregorian date from a day count, with March based years.
	z := days + 719_468
	era := z / 146_097
	doe := z - era * 146_097
	yoe := (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	day := doy - (153 * mp + 2) / 5 + 1
	month := mp < 10 ? mp + 3 : mp - 9
	year := yoe + era * 400 + (month <= 2 ? 1 : 0)

	digits :: proc(dst: []u8, value: i64) {
		x := value
		for i := len(dst) - 1; i >= 0; i -= 1 {
			dst[i] = u8('0' + x % 10)
			x /= 10
		}
	}
	copy(buf[:], "0000-00-00T00:00:00.000000000+00:00")
	digits(buf[0:4], year)
	digits(buf[5:7], month)
	digits(buf[8:10], day)
	digits(buf[11:13], clock / 3600)
	digits(buf[14:16], clock / 60 % 60)
	digits(buf[17:19], clock % 60)
	digits(buf[20:29], fraction)
	return string(buf[:])
}
