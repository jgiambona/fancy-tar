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

# Print a directory to use as PATH that has every command on PATH except the ones named
path_without() {
  local hidden=" $* " dir="$PWD/$TMP/path-without-$(echo "$@" | tr ' ' '-')" entry cmd name
  mkdir -p "$dir"
  local IFS=:
  for entry in $PATH; do
    for cmd in "$entry"/*; do
      name=${cmd##*/}
      case "$hidden" in *" $name "*) continue ;; esac
      [ -x "$cmd" ] && [ ! -e "$dir/$name" ] && ln -s "$cmd" "$dir/$name"
    done
  done
  echo "$dir"
}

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

# 5. Test writing to a device (/dev/null), with and without --force:
#    no overwrite or rename handling, no size errors
for flag in "" "--force"; do
  devnull_status=0
  devnull_out=$($SCRIPT "$TMP/sample.txt" -o /dev/null $flag 2>&1 </dev/null) || devnull_status=$?
  if [ "$devnull_status" -ne 0 ] \
    || echo "$devnull_out" | grep -qE "syntax error|unary operator|Overwriting|already exist|Output file exists" \
    || ! echo "$devnull_out" | grep -q "Archive size: n/a" \
    || [ ! -c /dev/null ]; then
    echo "❌ Device output test failed (${flag:-no flag})"
    echo "$devnull_out"
    FAILED=1
  fi
done

# 6. Test a device output with an option that needs a regular file is refused
while IFS='|' read -r opts expected; do
  devnull_status=0
  devnull_out=$($SCRIPT "$TMP/sample.txt" -o /dev/null $opts 2>&1 </dev/null) || devnull_status=$?
  if [ "$devnull_status" -eq 0 ] || ! echo "$devnull_out" | grep -q -- "cannot be used with: $expected"; then
    echo "❌ Device output option conflict test failed ($opts)"
    echo "$devnull_out"
    FAILED=1
  fi
done <<'EOF'
--hash|--hash
--zip|--zip
--7z|--7z
--split-size=1M|--split-size
--password=x|encryption
--encrypt=openssl|encryption
--manifest tree|--manifest
--verify|--verify
EOF

# 7. Test a FIFO the user owns is written to as a stream and the reader gets the archive
mkfifo "$TMP/pipe"
cat "$TMP/pipe" > "$TMP/pipe.out" &
reader_pid=$!
fifo_status=0
fifo_out=$($SCRIPT "$TMP/sample.txt" -o "$TMP/pipe" --force 2>&1 </dev/null) || fifo_status=$?
# A reader still blocked here means the FIFO was replaced, not written to: stop it, don't hang
sleep 1
kill "$reader_pid" 2>/dev/null || true
wait "$reader_pid" 2>/dev/null || true
if [ "$fifo_status" -ne 0 ] || [ ! -p "$TMP/pipe" ] || ! tar -tf "$TMP/pipe.out" >/dev/null 2>&1; then
  echo "❌ FIFO output test failed"
  echo "$fifo_out"
  FAILED=1
fi

# 8. Test a symlink to a device: trusted as a stream when the user owns the link,
#    renamed around (not written through) when someone else does. The second case needs
#    root to give the link away, so it only runs as root.
ln -s /dev/null "$TMP/link.tar.gz"
link_out=$($SCRIPT "$TMP/sample.txt" -o "$TMP/link.tar.gz" 2>&1 </dev/null) || true
if [ ! -L "$TMP/link.tar.gz" ] || [ -e "$TMP/link_1.tar.gz" ] || ! echo "$link_out" | grep -q "Archive size: n/a"; then
  echo "❌ Own symlinked device output test failed"
  echo "$link_out"
  FAILED=1
fi
if [ "$(id -u)" -eq 0 ] && id nobody >/dev/null 2>&1; then
  ln -s /dev/null "$TMP/planted.tar.gz"
  chown -h nobody "$TMP/planted.tar.gz"
  $SCRIPT "$TMP/sample.txt" -o "$TMP/planted.tar.gz" </dev/null >/dev/null 2>&1 || true
  if [ ! -L "$TMP/planted.tar.gz" ] || [ ! -f "$TMP/planted_1.tar.gz" ] || [ ! -c /dev/null ]; then
    echo "❌ Planted symlinked device output test failed"
    FAILED=1
  fi
fi

# 9. Test stdout is refused as an output (status messages would corrupt the archive)
stdout_status=0
stdout_out=$($SCRIPT "$TMP/sample.txt" -o /dev/stdout 2>&1 </dev/null) || stdout_status=$?
if [ "$stdout_status" -eq 0 ] || ! echo "$stdout_out" | grep -q "Cannot write the archive to '/dev/stdout'"; then
  echo "❌ Stdout output test failed"
  FAILED=1
fi

# 10. Test a dangling symlink at the output path: followed when the user owns it,
#     never written through when someone else does (renamed around, or removed by --force).
#     The second case needs root to give the link away, so it only runs as root.
ln -s "$PWD/$TMP/own-target.tar.gz" "$TMP/own-link.tar.gz"
$SCRIPT "$TMP/sample.txt" -o "$TMP/own-link.tar.gz" </dev/null >/dev/null 2>&1 || true
if [ ! -L "$TMP/own-link.tar.gz" ] || [ ! -f "$TMP/own-target.tar.gz" ]; then
  echo "❌ Own dangling symlink output test failed"
  FAILED=1
fi
# A rename never lands on a symlink, even the user's own (runs everywhere)
echo "old" > "$TMP/rc.tar.gz"
ln -s "$PWD/$TMP/rc-target" "$TMP/rc_1.tar.gz"
$SCRIPT "$TMP/sample.txt" -o "$TMP/rc.tar.gz" </dev/null >/dev/null 2>&1 || true
if [ -e "$TMP/rc-target" ] || [ ! -f "$TMP/rc_2.tar.gz" ]; then
  echo "❌ Rename candidate symlink test failed"
  FAILED=1
fi
if [ "$(id -u)" -eq 0 ] && id nobody >/dev/null 2>&1; then
  for flag in "" "--force"; do
    rm -f "$TMP/dangling.tar.gz" "$TMP/dangling_1.tar.gz" "$TMP/dangling-target"
    ln -s "$PWD/$TMP/dangling-target" "$TMP/dangling.tar.gz"
    chown -h nobody "$TMP/dangling.tar.gz"
    # A symlink at the first rename candidate is skipped too
    ln -s "$PWD/$TMP/dangling-target" "$TMP/dangling_1.tar.gz"
    chown -h nobody "$TMP/dangling_1.tar.gz"
    $SCRIPT "$TMP/sample.txt" -o "$TMP/dangling.tar.gz" $flag </dev/null >/dev/null 2>&1 || true
    if [ -e "$TMP/dangling-target" ]; then
      echo "❌ Foreign dangling symlink output test failed (${flag:-no flag}): wrote through the link"
      FAILED=1
    elif [ -z "$flag" ] && [ ! -f "$TMP/dangling_2.tar.gz" ]; then
      echo "❌ Foreign dangling symlink output test failed: no renamed archive"
      FAILED=1
    elif [ -n "$flag" ] && [ ! -f "$TMP/dangling.tar.gz" ]; then
      echo "❌ Foreign dangling symlink output test failed (--force): no archive"
      FAILED=1
    fi
  done
  # A name with a space and glob characters is matched literally, so --force removes the link
  ln -s "$PWD/$TMP/space-target" "$TMP/my out[1].tar.gz"
  chown -h nobody "$TMP/my out[1].tar.gz"
  $SCRIPT "$TMP/sample.txt" -o "$TMP/my out[1].tar.gz" --force </dev/null >/dev/null 2>&1 || true
  if [ -e "$TMP/space-target" ] || [ -L "$TMP/my out[1].tar.gz" ] || [ ! -f "$TMP/my out[1].tar.gz" ]; then
    echo "❌ Foreign dangling symlink with spaces test failed"
    FAILED=1
  fi
else
  echo "ℹ️  Skipped foreign-owner symlink tests (need root to give a link to 'nobody')"
fi

# 11. Test --zip with an extensionless name reports and writes the .zip file zip creates
if command -v zip >/dev/null 2>&1; then
  zip_out=$($SCRIPT "$TMP/sample.txt" --zip -o "$TMP/zipout" 2>&1 </dev/null) || true
  if [ ! -f "$TMP/zipout.zip" ] || ! echo "$zip_out" | grep -q "Archive created successfully: $TMP/zipout.zip"; then
    echo "❌ Extensionless --zip output test failed"
    echo "$zip_out"
    FAILED=1
  fi
else
  echo "ℹ️  Skipped extensionless --zip test (zip not installed)"
fi

# 12. Test a password never reaches a tool's command line (visible to other users in ps)
#     or the --debug output, and the archive opens with the password that was given.
#     Shims on PATH log the arguments each tool is started with.
secret="pw-$$-Secret"
printf '%s\n' "$secret" > "$TMP/key.txt"
shim_dir="$PWD/$TMP/shims"
argv_log="$PWD/$TMP/argv.log"
mkdir -p "$shim_dir"
for tool in 7z zip gpg openssl; do
  real=$(command -v "$tool") || continue
  cat > "$shim_dir/$tool" <<EOF
#!/bin/bash
echo "$tool \$*" >> "$argv_log"
exec "$real" "\$@"
EOF
  chmod +x "$shim_dir/$tool"
done
gnupg_enc=$(mktemp -d)
gnupg_dec=$(mktemp -d)
# name|fancy-tar options|file written|command that must open it with the key file
while IFS='|' read -r name opts written check; do
  # A password zip is made by 7z, and checked with unzip
  needs="$name"
  [ "$name" = "zip" ] && needs="zip 7z unzip"
  missing=""
  for tool in $needs; do
    command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
  done
  if [ -n "$missing" ]; then
    echo "ℹ️  Skipped $name password test (not installed:$missing)"
    continue
  fi
  : > "$argv_log"
  pw_status=0
  pw_out=$(PATH="$shim_dir:$PATH" GNUPGHOME="$gnupg_enc" $SCRIPT "$TMP/sample.txt" $opts \
    --key-file "$TMP/key.txt" --debug -o "$TMP/$written" 2>&1 </dev/null) || pw_status=$?
  written="$TMP/$written"
  [ "$name" = "gpg" ] && written="$written.gpg"
  if [ "$pw_status" -ne 0 ] || [ ! -s "$argv_log" ] || grep -qF -- "$secret" "$argv_log" \
    || echo "$pw_out" | grep -qF -- "$secret" \
    || ! (cd "$TMP" && GNUPGHOME="$gnupg_dec" KEY=key.txt PW="$secret" ARCHIVE="$(basename "$written")" bash -c "$check") >/dev/null 2>&1; then
    echo "❌ Password handling test failed ($name)"
    sed "s/$secret/<secret>/g" "$argv_log"
    FAILED=1
  fi
done <<'EOF'
openssl|--encrypt=openssl|pw-ossl.tar.gz|openssl enc -d -aes-256-cbc -pbkdf2 -in "$ARCHIVE" -pass "file:$KEY" | tar -tzf -
gpg|--encrypt=gpg|pw-gpg.tar.gz|gpg --batch --pinentry-mode loopback --passphrase-file "$KEY" -d "$ARCHIVE" | tar -tzf -
7z|--7z --verify|pw.7z|7z t -p"$PW" "$ARCHIVE"
zip|--zip|pw.zip|unzip -P "$PW" -t "$ARCHIVE"
EOF
for home in "$gnupg_enc" "$gnupg_dec"; do
  GNUPGHOME="$home" gpgconf --kill gpg-agent >/dev/null 2>&1 || true
  rm -rf "$home"
done
# Without 7z, a password zip falls back to zip -P with a warning, and still opens with the password
if command -v zip >/dev/null 2>&1 && command -v unzip >/dev/null 2>&1; then
  nozip_out=$(PATH="$(path_without 7z)" $SCRIPT "$TMP/sample.txt" --zip --key-file "$TMP/key.txt" \
    -o "$TMP/pw-no7z.zip" 2>&1 </dev/null) || true
  if ! echo "$nozip_out" | grep -q "7z is not installed" \
    || ! unzip -P "$secret" -t "$TMP/pw-no7z.zip" >/dev/null 2>&1; then
    echo "❌ Password zip without 7z test failed"
    echo "$nozip_out"
    FAILED=1
  fi
else
  echo "ℹ️  Skipped password zip without 7z test (needs zip and unzip)"
fi
# The password is piped one line at a time, so a line break in it is refused, not cut short
nl_status=0
nl_out=$($SCRIPT "$TMP/sample.txt" --encrypt=openssl --password "$(printf 'a\nb')" -o "$TMP/nl.tar.gz" 2>&1 </dev/null) || nl_status=$?
if [ "$nl_status" -eq 0 ] || ! echo "$nl_out" | grep -q "line break" || [ -e "$TMP/nl.tar.gz" ]; then
  echo "❌ Password with a line break test failed"
  echo "$nl_out"
  FAILED=1
fi

# Final cleanup
cleanup
echo
[ "$FAILED" -eq 0 ] && echo "✅ All tests passed!" || echo "⚠️ Some tests failed"
exit "$FAILED"
