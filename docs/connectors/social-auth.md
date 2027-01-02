# Account authorization for native social connectors

The X, YouTube, Threads, Instagram, TikTok Business, Google Marketing, Google
Analytics and Meta Marketing family hosts use private account aliases. Use an
explicit account and role when the family exposes its `auth` commands. Start
with `noko connector FAMILY auth --help`.

| Command under `auth` | Purpose |
| --- | --- |
| `login --account ALIAS --role ROLE` | Approve the account policy and sign in or deliberately import a private credential |
| `status --account ALIAS --role ROLE` | Report the selected account's local lifecycle state |
| `refresh --account ALIAS --role ROLE` | Request a new generation when the provider and credential support refresh |
| `logout --account ALIAS --role ROLE` | Revoke local access for the observed login |

Use `reader` and `writer` only where the family supports them. In Google
Marketing the role includes a product, such as `google-ads:reader` or
`admob:writer`. Instagram distinguishes `reader` for Instagram login and
`facebook:reader` for Facebook login. Request a different alias for each
role. Google Ads accounts with identical OAuth scopes still have distinct
reader, writer, deleter and admin roles.

The owner-approved policy identifies the provider account and client, exact
role, approved operations and targets, credential origin, permitted file
roots, and limits. Supply the credential through the private input channel
offered by the family. Google login gives a link to open manually and accepts
the callback on the same machine. Run account management outside saved
workflows. Keep credentials, OAuth codes and webhook secrets out of arguments
and workflow definitions.

For example, a private X account named `xr` could be approved for
`account_me` and then used with
`noko connector x account_me --account xr --grant account_me --select id`.
That grant cannot be used for `posts` or a different family. An Ads reader
alias cannot authorize a write. A TikTok grant still requires the requested
advertiser to appear in the approved account policy. An auxiliary application
or signing credential has its own checked audience and binding.

After a refresh, replacement, rejection or logout, a previously prepared
approval can no longer dispatch. After restoring the account, prepare and
approve the operation against its current login and generation. A local
status command does not contact the provider. Family hosts supply the separate
confirmation, approval and recovery rules for their effects.
