package flowapi

import gql "../../vendor/odin-graphql/graphql"

// Returned descriptors borrow storage and remain valid while storage does.
catalog_input_fields :: proc(action: Catalog_Action, storage: ^[10]gql.Input_Field) -> []gql.Input_Field {
 n := 0
 switch action {
 case .List:
  storage[n] = {name = "after", type = gql.ty("String")}; n += 1
  storage[n] = {name = "limit", type = gql.ty("Int")}; n += 1
 case .Versions:
  storage[n] = {name = "id", type = gql.ty_nn("String")}; n += 1
  storage[n] = {name = "beforeSnapshot", type = gql.ty("String")}; n += 1
  storage[n] = {name = "limit", type = gql.ty("Int")}; n += 1
 case .Show, .Export, .Inspect, .Validate:
  storage[n] = {name = "id", type = gql.ty_nn("String")}; n += 1
  storage[n] = {name = "snapshot", type = gql.ty("String")}; n += 1
 case .Compare:
  storage[n] = {name = "id", type = gql.ty_nn("String")}; n += 1
  storage[n] = {name = "left", type = gql.ty_nn("String")}; n += 1
  storage[n] = {name = "right", type = gql.ty_nn("String")}; n += 1
 case .Receipt:
  storage[n] = {name = "request", type = gql.ty_nn("String")}; n += 1
 case .Import:
  storage[n] = {name = "items", type = gql.ty_nn_list_nn_items("CatalogInput")}; n += 1
 case .Update, .Restore, .Delete:
  storage[n] = {name = "id", type = gql.ty_nn("String")}; n += 1
  storage[n] = {name = "expected", type = gql.ty_nn("String")}; n += 1
  if action == .Update { storage[n] = {name = "bytes", type = gql.ty_nn("String")}; n += 1 }
  if action == .Restore { storage[n] = {name = "target", type = gql.ty_nn("String")}; n += 1 }
 }
 if action == .Import || action == .Update || action == .Restore || action == .Delete {
  storage[n] = {name = "request", type = gql.ty_nn("String")}; n += 1
  storage[n] = {name = "reason", type = gql.ty_nn("String")}; n += 1
 }
 return storage[:n]
}
