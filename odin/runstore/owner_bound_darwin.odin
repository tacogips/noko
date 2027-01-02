package runstore

// Checked recheck of a held owner for a host that commits its own evidence under
// the run root lock, such as before it publishes a reservation. It rechecks the
// pinned root and the locked name, reveals no descriptor and grants no write
// right. A lost binding permanently revokes this owner.
owner_bound :: proc(owner: ^Owner, token: u64) -> Reason {
 return validate_owner_binding(owner, token)
}
