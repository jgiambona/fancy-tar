#!/bin/bash

# Exit on error
set -e

# Get version from VERSION file
VERSION=$(cat VERSION)

echo "Updating version to $VERSION..."

# Edit file $1 with the sed arguments that follow. BSD and GNU sed take -i differently, so
# the result is written back through a temporary file (with cat, keeping the file's mode).
sed_in_place() {
    local file="$1"
    shift
    sed "$@" "$file" > "$file.tmp" && cat "$file.tmp" > "$file" && rm -f "$file.tmp"
}

# Update fancy-tar.spec if it exists
if [ -f fancy-tar.spec ]; then
    sed_in_place fancy-tar.spec "s/^Version:.*/Version:        $VERSION/"
    echo "✓ Updated fancy-tar.spec"
fi

# Update debian/changelog if it exists
if [ -f debian/changelog ]; then
    # Get current date in RFC format
    CURRENT_DATE=$(date -R)
    
    # Create new changelog entry
    cat > debian/changelog.new << EOF
fancy-tar ($VERSION-1) unstable; urgency=medium

  * Release v$VERSION
  * Update version and changelog

 -- $(git config user.name) <$(git config user.email)>  $CURRENT_DATE

EOF
    
    # Append the existing entries whole (each needs its "fancy-tar (X) ..." header line)
    cat debian/changelog >> debian/changelog.new
    
    # Replace the original file
    mv debian/changelog.new debian/changelog
    echo "✓ Updated debian/changelog"
else
    echo "⚠ Skipping debian/changelog update (file not found)"
fi

# Update docs/fancy-tar.1 if it exists
if [ -f docs/fancy-tar.1 ]; then
    # Write the format the release workflow's version check reads (6th field = version)
    sed_in_place docs/fancy-tar.1 "s/^\.TH FANCY-TAR 1 .*/.TH FANCY-TAR 1 \"$(date +%Y-%m-%d)\" \"$VERSION\" \"$VERSION\"/"
    # Update all usage examples and the VERSION section to the new version
    # This matches only a version right after 'fancy-tar ' (examples must not start with a digit)
    sed_in_place docs/fancy-tar.1 -E "s/(fancy-tar )([0-9]+\.[0-9]+\.[0-9]+)/\\1$VERSION/g"
    # Update the VERSION section (e.g. 'fancy-tar 1.8.5' on its own line)
    sed_in_place docs/fancy-tar.1 -E "s/^(fancy-tar )[0-9]+\.[0-9]+\.[0-9]+/\\1$VERSION/"
    echo "✓ Updated docs/fancy-tar.1 (all version numbers)"
fi

# Update scripts/fancy_tar_progress.sh
if [ -f scripts/fancy_tar_progress.sh ]; then
    sed_in_place scripts/fancy_tar_progress.sh "s/^VERSION=.*/VERSION=\"$VERSION\"/"
    echo "✓ Updated scripts/fancy_tar_progress.sh"
fi

# Update docs/FUTURE.md if it exists
if [ -f docs/FUTURE.md ]; then
    # (a backslash and a newline put a newline in the replacement, in BSD and GNU sed)
    sed_in_place docs/FUTURE.md "s/^## \[Unreleased\].*/## [Unreleased]\\
\\
## [$VERSION] - $(date +%Y-%m-%d)/"
    echo "✓ Updated docs/FUTURE.md"
fi

# Update version in README.md (-E: BSD sed reads \+ in a basic expression as a literal +)
if [ -f README.md ]; then
    sed_in_place README.md -E -e "s/version-[0-9]+\.[0-9]+\.[0-9]+/version-$VERSION/g" \
              -e "s/v[0-9]+\.[0-9]+\.[0-9]+\/fancy-tar_[0-9]+\.[0-9]+\.[0-9]+/v$VERSION\/fancy-tar_$VERSION/g" \
              -e "s/v[0-9]+\.[0-9]+\.[0-9]+\/fancy-tar-[0-9]+\.[0-9]+\.[0-9]+/v$VERSION\/fancy-tar-$VERSION/g" \
              -e "s/fancy-tar_[0-9]+\.[0-9]+\.[0-9]+/fancy-tar_$VERSION/g" \
              -e "s/fancy-tar-[0-9]+\.[0-9]+\.[0-9]+/fancy-tar-$VERSION/g" \
              -e "s/\[version [0-9]+\.[0-9]+\.[0-9]+\]/[version $VERSION]/g"
    echo "✓ Updated README.md"
fi

# Verify version consistency
echo ""
echo "🔍 Verifying version consistency..."
VERSION_FILES=(
    "VERSION:$VERSION"
    "fancy-tar.spec:$(grep '^Version:' fancy-tar.spec | awk '{print $2}' 2>/dev/null || echo 'not found')"
    "debian/changelog:$(head -n1 debian/changelog | cut -d' ' -f2 | tr -d '()' | cut -d'-' -f1 2>/dev/null || echo 'not found')"
    "docs/fancy-tar.1:$(grep '\.TH FANCY-TAR' docs/fancy-tar.1 | awk '{print $6}' | tr -d '"' 2>/dev/null || echo 'not found')"
    "scripts/fancy_tar_progress.sh:$(grep '^VERSION=' scripts/fancy_tar_progress.sh | cut -d'"' -f2 2>/dev/null || echo 'not found')"
    "README.md:$(grep -oE 'badge/version-[0-9]+\.[0-9]+\.[0-9]+' README.md | head -n1 | cut -d- -f2 | grep . || echo 'not found')"
)

# A missed update fails the script, so it is not shipped unnoticed
consistent=true
for file_version in "${VERSION_FILES[@]}"; do
    file="${file_version%:*}"
    found_version="${file_version#*:}"
    
    if [ "$found_version" = "$VERSION" ]; then
        echo "✅ $file: $found_version"
    else
        echo "❌ $file: expected $VERSION, found $found_version"
        consistent=false
    fi
done

echo ""
if [ "$consistent" != true ]; then
    echo "Version update incomplete: fix the files marked ❌."
    exit 1
fi
echo "Version update complete!" 