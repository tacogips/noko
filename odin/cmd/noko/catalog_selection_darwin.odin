package main

import catalog "../../catalog"
import clispec "../../catalog/clispec"
import ph "../../planhost"
import "core:mem"

// What the issuing code may read while the catalog owner is held. The bytes
// and the key borrow the selection and end at the first release.
Catalog_Durable_View :: struct {
 key: catalog.Snapshot,
 revision, instance: catalog.Digest,
 source: []u8,
}

// The narrow host callbacks. The context is opaque to the issuer. Revalidate
// is the late head check before publication. Release ends both catalog
// resources and must run once, at the durable commit or at an abort. A second
// call changes nothing and reports invalid input.
Catalog_Durable_Host :: struct {
 ctx: rawptr,
 revalidate: proc(ctx: rawptr) -> catalog.Error,
 release: proc(ctx: rawptr) -> catalog.Error,
}

// The issuer runs synchronously under the owner. It returns .None only when
// the run was issued. It must not launch a child or wait on one.
Catalog_Issue_Proc :: #type proc(user: rawptr, view: Catalog_Durable_View, host: Catalog_Durable_Host) -> catalog.Error

// Counts for tests and for the caller's own reporting. It holds no user data.
Catalog_Durable_Report :: struct {
 selected: bool,
 releases: int,
 release_error: catalog.Error,
}

@(private="file")
Catalog_Durable_State :: struct {
 owner: catalog.Owner,
 selection: catalog.Durable_Selection,
 report: ^Catalog_Durable_Report,
 release_error: catalog.Error,
}

@(private="file")
catalog_durable_revalidate :: proc(ctx: rawptr) -> catalog.Error {
 state := (^Catalog_Durable_State)(ctx)
 if state == nil { return .Invalid_Input }
 return catalog.durable_check(&state.selection)
}

@(private="file")
catalog_durable_release :: proc(ctx: rawptr) -> catalog.Error {
 state := (^Catalog_Durable_State)(ctx)
 if state == nil { return .Invalid_Input }
 err := catalog.durable_release(&state.selection)
 // A repeated call is refused before any effect and is not counted.
 if err == .Invalid_Input { return err }
 state.release_error = err
 if state.report != nil {
  state.report.releases += 1
  state.report.release_error = err
 }
 return err
}

// Selects the exact live head with owned bytes and runs the issuer under the
// held owner. The caller keeps the root descriptors and closes them after
// return. The rights come from the explicit export mapping, so a caller
// without Read and Source is refused before any file is read. The authority
// and ID come only from the expected key, never from the environment.
// Every exit after the owner opens releases it exactly once, on the issuer's
// success, its error, or when it returned without releasing.
catalog_durable_issue :: proc(
 root: catalog.Verified_Root,
 rights: clispec.Rights,
 expected: catalog.Snapshot,
 digests: Maybe(catalog.Digest_Pair),
 inputs: ph.Inputs,
 issue: Catalog_Issue_Proc,
 user: rawptr,
 report: ^Catalog_Durable_Report,
 a: mem.Allocator,
) -> catalog.Error {
 if issue == nil { return .Invalid_Input }
 export := clispec.rights_of(.Export)
 if !rights.read || !rights.source || !export.read || !export.source { return .Unauthorized }
 state: Catalog_Durable_State
 state.report = report
 if report != nil { report^ = {} }
 owner, oe := catalog.open(root, .Existing, a)
 if oe != .None { return oe }
 state.owner = owner
 caller := catalog.Caller{principal = "local", read = true, source = true}
 selection, se := catalog.select_durable(&state.owner, caller, expected, digests, inputs, a)
 if se != .None {
  // Nothing was selected, so only the owner is left to close.
  ce := catalog.close(&state.owner)
  if ce != .None { state.owner.quarantined = true }
  return se
 }
 state.selection = selection
 if report != nil { report.selected = true }
 view := Catalog_Durable_View{
  key = catalog.durable_key(&state.selection),
  revision = state.selection.revision,
  instance = state.selection.instance,
  source = state.selection.bytes,
 }
 host := Catalog_Durable_Host{ctx = &state, revalidate = catalog_durable_revalidate, release = catalog_durable_release}
 result := issue(user, view, host)
 // An issuer that did not release leaves the abort to this adapter.
 if state.selection.live {
  re := catalog_durable_release(&state)
  if result == .None && re != .None { result = re }
  return result
 }
 // A release failure the issuer saw is still refused here.
 if result == .None && state.release_error != .None { result = state.release_error }
 return result
}
