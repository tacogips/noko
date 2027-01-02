// An independent consumer of the public rules and typed readers.
// usage: consumer ROOT
package main

import "core:fmt"
import "core:os"
import rules "../../../odin/meshrules"
import store "../../../odin/meshstore"

main :: proc() {
	if len(os.args) != 2 {
		os.exit(2)
	}
	root := os.args[1]
	config, found, cerr := store.read_config(root)
	if cerr != .None || !found {
		os.exit(1)
	}
	defer store.config_destroy(&config)
	peers, perr := store.read_peers(root)
	if perr != .None {
		os.exit(1)
	}
	defer store.peers_destroy(&peers)
	fmt.printfln("config %s %s", config.env_id, rules.role_name(config.role))
	for p in peers.rows {
		health := rules.Health.Unknown
		if p.has_telemetry {
			health = rules.health_of_age(rules.age_ms(p.received_at_ms + 30_000, p.received_at_ms))
		}
		policy, _, lerr := store.read_policy(root, p.env_id)
		if lerr != .None {
			os.exit(1)
		}
		fmt.printfln("peer %s %s %s tags=%d", p.env_id, p.peer_id, rules.health_name(health), len(policy.tags))
		store.policy_destroy(&policy)
	}
	entries, terr := store.read_telemetry(root, false, "")
	if terr != .None {
		os.exit(1)
	}
	defer store.telemetry_destroy(&entries)
	for row in entries.rows {
		fmt.printfln("telemetry %s drones=%d", row.node, row.snapshot.active_drones)
	}
}
