# Public decision admission

`noko ai decide` uses explicitly authorized loopback endpoints. The public
decision path requires the separate `noko ai decide-public` command and its
own `--authorize-public-decision` flag. See the
[operator contract](../../docs/migration/typedtransport.md#operator-contract-proposed-for-approval)
for the invocation and descriptor requirements.

Public admission binds exactly one provider, operation, model, workspace,
generation and input commitment. The allowed HTTPS base and route pairs are
OpenRouter decisions and extractions under `https://openrouter.ai/api`, and
TypeSafe decisions under `https://api.typesafe.ai/v1`. Use the exact base
spelling. The maximum public budget is 60 seconds. Each permission covers
only the synchronous decision, with an isolated workspace and a restricted
launcher.

## Host integration

1. Build the independent policy, launcher and workspace permissions with
   `.Decision` alone. Bind the exact byte count, digest, ticket, deadline,
   control and source along with the selected destination.
2. Put the same `Public_Decision_Authority` in all four
   `Decision_Binding.public_authority` fields. Set `consent` explicitly,
   set a nonzero `credential_source_id`, use the ticket's `generation`,
   and set `reader_identity` to the opaque identity of the specific
   credential reader. The host owns the reader and verifies that it still
   represents the authorized source before consumption. Policy never
   reads credential bytes.
3. Pass the independent authority value to `resolve_public_decision`
   and `decision_issue_public`. Keep the issuer, reader context, control,
   source callbacks and borrowed destination strings stable through
   settlement. `decision_begin` revalidates with the issuer's seal and
   reserves only the exact issued route. Each grant can dispatch and send
   once. Settlement consumes the grant and clears its borrowed state.

Leave every public authority field zero for `resolve_decision` and
`decision_issue`. A loopback grant requires a canonical
`http://127.0.0.1:PORT` base and the provider-specific path. Public
decision grants confer no permission for chat turns, worker launches or
workspace reads.
