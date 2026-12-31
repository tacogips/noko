package x

// Integration publishes this text with the corresponding authorized routes.
WRITER_HELP :: `X Writer
  noko connector x OP --account ALIAS --grant OP --arguments JSON --select FIELDS --plan
  Repeat the same invocation with --apply INTENT --confirm DIGEST.
  Use OP --account ALIAS --grant OP --status INTENT to check an existing intent.

  graphql query DOCUMENT accepts one supported mutation and its selection.
  A JSON DOCUMENT envelope may contain query and optional variables.
  Use the canonical operation name for --grant, including with a GraphQL alias.

  update_stream_rules with dryRun:true requires --grant rules.validate.
  Validation takes no plan, apply, confirm, correlation or status options.
  With dryRun:false or no dryRun, use --grant update_stream_rules and approval.

  Select ok for an OpenAPI result. Selecting payload requires private output.
  Encrypted chat inputs use approved private references. Attachment inputs need
  exact file grants and the related upload grants for the selected account.
  Check status before taking any further action on a pending upload.`
