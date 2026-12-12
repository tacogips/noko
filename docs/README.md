# noko documentation

See [JSON output compatibility for 1.0](compatibility-1.0.md) for the list envelope changes.

See [Platform support and plugin integrity for 1.0](platform-support.md) for the verification tiers (1.0 supports macOS arm64 non-root only; Linux is planned for 1.1) and the plugin signing deferral.

## Install

The Homebrew release catalog names the core formulas `noko` and `noko-ai-agents`. Once the project tap is available, install the desired formula with Homebrew, for example:

```sh
brew install noko
```

Plugin formulas are independently packaged; choose the least-privileged tool needed. The formula names in the release catalog are:

- `noko`
- `noko-ai-agents`
- `noko-x-reader`
- `noko-x-writer`
- `noko-gmail-reader`
- `noko-gmail-sender`
- `noko-gmail-draft`
- `noko-gmail-threads`
- `noko-gmail-message-box`
- `noko-google-service-reader`
- `noko-google-service-writer`
- `noko-google-service-admin`
- `noko-google-service-deleter`
- `noko-google-service-auth`
- `noko-google-analytics-reader`
- `noko-google-analytics-writer`
- `noko-google-analytics-admin`
- `noko-google-docs-reader`
- `noko-google-docs-writer`
- `noko-google-sheet-reader`
- `noko-google-sheet-writer`
- `noko-google-drive-reader`
- `noko-google-drive-writer`
- `noko-google-calendar-reader`
- `noko-google-calendar-writer`
- `noko-google-marketing-reader`
- `noko-google-marketing-writer`
- `noko-google-marketing-deleter`
- `noko-google-marketing-admin`
- `noko-google-document-ocr-reader`
- `noko-google-document-ocr-writer`
- `noko-google-document-ocr-deleter`
- `noko-google-document-ocr`
- `noko-notion-reader`
- `noko-notion-writer`
- `noko-youtube-reader`
- `noko-youtube`
- `noko-wrike-reader`
- `noko-wrike-writer`
- `noko-wrike-admin`
- `noko-apple`
- `noko-apple-reader`
- `noko-s3`
- `noko-web`
- `noko-webhooky`
- `noko-anydoc`
- `noko-pdf`
- `noko-pdf-reader`
- `noko-resend-reader`
- `noko-resend-writer`
- `noko-thread-reader`
- `noko-thread-writer`
- `noko-instagram-reader`
- `noko-instagram-writer`
- `noko-meta-marketing-reader`
- `noko-meta-marketing-writer`
- `noko-meta-marketing-deleter`
- `noko-meta-marketing-trusted-head-broker`
- `noko-tiktok-business-reader`
- `noko-tiktok-business-writer`

## Quick start

Run `noko --help` to discover commands and `noko <command> --help` for options. Run `noko --skill` or `noko <command> --skill` (including standalone nested subcommands such as `noko workflow show --skill`) to print the compile-time embedded Agent Skill markdown (`skills/noko*/SKILL.md`) offline with zero config, database, filesystem, or network side effects. For workflow syntax and execution, see [Workflow authoring](workflow-authoring.md). Individual tools expose their own help.

## Guides and command reference

- [Agent Skills](../skills/noko/SKILL.md)
- [AI agents](ai-agents.md)
- [noko commands](commands/noko.md)
- [Workflow authoring](workflow-authoring.md)
- [Plugin trust](plugin-trust.md)
- [Contributing](../CONTRIBUTING.md)
