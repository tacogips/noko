#+build darwin
package statestephost

import statestep ".."
import memory "../../memory"
import policy "../../cachepolicy"
import "core:strings"

INTENT_PAYLOAD_SLOTS :: 3

@(private)
intent_manifest_ok :: proc(slots: ^[2]memory.Intent_Slot) -> bool {
	used: [INTENT_PAYLOAD_SLOTS]bool
	for item in slots {
		if item.value.length == 0 {
			if item != {} {return false}
			continue
		}
		if !statestep.transaction_key(item.key, 1024) ||
		   !tx_value_valid(item.value, len(used), memory.INTENT_MAX_VALUE) || used[item.value.slot] {return false}
		used[item.value.slot] = true
	}
	return true
}

@(private)
tx_intent_ref :: proc(v: policy.Value) -> memory.Intent_Reference {
	if v.kind == .Null {return {}}
	slot, _ := policy.integer(tx_member(v, "slot"))
	return {1, tx_member(v, "ownerSHA256").text, int(slot), tx_member(v, "key").text, tx_member(v, "sha256").text}
}

@(private)
tx_issued_row :: proc(w: ^Work, ref: memory.Intent_Reference) -> Transaction_Write {
	text := tx_json(w, ref)
	b := strings.builder_make(w.a)
	put(&b, "issued/", tx_hash(w, text))
	return {key = tx_key(w, strings.to_string(b)), text = text, immutable = true}
}

@(private)
tx_validate_reference :: proc(t: ^Transaction, ref: memory.Intent_Reference, allow_released: bool) -> (string, End, bool) {
	w := t.w
	if ref.ownerSHA256 != w.tx.owner {return "", failed(.Denied), false}
	current, live := memory.intent_reference(&t.current.intent, w.tx.owner, ref.slot)
	if live && current == ref {
		return tx_read_value(t, t.current.intent[ref.slot].value)
	}
	if !allow_released {return "", failed(.Conflict), false}
	row := tx_issued_row(w, ref)
	text, revision, end, ok := tx_get(t, row.key)
	if !ok {return "", end, false}
	if revision == 0 {return "", failed(.Conflict), false}
	if revision != 1 || text != row.text {return "", failed(.Corrupt), false}
	return "", {}, true
}

@(private)
tx_intent :: proc(t: ^Transaction) -> End {
	w := t.w
	switch w.tx.action {
	case "load":
		reference := tx_intent_ref(tx_arg(w, "reference"))
		data, end, ok := tx_validate_reference(t, reference, true)
		if !ok {return end}
		if data == "" {return done(`{"found":false,"serializedJSON":null}`)}
		b := strings.builder_make(w.a)
		put(&b, `{"found":true,"serializedJSON":`)
		put_quoted(&b, data)
		put(&b, "}")
		return done(strings.to_string(b))
	case "stage":
		selected := tx_intent_ref(tx_arg(w, "selectedReference"))
		if selected.version != 0 {
			if _, end, ok := tx_validate_reference(t, selected, false); !ok {return end}
		}
		key := tx_arg(w, "key").text
		digest := tx_hash(w, w.tx.data)
		target, reuse := memory.intent_target(selected, key, digest)
		ref := memory.Intent_Reference{1, w.tx.owner, target, key, digest}
		b := strings.builder_make(w.a)
		put(&b, `{"reference":`, tx_json(w, ref), "}")
		text := strings.to_string(b)
		if len(text) > w.r.limit {return failed(.Limit)}
		if reuse {return done(text)}
		used: [INTENT_PAYLOAD_SLOTS]bool
		for item in t.current.intent {
			if item.value.length != 0 {used[item.value.slot] = true}
		}
		for taken, slot in used {
			if taken {continue}
			t.spare = {slot, len(w.tx.data), digest}
			break
		}
		if prior, live := memory.intent_reference(&t.current.intent, w.tx.owner, target); live {
			if _, end, ok := tx_read_value(t, t.current.intent[target].value); !ok {return end}
			t.retired[0] = prior
		}
		t.next.intent[target] = {key, t.spare}
		return done(text)
	case "clear":
		for i in 0 ..< len(t.current.intent) {
			if prior, live := memory.intent_reference(&t.current.intent, w.tx.owner, i); live {
				if _, end, ok := tx_read_value(t, t.current.intent[i].value); !ok {return end}
				t.retired[i] = prior
			}
		}
		t.next.intent = {}
		return done(`{"cleared":true}`)
	}
	return failed(.Config)
}
