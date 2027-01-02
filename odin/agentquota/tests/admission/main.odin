package main

import "core:fmt"
import quota "../.."

sample :: proc(ctx: rawptr) -> (u64, u64, bool) {
	i := (^int)(ctx)^
	return 10 if i == 11 else 9, 0, i != 10
}

main :: proc() {
	for route in ([6]quota.Route{.Claude, .Codex, .Gemini, .Antigravity, .Muse, .Kiro}) {
		for source in ([6]quota.Source{.OAuth, .Wham, .Session, .Status, .Allowance, .Text}) {
			for transport in ([2]quota.Transport{.Response, .Process}) {
				for i in 0..<14 {
					key := quota.Key{route, 1, 1, source, transport}
					if i == 0 {key.account = 0}
					if i == 1 {key.generation = 0}
					req := quota.Request{key, 7, 30000, 86400000}
					grant := quota.Grant{key, 7, 10, "/fixture", "/work", "/home"}
					switch i {
					case 2: req.budget_ms = 0
					case 3: req.budget_ms += 1
					case 4: req.budget_ms = 1
					case 5: req.grant_id = 0
					case 6: req.max_age_ms += 1
					case 7: grant.key.account = 2
					case 8: grant.id = 6
					case 9: grant.cwd = ""
					}
					reader: quota.Reader
					quota.init(&reader, 1)
					reader.serial = max(u64) if i == 11 || i == 12 else max(u64)-1
					before := reader.serial
					index := i
					ticket, code := quota.begin(&reader, req, grant, {&index, sample})
					if code == .Ok {
						assert(ticket.key == key && ticket.serial == max(u64) && reader.phase == .Pending)
					} else {
						assert(reader.serial == before && reader.phase == .Empty && ticket == {})
					}
					fmt.println(code)
				}
			}
		}
	}
}
