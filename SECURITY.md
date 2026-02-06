# Security Model

## Threat Model

### Credential Theft

| Threat | Vector | Mitigation |
|--------|--------|------------|
| Process table snooping | `security -w` exposes credentials in `ps` output | Pass credentials via stdin/fd, not CLI args |
| Plaintext file access | Same-user processes can read `~/.claude/.credentials.json` | gpg encryption on Linux/WSL; Keychain on macOS |
| Shell memory persistence | Credential variables persist after use | Zero out and unset variables; trap handlers |
| Core dump exposure | Crash dumps may contain credential data | Variable cleanup reduces window |

### Symlink Attacks

| Threat | Vector | Mitigation |
|--------|--------|------------|
| Credential redirection | Replace credential file with symlink to attacker-controlled path | Check `[[ -L path ]]` before all reads/writes; refuse symlinks |
| Config redirection | Replace config file with symlink | Same symlink check on all paths |
| Backup directory hijack | Replace backup dir with symlink to exfiltrate data | Validate directory is not a symlink |

### Supply Chain

| Threat | Vector | Mitigation |
|--------|--------|------------|
| Malicious jq binary | Attacker places trojan `jq` earlier in `$PATH` | Resolve `jq` to absolute path at startup; validate location |
| Dependency confusion | Wrong version of `jq` with different behavior | Pin expected behavior; validate outputs |

### Race Conditions

| Threat | Vector | Mitigation |
|--------|--------|------------|
| Interrupted switch | SIGINT during `perform_switch` leaves inconsistent state | Trap handlers; atomic writes; rollback on failure |
| TOCTOU on file checks | File changes between check and use | Minimize window; use atomic operations |
| Concurrent script execution | Two instances modifying same files | File locking on sequence.json (future) |

## Platform-Specific Security

### macOS

- **Credential storage**: macOS Keychain via `security` command
- **Protection level**: Keychain is encrypted at rest; access control via macOS authorization
- **Known issue**: `security -w` flag exposes credential in process table (Finding #1)
- **Post-fix**: Credentials passed via stdin to `security` commands

### Linux

- **Credential storage**: gpg-encrypted files in `~/.claude-switch-backup/credentials/`
- **Protection level**: Symmetric gpg encryption + file permissions (600) + directory permissions (700)
- **Pre-fix state**: Plaintext JSON files with 600 permissions only (Finding #2)
- **Encryption**: `gpg --symmetric --cipher-algo AES256` with passphrase derived from system identity

### WSL (Windows Subsystem for Linux)

- **Credential storage**: Same as Linux (gpg-encrypted)
- **Additional risk**: Windows processes can access WSL filesystem via `\\wsl$\` path
- **Mitigation**: Display security warning on first use (Finding #9)
- **Recommendation**: Users should be aware that Windows-side malware can access WSL files

## Security Design Decisions

1. **stdin over CLI args**: Credentials must never appear as command-line arguments. All credential transfer uses stdin or file descriptors.

2. **umask 077**: Set at script entry to ensure all created files/directories are owner-only by default.

3. **No symlinks**: The script refuses to operate on symlinked credential or config files. This prevents symlink-based redirection attacks.

4. **Atomic writes**: All file modifications use a temp-file-then-rename pattern to prevent data loss from interruptions.

5. **Credential lifetime**: Credential variables are zeroed and unset immediately after use. Trap handlers ensure cleanup on unexpected exit.

6. **Absolute tool paths**: External tools like `jq` are resolved to absolute paths at startup to prevent PATH-based supply chain attacks.

7. **Path sanitization**: Email addresses used in file paths are validated to reject traversal characters (`/`, `..`, null bytes).

## Reporting Vulnerabilities

If you discover a security vulnerability in cc-account-switcher, please report it responsibly:

1. **Do not** open a public GitHub issue for security vulnerabilities
2. Contact the maintainer privately via GitHub Security Advisories
3. Include a description of the vulnerability, reproduction steps, and potential impact
4. Allow reasonable time for a fix before public disclosure
