# Scripts Directory

Utility scripts for development and CI/CD operations.

## Available Scripts

### `build-app.sh`

Builds `Clio.app` from the command line (no Xcode UI) into
`.build/derived/Build/Products/<config>/`. Ad-hoc signs the app, falling back
to unsigned if no signing identity exists. Prints the app path on success;
build errors are extracted from the log.

```bash
./scripts/build-app.sh
CONFIG=Release ./scripts/build-app.sh
```

Requires the whisper framework, bundled models and anonymizer model to exist —
see the README section “Bygg og kjør lokalt”. Full logs land in
`.build/logs/build-app-*.log`.

### `install-local.sh`

Builds and installs Clio as a local app in `/Applications` (or
`~/Applications`), preserving the sandbox container across reinstalls. Local,
ad-hoc-signed install only — for distribution use `archive.sh`.

```bash
./scripts/install-local.sh
CONFIG=Debug ./scripts/install-local.sh
```

### `build-whisper-framework.sh`

Builds and installs the gitignored macOS arm64 Whisper framework required
by Xcode, using the pinned upstream revision. Requires Xcode and CMake.
Run from any directory:

```bash
./scripts/build-whisper-framework.sh
```

See [the framework setup guide](../Frameworks/README.md) for details.

### `verify-setup.sh`

Verifies project setup is complete and working:
- Python version check (3.9+)
- Virtual environment status
- Dependencies installed (pytest, pre-commit)
- Pre-commit hooks installed
- Tests directory exists

**Usage:**
```bash
./scripts/verify-setup.sh
```

### `verify-ci.sh`

Checks GitHub Actions CI status for a branch:
- Lists recent workflow runs
- Shows pass/fail status
- Provides commands to watch specific runs

**Usage:**
```bash
./scripts/verify-ci.sh [branch-name]
# Default: current branch
```

**Prerequisites:** GitHub CLI (`gh`) must be installed and authenticated.

## Adding New Scripts

1. Create script in this directory
2. Add shebang: `#!/bin/bash`
3. Make executable: `chmod +x scripts/your-script.sh`
4. Add documentation to this README
5. Test on fresh clone if possible

## Common Patterns

### Exit on Error
```bash
set -e  # Exit immediately if a command fails
```

### Check for Dependencies
```bash
if ! command -v gh &> /dev/null; then
    echo "❌ GitHub CLI (gh) not installed"
    exit 1
fi
```

### Color Output
```bash
RED='\033[0;31m'
GREEN='\033[0;32m'
NC='\033[0m'  # No Color
echo -e "${GREEN}✅ Success${NC}"
```
