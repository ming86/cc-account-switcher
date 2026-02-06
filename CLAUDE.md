# fork/ -- Bash Implementation

This submodule contains `ccswitch.sh`, the bash implementation of the multi-account switcher for Claude Code.

## Bash Conventions

- Script starts with `#!/usr/bin/env bash` and `set -euo pipefail`
- All functions use `snake_case`
- Local variables declared with `local` keyword
- Constants use `readonly`
- All variable expansions double-quoted
- Use `[[ ]]` for test expressions
- Use `$(...)` for command substitution
- ShellCheck clean (zero warnings)
- Arrays populated with `mapfile`/`readarray`, not word-splitting

## Function Naming

- Commands: `cmd_<name>` (e.g., `cmd_add_account`, `cmd_switch`)
- Internal helpers: descriptive snake_case (e.g., `perform_switch`, `read_credentials`)
- Validation: `validate_<thing>` (e.g., `validate_json`, `validate_email`)
- Predicates: `is_<thing>` or `<thing>_exists` (e.g., `is_claude_running`, `account_exists`)

## Security Requirements

- Credentials must never appear in CLI arguments (process table exposure)
- Pass credentials via stdin or file descriptors
- Set `umask 077` before creating any files
- Check all file paths are not symlinks before read/write
- Sanitize email-derived path components (reject `/`, `..`, null bytes)
- Use atomic write pattern (temp file + `mv`) for all file modifications
- Zero out credential variables after use: `var=""; unset var`
- Add trap handlers for SIGINT/SIGTERM to clean up temp files and credential variables
- Resolve external tools (`jq`) to absolute paths at startup

## Testing

- Framework: BATS (Bash Automated Testing System)
- Tests in `tests/` directory
- Helpers: `bats-support`, `bats-assert`, `bats-file`
- All tests run without real credentials or network access
- Mock platform-specific commands (`security`, `gpg`) for cross-platform test coverage
- Test both success and failure paths for all credential operations
