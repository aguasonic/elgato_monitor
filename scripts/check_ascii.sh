#!/bin/bash
# Check for non-ASCII characters in source code files.
# Usage: ./scripts/check_ascii.sh [root_dir]
#
# Exits with code 1 if non-ASCII characters are found in source code files.
# Exits with code 0 if all source code files are pure ASCII.
#
# Documentation files (.md) are NOT checked - they may contain author-placed
# unicode (e.g., emoji).

set -euo pipefail

ROOT="${1:-.}"

# Source code extensions to check
SOURCE_EXTS="cpp h hpp c go rs toml pkl txt mm m plist"

# Directories to exclude
EXCLUDE_DIRS=(.git .junie target build node_modules Testing)

found=0

# Find all source code files and check for non-ASCII characters
while IFS= read -r -d '' file; do
    # Check if file contains any non-ASCII bytes
    if LC_ALL=C grep -q '[^[:ascii:]]' "$file" 2>/dev/null; then
        echo "ERROR: Non-ASCII characters found in: $file"
        found=1
    fi
done < <(find "$ROOT" \
    \( -name '.git' -o -name '.junie' -o -name 'target' -o -name 'build' -o -name 'node_modules' -o -name 'Testing' \) -prune -o \
    \( -name '*.cpp' -o -name '*.h' -o -name '*.hpp' -o -name '*.c' -o -name '*.go' -o -name '*.rs' \
       -o -name '*.toml' -o -name '*.pkl' -o -name '*.txt' \
       -o -name '*.mm' -o -name '*.m' -o -name '*.plist' \
       -o -name 'CMakeLists.txt' -o -name 'Makefile' \) \
    -type f -print0)

if [ "$found" -eq 1 ]; then
    exit 1
fi

echo "OK: All source code files are pure ASCII"
exit 0
