package main

// Independent consumer of the public record service, as a later web handler
// would use it. Usage: consumer ROOT ORIGIN NAME NAME. Prints one result line
// and never prints a token.

import au "../../../odin/authusers"
import authlocal "../../../odin/authusers/local"
import "core:fmt"
import "core:os"

main :: proc() {
	if len(os.args) != 5 {os.exit(2)}
	service, err := authlocal.open(os.args[1], os.args[2])
	if err != .None {
		fmt.println("open", err)
		os.exit(1)
	}
	lengths: [2]int
	ids: [2]au.Id
	for name, i in os.args[3:] {
		issued, invite_err := authlocal.invite(&service, name)
		if invite_err != .None {
			fmt.println("invite", invite_err)
			os.exit(1)
		}
		lengths[i], ids[i] = len(issued.token), issued.user
		authlocal.release_issued(&issued)
	}
	first := os.args[3]
	revoked := authlocal.revoke_user(&service, first)
	repeated := authlocal.revoke_user(&service, first)
	key := authlocal.revoke_key(&service, "unknown")
	rows, rows_err := authlocal.users(&service)
	if rows_err != .None {os.exit(1)}
	defer authlocal.release_rows(&rows)
	fmt.print(lengths[0], lengths[1], ids[0] != ids[1], revoked, repeated, key, len(rows.users))
	for user in rows.users {
		fmt.print(" ", user.name, "=", user.enabled, sep = "")
	}
	fmt.println()
}
