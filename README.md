# Multi-Account Switcher for Claude Code

A simple tool to manage and switch between multiple Claude Code accounts on macOS, Linux, and WSL.

## Features

- **Multi-account management**: Add, remove, and list Claude Code accounts
- **Quick switching**: Switch between accounts with simple commands
- **Cross-platform**: Works on macOS, Linux, and WSL
- **Secure storage**: Uses system keychain (macOS) or gpg-encrypted files (Linux/WSL)
- **Settings preservation**: Only switches authentication -- your themes, settings, and preferences remain unchanged
- **Atomic operations**: File writes use temp+rename pattern to prevent data loss
- **Signal handling**: Graceful cleanup on interruption during account switch
- **Symlink protection**: Refuses to operate on symlinked credential or config files

## Installation

Download the script directly:

```bash
curl -O https://raw.githubusercontent.com/ming86/cc-account-switcher/main/ccswitch.sh
chmod +x ccswitch.sh
```

## Usage

### Basic Commands

```bash
# Add current account to managed accounts
./ccswitch.sh --add-account

# List all managed accounts
./ccswitch.sh --list

# Switch to next account in sequence
./ccswitch.sh --switch

# Switch to specific account by number or email
./ccswitch.sh --switch-to 2
./ccswitch.sh --switch-to user2@example.com

# Remove an account
./ccswitch.sh --remove-account user2@example.com

# Show help
./ccswitch.sh --help
```

### First Time Setup

1. **Log into Claude Code** with your first account (make sure you're actively logged in)
2. Run `./ccswitch.sh --add-account` to add it to managed accounts
3. **Log out** and log into Claude Code with your second account
4. Run `./ccswitch.sh --add-account` again
5. Now you can switch between accounts with `./ccswitch.sh --switch`
6. **Important**: After each switch, restart Claude Code to use the new authentication

> **What gets switched:** Only your authentication credentials change. Your themes, settings, preferences, and chat history remain exactly the same.

## Requirements

- Bash 4.4+
- `jq` (JSON processor)
- `gpg` (Linux/WSL only, for credential encryption)

### Installing Dependencies

**macOS:**

```bash
brew install jq
```

**Ubuntu/Debian:**

```bash
sudo apt install jq gnupg
```

**Fedora/RHEL:**

```bash
sudo dnf install jq gnupg2
```

## How It Works

The switcher stores account authentication data separately:

- **macOS**: Credentials in Keychain (via stdin, not CLI args), OAuth info in `~/.claude-switch-backup/`
- **Linux**: gpg-encrypted credentials and OAuth info in `~/.claude-switch-backup/` with restricted permissions
- **WSL**: Same as Linux, with additional security warnings about Windows-side visibility

When switching accounts, it:

1. Backs up the current account's authentication data
2. Restores the target account's authentication data
3. Updates Claude Code's authentication files
4. All writes are atomic (temp file + rename)

## Security Notes

- **macOS**: Credentials stored in macOS Keychain; passed via stdin to avoid process table exposure
- **Linux**: Credentials encrypted with gpg (AES-256); stored with 600 file permissions in 700 directories
- **WSL**: Same encryption as Linux; a warning is displayed about Windows-side filesystem access via `\\wsl$\`
- All file operations use atomic writes (temp file + mv) to prevent corruption
- Email-derived file paths are sanitized against path traversal
- Symlinked credential and config files are rejected
- `umask 077` is set at script entry to ensure restrictive default permissions
- External tools resolved to absolute paths to prevent supply chain attacks

See [SECURITY.md](SECURITY.md) for the full threat model and security design.

## Platform-Specific Notes

### macOS

- Uses macOS Keychain for credential storage
- Requires no additional encryption tools
- Credentials never appear in process table

### Linux

- Requires `gpg` for credential encryption
- Credentials encrypted with AES-256 symmetric encryption
- File permissions (600) and directory permissions (700) as secondary protection

### WSL

- Same security model as Linux
- **Warning**: Windows processes can access WSL files via `\\wsl$\` -- be aware of Windows-side security
- A warning is displayed on first use to inform users of this risk

## Troubleshooting

### If a switch fails

- Check that you have accounts added: `./ccswitch.sh --list`
- Verify Claude Code is closed before switching
- Try switching back to your original account

### If you can't add an account

- Make sure you're logged into Claude Code first
- Check that you have `jq` installed
- On Linux/WSL, verify `gpg` is installed: `gpg --version`
- Verify you have write permissions to your home directory

### If Claude Code doesn't recognize the new account

- Make sure you restarted Claude Code after switching
- Check the current account: `./ccswitch.sh --list` (look for "(active)")

## Cleanup/Uninstall

To stop using this tool and remove all data:

1. Note your current active account: `./ccswitch.sh --list`
2. Remove the backup directory: `rm -rf ~/.claude-switch-backup`
3. Delete the script: `rm ccswitch.sh`

Your current Claude Code login will remain active.

## License

MIT License - see LICENSE file for details
