# Native X input contracts

Run `noko connector x capabilities list` for commands available in this build.
`noko connector x health` checks the operation identities and grant catalog
locally.

For available commands, pass the exact account alias and canonical operation
grant. Use a JSON object with literal arguments and a comma-separated selection.
Ordinary argument documents and embedded JSON strings are limited to 262,144
bytes. Duplicate keys are refused, including escaped spellings and canonically
equivalent Unicode spellings inside nested objects or embedded JSON. Accepted
keys retain their original spelling.

For example, the existing post lookup accepts an ordered list of numeric ID
strings and projects the requested fields.

```sh
noko connector x posts --account xr --grant posts --arguments '{"ids":["42"]}' --select id,text
```

Live stream rule updates use `update_stream_rules` with `--plan` or a confirmed
apply. Validation has a reserved `rules.validate` grant. Its execution path is
pending the rule-validation integration.

## Input contracts for upcoming operations

The offline input parser can check collect and digest envelopes from supplied
stdin bytes or from an inline `{"input":{...}}` object. Supply one source and
select `payload`. Stdin input is limited to 8,000,000 bytes. The inline wrapper
uses the ordinary argument limit.

- For collect, omit `options.mode` for author collection or use `"lookup"`
  with an `ids` array. A nonempty lookup names the same account for
  `account_me` and `posts`. Author collection names `account_me` and
  `search_posts`. An empty lookup needs only the collect grant when both cache
  switches are off. Each enabled cache requires its own read and write pair
  and an approval form.
- For digest, use the primary grant `digest` and the exact related grant for
  the chosen action on the same alias. The action spellings are
  `read-state`, `normalize-fetched-posts`, `validate-summary-output`,
  `persist-state`, and `no-digest-output`. Persist-state uses the approval
  form. State-capability and backing-file checks occur in the state owner.
- Attachments carry ordered, exact file references. The shape allows one to
  four JPEG, PNG, or WebP images up to 5,000,000 bytes each, one GIF up to
  15,000,000 bytes, or one MP4, MOV, or WebM video up to 512,000,000 bytes.
  Optional alt text is nonblank, at most 1,000 Unicode characters, and applies
  to images and GIFs. The media owner checks contents and pins the snapshots.
- The nested read projection carries field aliases and child selections for
  the four existing read roots. Field and response names are checked within
  each parent, and reference traversal is limited to two levels.

The CLI, saved workflow compiler, and execution host gate these new shapes
until each corresponding handler, authorization path, and verification gate
is ready.
