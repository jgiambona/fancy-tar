#!/bin/bash
set -e

echo "🔧 Running fancy-tar test suite..."

FAILED=0
TMP=test-tmp
SCRIPT=./scripts/fancy_tar_progress.sh

# Function to clean up test files
cleanup() {
    rm -rf "$TMP"
    rm -f test.tar.gz test.tar.bz2 test.tar.xz test.7z test.zip test.tar.gz.sha256
}

# Ensure cleanup happens even on script exit
trap cleanup EXIT

# Initial cleanup
cleanup

mkdir -p "$TMP"
echo "Test file" > "$TMP/sample.txt"

# 1. Test --version
if ! $SCRIPT --version | grep -q "fancy-tar"; then
  echo "❌ Version test failed"
  FAILED=1
fi

# 2. Test tar.gz archive
$SCRIPT "$TMP/sample.txt" -o "$TMP/test.tar.gz"
if [ ! -f "$TMP/test.tar.gz" ]; then
  echo "❌ Archive creation failed"
  FAILED=1
fi

# 3. Test --hash
$SCRIPT "$TMP/sample.txt" -o "$TMP/test2.tar.gz" --hash
if [ ! -f "$TMP/test2.tar.gz.sha256" ]; then
  echo "❌ Hash generation failed"
  FAILED=1
fi

# 4. Test --self-test
if ! $SCRIPT --self-test; then
  echo "❌ Self-test failed"
  FAILED=1
fi

# 5. Test writing to a device (/dev/null): no overwrite handling, no size errors
devnull_status=0
devnull_out=$($SCRIPT "$TMP/sample.txt" -o /dev/null --force 2>&1) || devnull_status=$?
if [ "$devnull_status" -ne 0 ] \
  || echo "$devnull_out" | grep -qE "syntax error|unary operator|Overwriting|already exist" \
  || ! echo "$devnull_out" | grep -q "Archive size: n/a" \
  || [ ! -c /dev/null ]; then
  echo "❌ Device output test failed"
  echo "$devnull_out"
  FAILED=1
fi

# 6. Test a device output with an option that needs a regular file is refused
devnull_status=0
devnull_out=$($SCRIPT "$TMP/sample.txt" -o /dev/null --hash 2>&1) || devnull_status=$?
if [ "$devnull_status" -eq 0 ] || ! echo "$devnull_out" | grep -q "cannot be used with: --hash"; then
  echo "❌ Device output option conflict test failed"
  echo "$devnull_out"
  FAILED=1
fi

# Final cleanup
cleanup
echo
[ "$FAILED" -eq 0 ] && echo "✅ All tests passed!" || echo "⚠️ Some tests failed"
exit "$FAILED"
