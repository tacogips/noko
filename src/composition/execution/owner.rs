type Principal = noko_graphql::execution::ExecutionPrincipal;

use noko_graphql::execution::ExecutionPrincipal;

pub(crate) fn local_owner() -> Principal {
    ExecutionPrincipal::local_host_owner()
}
