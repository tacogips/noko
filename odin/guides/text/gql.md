# noko gql

`noko gql` is the short name of `noko graphql`: the same family with the same arguments. It runs
local GraphQL documents and session operations.

## Commands

```text
noko gql execute SOURCE GRANT [--operation-name NAME] [--variables JSON]
noko gql document SOURCE GRANT [--operation-name NAME] [--variables JSON]
noko gql schema [--runtime]
noko gql session N --store ROOT [--output json|jsonl|text]
noko gql inspect-session N --store ROOT [--output json|jsonl|text]
noko gql workflow-session N --store ROOT [--output json|jsonl|text]
noko gql session-health N --store ROOT [--output json|text]
noko gql session-progress N --store ROOT [--output json|text]
noko gql manager-session MANAGER_SESSION_ID [OPTIONS]
noko gql send-manager-message --workflow W --execution E (--message TEXT | --message-file FILE) [OPTIONS]
noko gql replay-communication COMMUNICATION_ID --workflow W --execution E [OPTIONS]
noko gql retry-communication COMMUNICATION_ID --workflow W --execution E [OPTIONS]
noko gql retry-communication-delivery COMMUNICATION_ID --workflow W --execution E [OPTIONS]
```

## Examples

```sh
noko gql schema
noko gql execute --query "$QUERY" --file "$FILE"
```

## Notes

SOURCE is exactly one of `--query TEXT`, `--document TEXT`, `--query-file PATH` or
`--document-file PATH`. GRANT is `--file FILE`, a read-only view of one workflow file, or
`--runtime N --store ROOT`, one confirmed session receipt. Nothing is dialed, launched or resumed.
The response envelope is printed once. See `noko graphql --help`.
The options of the manager actions are printed by `noko gql send-manager-message --help` and
`noko gql replay-communication --help`, which the two retry actions share, and by
`noko gql manager-session --help`.
Exit 0 data, 1 errors, 2 usage.
See `noko help graphql`.
