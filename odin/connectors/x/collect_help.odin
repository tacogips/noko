package x

// The connector help owner may render this for operation 10 after registration.
COLLECT_HELP :: `Read an X collection from JSON on stdin, or pass --arguments '{"input":{...}}'.
Use --account ALIAS --grant collect --select payload.

Lookup: set options.mode to "lookup", supply expectedAccount, expectedHandle
and ids, and optionally set maxPosts (1–100). A nonempty lookup needs
--related-grant account_me@ALIAS and --related-grant posts@ALIAS.
An empty lookup uses the local collection grant and sends no requests.

Authors: omit options.mode and supply expectedHandle, authorHandles, earliest,
start and end. Use --related-grant account_me@ALIAS and
--related-grant search_posts@ALIAS. Pass the returned checkpoint as
options.previous to continue a scan. maxPages defaults to 1.

Caches default to off. Each enabled cache needs its exact read and write
grants on the same alias and a matching --plan and --apply confirmation.
Use --status on a cache intent to inspect its durable outcome.
`
