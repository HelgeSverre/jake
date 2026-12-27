---
title: Installation
description: How to install Jake on your system.
---

## Homebrew (macOS / Linux)

```bash
brew install helgesverre/tap/jake
```

Upgrade later with `brew upgrade helgesverre/tap/jake`. Covers macOS and Linux on Intel and Apple Silicon / ARM64.

## Quick Install Script

```bash
curl -fsSL jakefile.dev/install.sh | sh
```

This downloads the latest release binary for your platform (Linux, macOS).

### Environment Variables

- `JAKE_VERSION` - Install a specific version (default: latest)
- `JAKE_INSTALL` - Installation directory (default: `~/.local/bin`)

To self-update an existing standalone install later, run:

```bash
jake upgrade
```

## From Source

Requires [Zig](https://ziglang.org/) 0.15.x (0.15.2+):

```bash
git clone https://github.com/HelgeSverre/jake.git
cd jake
zig build -Doptimize=ReleaseFast
```

The binary is at `zig-out/bin/jake`. Copy it to your PATH:

```bash
cp zig-out/bin/jake ~/.local/bin/
# or
sudo cp zig-out/bin/jake /usr/local/bin/
```

## Pre-built Binaries

Download from [GitHub Releases](https://github.com/HelgeSverre/jake/releases) for:

- Linux (x86_64, aarch64)
- macOS (x86_64, aarch64/Apple Silicon)
- Windows (x86_64)

## Verify Installation

```bash
jake --version
```

## Shell Completions

Jake supports shell completions for bash, zsh, and fish:

```bash
# Print completion script to stdout
jake --completions bash
jake --completions zsh
jake --completions fish

# Auto-install to your shell config
jake --completions --install

# Alias:
jake --install
```

## Uninstall

```bash
jake --completions --uninstall  # Remove completions and config
# Alias:
jake --uninstall
rm ~/.local/bin/jake
```

## Next Steps

- [Quick Start Guide](/docs/quick-start/)
