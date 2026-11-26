#!/bin/bash
# ASCII normalization script for elgato_monitor project.
# Usage: ./scripts/normalize_ascii.sh [root_dir]
#
# Normalizes source code files to pure ASCII. Documentation files get
# typographical unicode replaced (em dashes, curly quotes) but retain
# author-placed expressive unicode (e.g., emoji).

set -euo pipefail

ROOT="${1:-.}"

# Source code extensions (strict ASCII required)
SOURCE_EXTS=(cpp h hpp c go rs toml pkl txt mm m plist)

# Files without standard extensions that are source code
SOURCE_FILES=(CMakeLists.txt Makefile)

# Directories to exclude
EXCLUDE_DIRS=(.git .junie target build node_modules Testing)

modified=0

# Find all text files and normalize them
while IFS= read -r -d '' file; do
    # Determine if this is a source code file
    is_source=0
    basename_file="$(basename "$file")"
    # Check if file matches source file names (e.g., CMakeLists.txt, Makefile)
    for sf in "${SOURCE_FILES[@]}"; do
        if [ "$basename_file" = "$sf" ]; then
            is_source=1
            break
        fi
    done
    # Check if file has a source code extension
    if [ "$is_source" -eq 0 ]; then
        ext="${file##*.}"
        for se in "${SOURCE_EXTS[@]}"; do
            if [ "$ext" = "$se" ]; then
                is_source=1
                break
            fi
        done
    fi

    # Apply typographical replacements using perl (handles UTF-8 reliably)
    perl -i -pe '
        s/\x{2014}/--/g;   # Em dash -> double hyphen
        s/\x{2013}/-/g;    # En dash -> hyphen
        s/\x{201C}/"/g;    # Left double quote -> straight quote
        s/\x{201D}/"/g;    # Right double quote -> straight quote
        s/\x{2018}/'"'"'/g;    # Left single quote -> straight quote
        s/\x{2019}/'"'"'/g;    # Right single quote -> straight quote
        s/\x{2026}/.../g;  # Ellipsis -> three periods
        s/\x{2192}/->/g;   # Right arrow -> ->
    ' "$file"

    # For source code files, also strip any remaining non-ASCII characters
    if [ "$is_source" -eq 1 ]; then
        # Remove any remaining non-ASCII bytes
        if LC_ALL=C grep -q '[^[:ascii:]]' "$file" 2>/dev/null; then
            LC_ALL=C tr -d '\128-\377' < "$file" > "${file}.tmp" && mv "${file}.tmp" "$file"
        fi
    fi

    # Check if file was modified (compare with git)
    if ! git diff --quiet "$file" 2>/dev/null; then
        modified=$((modified + 1))
        echo "Modified: $file"
    fi
done < <(find "$ROOT" \
    \( -name '.git' -o -name '.junie' -o -name 'target' -o -name 'build' -o -name 'node_modules' -o -name 'Testing' \) -prune -o \
    -type f -print0)

echo ""
echo "Total files modified: $modified"
