# noko graphql

Run local GraphQL documents and session operations against one workflow file or one confirmed
run of a private store. Offline.

## Commands

```text
noko graphql execute SOURCE GRANT [--operation-name NAME] [--variables JSON]
noko graphql document SOURCE GRANT [--operation-name NAME] [--variables JSON]
noko graphql schema [--runtime]
noko graphql session N --store ROOT [--output json|jsonl|text]
noko graphql inspect-session N --store ROOT [--output json|jsonl|text]
noko graphql workflow-session N --store ROOT [--output json|jsonl|text]
noko graphql session-health N --store ROOT [--output json|text]
noko graphql session-progress N --store ROOT [--output json|text]
noko graphql manager-session MANAGER_SESSION_ID [OPTIONS]
noko graphql send-manager-message --workflow W --execution E (--message TEXT | --message-file FILE) [OPTIONS]
noko graphql replay-communication COMMUNICATION_ID --workflow W --execution E [OPTIONS]
noko graphql retry-communication COMMUNICATION_ID --workflow W --execution E [OPTIONS]
noko graphql retry-communication-delivery COMMUNICATION_ID --workflow W --execution E [OPTIONS]
```

## Examples

```sh
noko graphql schema --runtime
noko graphql execute --query "$QUERY" --runtime 1 --store "$ROOT"
noko graphql session-health 1 --store "$ROOT" --output json
```

## Notes

SOURCE is exactly one of `--query TEXT`, `--document TEXT`, `--query-file PATH` or
`--document-file PATH`. GRANT is `--file FILE`, a read-only view of one workflow file, or
`--runtime N --store ROOT`, one confirmed session receipt. Nothing is dialed, launched or resumed.
The response envelope is printed once. See `noko graphql --help`.
The options of the manager actions are printed by `noko graphql send-manager-message --help` and
`noko graphql replay-communication --help`, which the two retry actions share, and by
`noko graphql manager-session --help`.
Exit 0 data, 1 errors, 2 usage.
The five manager message actions work on a run store like `noko workflow manager`.
`noko gql` is the same command family.
