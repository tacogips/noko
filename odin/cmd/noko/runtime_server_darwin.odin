#+build darwin
package main

// The GraphQL side of `noko workflow serve --runtime`: one query root,
// `sessionStatus`, resolved from one confirmed session receipt.
//
// The schema, principal, authorization and resolver live in
// odin/graphdoc/runtimestatus, shared with `noko graphql`. The production read
// is odin/graphdoc/local: runhost.session_read plus runhost.session_status, the
// same pair that backs `noko session status`. The aliases keep the names the
// loopback hosts and their tests use.

import graphdoc_local "../../graphdoc/local"
import rts "../../graphdoc/runtimestatus"

RUNTIME_ROOT_FIELD :: rts.RUNTIME_ROOT_FIELD

Runtime_Read_Proc :: rts.Runtime_Read_Proc
Runtime_Schema :: rts.Runtime_Schema
Runtime_Server :: rts.Runtime_Server

runtime_limits :: rts.runtime_limits
runtime_principal :: rts.runtime_principal
runtime_server_init :: rts.runtime_server_init
runtime_server_mount_ok :: rts.runtime_server_mount_ok
runtime_server_execute_proc :: rts.runtime_server_execute_proc
// Shared with the other loopback hosts.
runtime_decimal :: rts.runtime_decimal

// Production read: the confirmed receipt and its shared projection.
runtime_read_confirmed :: graphdoc_local.read_confirmed
