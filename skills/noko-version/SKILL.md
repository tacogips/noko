---
name: noko-version
description: Print the installed Noko version.
---

# noko version

## Usage

`noko version`, `noko --version`, and `noko -V` print the version. These bypass Stage B configuration admission. Example: `noko version`.

## Exit codes

`0` success; `2` invalid arguments. `noko version --skill` bypasses configuration admission and has no runtime side effects.
