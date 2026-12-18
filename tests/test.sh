#!/bin/bash
set -e

# Usage: bash tests/test.sh [section...]
# With section names, run only those sections; --list prints the names. A section is the code
# between "if section NAME; then" and its "fi" (left unindented); a name may have several.
# Sections share only what is set up before the first one, so each also runs by itself.
all_sections=$(sed -n 's/^if section \([a-z0-9-]*\); then$/\1/p' "$0" | awk '!seen[$0]++')
if [ "${1:-}" = --list ]; then
  echo "$all_sections"
  exit 0
fi
for arg in "$@"; do
  known=false
  for name in $all_sections; do
    [ "$name" = "$arg" ] && known=true
  done
  if [ "$known" = false ]; then
    echo "Unknown test section: $arg (bash tests/test.sh --list prints them)" >&2
    exit 2
  fi
done
only="$*"
section() {
  [ -z "$only" ] && return 0
  case " $only " in *" $1 "*) return 0 ;; esac
  return 1
}

# The tests run tar themselves, without the caller's default options
unset TAR_OPTIONS TAR_WRITER_OPTIONS TAR_READER_OPTIONS

echo "🔧 Running fancy-tar test suite${only:+ (only: $only)}..."

FAILED=0
TMP=""
SCRIPT=./scripts/fancy_tar_progress.sh
script_path="$PWD/$SCRIPT"

# Function to clean up test files
gnupg_enc=""
gnupg_dec=""
gnupg_own=""
gnupg_other=""
exfat_mount=""
# (where a test keeps copies of /etc/passwd and /etc/group, to put back however the run ends)
user_db=""
cleanup() {
    if [ -n "$user_db" ]; then
        cat "$user_db/passwd" > /etc/passwd || true
        cat "$user_db/group" > /etc/group || true
        user_db=""
    fi
    # A volume may be mounted in $TMP (on macOS), also when a Ctrl-C ended the command that
    # mounts it. Where it cannot be detached $TMP is left, as rm -rf would empty the volume.
    # (/usr/bin/stat, as GNU's may come first on PATH; another Ctrl-C would end the detach)
    [ -z "$exfat_mount" ] || trap '' INT
    [ -z "$exfat_mount" ] || hdiutil detach -force "$exfat_mount" >/dev/null 2>&1 || true
    if [ -n "$exfat_mount" ] && [ "$(/usr/bin/stat -f %d "$exfat_mount")" != "$(/usr/bin/stat -f %d "$TMP")" ]; then
        echo "⚠️  Could not detach $exfat_mount"
    else
        rm -rf "$TMP"
    fi
    exfat_mount=""
    rm -f test.tar.gz test.tar.bz2 test.tar.xz test.7z test.zip test.tar.gz.sha256
    local home
    for home in "$gnupg_enc" "$gnupg_dec" "$gnupg_own" "$gnupg_other"; do
        [ -n "$home" ] || continue
        GNUPGHOME="$home" gpgconf --kill gpg-agent >/dev/null 2>&1 || true
        rm -rf "$home"
    done
}

# Ensure cleanup happens even on script exit
trap cleanup EXIT
# (bash 3.2 can skip the EXIT trap on Ctrl-C without this. No trap on TERM: the EXIT trap runs
# at once without one, but only after the command in progress with one.)
trap 'exit 130' INT

# Initial cleanup
cleanup

# A directory of its own, so runs at the same time do not remove each other's files; readable,
# because run as root some tests use it as nobody
TMP=$(mktemp -d test-tmp.XXXXXX)
chmod 755 "$TMP"
echo "Test file" > "$TMP/sample.txt"
# zip will not split below 64 KB; random data does not compress
head -c 200000 /dev/urandom > "$TMP/random.bin"
de_locale=$(locale -a 2>/dev/null | grep -iE '^de_DE\.utf-?8$' | head -n 1 || true)
# Separate GnuPG homes, so a passphrase cached while encrypting cannot satisfy the check. The
# first is the default, so no test uses the caller's own.
gnupg_enc=$(mktemp -d)
gnupg_dec=$(mktemp -d)
export GNUPGHOME="$gnupg_enc"

# Check a .sha256 file ($1) with sha256sum or shasum, whichever this machine has (fancy-tar
# needs neither in particular)
sha_check() {
  # (macOS's sha256sum -c passes an empty file)
  [ -s "$1" ] || return 1
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -c "$1"
  else
    shasum -a 256 -c "$1"
  fi
}

# Print a directory to use as PATH that has every command on PATH except the ones named
path_without() {
  local hidden=" $* " dir="$PWD/$TMP/path-without-$(echo "$@" | tr ' ' '-')" entry cmd name links
  mkdir -p "$dir"
  local IFS=:
  for entry in $PATH; do
    links=()
    for cmd in "$entry"/*; do
      name=${cmd##*/}
      case "$hidden" in *" $name "*) continue ;; esac
      [ -x "$cmd" ] && [ ! -e "$dir/$name" ] && links+=("$cmd")
    done
    # (as few ln as ARG_MAX allows: one for each command took seconds)
    [ "${#links[@]}" -eq 0 ] || printf '%s\0' "${links[@]}" | xargs -0 sh -c 'ln -s "$@" "$0"' "$dir/"
  done
  echo "$dir"
}
# Print the tools missing for a password test: a password zip is made by 7z, checked with unzip
missing_for() {
  local tool missing=""
  for tool in $1 $([ "$1" = zip ] && echo "7z unzip"); do
    command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
  done
  echo "$missing"
}
# Wait until file $1 has something in it, for at most $2 seconds
wait_for() {
  local i
  for ((i = 0; i < $2 * 10; i++)); do
    [ -s "$1" ] && return 0
    sleep 0.1
  done
}

if section basic; then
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
fi

# Run a command (after $1, the number of seconds it may take) with stdin a pipe that stays
# open but is never written to (as some CI runners and editors give), so a wait for input
# hangs rather than reading end-of-file. (macOS script will not take a FIFO as stdin.) The
# command runs in its own process group, and the whole group is stopped if it takes longer,
# so a hung child stops too and nothing is left holding the suite's output open. Exits with
# the command's status, or 124 on timeout.
with_watchdog() {
  perl -e '
    my $secs = shift;
    pipe(my $r, my $w) or die "pipe: $!\n";
    my $pid = fork() // die "fork: $!\n";
    if (!$pid) {
      setpgrp(0, 0);
      close $w;
      open(STDIN, "<&", $r) or die "stdin: $!\n";
      close $r;
      exec @ARGV or die "$ARGV[0]: $!\n";
    }
    close $r;
    setpgrp($pid, $pid);
    $SIG{ALRM} = sub {
      print STDERR "Timed out after $secs seconds: @ARGV\n";
      kill "TERM", -$pid; sleep 2; kill "KILL", -$pid;
      exit 124;
    };
    alarm $secs;
    waitpid($pid, 0);
    exit($? & 127 ? 128 + ($? & 127) : $? >> 8);
  ' "$@"
}

if section self-test; then
# 4. Test --self-test with stdin open but never written to, so that waiting for input in the
#    self-test itself would hang, and then on a terminal, where a case that prompts would
#    hang. The watchdog stops either after 300 seconds. Without perl there is no watchdog,
#    so stdin is /dev/null instead and a wait for input is not caught, and the terminal run
#    is skipped.
self_test_status=0
if command -v perl >/dev/null 2>&1; then
  with_watchdog 300 $SCRIPT --self-test || self_test_status=$?
else
  echo "ℹ️  Running the self-test without a watchdog (needs perl), with stdin from /dev/null"
  $SCRIPT --self-test </dev/null || self_test_status=$?
fi
if [ "$self_test_status" -ne 0 ]; then
  echo "❌ Self-test failed (status $self_test_status)"
  FAILED=1
fi
if command -v perl >/dev/null 2>&1 && command -v script >/dev/null 2>&1; then
  run="$(printf '%q ' "$PWD/$SCRIPT" --self-test) > $(printf '%q' "$TMP/selftest-tty.out") 2>&1; echo \$? > $(printf '%q' "$TMP/selftest-tty.status")"
  if script --version 2>/dev/null | grep -q util-linux; then
    pty=(script -qec "$run" /dev/null)
  else
    pty=(script -q /dev/null bash -c "$run")
  fi
  with_watchdog 300 "${pty[@]}" >/dev/null 2>&1 || true
  if [ "$(cat "$TMP/selftest-tty.status" 2>/dev/null)" != 0 ] \
    || ! grep -q 'Self-test summary: [0-9]* passed, 0 failed' "$TMP/selftest-tty.out" 2>/dev/null; then
    echo "❌ Self-test on a terminal failed (status $(cat "$TMP/selftest-tty.status" 2>/dev/null))"
    tail -5 "$TMP/selftest-tty.out" 2>/dev/null
    FAILED=1
  fi
  rm -f "$TMP/selftest-tty.out" "$TMP/selftest-tty.status"
else
  echo "ℹ️  Skipped self-test on a terminal (needs perl and script)"
fi
fi

if section output; then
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
  if [ "$devnull_status" -ne 2 ] || ! echo "$devnull_out" | grep -q -- "cannot be used with: $expected"; then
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
if [ "$stdout_status" -ne 2 ] || ! echo "$stdout_out" | grep -q "Cannot write the archive to '/dev/stdout'"; then
  echo "❌ Stdout output test failed"
  FAILED=1
fi

# ...and so is stdin, under any of its names: the last command of the pipeline would open its
# own stdin, the pipe it reads from, and never end
ln -s /dev/stdin "$TMP/stdin-link"
if command -v perl >/dev/null 2>&1; then
  for stdin_name in /dev/fd/0 /dev/stdin /proc/self/fd/0 /dev//fd/0 "$TMP/stdin-link"; do
    stdin_status=0
    stdin_out=$(with_watchdog 10 $SCRIPT "$TMP/sample.txt" -n -o "$stdin_name" 2>&1) || stdin_status=$?
    if [ "$stdin_status" -ne 2 ] \
      || [[ "$stdin_out" != *"Cannot write the archive to '$stdin_name': it is fancy-tar's standard input."* ]]; then
      echo "❌ Stdin output test failed ($stdin_name: status $stdin_status)"
      FAILED=1
    fi
  done
else
  echo "ℹ️  Skipped stdin output tests (need perl)"
fi
# Another descriptor still gets the whole archive, also when stdin is the same pipe
for stdin_fd in 3 7; do
  stdin_names=$($SCRIPT "$TMP/sample.txt" -n -o "/dev/fd/$stdin_fd" 3>&1 7>&1 0>&1 >/dev/null 2>&1 \
    | tar -tf - 2>/dev/null) || stdin_names="$stdin_names (not complete)"
  if [[ "$stdin_names" != *sample.txt ]]; then
    echo "❌ Stdin output test failed (-o /dev/fd/$stdin_fd: archived '$stdin_names')"
    FAILED=1
  fi
done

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
fi

if section zip-7z-names; then
# 11. Test --zip with an extensionless name reports and writes the .zip file zip creates
if command -v zip >/dev/null 2>&1; then
  zip_out=$($SCRIPT "$TMP/sample.txt" --zip -o "$TMP/zipout" 2>&1 </dev/null) || true
  if [ ! -f "$TMP/zipout.zip" ] || ! echo "$zip_out" | grep -q "Archive created successfully: $TMP/zipout.zip"; then
    echo "❌ Extensionless --zip output test failed"
    echo "$zip_out"
    FAILED=1
  fi
  # --zip refuses a name that does not end in .zip the same way (also split, where the
  # name picked 7z or tar volumes, and with a password)
  echo old > "$TMP/zdotout"
  while IFS='|' read -r name opts; do
    ext_status=0
    ext_out=$($SCRIPT "$TMP/sample.txt" --zip $opts -o "$TMP/$name" </dev/null 2>&1) || ext_status=$?
    if [ "$ext_status" -ne 2 ] || [ -e "$TMP/$name" ] || [ -n "$(ls "$TMP/$name".* 2>/dev/null)" ] \
      || [ -n "$(ls -d "$TMP"/.fancy-tar.* 2>/dev/null)" ] \
      || ! echo "$ext_out" | grep -qF "Error: --zip writes a zip archive, so the output name must end in .zip: '$TMP/$name'"; then
      echo "❌ --zip non-.zip name test failed ($name $opts: status $ext_status)"
      echo "$ext_out" | tail -2
      FAILED=1
    fi
  done <<'EOF'
zdotout.|
extz.tar|
extz.7z|--split-size=100K
extz.tar.gz|--split-size=100K
extz.ZIP|
extzp.7z|--password=pw
EOF
  if [ "$(cat "$TMP/zdotout")" != old ]; then
    echo "❌ --zip output ending in a dot changed the file without the dot"
    FAILED=1
  fi
  # --zip with a .zip name, or none, still writes a zip
  rm -f "$TMP/zok.zip" "$TMP/zbare.zip"
  zok_status=0
  $SCRIPT "$TMP/sample.txt" --zip -o "$TMP/zok.zip" </dev/null >/dev/null 2>&1 || zok_status=$?
  $SCRIPT "$TMP/sample.txt" --zip -o "$TMP/zbare" </dev/null >/dev/null 2>&1 || zok_status=$?
  # With --7z too, --7z decides: a .7z name is written
  if command -v 7z >/dev/null 2>&1; then
    $SCRIPT "$TMP/sample.txt" --zip --7z -o "$TMP/zboth.7z" </dev/null >/dev/null 2>&1 || zok_status=$?
    7z t "$TMP/zboth.7z" >/dev/null 2>&1 || zok_status=1
  fi
  # A name that is only .zip, renamed because it exists, keeps .zip (it became .zip_1)
  (cd "$TMP" && rm -f .zip _1.zip && "$OLDPWD/$SCRIPT" "$OLDPWD/$TMP/sample.txt" --zip -o .zip </dev/null >/dev/null 2>&1 \
    && "$OLDPWD/$SCRIPT" "$OLDPWD/$TMP/sample.txt" --zip --no-prompt -o .zip </dev/null >/dev/null 2>&1) || zok_status=$?
  if [ "$zok_status" -ne 0 ] || ! unzip -tq "$TMP/zok.zip" >/dev/null 2>&1 || ! unzip -tq "$TMP/zbare.zip" >/dev/null 2>&1 \
    || ! unzip -tq "$TMP/_1.zip" >/dev/null 2>&1 || [ -e "$TMP/.zip_1" ]; then
    echo "❌ --zip .zip name test failed (status $zok_status)"
    FAILED=1
  fi
  rm -f "$TMP/zok.zip" "$TMP/zbare.zip" "$TMP/zboth.7z" "$TMP/.zip" "$TMP/_1.zip" "$TMP/.zip_1"
  # With --encrypt=gpg, --zip takes a name ending in .zip.gpg: the file gpg writes from the
  # zip (--7z encrypts with 7z itself, so its name ends in .7z)
  if command -v gpg >/dev/null 2>&1; then
    rm -f "$TMP/g.zip.gpg"
    gpg_status=0
    $SCRIPT "$TMP/sample.txt" --zip --encrypt=gpg --password=pw -o "$TMP/g.zip.gpg" </dev/null >/dev/null 2>&1 || gpg_status=$?
    # Renamed because it exists, it keeps .zip.gpg (it became g.zip_1.gpg)
    $SCRIPT "$TMP/sample.txt" --zip --encrypt=gpg --password=pw --no-prompt -o "$TMP/g.zip.gpg" </dev/null >/dev/null 2>&1 \
      || gpg_status=$?
    if [ "$gpg_status" -ne 0 ] || [ ! -s "$TMP/g.zip.gpg" ] || [ -e "$TMP/g.zip.gpg.gpg" ] \
      || [ ! -s "$TMP/g_1.zip.gpg" ] || [ -e "$TMP/g.zip_1.gpg" ]; then
      echo "❌ --zip --encrypt=gpg .zip.gpg name test failed (status $gpg_status)"
      FAILED=1
    fi
    rm -f "$TMP/g.zip.gpg" "$TMP/g.zip.gpg.sha256" "$TMP/g_1.zip.gpg" "$TMP/g_1.zip.gpg.sha256" "$TMP/g.zip_1.gpg"
  fi
else
  echo "ℹ️  Skipped extensionless --zip test (zip not installed)"
fi
# p7zip 16.02 in an ASCII locale (Utf16=off) stores a name that is not ASCII garbled and
# reads such a password its own way (#69): when 7z writes the archive and a name or the
# password is not ASCII, each 7z command, and unzip reading a zip back, runs under a UTF-8
# locale where 7z says Utf16=on. With none, or with a name that is not UTF-8 (which 7z would
# refuse there), 7z runs as before and a warning says so. Shims log the LC_ALL of each 7z and
# unzip command (and its first argument) before running the real tool; the 7z shim plays
# p7zip 16.02's banner: Utf16=off unless LC_ALL names a UTF-8 locale, or always with
# U16_NEVER=1.
if command -v 7z >/dev/null 2>&1; then
  u16="$PWD/$TMP/utf16"
  rm -rf "$u16" && mkdir -p "$u16/bin" "$u16/in/d" "$u16/ascii"
  printf a > "$u16/in/d/café.txt"
  printf a > "$u16/ascii/plain.txt"
  cat > "$u16/bin/7z" <<EOF
#!/bin/bash
printf '7z|%s|%s\n' "\${LC_ALL-unset}" "\${1-}" >> "$u16/log"
if [ \$# -eq 0 ]; then
  utf16=off
  case "\${LC_ALL-}" in *.UTF-8|*.utf8) [ "\${U16_NEVER-}" = 1 ] || utf16=on ;; esac
  echo "p7zip Version 16.02 (locale=C,Utf16=\$utf16,HugeFiles=on,64 bits)"
  exit 0
fi
# With U16_MISREAD=1, a name that is not UTF-8 is read as another under a UTF-8 locale only
if [ "\${U16_MISREAD-}" = 1 ] && [ "\$1" = h ]; then
  case "\${LC_ALL-}" in *.UTF-8|*.utf8) exit 0 ;; *) exit 1 ;; esac
fi
exec $(printf %q "$(command -v 7z)") "\$@"
EOF
  if command -v unzip >/dev/null 2>&1; then
    printf '#!/bin/bash\nprintf '"'"'unzip|%%s|%%s\\n'"'"' "${LC_ALL-unset}" "${1-}" >> %q\nexec %q "$@"\n' \
      "$u16/log" "$(command -v unzip)" > "$u16/bin/unzip"
    chmod +x "$u16/bin/unzip"
  fi
  chmod +x "$u16/bin/7z"
  # é as stored: precomposed, or decomposed as macOS may give it
  u16_cafe="caf($(printf '\303\251')|e$(printf '\314\201'))\\.txt"
  # (A name that is not UTF-8 cannot be made on some file systems, such as APFS)
  u16_latin1=$(printf 'caf\351.txt')
  u16_cases="7z 7z-verify-password zip-password split split-no-7z-option password-only never"
  { printf b > "$u16/in/$u16_latin1"; } 2>/dev/null && u16_cases+=" latin1"
  for u16_case in $u16_cases; do
    rm -f "$u16/log" "$u16"/o.*
    u16_never=0 u16_src=(d) u16_dir="$u16/in" u16_out="$u16/o.7z" u16_opts=(--7z) u16_utf8=true
    case "$u16_case" in
      7z) u16_opts+=(--manifest csvhash) ;;
      7z-verify-password) u16_opts+=(--verify --password pw) ;;
      zip-password)
        command -v unzip >/dev/null 2>&1 && command -v zip >/dev/null 2>&1 || continue
        u16_opts=(--zip --password pw --manifest csv)
        u16_out="$u16/o.zip"
        ;;
      split) u16_opts+=(--split-size=1K) ;;
      split-no-7z-option) u16_opts=(--split-size=1K) ;;
      password-only) u16_dir="$u16/ascii" u16_src=(plain.txt) u16_opts+=(--password "$(printf 'caf\303\251')") ;;
      never) u16_never=1 u16_utf8=false ;;
      latin1) u16_src=(d "$u16_latin1") u16_utf8=false ;;
    esac
    u16_status=0
    u16_text=$(cd "$u16_dir" && env LC_ALL=C U16_NEVER="$u16_never" PATH="$u16/bin:$PATH" \
      "$script_path" "${u16_src[@]}" "${u16_opts[@]}" -o "$u16_out" </dev/null 2>&1) || u16_status=$?
    u16_bad=""
    grep -q '^7z|[^|]*|a$' "$u16/log" 2>/dev/null || u16_bad+=" (no 7z a)"
    if [ "$u16_utf8" = true ]; then
      # Every 7z and unzip command with arguments ran under a UTF-8 locale
      u16_bad+=$(awk -F'|' '$3 != "" && $2 !~ /(UTF-8|utf8)$/' "$u16/log" 2>/dev/null)
      echo "$u16_text" | grep -q 'not ASCII garbled' && u16_bad+=" (warned)"
      if [ "$u16_case" = 7z ]; then
        LC_ALL=C grep -Eqx "d/$u16_cafe,.*,ca978112ca1bbdcafac231b39a23dc4da786eff8147c4e72b9807785afee48bb" "$u16/o.7z.csv" 2>/dev/null \
          || u16_bad+=" (no manifest row)"
      fi
      [ "$u16_case" = 7z-verify-password ] && ! grep -q '^7z|[^|]*|t$' "$u16/log" && u16_bad+=" (no 7z t)"
      [ "$u16_case" = zip-password ] && ! grep -q '^unzip|' "$u16/log" && u16_bad+=" (no unzip)"
    else
      # Every 7z command ran in the C locale, as before, and a warning says names are garbled
      u16_bad+=$(awk -F'|' '$3 != "" && $2 != "C"' "$u16/log" 2>/dev/null)
      echo "$u16_text" | grep -q 'not ASCII garbled' || u16_bad+=" (no warning)"
    fi
    if [ "$u16_status" -ne 0 ] || [ -n "$u16_bad" ]; then
      echo "❌ p7zip Utf16=off test failed ($u16_case: status $u16_status, $(printf %q "$u16_bad"))"
      echo "$u16_text" | tail -3
      FAILED=1
    fi
  done
  # A password typed at the prompt is read after the run starts: the locale is chosen then,
  # and --debug's trace must not show the password it reads. script gives the run a terminal
  # and repeats the answer until the run ends.
  if command -v script >/dev/null 2>&1 && command -v perl >/dev/null 2>&1; then
    u16_secret="u16-$$-caf$(printf '\303\251')"
    # Run with options $2 and so on, output $1 and that password
    u16_typed() {
      local run pty out="$1"
      shift
      rm -f "$u16/log" "$u16"/o.* "$u16/typed.out" "$u16/typed.status"
      run="cd $(printf %q "$u16/ascii") && env LC_ALL=C U16_NEVER=0 U16_MISREAD=${U16_MISREAD-} PATH=$(printf %q "$u16/bin:$PATH") $(printf '%q ' "$script_path" plain.txt --7z --encrypt "$@" -o "$out") > $(printf %q "$u16/typed.out") 2>&1; echo \$? > $(printf %q "$u16/typed.status")"
      # (In bash: script may run sh, which does not know the $'...' of printf %q)
      printf '%s\n' "$run" > "$u16/typed.sh"
      run="bash $(printf %q "$u16/typed.sh")"
      if script --version 2>/dev/null | grep -q util-linux; then
        pty=(script -qec "$run" /dev/null)
      else
        pty=(script -q /dev/null bash -c "$run")
      fi
      U16_SECRET="$u16_secret" perl -e '$| = 1; $SIG{PIPE} = sub { exit }; for (1..120) { select(undef, undef, undef, 0.5); print "$ENV{U16_SECRET}\n" }' \
        | perl -e 'alarm 60; exec @ARGV' "${pty[@]}" >/dev/null 2>&1 || true
    }
    u16_typed "$u16/o.7z" --debug
    u16_bad=""
    [ "$(cat "$u16/typed.status" 2>/dev/null)" = 0 ] || u16_bad+=" (status $(cat "$u16/typed.status" 2>/dev/null))"
    grep -q '^7z|[^|]*|a$' "$u16/log" 2>/dev/null || u16_bad+=" (no 7z a)"
    u16_bad+=$(awk -F'|' '$3 != "" && $2 !~ /(UTF-8|utf8)$/' "$u16/log" 2>/dev/null)
    LC_ALL=C grep -aqF "u16-$$-caf" "$u16/typed.out" 2>/dev/null && u16_bad+=" (password in the output)"
    # The trace was on, and is on again after the check (start_time is set just after it)
    LC_ALL=C grep -aq '^+* *start_time=' "$u16/typed.out" 2>/dev/null || u16_bad+=" (no trace after the check)"
    if [ -n "$u16_bad" ]; then
      echo "❌ p7zip Utf16=off test failed (typed password: $(printf %q "$u16_bad"))"
      FAILED=1
    fi
    # An output path 7z reads as another name only in the locale chosen then is refused (#137)
    mkdir "$u16/typed"
    for u16_opts in --no-recurse --split-size=1K; do
      U16_MISREAD=1 u16_typed "$u16/typed/$(printf 'x\351.7z')" "$u16_opts"
      u16_bad=""
      [ "$(cat "$u16/typed.status" 2>/dev/null)" = 2 ] || u16_bad+=" (status $(cat "$u16/typed.status" 2>/dev/null))"
      grep -q 'another place than the output path' "$u16/typed.out" 2>/dev/null || u16_bad+=" (message)"
      grep -q '^7z|[^|]*|a$' "$u16/log" 2>/dev/null && u16_bad+=" (7z a was run)"
      grep -qF "/typed/x\\351.7z'" "$u16/typed.out" 2>/dev/null || u16_bad+=" (path)"
      # The check before the password was typed let it pass, and the one after it did not
      [ "$(sed -n 's/^7z|\(.*\)|h$/\1/p' "$u16/log" | sed 's/.*[uU][tT][fF].*/UTF-8/' | tr '\n' ' ')" = "C UTF-8 " ] || u16_bad+=" (checks)"
      [ -z "$(ls -A "$u16/typed")" ] || u16_bad+=" (something was left)"
      if [ -n "$u16_bad" ]; then
        echo "❌ p7zip Utf16=off test failed (typed password, $u16_opts, output not UTF-8:$u16_bad)"
        FAILED=1
      fi
    done
    # After the prompt too, a path with .. is checked as 7z gets it, by its full path (#166):
    # l\351/s/.. is the ASCII real/sub. (Not where such a name cannot be made, as on macOS.)
    mkdir -p "$u16/real/sub/s" "$u16/real/split/s"
    if ln -s "$u16/real/sub" "$u16/typed/$(printf 'l\351')" 2>/dev/null \
      && ln -s "$u16/real/split" "$u16/typed/$(printf 's\351')"; then
      for u16_opts in --no-recurse --split-size=1K; do
        u16_link=$(printf 'l\351') u16_want=o.7z
        [ "$u16_opts" = --no-recurse ] || u16_link=$(printf 's\351') u16_want="o.7z.001 o.7z.parts.txt"
        U16_MISREAD=1 u16_typed "$u16/typed/$u16_link/s/../o.7z" "$u16_opts"
        u16_bad=""
        [ "$(cat "$u16/typed.status" 2>/dev/null)" = 0 ] || u16_bad+=" (status $(cat "$u16/typed.status" 2>/dev/null))"
        [ "$(ls -A "$(cd "$u16/typed/$u16_link" && pwd -P)" | tr '\n' ' ')" = "$u16_want s " ] || u16_bad+=" (not just the archive was written)"
        [ "$(ls -A "$u16/typed" | LC_ALL=C sort | LC_ALL=C tr '\n' ' ')" = "$(printf 'l\351 s\351 ')" ] || u16_bad+=" (something was left)"
        if [ -n "$u16_bad" ]; then
          echo "❌ p7zip Utf16=off test failed (typed password, $u16_opts, output path with ..:$u16_bad)"
          FAILED=1
        fi
      done
    fi
  else
    echo "ℹ️  Skipped p7zip Utf16=off typed password test (needs perl and script)"
  fi
  rm -rf "$u16"
else
  echo "ℹ️  Skipped p7zip Utf16=off test (7z not installed)"
fi

# 11b. Test --7z with an extensionless name writes, checks and reports the .7z file 7z creates:
#      an existing one is renamed around, not added to
if command -v 7z >/dev/null 2>&1; then
  sevenz_out=$($SCRIPT "$TMP/sample.txt" --7z -o "$TMP/sevenout" 2>&1 </dev/null) || true
  if [ ! -f "$TMP/sevenout.7z" ] || ! echo "$sevenz_out" | grep -q "Archive created successfully: $TMP/sevenout.7z"; then
    echo "❌ Extensionless --7z output test failed"
    echo "$sevenz_out"
    FAILED=1
  fi
  if [ -f "$TMP/sevenout.7z" ]; then
    before=$(cksum < "$TMP/sevenout.7z")
    sevenz_out=$($SCRIPT "$TMP/sample.txt" --7z -o "$TMP/sevenout" 2>&1 </dev/null) || true
    if [ "$(cksum < "$TMP/sevenout.7z")" != "$before" ] || [ ! -f "$TMP/sevenout_1.7z" ] \
      || ! echo "$sevenz_out" | grep -q "Archive created successfully: $TMP/sevenout_1.7z"; then
      echo "❌ Extensionless --7z existing output test failed"
      echo "$sevenz_out"
      FAILED=1
    fi
  fi
  # --force replaces an existing name.7z rather than adding to it
  echo marker > "$TMP/marker.txt"
  (cd "$TMP" && 7z a forced.7z marker.txt >/dev/null)
  $SCRIPT "$TMP/sample.txt" --7z --force -o "$TMP/forced" </dev/null >/dev/null 2>&1 || true
  if 7z l "$TMP/forced.7z" 2>/dev/null | grep -q marker.txt || ! 7z l "$TMP/forced.7z" 2>/dev/null | grep -q sample.txt; then
    echo "❌ Extensionless --7z --force test failed"
    FAILED=1
  fi
  # Files written beside it, and --verify, use the .7z name
  side_out=$($SCRIPT "$TMP/sample.txt" --7z --hash --manifest csv --verify -o "$TMP/side" 2>&1 </dev/null) || true
  if [ ! -f "$TMP/side.7z.sha256" ] || [ ! -f "$TMP/side.7z.csv" ] || [ -e "$TMP/side.sha256" ] || [ -e "$TMP/side.csv" ] \
    || ! sha_check "$TMP/side.7z.sha256" >/dev/null 2>&1; then
    echo "❌ Extensionless --7z sidecar test failed"
    echo "$side_out" | tail -5
    FAILED=1
  fi
  # --split-size makes 7z volumes, not a tar split
  head -c 300000 /dev/urandom > "$TMP/split7.bin"
  $SCRIPT "$TMP/split7.bin" --7z --split-size=100K -o "$TMP/sp7" </dev/null >/dev/null 2>&1 || true
  if [ ! -f "$TMP/sp7.7z.001" ] || ! 7z t "$TMP/sp7.7z.001" >/dev/null 2>&1 || [ -e "$TMP/sp7.ab" ]; then
    echo "❌ Extensionless --7z split test failed"
    FAILED=1
  fi
  # --7z refuses a name that does not end in .7z, before writing anything: one ending in a
  # dot, another format's extension, or an uppercase .7Z (the split code goes by .7z), also
  # with --zip or --split-size. A file at the name without the dot is left alone.
  echo old > "$TMP/dotout"
  while IFS='|' read -r name opts; do
    ext_status=0
    ext_out=$($SCRIPT "$TMP/sample.txt" --7z $opts -o "$TMP/$name" </dev/null 2>&1) || ext_status=$?
    if [ "$ext_status" -ne 2 ] || [ -e "$TMP/$name" ] || [ -n "$(ls "$TMP/$name".* 2>/dev/null)" ] \
      || [ -n "$(ls -d "$TMP"/.fancy-tar.* 2>/dev/null)" ] \
      || ! echo "$ext_out" | grep -qF "Error: --7z writes a 7z archive, so the output name must end in .7z: '$TMP/$name'"; then
      echo "❌ --7z non-.7z name test failed ($name $opts: status $ext_status)"
      echo "$ext_out" | tail -2
      FAILED=1
    fi
  done <<'EOF'
dotout.|
ext7.zip|--password=pw
ext7.tar|
ext7.7Z|
ext7z.zip|--zip --password=pw
ext7s.zip|--split-size=100K
EOF
  if [ "$(cat "$TMP/dotout")" != old ]; then
    echo "❌ --7z output ending in a dot changed the file without the dot"
    FAILED=1
  fi
  # A name that is only .7z ends in .7z, so it is written
  bare_status=0
  (cd "$TMP" && "$OLDPWD/$SCRIPT" "$OLDPWD/$TMP/sample.txt" --7z -o .7z </dev/null >/dev/null 2>&1) || bare_status=$?
  if [ "$bare_status" -ne 0 ] || ! 7z t "$TMP/.7z" >/dev/null 2>&1; then
    echo "❌ --7z bare .7z name test failed (status $bare_status)"
    FAILED=1
  fi
  rm -f "$TMP/.7z"
  # What --7z writes is 7z, and with a password its files are encrypted with AES, and its
  # headers too (-mhe=on): without the password the names cannot be listed, and none is stored
  # in the clear. Also for a split 7z, and the manifest still lists the files.
  for aes_case in "|aes.7z|aes.7z" "--split-size=100K|aess.7z|aess.7z.001"; do
    aes_opts=${aes_case%%|*}
    aes_rest=${aes_case#*|}
    aes_name=${aes_rest%%|*}
    aes_first=${aes_rest#*|}
    rm -f "$TMP/$aes_name"*
    aes_status=0
    $SCRIPT "$TMP/sample.txt" --7z $aes_opts --password=pw --manifest txt -o "$TMP/$aes_name" </dev/null >/dev/null 2>&1 \
      || aes_status=$?
    aes_list=$(7z l -slt -ppw "$TMP/$aes_first" </dev/null 2>/dev/null) || aes_status=1
    if [ "$aes_status" -ne 0 ] || ! echo "$aes_list" | grep -qx 'Type = 7z' \
      || ! echo "$aes_list" | grep -q '^Method = .*7zAES' || ! echo "$aes_list" | grep -q '^Path = .*sample\.txt$' \
      || 7z l -slt -pwrong "$TMP/$aes_first" </dev/null >/dev/null 2>&1 || grep -q sample "$TMP/$aes_first" \
      || ! grep -q 'sample\.txt' "$TMP/$aes_name.txt" 2>/dev/null; then
      echo "❌ --7z AES test failed ($aes_name: status $aes_status)"
      FAILED=1
    fi
    rm -f "$TMP/$aes_name"*
  done
else
  echo "ℹ️  Skipped extensionless --7z test (7z not installed)"
fi
fi

if section split; then
# 11c. Test the printed command that opens split parts works as pasted, for a name with a
#      space and glob characters, and does not take in the .sha256 or part lists: it runs
#      in a copy of the parts and their sidecar files (gzip -t fails on anything joined after
#      the parts). The manifest gives the same command. For zip, the name has a *, which 7z
#      must not take as a wildcard: a decoy archive it would match sits beside the parts.
#      A second run with the same name is renamed around the existing parts.
while IFS='|' read -r opts name hint_start check; do
  if [ -n "$opts" ] && ! command -v 7z >/dev/null 2>&1; then
    echo "ℹ️  Skipped split $opts hint test (7z not installed)"
    continue
  fi
  if [ "$opts" = "--zip" ] && ! command -v zip >/dev/null 2>&1; then
    echo "ℹ️  Skipped split zip hint test (zip not installed)"
    continue
  fi
  split_out=$(cd "$TMP" && "$OLDPWD/$SCRIPT" random.bin $opts --split-size=64K --hash --manifest txt -o "$name" 2>&1 </dev/null) || true
  hint=$(echo "$split_out" | grep -m1 "^   $hint_start" | sed 's/^   //')
  # zip parts are .z01, .z02, ..., so copy by the name without its last extension
  rm -rf "$TMP/open" && mkdir "$TMP/open" && { cp "$TMP/${name%.*}".* "$TMP/open/" 2>/dev/null || true; }
  if [ "$opts" = "--zip" ]; then
    echo decoy > "$TMP/decoy.txt"
    (cd "$TMP/open" && 7z a -tzip "${name/\*/X}" ../decoy.txt) >/dev/null 2>&1
  fi
  if [ -z "$hint" ] || ! (cd "$TMP/open" && bash -c "$hint" && eval "$check" && [ ! -e decoy.txt ]) </dev/null >/dev/null 2>&1 \
    || ! grep -qxF -- "$([ -n "$opts" ] && echo "To extract:" || echo "To reassemble:") $hint" "$TMP/$name.txt" 2>/dev/null; then
    echo "❌ Split reassembly hint test failed (${opts:-tar}): $hint"
    FAILED=1
  fi
  # 7z names every part, the first .001; the others keep the archive name for one part
  first="$TMP/$name"
  [ "$opts" = "--7z" ] && first="$TMP/$name.001"
  before=$(cksum < "$first" 2>/dev/null) || before=missing
  again_status=0
  again_out=$(cd "$TMP" && "$OLDPWD/$SCRIPT" random.bin $opts --split-size=64K -o "$name" 2>&1 </dev/null) || again_status=$?
  renamed="${name%%.*}_1.${name#*.}"
  [ "$opts" = "--7z" ] && renamed="$renamed.001"
  if [ "$before" = missing ] || [ "$(cksum < "$first")" != "$before" ] || [ "$again_status" -ne 0 ] \
    || ! echo "$again_out" | grep -q "Output file exists, using:" || [ ! -s "$TMP/$renamed" ]; then
    echo "❌ Split existing parts test failed (${opts:-tar})"
    echo "$again_out"
    FAILED=1
  fi
done <<'EOF'
|split out[1].tar.gz|(LC_ALL=C; cat |gzip -t combined_archive && tar -xzOf combined_archive random.bin | cmp - ../random.bin
--zip|split* out[1].zip|7z x |cmp random.bin ../random.bin
--7z|split out[1].7z|7z x |cmp random.bin ../random.bin
EOF

# With --verify, a split zip or tar archive is not verified, and the note gives the commands
# that do it, which work as given (for tar, with the test for its compression)
while IFS='|' read -r opts name; do
  if [ "$opts" = "--zip" ] && ! { command -v zip >/dev/null 2>&1 && command -v 7z >/dev/null 2>&1; }; then
    echo "ℹ️  Skipped split zip --verify note test (zip or 7z not installed)"
    continue
  fi
  rm -rf "$TMP/vnote" && mkdir "$TMP/vnote" && cp "$TMP/random.bin" "$TMP/vnote/"
  vnote_out=$(cd "$TMP/vnote" && "$OLDPWD/$SCRIPT" random.bin $opts --split-size=64K --verify -o "$name" 2>&1 </dev/null) || true
  if [ -n "$opts" ]; then
    vcmd=$(echo "$vnote_out" | sed -n 's/^   To verify integrity, run: //p')
    vok=$([[ "$vcmd" == "7z t "* ]] && (cd "$TMP/vnote" && bash -c "$vcmd") </dev/null >/dev/null 2>&1 && echo true) || true
  else
    vjoin=$(echo "$vnote_out" | grep -A1 '^   To verify integrity, first reassemble' | tail -1 | sed 's/^   //')
    vcmd=$(echo "$vnote_out" | sed -n 's/^   and then run: //p' | sed 's/ *#.*//')
    vok=$([[ "$vcmd" == "bzip2 -t combined_archive" ]] \
      && (cd "$TMP/vnote" && bash -c "$vjoin" && bash -c "$vcmd") </dev/null >/dev/null 2>&1 && echo true) || true
  fi
  if [ "$vok" != true ]; then
    echo "❌ Split --verify note test failed (${opts:-tar}): ${vjoin:+$vjoin; }$vcmd"
    FAILED=1
  fi
done <<'EOF'
--zip|v z.zip
|v z.tar.bz2
EOF
rm -rf "$TMP/vnote"

# A tar split of a single part, one of 651-676 parts (BSD split names them up to .zz), and
# (with GNU split, which goes on from .yz to .zaaa) one of more than 676 parts: the printed
# command joins exactly the parts, in bash and in zsh, which fails on a glob that matches
# nothing (and, with extendedglob, reads # in a name). Where it exists, the shell runs in a
# Czech locale, which sorts .ch after .cz
pasted_locale=$(locale -a 2>/dev/null | grep -m1 -ix 'cs_CZ.utf-\?8') || pasted_locale=C
for kb in 0 660 720; do
  if [ "$kb" -eq 720 ] && ! split --version 2>/dev/null | grep -q GNU; then
    echo "ℹ️  Skipped split test with more than 676 parts (needs GNU split)"
    continue
  fi
  rm -rf "$TMP/many" && mkdir "$TMP/many"
  head -c $((kb * 1024 + 100)) /dev/urandom > "$TMP/many/data.bin"
  many_out=$(cd "$TMP/many" && "$OLDPWD/$SCRIPT" data.bin --split-size=1K -o "many #1 out.tar.gz" 2>&1 </dev/null) || true
  hint=$(echo "$many_out" | grep -m1 "^   (LC_ALL=C; cat " | sed 's/^   //')
  for sh in bash zsh; do
    command -v "$sh" >/dev/null 2>&1 || continue
    rm -f "$TMP/many/combined_archive"
    sh_opts=""
    [ "$sh" = zsh ] && sh_opts="-o extendedglob"
    if [ -z "$hint" ] || ! (cd "$TMP/many" && LC_ALL="$pasted_locale" "$sh" $sh_opts -c "$hint" && gzip -t combined_archive \
      && tar -xzOf combined_archive data.bin | cmp -s - data.bin) </dev/null >/dev/null 2>&1; then
      echo "❌ Split reassembly hint test failed (${kb}K, $sh): $hint"
      FAILED=1
    fi
  done
  if [ "$kb" -eq 720 ] && [ "$(grep -c . "$TMP/many/many #1 out.tar.gz.parts.txt")" -le 676 ]; then
    echo "❌ Split parts list test failed: $(grep -c . "$TMP/many/many #1 out.tar.gz.parts.txt") parts listed"
    FAILED=1
  fi
done
rm -rf "$TMP/many"

# GNU split widens its suffixes by two letters at a time without end (.zaaa after .yz,
# .zzaaaa after .zyzz, .zzzaaaaa ...): a split shim renames the parts to one of each width,
# in GNU's order, and the printed command and the parts list take them all
wide_dir="$PWD/$TMP/shims-wide"
mkdir -p "$wide_dir"
cat > "$wide_dir/split" <<EOF
#!/bin/bash
$(printf '%q' "$(command -v split)") "\$@" || exit
prefix="\${@: -1}"
wide=(aa ab zaaa zzaaaa zzzaaaaa zzzaaaab zzzaaaac)
i=0
for f in "\$prefix"[a-z][a-z]; do
  mv "\$f" "\$prefix\${wide[\$i]}.tmp"
  i=\$((i + 1))
done
for f in "\$prefix"*.tmp; do
  mv "\$f" "\${f%.tmp}"
done
EOF
chmod +x "$wide_dir/split"
rm -rf "$TMP/wide" && mkdir "$TMP/wide"
head -c 6000 /dev/urandom > "$TMP/wide/data.bin"
wide_out=$(cd "$TMP/wide" && PATH="$wide_dir:$PATH" "$OLDPWD/$SCRIPT" data.bin --split-size=1K -o w.tar.gz 2>&1 </dev/null) || true
hint=$(echo "$wide_out" | grep -m1 "^   (LC_ALL=C; cat " | sed 's/^   //')
if [ ! -e "$TMP/wide/w.tar.gz.zzzaaaaa" ] || [ -z "$hint" ] \
  || ! (cd "$TMP/wide" && bash -c "$hint" && gzip -t combined_archive && tar -xzOf combined_archive data.bin | cmp -s - data.bin) \
    </dev/null >/dev/null 2>&1 \
  || [ "$(grep -c . "$TMP/wide/w.tar.gz.parts.txt")" -ne "$(ls "$TMP/wide"/w.tar.gz* | grep -vc '\.parts\.txt$')" ]; then
  echo "❌ Split with widening suffixes test failed: $hint"
  ls "$TMP/wide"
  FAILED=1
fi
rm -rf "$TMP/wide"

# A wider part left by an earlier run counts as an existing file even with no parts of the
# widths before it: renamed around without a flag, removed with --force
for flag in "" --force; do
  rm -rf "$TMP/gap" && mkdir "$TMP/gap"
  echo old > "$TMP/gap/a.tar.gz.zzaaaa"
  gap_status=0
  $SCRIPT "$TMP/sample.txt" --split-size=1K $flag -o "$TMP/gap/a.tar.gz" </dev/null >/dev/null 2>&1 || gap_status=$?
  if [ "$gap_status" -ne 0 ] \
    || { [ -z "$flag" ] && { [ ! -f "$TMP/gap/a_1.tar.gz" ] || [ "$(cat "$TMP/gap/a.tar.gz.zzaaaa")" != old ]; }; } \
    || { [ -n "$flag" ] && { [ -e "$TMP/gap/a.tar.gz.zzaaaa" ] || [ ! -f "$TMP/gap/a.tar.gz" ]; }; }; then
    echo "❌ Orphaned wider split part test failed (${flag:-no flag})"
    ls "$TMP/gap"
    FAILED=1
  fi
done
rm -rf "$TMP/gap"

# A tar split whose own name is combined_archive, however it is spelled, is joined into
# another file, not over its first part
rm -rf "$TMP/ca" && mkdir "$TMP/ca"
head -c 3000 /dev/urandom > "$TMP/ca/data.bin"
ca_out=$(cd "$TMP/ca" && "$OLDPWD/$SCRIPT" data.bin --split-size=1K -o "$PWD/combined_archive" 2>&1 </dev/null) || true
hint=$(echo "$ca_out" | grep -m1 "^   (LC_ALL=C; cat " | sed 's/^   //')
if [ -z "$hint" ] || ! (cd "$TMP/ca" && bash -c "$hint" && tar -xOf combined_archive.joined data.bin | cmp -s - data.bin) \
  </dev/null >/dev/null 2>&1; then
  echo "❌ Split named combined_archive test failed: $hint"
  FAILED=1
fi
rm -rf "$TMP/ca"

# 11c2. Test the summary of a split archive gives the size of all its parts, without errors,
#       the parts list names every part (zip's .z01, .z02, ... included), and
#       --print-filename prints each part's whole name
for opts in "" --zip --7z; do
  if [ -n "$opts" ] && ! command -v "${opts#--}" >/dev/null 2>&1; then
    echo "ℹ️  Skipped split $opts size test (${opts#--} not installed)"
    continue
  fi
  case "$opts" in --zip) ext=zip ;; --7z) ext=7z ;; *) ext=tar.gz ;; esac
  name="size ${ext%%.*}.$ext"
  size_status=0
  size_out=$(cd "$TMP" && "$OLDPWD/$SCRIPT" random.bin $opts --split-size=64K --print-filename -o "$name" 2>&1 </dev/null) || size_status=$?
  # Every file of the set, from the name without its last extension (zip's parts drop .zip)
  on_disk=0
  count=0
  printed=true
  for f in "$TMP/${name%.*}".*; do
    case "$f" in *.parts.txt|*.parts.sha256|*.sha256) continue ;; esac
    on_disk=$((on_disk + $(wc -c < "$f")))
    count=$((count + 1))
    echo "$size_out" | grep -qxF "${f#"$TMP"/}" || printed=false
  done
  listed=$(awk '{ total += $NF } END { print total + 0 }' "$TMP/$name.parts.txt" 2>/dev/null)
  # As human_readable_size gives it: kilobytes of 1000 bytes, cut to one decimal
  expected="$(awk -v kb="$(echo "scale=1; $on_disk / 1000" | bc)" 'BEGIN { printf "%.1f", kb }')KB"
  if [ "$size_status" -ne 0 ] || echo "$size_out" | grep -qE 'syntax error|unary operator' || [ "$count" -lt 2 ] \
    || [ "$listed" != "$on_disk" ] || ! echo "$size_out" | grep -qF "Archive size: $expected in $count parts" \
    || [ "$printed" = false ]; then
    echo "❌ Split archive size test failed (${opts:-tar}: status $size_status, $count parts, $on_disk bytes, $listed listed, $expected expected)"
    echo "$size_out" | grep -E 'Archive size|error|operator'
    FAILED=1
  fi
done

# 11c2b. Test human_readable_size prints n/a for what is not a number, and formats whole
#        and decimal sizes (the progress line passes a speed with decimals); whole ones
#        go to format_size
eval "$(sed -n '/^human_readable_size() {/,/^}/p; /^format_size() {/,/^}/p' "$SCRIPT")"
while IFS='|' read -r given expected; do
  got=$(human_readable_size "$given")
  if [ "$got" != "$expected" ]; then
    echo "❌ human_readable_size test failed ('$given': '$got', expected '$expected')"
    FAILED=1
  fi
done <<'EOF'
|n/a
abc|n/a
1.2.3|n/a
.|n/a
0|0B
999|999B
1000|1.0KB
1234.567|1.2KB
.5|0B
5000000000|5.0GB
EOF

# 11c3. Test zip parts past .z99 and 7z parts past .999 are listed in order, hashed and
#       counted, that --force with a one-part set replaces them all, and that a file such as
#       name.20241210 beside them is not taken for a part. p7zip holds every part open, so
#       the soft limit on open files is below the number of parts (256, macOS's default, or
#       64), for making a 7z set and for the manifest of a zip set, and the printed ulimit
#       command lets 7z test the set (#88).
for opts in --zip --7z; do
  if ! command -v "${opts#--}" >/dev/null 2>&1; then
    echo "ℹ️  Skipped wide split $opts test (${opts#--} not installed)"
    continue
  fi
  rm -rf "$TMP/wide" && mkdir -p "$TMP/wide"
  # zip's smallest part is 64K, so 107 of them; 7z takes 1K parts. The list puts the
  # archive (zip's last part, named .zip) first.
  if [ "$opts" = --zip ]; then
    head -c 7000000 /dev/urandom > "$TMP/wide/in.bin"
    split=64K dated=w.z20241210 one=w.zip limit=64 wide_manifest="--manifest txt"
    command -v 7z >/dev/null 2>&1 || wide_manifest=""
  else
    head -c 1100000 /dev/urandom > "$TMP/wide/in.bin"
    split=1K dated=w.7z.20241210 one=w.7z.001 limit=256 wide_manifest=""
  fi
  echo keep > "$TMP/wide/$dated"
  echo keep > "$TMP/wide/w.${opts#--}.20241210"
  wide_status=0
  wide_out=$(ulimit -Sn $limit; cd "$TMP/wide" && "$OLDPWD/$SCRIPT" in.bin $opts --split-size=$split --hash $wide_manifest -o "w.${opts#--}" 2>&1 </dev/null) || wide_status=$?
  if [ "$opts" = --zip ]; then
    count=$(cd "$TMP/wide" && ls | grep -v 20241210 | grep -c '^w\.z[0-9][0-9][0-9]*$') || true
    expected=$( { echo w.zip; for ((i = 1; i <= count; i++)); do printf 'w.z%02d\n' "$i"; done; } )
    count=$((count + 1))
  else
    count=$(cd "$TMP/wide" && ls | grep -v 20241210 | grep -c '^w\.7z\.[0-9][0-9][0-9]*$') || true
    expected=$(for ((i = 1; i <= count; i++)); do printf 'w.7z.%03d\n' "$i"; done)
  fi
  listed=$(sed 's/ [^ ]*$//' "$TMP/wide/w.${opts#--}.parts.txt" 2>/dev/null) || true
  if [ "$wide_status" -ne 0 ] || [ "$count" -le 100 ] || { [ "$opts" = --7z ] && [ "$count" -le 1000 ]; } \
    || [ "$listed" != "$expected" ] || ! (cd "$TMP/wide" && sha_check "w.${opts#--}.parts.sha256" >/dev/null 2>&1) \
    || [ "$(wc -l < "$TMP/wide/w.${opts#--}.parts.sha256")" -ne "$count" ] \
    || ! echo "$wide_out" | grep -q "in $count parts"; then
    echo "❌ Wide split part test failed ($opts: status $wide_status, $count parts)"
    echo "$wide_out" | grep -E 'Archive size|rror|Output file'
    FAILED=1
  fi
  rm -f "$TMP/wide/w.zip.txt"
  if [ "$opts" = --7z ] && ! (ulimit -Sn 256; cd "$TMP/wide" \
    && wide_raise=$(printf '%s\n' "$wide_out" | sed -n 's/.*first run: \(ulimit -Sn [0-9]*\))$/\1/p') \
    && [ -n "$wide_raise" ] && $wide_raise && 7z t w.7z.001 </dev/null >/dev/null 2>&1); then
    echo "❌ Wide split part test failed ($opts: 7z cannot test the set after the printed ulimit command)"
    FAILED=1
  fi
  # A set of one part over it, with --force, leaves only that part (and the dated files).
  # The zip set first loses its two-digit parts, so only its parts list names the rest; the
  # 7z set loses its parts list, so its parts are found by their numbers alone.
  # The list also names files that are not parts, which must be left alone.
  if [ "$opts" = --zip ]; then
    rm -f "$TMP/wide"/w.z[0-9][0-9]
    printf '%s\n' "w.zip.20241210 5" "in.bin 7" >> "$TMP/wide/w.zip.parts.txt"
  else
    rm -f "$TMP/wide/w.7z.parts.txt"
  fi
  wide_status=0
  wide_out=$(cd "$TMP/wide" && "$OLDPWD/$SCRIPT" in.bin $opts --split-size=100M --force -o "w.${opts#--}" 2>&1 </dev/null) || wide_status=$?
  left=$(cd "$TMP/wide" && ls | grep -vx 'in\.bin' | grep -v '\.parts\.txt$' | sort | tr '\n' ' ')
  want=$(printf '%s\n' "$one" "$dated" "w.${opts#--}.20241210" | sort -u | tr '\n' ' ')
  if [ "$wide_status" -ne 0 ] || [ "$left" != "$want" ] || [ ! -f "$TMP/wide/in.bin" ] || ! echo "$wide_out" | grep -q "in 1 part$"; then
    echo "❌ Wide split replace test failed ($opts: status $wide_status, left: $left)"
    echo "$wide_out" | grep -E 'Archive size|rror|Overwriting'
    FAILED=1
  fi
done
rm -rf "$TMP/wide"

# p7zip 16.02 cannot open a split zip whose list of files starts before its last part (#103):
# the run says so for such a set, and only then, and its manifest does too. Where 7z cannot
# open the set, the manifest cannot be made: the run fails, says why, and writes nothing. When
# 7z fails for another reason, p7zip 16.02 is not blamed. Long names make the list of "early"
# longer than a part. The third field is what a 7z that fails to list says ("": the installed 7z).
if command -v zip >/dev/null 2>&1 && command -v 7z >/dev/null 2>&1; then
  ez="$PWD/$TMP/early-zip"
  rm -rf "$ez" && mkdir -p "$ez/early" "$ez/late" "$ez/shim"
  head -c 100000 /dev/urandom > "$ez/late/big"
  cp "$ez/late/big" "$ez/early/big"
  for ez_i in {1000..1319}; do
    : > "$ez/early/$ez_i$(printf 'x%.0s' {1..196})"
  done
  printf '#!/bin/bash\n[ "$1" = l ] || exec %q "$@"\nprintf "\\n%%s\\n" "$EZ_SAYS"\nexit 2\n' "$(command -v 7z)" > "$ez/shim/7z"
  chmod +x "$ez/shim/7z"
  ez_note='p7zip 16.02 (Ubuntu 22.04) cannot open this set'
  while IFS='|' read -r ez_set ez_opts ez_says; do
    mkdir "$ez/out"
    ez_env=( )
    # (with pipefail inherited, which the check of what 7z says must not depend on)
    [ -n "$ez_says" ] && ez_env=(SHELLOPTS=braceexpand:hashall:interactive-comments:pipefail "PATH=$ez/shim:$PATH" "EZ_SAYS=$ez_says")
    ez_status=0
    ez_out=$(cd "$ez" && env "${ez_env[@]}" "$script_path" $ez_set --zip --split-size=64K $ez_opts -o out/e.zip 2>&1 </dev/null) || ez_status=$?
    # (the first case of a set, without a manifest, says whether 7z here opens it)
    if [ -z "$ez_opts" ]; then
      ez_opens=true
      (cd "$ez/out" && 7z l -spd e.zip </dev/null >/dev/null 2>&1) || ez_opens=false
    fi
    ez_want=0
    [ $ez_set = early ] && ez_want=1
    ez_ok=true
    if [ -n "$ez_opts" ] && { [ -n "$ez_says" ] || [ "$ez_opens" = false ]; }; then
      [ "$ez_status" -eq 2 ] && [ -z "$(ls -A "$ez/out")" ] || ez_ok=false
      if [[ "$ez_says" != *unknown* ]]; then
        ez_want=$((ez_want + 1))
        [[ "$ez_out" == *"for the manifest."$'\n'"   $ez_note"*$'\n'"   Or leave out --manifest"* ]] || ez_ok=false
      fi
    else
      [ "$ez_status" -eq 0 ] || ez_ok=false
      [ "$ez_opens" = true ] || [ $ez_set = early ] || ez_ok=false
      if [ -n "$ez_opts" ]; then
        [ "$(grep -cF "$ez_note" "$ez/out/e.zip.csv")" = "$ez_want" ] || ez_ok=false
        [ "$(grep -c "^$ez_set/" "$ez/out/e.zip.csv")" = "$(ls "$ez/$ez_set" | wc -l | tr -d ' ')" ] || ez_ok=false
      fi
    fi
    [ "$(printf '%s\n' "$ez_out" | grep -cF "$ez_note")" = "$ez_want" ] || ez_ok=false
    if [ "$ez_ok" != true ]; then
      echo "❌ Split zip for p7zip 16.02 test failed ($ez_set|$ez_opts|$ez_says: status $ez_status, 7z opens it: $ez_opens)"
      printf '%s\n' "$ez_out" | tail -8
      FAILED=1
    fi
    rm -rf "$ez/out"
  done <<'EOF'
early||
early|--manifest csv|
early|--manifest csv|Unexpected end of archive
early|--manifest csv|Open ERROR: Can not open the file as [zip] archive
early|--manifest csv|ERROR: e.zip : opening : unknown error
late||
late|--manifest csv|
EOF
  rm -rf "$ez"
else
  echo "ℹ️  Skipped split zip for p7zip 16.02 test (zip or 7z not installed)"
fi

# zip -sf cannot read some good split zips, so their files are counted by the end record, without
# 7z (#142). With one file of 130960 bytes and 64K parts, the list of files starts a part of its
# own; with one of 130916 only the end record does: zip gives it a wrong part number there, no 7z
# opens the set, and the run fails. A file that zip leaves out (the shim takes it off zip's list)
# is still found missing. (zip stores a .zip as it is: deflated, the same size can vary.)
if command -v zip >/dev/null 2>&1; then
  sc="$PWD/$TMP/split-count"
  rm -rf "$sc" && mkdir -p "$sc/shim" "$sc/x"
  printf '#!/bin/bash\ncase " $* " in *" -@ "*) grep -v gone | %q "$@" ;; *) exec %q "$@" ;; esac\n' \
    "$(command -v zip)" "$(command -v zip)" > "$sc/shim/zip"
  chmod +x "$sc/shim/zip"
  echo x > "$sc/gone.txt"
  sc_path=$(path_without 7z)
  while IFS='|' read -r sc_bytes sc_split sc_files sc_want sc_says; do
    mkdir "$sc/out"
    head -c "$sc_bytes" /dev/urandom > "$sc/big.zip"
    sc_status=0
    sc_out=$(cd "$sc" && PATH="$sc/shim:$sc_path" "$script_path" $sc_files --zip --split-size=$sc_split -o out/s.zip 2>&1 </dev/null) || sc_status=$?
    sc_ok=true
    [ "$sc_status" -eq "$sc_want" ] && [[ "$sc_out" == *"$sc_says"* ]] || sc_ok=false
    if [ "$sc_want" -ne 0 ]; then
      [ -z "$(ls -A "$sc/out")" ] || sc_ok=false
    elif [ "$sc_split" = 64K ]; then
      # (or this set does not test the count)
      if zip -sf "$sc/out/s.zip" </dev/null >/dev/null 2>&1; then
        sc_ok=false
        echo "zip -sf reads the set"
      fi
      # (p7zip 16.02 cannot open it)
      if command -v 7z >/dev/null 2>&1 && ! 7z 2>/dev/null </dev/null | grep 'Version 16\.02' >/dev/null; then
        7z x -y -o"$sc/x" "$sc/out/s.zip" </dev/null >/dev/null 2>&1 && cmp "$sc/big.zip" "$sc/x/big.zip" || sc_ok=false
      fi
    fi
    if [ "$sc_ok" != true ]; then
      echo "❌ Split zip count test failed ($sc_bytes|$sc_split|$sc_files: status $sc_status)"
      printf '%s\n' "$sc_out" | tail -8
      FAILED=1
    fi
    rm -rf "$sc/out"
  done <<'EOF'
130960|64K|big.zip|0|created successfully
130960|64K|big.zip gone.txt|2|zip left 1 of 2 files out
130916|64K|big.zip|2|try another --split-size
130916|65K|big.zip|0|created successfully
EOF
  rm -rf "$sc"
else
  echo "ℹ️  Skipped split zip count test (zip not installed)"
fi
# split_zip_count itself, on made-up sets: .z01 has 10 bytes, and the second and third fields are
# .z02 and .zip. H is a header in the list of files. The end record (PK 5 6) holds its own part
# number, the part where the list starts, the files listed in its part and in all, and the list's
# length and offset. R is a zip64 record with 65537 files (@ is its part number), L its locator.
(
  eval "$(sed -n '/^numbered_parts() {/,/^}/p; /^file_size() {/,/^}/p; /^little_endian() {/,/^}/p; /^split_zip_count() {/,/^}/p' "$SCRIPT")"
  H='PK\1\2'
  P='\0\0'
  L="PK\\6\\7\\2$P\\0\\4$P$P$P\\0\\3$P\\0"
  R="PK\\6\\6\\54$P$P$P\\0-\\0-\\0\\@$P\\0\\1$P\\0\\0$P$P$P\\0\\1\\0\\1$P$P\\0\\4$P$P$P\\0\\6$P$P$P\\0"
  rm -rf "$TMP/szc" && mkdir "$TMP/szc"
  printf 0123456789 > "$TMP/szc/s.z01"
  status=0
  while IFS='|' read -r name second last want; do
    printf "$second" > "$TMP/szc/s.z02"
    printf "$last" > "$TMP/szc/s.zip"
    got_status=0
    got=$(split_zip_count "$TMP/szc/s.zip" 2>&1) || got_status=$?
    if [ "$got_status:$got" != "$want" ]; then
      echo "❌ split_zip_count test failed ($name: '$got_status:$got', expected '$want')"
      status=1
    fi
  done <<EOF
list in the last part|abcdef|ab${H}%0300dPK\\5\\6\\2\\0\\2\\0\\3\\0\\3\\1\\60\\1$P\\2$P\\0$P|0:259
list in an earlier part|ab${H}|${H}PK\\5\\6\\2\\0\\1\\0\\1\\0\\2\\0\\10$P\\0\\2$P\\0$P|0:2
list recorded at the end of a part|abcdef|${H}PK\\5\\6\\2\\0\\1\\0\\1\\0\\1\\0\\4$P\\0\\6$P\\0$P|0:1
65535 files, no zip64 record|abcdef|${H}PK\\5\\6\\2\\0\\2\\0\\1\\0\\377\\377\\4$P\\0\\0$P\\0$P|0:65535
zip64|abcdef|${H}${R/@/2}${L}PK\\5\\6\\2\\0\\1\\0\\377\\377\\377\\377\\4$P\\0\\6$P\\0$P|0:65537
zip64 with another part number|abcdef|${H}${R/@/1}${L}PK\\5\\6\\2\\0\\1\\0\\377\\377\\377\\377\\4$P\\0\\6$P\\0$P|2:
another part number|ab${H}|PK\\5\\6\\1\\0\\1\\0\\1\\0\\1\\0\\4$P\\0\\2$P\\0$P|2:
wrong offset|abcdef|ab${H}PK\\5\\6\\2\\0\\2\\0\\1\\0\\1\\0\\4$P\\0\\1$P\\0$P|1:
wrong length|abcdef|ab${H}PK\\5\\6\\2\\0\\2\\0\\1\\0\\1\\0\\5$P\\0\\2$P\\0$P|1:
no header there|abcdef|abcdefPK\\5\\6\\2\\0\\2\\0\\1\\0\\1\\0\\4$P\\0\\2$P\\0$P|1:
list in a part there is none of|abcdef|${H}PK\\5\\6\\2\\0\\3\\0\\1\\0\\1\\0\\4$P\\0\\0$P\\0$P|1:
no end record|abcdef|0123456789012345678901234567|1:
too short|abcdef|PK\\5\\6|1:
EOF
  exit $status
) || FAILED=1
rm -rf "$TMP/szc"

# 11c3b. Test parts_total: the total and count of a parts list, n/a for a line without a size
eval "$(sed -n '/^parts_total() {/,/^}/p' "$SCRIPT")"
printf '' > "$TMP/parts-empty"
while IFS='|' read -r list expected; do
  if [ "$list" = EMPTY ]; then
    got=$(parts_total "$TMP/parts-empty")
  else
    got=$(printf "$list" > "$TMP/parts-list" && parts_total "$TMP/parts-list")
  fi
  if [ "$got" != "$expected" ]; then
    echo "❌ parts_total test failed ('$list': '$got', expected '$expected')"
    FAILED=1
  fi
done <<'EOF'
a.zip 1\nb.z01 2\n|3 2
a b.zip 3\n|3 1
a.zip 1\nb 123 ?\n|n/a 2
EMPTY|n/a 0
x.001 3000000000\ny.002 3000000000\n|6000000000 2
EOF
rm -f "$TMP/parts-empty" "$TMP/parts-list"
# file_size gives a file's size in bytes, and ? (which parts_total takes for no size) when it
# cannot read it
eval "$(sed -n '/^file_size() {/,/^}/p' "$SCRIPT")"
# (nothing on stderr), also when wc prints a count and then fails
wc_dir="$PWD/$TMP/shims-wc"
mkdir -p "$wc_dir"
printf '#!/bin/bash\necho 123\nexit 1\n' > "$wc_dir/wc"
chmod +x "$wc_dir/wc"
size_ok=$(file_size "$TMP/random.bin")
size_missing=$(file_size "$TMP/no-such-part" 2>&1)
size_failed=$(PATH="$wc_dir:$PATH"; file_size "$TMP/random.bin")
if [ "$size_ok" != 200000 ] || [ "$size_missing" != "?" ] || [ "$size_failed" != "?" ]; then
  echo "❌ file_size test failed ('$size_ok', '$size_missing', '$size_failed')"
  FAILED=1
fi
fi

if section tar-status; then
# 11d. Test a failing stage of the tar pipeline fails the run (exit 2) and leaves no archive,
#      while a GNU tar warning (exit 1, such as a file changed as it was read) keeps the
#      archive and exits 1. A tar shim runs the real tar, then exits as told and names itself
#      GNU tar or not; gzip, pigz, split, cat, zip and mv shims fail when told to. pv is
#      replaced by cat (or fails) for the pv path, or hidden for the path where tar
#      compresses, and --split-size takes the split path.
shim_tar_dir="$PWD/$TMP/shims-tar"
mkdir -p "$shim_tar_dir/bin" "$shim_tar_dir/pv"
# Options only GNU tar takes (--no-unquote) are dropped when the real tar is not GNU tar
real_tar_gnu=false
tar --version 2>/dev/null | grep -q 'GNU tar' && real_tar_gnu=true
cat > "$shim_tar_dir/bin/tar" <<EOF
#!/bin/bash
if [ "\$1" = --version ]; then
  [ "\$TAR_FLAVOUR" = gnu ] && echo "tar (GNU tar) 1.35" || echo "bsdtar 3.7.2"
  exit 0
fi
args=( )
for a in "\$@"; do
  [ "\$a" = --no-unquote ] && [ "$real_tar_gnu" != true ] && continue
  args+=("\$a")
done
$(printf '%q' "$(command -v tar)") "\${args[@]}" || exit
exit "\${TAR_EXIT:-0}"
EOF
# The script uses pigz for .gz when it is installed. A failing tool reads its input first,
# so the command before it is not stopped by a closed pipe; one in STOP_TOOL does not.
for tool in gzip pigz split; do
  command -v "$tool" >/dev/null 2>&1 || continue
  cat > "$shim_tar_dir/bin/$tool" <<EOF
#!/bin/bash
case "\$STOP_TOOL" in *$tool*) exit 1 ;; esac
case "\$FAIL_TOOL" in *$tool*) cat >/dev/null; exit 1 ;; esac
exec $(printf '%q' "$(command -v "$tool")") "\$@"
EOF
done
# cat cuts a stream (it has no arguments) short and fails when told to
real_cat=$(printf '%q' "$(command -v cat)")
cat > "$shim_tar_dir/bin/cat" <<EOF
#!/bin/bash
[ -n "\$CAT_FAIL" ] && [ \$# -eq 0 ] || exec $real_cat "\$@"
head -c 1024
$real_cat >/dev/null
exit 1
EOF
if command -v zip >/dev/null 2>&1; then
  printf '#!/bin/bash\n%q "$@" || exit\nexit "${ZIP_EXIT:-0}"\n' "$(command -v zip)" > "$shim_tar_dir/bin/zip"
fi
# mv fails to move the first split part into place when told to
printf '#!/bin/bash\n[ -n "$MV_FAIL_AA" ] && [[ "$1" == *.aa ]] && exit 1\nexec %q "$@"\n' "$(command -v mv)" > "$shim_tar_dir/bin/mv"
printf '#!/bin/bash\ncat\n[ -n "$PV_FAIL" ] && exit 1\nexit 0\n' > "$shim_tar_dir/pv/pv"
chmod +x "$shim_tar_dir"/bin/* "$shim_tar_dir/pv/pv"
# GNU tar runs gzip for -z; bsdtar compresses within itself, so a failing gzip cannot reach it
tar --version 2>/dev/null | grep -q 'GNU tar' && gnu_tar=true || gnu_tar=false
plain_path="$shim_tar_dir/bin:$(path_without pv)"
# Print the archive's one file (random.bin) to stdout: the parts joined when split, and
# decompressed when the name ends in .gz. Run it with pipefail, so a damaged archive fails.
archive_content() {
  if [ "$2" = split ]; then cat "$1" "$1".[a-z][a-z]; else cat "$1"; fi |
    case "$1" in *.gz) gzip -dc ;; *) cat ;; esac | tar -xOf -
}
# name|env|mode|archive extension|extra options|expect: keep (status 1, the archive kept
# whole) or fail (status 2, nothing kept)|on failure, the command the message blames
while IFS='|' read -r case_name case_env mode ext opt expect blame; do
  [ -z "$case_name" ] && continue
  [ "$case_name" = gzip-fail-plain ] && [ "$gnu_tar" = false ] && continue
  [[ "$opt" == *openssl* ]] && ! command -v openssl >/dev/null 2>&1 && continue
  case_path="$shim_tar_dir/pv:$shim_tar_dir/bin:$PATH"
  [ "$mode" = plain ] && case_path="$plain_path"
  out="$TMP/pipe-$case_name.$ext"
  extra=()
  [ "$mode" = split ] && extra=(--split-size=64K)
  [ -n "$opt" ] && extra+=($opt)
  case_status=0
  case_out=$(env PATH="$case_path" $case_env $SCRIPT "$TMP/random.bin" "${extra[@]}" -o "$out" 2>&1 </dev/null) || case_status=$?
  ok=true
  if [ "$expect" = keep ]; then
    [ "$case_status" -eq 1 ] || ok=false
    echo "$case_out" | grep -q "tar reported a problem" || ok=false
    echo "$case_out" | grep -q "created successfully" && ok=false
    # (a file that is gone fails the run instead: tar gets every file by name)
    echo "$case_out" | grep -q "missing" && ok=false
    (set -o pipefail; archive_content "$out" "$mode" 2>/dev/null | cmp -s - "$TMP/random.bin") || ok=false
  else
    [ "$case_status" -eq 2 ] || ok=false
    echo "$case_out" | grep -q "Archive creation failed" || ok=false
    [ -z "$blame" ] || echo "$case_out" | grep -Eq "^Error: ($blame) exited with status" || ok=false
    # (what zip and 7z get when they fail: no message of theirs for tar)
    echo "$case_out" | grep -Eq "^Error: (zip|7z)? ?exited with status|gave no reason" && ok=false
    [ -z "$(ls -A "$TMP" | grep -F "pipe-$case_name")" ] || ok=false
  fi
  if [ "$ok" = false ]; then
    echo "❌ tar pipeline status test failed ($case_name: status $case_status)"
    echo "$case_out" | tail -5
    FAILED=1
  fi
done <<'EOF'
gnu-warn-pv|TAR_FLAVOUR=gnu TAR_EXIT=1|pv|tar.gz||keep
gnu-warn-pv-raw|TAR_FLAVOUR=gnu TAR_EXIT=1|pv|tar|-n|keep
gnu-warn-plain|TAR_FLAVOUR=gnu TAR_EXIT=1|plain|tar.gz||keep
gnu-warn-split|TAR_FLAVOUR=gnu TAR_EXIT=1|split|tar.gz||keep
gnu-warn-split-raw|TAR_FLAVOUR=gnu TAR_EXIT=1|split|tar||keep
gnu-fatal-pv|TAR_FLAVOUR=gnu TAR_EXIT=2|pv|tar.gz||fail|tar
gnu-fatal-pv-raw|TAR_FLAVOUR=gnu TAR_EXIT=2|pv|tar|-n|fail|tar
gnu-fatal-plain|TAR_FLAVOUR=gnu TAR_EXIT=2|plain|tar.gz||fail|tar
gnu-fatal-split|TAR_FLAVOUR=gnu TAR_EXIT=2|split|tar.gz||fail|tar
gnu-fatal-split-raw|TAR_FLAVOUR=gnu TAR_EXIT=2|split|tar||fail|tar
bsd-error-pv|TAR_FLAVOUR=bsd TAR_EXIT=1|pv|tar.gz||fail|tar
bsd-error-plain|TAR_FLAVOUR=bsd TAR_EXIT=1|plain|tar.gz||fail|tar
bsd-error-split|TAR_FLAVOUR=bsd TAR_EXIT=1|split|tar.gz||fail|tar
gzip-fail-pv|FAIL_TOOL=gzip,pigz|pv|tar.gz||fail|gzip|pigz
gzip-fail-plain|FAIL_TOOL=gzip,pigz|plain|tar.gz||fail|tar
gzip-fail-split|FAIL_TOOL=gzip,pigz|split|tar.gz||fail|gzip|pigz
warn-and-gzip-fail-pv|TAR_FLAVOUR=gnu TAR_EXIT=1 FAIL_TOOL=gzip,pigz|pv|tar.gz||fail|gzip|pigz
pv-fail|PV_FAIL=1|pv|tar.gz||fail|pv
pv-fail-raw|PV_FAIL=1|pv|tar|-n|fail|pv
split-fail|FAIL_TOOL=split|split|tar||fail|split
split-stops|STOP_TOOL=split|split|tar||fail|split
split-stops-gz|STOP_TOOL=split|split|tar.gz||fail|split
cat-fail-split|CAT_FAIL=1|split|tar||fail|cat
cat-fail-split-gz|CAT_FAIL=1|split|tar.gz||fail|cat
cat-fail-split-encrypt|CAT_FAIL=1|split|tar|--encrypt=openssl --password=pw|fail|cat
split-rename-fail|MV_FAIL_AA=1|split|tar||fail
EOF
# With --print-filename a warned run prints the names it kept and exits 1; a failed one
# prints no name on a line of its own and exits 2
for mode in pv split; do
  extra=()
  [ "$mode" = split ] && extra=(--split-size=64K)
  for tar_exit in 1 2; do
    out="$PWD/$TMP/pipe-pf-$mode-$tar_exit.tar.gz"
    case_status=0
    case_out=$(env PATH="$shim_tar_dir/pv:$shim_tar_dir/bin:$PATH" TAR_FLAVOUR=gnu TAR_EXIT=$tar_exit $SCRIPT "$TMP/random.bin" "${extra[@]}" --print-filename -o "$out" 2>/dev/null </dev/null) || case_status=$?
    if [ "$tar_exit" -eq 1 ]; then
      [ "$case_status" -eq 1 ] && echo "$case_out" | grep -qxF "$out" && [ -f "$out" ]
    else
      [ "$case_status" -eq 2 ] && ! echo "$case_out" | grep -qxF "$out" && [ ! -e "$out" ]
    fi || {
      echo "❌ --print-filename tar status test failed ($mode, tar exit $tar_exit: status $case_status)"
      echo "$case_out" | tail -5
      FAILED=1
    }
  done
done
# tar writes the archive to the pipe, wherever TAPE points
case_status=0
case_out=$(env PATH="$shim_tar_dir/pv:$PATH" TAPE="$PWD/$TMP/pipe-tape-device" $SCRIPT "$TMP/random.bin" -o "$TMP/pipe-tape.tar.gz" 2>&1 </dev/null) || case_status=$?
if [ "$case_status" -ne 0 ] || ! (set -o pipefail; archive_content "$TMP/pipe-tape.tar.gz" pv 2>/dev/null | cmp -s - "$TMP/random.bin"); then
  echo "❌ TAPE test failed (status $case_status)"
  echo "$case_out" | tail -5
  FAILED=1
fi
rm -f "$TMP/pipe-tape-device"
# Once everything is in place, a staging directory that cannot be removed is reported, but
# the run still succeeds: an rm shim fails to remove it
mkdir -p "$TMP/cleanup" "$shim_tar_dir/rm"
printf '#!/bin/bash\nfor a; do case "$a" in */.fancy-tar.*) [ "$1" = -rf ] && exit 1 ;; esac; done\nexec %q "$@"\n' "$(command -v rm)" > "$shim_tar_dir/rm/rm"
chmod +x "$shim_tar_dir/rm/rm"
case_status=0
case_out=$(env PATH="$shim_tar_dir/rm:$PATH" $SCRIPT "$TMP/random.bin" --hash -o "$TMP/cleanup/c.tar.gz" 2>&1 </dev/null) || case_status=$?
if [ "$case_status" -ne 0 ] || ! echo "$case_out" | grep -q "Could not remove the staging directory" \
  || ! (set -o pipefail; archive_content "$TMP/cleanup/c.tar.gz" pv 2>/dev/null | cmp -s - "$TMP/random.bin"); then
  echo "❌ Staging cleanup failure test failed (status $case_status)"
  echo "$case_out" | tail -5
  FAILED=1
fi
rm -rf "$TMP/cleanup"
# An exit status of 3 from zip is a failure, not a tar warning
if command -v zip >/dev/null 2>&1; then
  case_status=0
  case_out=$(env PATH="$shim_tar_dir/bin:$PATH" ZIP_EXIT=3 $SCRIPT "$TMP/random.bin" --zip -o "$TMP/pipe-zip3.zip" 2>&1 </dev/null) || case_status=$?
  if [ "$case_status" -ne 2 ] || [ -e "$TMP/pipe-zip3.zip" ] || echo "$case_out" | grep -q "tar reported"; then
    echo "❌ zip exit status test failed (status $case_status)"
    echo "$case_out" | tail -5
    FAILED=1
  fi
fi
# Files deleted between the listing and zip (#81): the run fails and names each one. zip leaves
# them out with a warning and exits 0 unless told not to. The shim deletes them, then runs the
# real zip (without 7z, which would make the password zip). A name with a carriage return goes
# to zip on its command line, not in the list. Unreadable files are all named too, where zip
# stops at the first (not as root, who reads them anyway).
if command -v zip >/dev/null 2>&1; then
  mkdir -p "$TMP/gone-bin"
  printf '#!/bin/bash\nrm -rf "$GONE_DIR"/gone*\nexec %q "$@"\n' "$(command -v zip)" > "$TMP/gone-bin/zip"
  chmod +x "$TMP/gone-bin/zip"
  for opts in "--zip" "--zip --split-size=64K" "--zip --password=gone-pw"; do
    for gone in names cr many locked; do
      [ "$gone" != locked ] || [ "$(id -u)" -ne 0 ] || continue
      rm -rf "$TMP/gone-in"; mkdir -p "$TMP/gone-in" "$TMP/gone-out"
      echo kept > "$TMP/gone-in/kept.txt"
      case "$gone" in
        names) echo x > "$TMP/gone-in/gone 1.txt"; echo x > "$TMP/gone-in/gone[2].txt" ;;
        cr) echo x > "$TMP/gone-in/gone"$'\r' ;;
        many) for i in $(seq 1 25); do echo x > "$TMP/gone-in/gone$i"; done ;;
        locked) echo x > "$TMP/gone-in/locked1"; echo x > "$TMP/gone-in/locked2"; chmod 000 "$TMP/gone-in"/locked? ;;
      esac
      case_status=0
      case_out=$(env PATH="$PWD/$TMP/gone-bin:$(path_without 7z)" GONE_DIR="$PWD/$TMP/gone-in" $SCRIPT "$TMP/gone-in" $opts -o "$TMP/gone-out/g.zip" 2>&1 </dev/null) || case_status=$?
      ok=true
      [ "$case_status" -eq 2 ] || ok=false
      [ -z "$(ls -A "$TMP/gone-out")" ] || ok=false
      case "$case_out" in *"created successfully"*) ok=false ;; esac
      message=${case_out#*"Some files to archive cannot be found"}
      [ "$message" != "$case_out" ] || ok=false
      case "$message" in *kept.txt*) ok=false ;; esac
      case "$gone" in
        names) [[ "$message" == *"gone 1.txt'"* && "$message" == *"gone[2].txt'"* ]] || ok=false ;;
        cr) [[ "$message" == *'gone\r'* ]] || ok=false ;;
        many) [ "$(echo "$message" | grep -c "gone[0-9]")" -eq 20 ] && [[ "$message" == *"and 5 more"* ]] || ok=false ;;
        locked) [[ "$message" == *"locked1'"* && "$message" == *"locked2'"* ]] || ok=false ;;
      esac
      if [ "$ok" = false ]; then
        echo "❌ Deleted file test failed ($opts, $gone: status $case_status)"
        echo "$case_out" | tail -8 | cat -v
        FAILED=1
      fi
      rm -rf "$TMP/gone-out"
    done
  done
  rm -rf "$TMP/gone-in" "$TMP/gone-bin"
fi
# A count that is not a number, as bash 3.2 can make it on a full disk, fails the check of a zip
count_status=0
count_out=$(eval "$(sed -n -e '/^sort_zip_files() {/,/^}/p' -e '/^report_zip_skipped() {/,/^}/p' \
    -e '/^zip_is_complete() {/,/^}/p' "$SCRIPT")"; FILTERED_FILES=(a.txt b.txt)
  zip() { echo "Total 1 entries (1 bytes)"; }
  wc() { cat >/dev/null; echo "some text 2"; }
  zip_is_complete a.zip 2>&1) || count_status=$?
if [ "$count_status" -ne 1 ] || [ "$count_out" != "Error: Could not count the files in the zip archive." ]; then
  echo "❌ Zip count that is not a number test failed (status $count_status: $count_out)"
  FAILED=1
fi
# A file deleted after zip -MM has matched it is left out with no warning and exit 0. The shim
# gives the same result: it takes the file off zip's list and deletes it. A zip that cannot be
# counted (zip -sf fails) fails too. The user's default options for zip do not apply: -x would
# leave a file out, and -m delete the files. A FIFO is left out with a warning. A file given
# twice, or as - and ./-, is stored once and is not left out.
if command -v zip >/dev/null 2>&1; then
  mkdir -p "$TMP/left-bin" "$TMP/left-in" "$TMP/left-out"
  printf '#!/bin/bash\ncase " $* " in *" -@ "*) rm -f "$GONE_DIR"/gone*; grep -v gone | %q "$@" ;; *) exec %q "$@" ;; esac\n' \
    "$(command -v zip)" "$(command -v zip)" > "$TMP/left-bin/zip"
  chmod +x "$TMP/left-bin/zip"
  mkdir -p "$TMP/left-bin-sf"
  printf '#!/bin/bash\n[ "$1" != -sf ] || { %q "$@"; exit 1; }\nexec %q "$@"\n' "$(command -v zip)" "$(command -v zip)" > "$TMP/left-bin-sf/zip"
  chmod +x "$TMP/left-bin-sf/zip"
  echo kept > "$TMP/left-in/kept.txt"
  echo skip > "$TMP/left-in/skip.txt"
  echo dash > "$TMP/left-in/-"
  printf '%s\n' kept.txt kept.txt skip.txt - ./- > "$TMP/left.lst"
  left_path=$(path_without 7z)
  left_script="$PWD/$SCRIPT"
  for opts in "--zip" "--zip --split-size=64K" "--zip --password=gone-pw"; do
    echo x > "$TMP/left-in/gone.txt"
    case_status=0
    case_out=$(env PATH="$PWD/$TMP/left-bin:$(path_without 7z)" GONE_DIR="$PWD/$TMP/left-in" $SCRIPT "$TMP/left-in" $opts -o "$TMP/left-out/l.zip" 2>&1 </dev/null) || case_status=$?
    if [ "$case_status" -ne 2 ] || [ -n "$(ls -A "$TMP/left-out")" ] \
      || [[ "$case_out" != *"zip left 1 of 4 files out"*"cannot be found"*"gone.txt'"* ]]; then
      echo "❌ File left out by zip test failed ($opts: status $case_status)"
      echo "$case_out" | tail -8
      FAILED=1
    fi
    rm -rf "$TMP/left-out"; mkdir -p "$TMP/left-out"
    case_status=0
    case_out=$(env PATH="$PWD/$TMP/left-bin-sf:$(path_without 7z)" $SCRIPT "$TMP/left-in" $opts -o "$TMP/left-out/l.zip" 2>&1 </dev/null) || case_status=$?
    if [ "$case_status" -ne 2 ] || [ -n "$(ls -A "$TMP/left-out")" ] || [[ "$case_out" != *"Could not count the files"* ]]; then
      echo "❌ Zip that cannot be counted test failed ($opts: status $case_status)"
      echo "$case_out" | tail -8
      FAILED=1
    fi
    rm -rf "$TMP/left-out"; mkdir -p "$TMP/left-out"
    # The file is there again when the run looks (the shim only takes it off the list)
    echo x > "$TMP/left-in/gone.txt"
    case_status=0
    case_out=$(env PATH="$PWD/$TMP/left-bin:$(path_without 7z)" GONE_DIR="$PWD/$TMP/left-none" $SCRIPT "$TMP/left-in" $opts -o "$TMP/left-out/l.zip" 2>&1 </dev/null) || case_status=$?
    rm -f "$TMP/left-in/gone.txt"
    if [ "$case_status" -ne 2 ] || [ -n "$(ls -A "$TMP/left-out")" ] || [[ "$case_out" != *"zip left 1 of 4 files out"* ]]; then
      echo "❌ File left out by zip but back test failed ($opts: status $case_status)"
      echo "$case_out" | tail -8
      FAILED=1
    fi
    for var in ZIP ZIPOPT; do
      rm -rf "$TMP/left-out"; mkdir -p "$TMP/left-out"
      case_status=0
      case_out=$(cd "$TMP/left-in" && env PATH="$left_path" ZIP= ZIPOPT= "$var=-m -x *skip.txt" "$left_script" --files-from ../left.lst $opts -o "../left-out/x.zip" 2>&1 </dev/null) || case_status=$?
      stored=$(ZIPOPT= ZIP= zip -sf "$TMP/left-out/x.zip" 2>/dev/null | sed -n 's/^Total \([0-9]*\) entr.*/\1/p')
      if [ "$case_status" -ne 0 ] || [ "$stored" != 3 ] || [ ! -e "$TMP/left-in/kept.txt" ] || [[ "$case_out" == *"left"*"out of the archive"* ]]; then
        echo "❌ zip's own default options test failed ($opts, $var: status $case_status, $stored files)"
        echo "$case_out" | tail -8
        FAILED=1
      fi
      echo kept > "$TMP/left-in/kept.txt"
      echo dash > "$TMP/left-in/-"
    done
    rm -rf "$TMP/left-out"; mkdir -p "$TMP/left-out"
    mkfifo "$TMP/left.fifo"
    case_status=0
    case_out=$(env PATH="$left_path" $SCRIPT "$TMP/left-in/kept.txt" "$TMP/left.fifo" $opts -o "$TMP/left-out/l.zip" 2>&1 </dev/null) || case_status=$?
    rm -f "$TMP/left.fifo"
    if [ "$case_status" -ne 0 ] || [ ! -s "$TMP/left-out/l.zip" ] || [[ "$case_out" != *"Left out of the archive:"*"left.fifo'"* ]]; then
      echo "❌ FIFO given to zip test failed ($opts: status $case_status)"
      echo "$case_out" | tail -8
      FAILED=1
    fi
    rm -rf "$TMP/left-out"; mkdir -p "$TMP/left-out"
  done
  rm -rf "$TMP/left-bin" "$TMP/left-bin-sf" "$TMP/left-in" "$TMP/left-out" "$TMP/left.lst"
fi
# A zip with a password leaves out the same files as one without, with the same warning: a FIFO
# made 7z wait for a writer (#139). The link is to a FIFO, "locked" is one that cannot be read,
# and nothing here opens them. q*.txt takes the other way seven_zip_names counts the files.
if ! command -v zip >/dev/null 2>&1 || ! command -v unzip >/dev/null 2>&1 \
  || ! command -v 7z >/dev/null 2>&1 || ! command -v perl >/dev/null 2>&1; then
  echo "ℹ️  Skipped FIFO test for a zip with a password (needs zip, unzip, 7z and perl)"
else
  ff="$PWD/$TMP/fifo-zip"
  ff_script="$PWD/$SCRIPT"
  mkdir -p "$ff/in" "$ff/bin" "$ff/out"
  echo a > "$ff/in/a.txt"
  echo q > "$ff/in/q*.txt"
  mkfifo "$ff/in/-p ipe" "$ff/in/locked"
  chmod 000 "$ff/in/locked"
  ln -s "./-p ipe" "$ff/in/link"
  printf '#!/bin/bash\ncase "$1" in a) echo started >> %q ;; esac\nexec %q "$@"\n' \
    "$ff/started" "$(command -v 7z)" > "$ff/bin/7z"
  chmod +x "$ff/bin/7z"
  # Run in $ff/in, with the options given, and keep the lines of the warning in ff_warning
  ff_run() {
    rm -rf "$ff/out" "$ff/started"
    mkdir "$ff/out"
    case_status=0
    case_out=$(cd "$ff/in" && PATH="$ff/bin:$PATH" with_watchdog 60 "$ff_script" "$@" --zip -o ../out/o.zip 2>&1) || case_status=$?
    ff_warning=$(printf '%s\n' "$case_out" | grep -a "^   '\|Left out") || true
  }
  ff_fail() {
    echo "❌ FIFO given to a zip with a password test failed ($1: status $case_status)"
    echo "$case_out" | tail -8 | cut -c1-300
    FAILED=1
  }
  printf '%s\n' a.txt 'q*.txt' > "$ff/files"
  ff_want="⚠️  zip cannot store a FIFO or a device. Left out of the archive:
   './-p ipe'
   'locked'
   'link'
   '/dev/null'"
  ff_run a.txt './-p ipe' locked link /dev/null 'q*.txt'
  [ "$case_status" -eq 0 ] && [ "$ff_warning" = "$ff_want" ] || ff_fail "no password"
  ff_run a.txt './-p ipe' locked link /dev/null 'q*.txt' --password Sekret77 --manifest csvhash --hash --verify
  unzip -Z1 "$ff/out/o.zip" 2>/dev/null | LC_ALL=C sort > "$ff/stored" || true
  if [ "$case_status" -ne 0 ] || [ "$ff_warning" != "$ff_want" ] || [ ! -e "$ff/started" ] \
    || ! cmp -s "$ff/files" "$ff/stored" || [ "$(grep -c '\.txt' "$ff/out/o.zip.csv")" != 2 ] \
    || grep -q 'ipe\|locked\|link\|null' "$ff/out/o.zip.csv" \
    || ! (cd "$ff/out" && sha_check o.zip.sha256) >/dev/null 2>&1; then
    ff_fail "password"
    cat "$ff/stored" "$ff/out/o.zip.csv" 2>/dev/null || true
  fi
  # p7zip 16.02 in a UTF-8 locale reads a name that is not UTF-8 as another, which stops the run,
  # but not for a FIFO
  # (macOS's APFS has no such names)
  if mkfifo "$ff/in/"$'bad\xe9' 2>/dev/null; then
    LC_ALL=C.UTF-8 ff_run a.txt $'bad\xe9' --password Sekret77
    [ "$case_status" -eq 0 ] && [ -s "$ff/out/o.zip" ] && [[ "$ff_warning" == *"Left out of the archive:"*bad* ]] \
      || ff_fail "name not UTF-8"
  else
    echo "ℹ️  Skipped FIFO test for a name that is not UTF-8 (the filesystem has no such names)"
  fi
  # With nothing else to archive, both runs fail and write nothing
  for ff_password in "" --password=Sekret77; do
    ff_run './-p ipe' /dev/null ${ff_password:+"$ff_password"}
    if [ "$case_status" -ne 2 ] || [ -n "$(ls -A "$ff/out")" ] || [ -e "$ff/started" ] \
      || [[ "$case_out" != *"-p ipe"*"nothing was written to"* ]]; then
      ff_fail "only a FIFO and a device${ff_password:+, password}"
    fi
  done
  rm -rf "$ff"
fi
# An unreadable input, with the real tar (root reads it anyway)
if [ "$(id -u)" -ne 0 ]; then
  mkdir -p "$TMP/unreadable"
  echo secret > "$TMP/unreadable/locked.txt"
  echo open > "$TMP/unreadable/open.txt"
  chmod 000 "$TMP/unreadable/locked.txt"
  for mode in pv plain split; do
    case_path="$shim_tar_dir/pv:$PATH"
    [ "$mode" = plain ] && case_path="$(path_without pv)"
    extra=()
    [ "$mode" = split ] && extra=(--split-size=1K)
    out="$TMP/pipe-unreadable-$mode.tar.gz"
    case_status=0
    case_out=$(PATH="$case_path" $SCRIPT "$TMP/unreadable" "${extra[@]}" -o "$out" 2>&1 </dev/null) || case_status=$?
    if [ "$case_status" -ne 2 ] || [ -n "$(ls -A "$TMP" | grep -F "pipe-unreadable-$mode")" ]; then
      echo "❌ Unreadable input test failed ($mode: status $case_status)"
      echo "$case_out" | tail -5
      FAILED=1
    fi
  done
  chmod 600 "$TMP/unreadable/locked.txt"
else
  echo "ℹ️  Skipped unreadable input test (root reads every file)"
fi

# A directory that cannot be listed completely stops the run with exit 2 and nothing written
# (#96): its files were left out, with exit 0. The old archive stays, with --force too.
ul="$PWD/$TMP/unlisted"
mkdir -p "$ul/in/locked" "$ul/in/more" "$ul/top" "$ul/bare/empty" "$ul/lines" "$ul/out" "$ul/bin"
echo a > "$ul/in/a.txt"
echo b > "$ul/in/locked/.b.txt"
echo c > "$ul/in/more/c.txt"
echo t > "$ul/top/t.txt"
echo e > "$ul/bare/e.txt"
echo n > "$ul/lines/$(printf 'two\nlines')"
# A find that fails after listing everything, which root gets too
printf '#!/bin/sh\n%q "$@"\necho "find: gone: No such file or directory" >&2\nexit 1\n' \
  "$(type -P find)" > "$ul/bin/find"
chmod +x "$ul/bin/find"
# A realpath that fails (#111), and link/.., which is real and not this directory (#109)
mkdir -p "$ul/rp" "$ul/real/deep"
printf '#!/bin/sh\necho "realpath: broken" >&2\nexit 1\n' > "$ul/rp/realpath"
chmod +x "$ul/rp/realpath"
echo r > "$ul/real/r.txt"
echo d > "$ul/real/deep/d.txt"
ln -s real/deep "$ul/link"
# Run the script on the arguments after $1 (the name of the case), $2 (the status wanted) and
# $3 (text wanted in the output, if any), and check what is left at the output name
ul_check() {
  local name="$1" want="$2" text="$3" status=0 out bad=""
  shift 3
  rm -rf "$ul/out"
  mkdir "$ul/out"
  echo old > "$ul/out/a.$ul_ext"
  out=$(cd "$ul" && PATH="$ul_path" "$script_path" "$@" $ul_opts --force -o "out/a.$ul_ext" 2>&1 </dev/null) || status=$?
  [ "$status" -eq "$want" ] || bad+=" status $status;"
  [[ "$out" == *"$text"* ]] || bad+=" no \"$text\";"
  [[ "$out" != *"realpath: broken"* && "$out" != *"cd: "* ]] || bad+=" an error of realpath or cd;"
  [ "$(ls -A "$ul/out")" = "a.$ul_ext" ] || bad+=" left $(ls -A "$ul/out" | tr '\n' ' ');"
  if [ "$want" -eq 2 ]; then
    [ "$(cat "$ul/out/a.$ul_ext")" = old ] || bad+=" the old archive is gone;"
    [[ "$out" != *"created successfully"* ]] || bad+=" reported as created;"
    # Two errors: the one reason, and "File filtering failed"
    [ "$(printf '%s\n' "$out" | grep -c '^Error: ')" -eq 2 ] || bad+=" other errors;"
  elif [ "$(cat "$ul/out/a.$ul_ext")" = old ]; then
    bad+=" no archive;"
  fi
  if [ -n "$bad" ]; then
    echo "❌ Directory not listed completely test failed ($ul_ext, $name:$bad)"
    printf '%s\n' "$out" | tail -5
    FAILED=1
  fi
}
# Check that the archive ul_check left holds the files $2 (sorted, each followed by |)
ul_holds() {
  local name="$1" want="$2" got
  case "$ul_ext" in
    tar.gz) got=$(tar -tzf "$ul/out/a.$ul_ext" 2>/dev/null) || true ;;
    zip)
      command -v unzip >/dev/null 2>&1 || { echo "ℹ️  Skipped the names in the zip ($name: needs unzip)"; return 0; }
      got=$(unzip -Z1 "$ul/out/a.$ul_ext" 2>/dev/null) || true ;;
    7z) got=$(7z l -slt "$ul/out/a.$ul_ext" </dev/null 2>/dev/null | sed -n '/^----------/,$ s/^Path = //p') || true ;;
  esac
  got=$(printf '%s\n' "$got" | LC_ALL=C sort | tr '\n' '|')
  if [ "$got" != "$want" ]; then
    echo "❌ Directory resolved without realpath test failed ($ul_ext, $name: archived '$got', not '$want')"
    FAILED=1
  fi
}
ul_no_realpath=$(path_without realpath)
# Without realpath, an input that may not be searched has no path to list it by
ul_locked="Error: The directory 'in/locked' could not be listed completely."
command -v realpath >/dev/null 2>&1 || ul_locked="Error: The full path of the directory 'in/locked' could not be found."
for ul_ext in tar.gz zip 7z; do
  ul_opts=""
  if [ "$ul_ext" != tar.gz ]; then
    ul_opts="--$ul_ext"
    if ! command -v "$ul_ext" >/dev/null 2>&1; then
      echo "ℹ️  Skipped tests of a directory not listed completely ($ul_ext: needs $ul_ext)"
      continue
    fi
  fi
  ul_path="$ul/bin:$PATH"
  ul_check "find fails" 2 "Error: The directory 'top' could not be listed completely." top
  ul_check "find fails, --no-recurse" 2 "Error: The directory 'top' could not be listed completely." top --no-recurse
  ul_check "find fails, second input" 2 "Error: The directory 'top' could not be listed completely." in/a.txt top
  # A refused name ends the listing: that is the reason given, not the find that then fails
  ul_check "refused name" 2 "Error: A name with a line break" lines
  # Where realpath fails or is not installed, a directory is still walked, not handed over whole
  for ul_realpath in fails missing; do
    ul_path="$ul/rp:$PATH"
    [ "$ul_realpath" = missing ] && ul_path=$ul_no_realpath
    ul_check "realpath $ul_realpath, --exclude" 0 "" in --exclude a.txt
    ul_holds "realpath $ul_realpath, --exclude" "in/locked/.b.txt|in/more/c.txt|"
    ul_check "realpath $ul_realpath, --no-recurse" 0 "" real --no-recurse --exclude d.txt
    ul_holds "realpath $ul_realpath, --no-recurse" "real/r.txt|"
    ul_check "realpath $ul_realpath, link/.." 0 "" link/..
    ul_holds "realpath $ul_realpath, link/.." "real/deep/d.txt|real/r.txt|"
    ul_check "realpath $ul_realpath, link/.. --no-recurse" 0 "" link/.. --no-recurse
    ul_holds "realpath $ul_realpath, link/.. --no-recurse" "real/r.txt|"
  done
  ul_path="$PATH"
  if [ "$(id -u)" -eq 0 ]; then
    echo "ℹ️  Skipped unreadable directory test ($ul_ext: root reads every directory)"
    continue
  fi
  # 444: its names can be read, but not what they are. macOS's find passes over them, exit 0.
  for ul_mode in 000 444; do
    chmod "$ul_mode" "$ul/in/locked"
    ul_check "subdirectory, $ul_mode" 2 "Error: The directory 'in' could not be listed completely." in
    TERM=xterm-256color TERMINFO=/usr/share/terminfo CLICOLOR=1 CLICOLOR_FORCE=1 \
      ul_check "subdirectory, $ul_mode, color forced" 2 "Error: The directory 'in' could not be listed completely." in
    ul_check "subdirectory, $ul_mode, named" 2 "/in/locked" in
    ul_check "subdirectory, $ul_mode, --exclude" 2 "Error: The directory 'in' could not be listed completely." in --exclude locked
    # It is not listed with --no-recurse, so it does not matter there
    ul_check "subdirectory, $ul_mode, --no-recurse" 0 "Total files: 1" in --no-recurse
    # The way around it that the documentation gives
    ul_check "the other parts, $ul_mode" 0 "Total files: 2" in/a.txt in/more
    ul_check "input, $ul_mode, --no-recurse" 2 "$ul_locked" top in/locked --no-recurse
    # (macOS's find then says nothing about the input itself either)
    COMMAND_MODE=legacy \
      ul_check "input, $ul_mode, --no-recurse, legacy" 2 "$ul_locked" top in/locked --no-recurse
    # One that cd cannot open either stops the run: zip stored it empty (#111)
    for ul_realpath in fails missing; do
      ul_path="$ul/rp:$PATH"
      [ "$ul_realpath" = missing ] && ul_path=$ul_no_realpath
      ul_check "input, $ul_mode, realpath $ul_realpath" 2 "Error: The full path of the directory 'in/locked' could not be found." in/a.txt in/locked
      ul_check "input, $ul_mode, realpath $ul_realpath, --no-recurse" 2 "Error: The full path of the directory 'in/locked' could not be found." in/a.txt in/locked --no-recurse
    done
    ul_path="$PATH"
  done
  chmod 755 "$ul/in/locked"
  # Nothing is left out when there is nothing in it
  chmod 444 "$ul/bare/empty"
  ul_check "empty subdirectory, 444" 0 "Total files: 1" bare
  chmod 755 "$ul/bare/empty"
done
# Symbolic links, FIFOs and the like in an input directory are not archived, and one line on
# stderr says how many there are, with a few names (#129)
lo="$PWD/$TMP/links{}"
mkdir -p "$lo/in/sub" "$lo/many" "$lo/plain" "$lo/out"
echo a > "$lo/in/a.txt"
echo s > "$lo/in/sub/s.txt"
echo m > "$lo/many/m.txt"
echo p > "$lo/plain/p.txt"
ln -s a.txt "$lo/in/to file"
ln -s nowhere "$lo/in/sub/dangling.so"
ln -s ../sub "$lo/in/sub/to-dir"
for lo_i in 1 2 3 4 5; do
  ln -s m.txt "$lo/many/l$lo_i"
done
cp -R "$lo/many" "$lo-outside"
lo_head="Left out of the archive:"
# Run the script in $lo on the arguments after $1 (the name of the case), $2 (the files wanted
# in the archive, as Total files gives them) and $3 (how the one line must begin after lo_head;
# empty: no line). The rest of that line is left in lo_line.
lo_check() {
  local name="$1" files="$2" want="$3" status=0 out bad="" lines
  shift 3
  rm -rf "$lo/out"
  mkdir "$lo/out"
  out=$(cd "$lo" && "$script_path" "$@" $lo_opts -o "out/a.$lo_ext" 2>"$lo/err" </dev/null) || status=$?
  lo_line=$(grep -F "$lo_head" "$lo/err") || true
  lines=$(grep -c -F "$lo_head" "$lo/err") || true
  [ "$status" -eq 0 ] && [ -s "$lo/out/a.$lo_ext" ] || bad+=" status $status;"
  [[ "$out" == *"Total files: $files"$'\n'* ]] || bad+=" not $files files;"
  [[ "$out" != *"$lo_head"* ]] || bad+=" on stdout;"
  if [ -z "$want" ]; then
    [ "$lines" -eq 0 ] || bad+=" a line;"
  else
    [ "$lines" -eq 1 ] && [[ "$lo_line" == *"$lo_head $want in the input directories ("*")" ]] || bad+=" not \"$want\";"
  fi
  if [ -n "$bad" ]; then
    echo "❌ Links left out test failed ($lo_ext, $name:$bad)"
    { printf '%s\n' "$out" | tail -5; cat "$lo/err"; }
    FAILED=1
  fi
}
# Check that lo_line holds (or, with $1 = no, does not hold) each of the other arguments
lo_names() {
  local has="$1" text found
  shift
  for text in "$@"; do
    found=no
    [[ "$lo_line" != *"$text"* ]] || found=yes
    if [ "$found" != "$has" ]; then
      echo "❌ Names of links left out test failed ($has '$text': $lo_line)"
      FAILED=1
    fi
  done
}
for lo_ext in tar.gz zip 7z; do
  lo_opts=""
  if [ "$lo_ext" != tar.gz ]; then
    lo_opts="--$lo_ext"
    if ! command -v "$lo_ext" >/dev/null 2>&1; then
      echo "ℹ️  Skipped tests of links left out ($lo_ext: needs $lo_ext)"
      continue
    fi
  fi
  lo_check "in subdirectories" 2 "3 symbolic links" in
  lo_names yes 'in/to\ file' in/sub/dangling.so in/sub/to-dir
  lo_names no "more)"
  lo_check "link given too" 3 "2 symbolic links" in "in/to file"
  lo_names no "to\\ file"
done
lo_ext=tar.gz lo_opts=""
lo_check "--no-recurse" 1 "1 symbolic link" in --no-recurse
lo_names yes '(in/to\ file)'
lo_got=$(tar -tzf "$lo/out/a.tar.gz")
if [ "$lo_got" != in/a.txt ]; then
  echo "❌ Links left out test failed (--no-recurse archived '$lo_got')"
  FAILED=1
fi
lo_check "many" 1 "5 symbolic links" many
if [[ "$lo_line" != *"(many/l"?", many/l"?", many/l"?" and 2 more)" ]]; then
  echo "❌ Names of links left out test failed (not three: $lo_line)"
  FAILED=1
fi
lo_check "none" 1 "" plain
lo_check "only links given" 1 "" "in/to file"
# However the directory and the link are spelled; a link to a directory given is walked
lo_check "link given, ./" 3 "2 symbolic links" in "./in/to file"
lo_check "link given, absolute" 3 "2 symbolic links" ./in "$lo/in/to file"
lo_check "link given, through .." 3 "2 symbolic links" "$lo/in" "in/sub/../to file"
lo_check "links given, absolute, outside the working directory" 2 "4 symbolic links" "$lo-outside" "$lo/../links{}-outside/l3"
lo_check "links given, two directories" 5 "6 symbolic links" in many "in/to file" many/l1
mkdir -p "$lo/real/deep"
echo r > "$lo/real/r.txt"
ln -s r.txt "$lo/real/l"
ln -s real/deep "$lo/jump"
lo_check "link given, link/.." 2 "" real jump/../l
lo_check "link to a directory given" 2 "2 symbolic links" in in/sub/to-dir
lo_check "overlapping inputs" 2 "3 symbolic links" in in/sub
# A link that the patterns would leave out is not missed
lo_check "--exclude" 2 "2 symbolic links" in --exclude "*.so"
lo_names no dangling.so
lo_check "two --exclude" 2 "1 symbolic link" in --exclude "*.so" --exclude "to-*"
lo_check "--exclude, all" 1 "" many --exclude "l?"
lo_check "--include" 2 "" in --include "*.txt"
lo_check "--include, some" 2 "1 symbolic link" in --include "*.txt" --include "*.so"
echo in/a.txt > "$lo/list"
lo_check "--files-from" 1 "" --files-from list
lo_check "--files-from, input ignored" 1 "" in --files-from list
# The archive is made, with exit 0, when the line cannot be written: stderr is closed, cannot be
# written or is a pipe nobody reads any more
for lo_err in closed read-only pipe; do
  rm -f "$lo/out/err.tar.gz"
  lo_status=0
  (
    cd "$lo"
    case $lo_err in
      closed) exec 2>&- ;;
      read-only) exec 2</dev/null ;;
      pipe) exec 2> >(exec true); sleep 1 ;;
    esac
    "$script_path" in -o out/err.tar.gz </dev/null >/dev/null
  ) || lo_status=$?
  if [ "$lo_status" -ne 0 ] || [ "$(tar -tzf "$lo/out/err.tar.gz" 2>/dev/null | wc -l)" -ne 2 ]; then
    echo "❌ Links left out with no usable stderr test failed ($lo_err: status $lo_status)"
    FAILED=1
  fi
done
# The list of the links is not archived when the temporary directory is in the source (macOS's
# mktemp ignores TMPDIR, so one that does not is used)
mkdir "$lo/many/tmp" "$lo/bin"
printf '#!/bin/sh\n[ "$*" = -d ] && set -- -d "$TMPDIR/tmp.XXXXXX"\nexec %q "$@"\n' "$(type -P mktemp)" > "$lo/bin/mktemp"
chmod +x "$lo/bin/mktemp"
PATH="$lo/bin:$PATH" TMPDIR="$lo/many/tmp" lo_check "TMPDIR in the source" 1 "5 symbolic links" many
printf '%s\n' in/a.txt 'many/tmp/*/*' > "$lo/list"
PATH="$lo/bin:$PATH" TMPDIR="$lo/many/tmp" lo_check "TMPDIR in a --files-from pattern" 1 "" --files-from list
# A name with a line break stops the run for a file, but this one is not archived
ln -s m.txt "$lo/plain/$(printf 'two\nlines')"
mkfifo "$lo/plain/pipe"
lo_check "a FIFO, and a line break" 1 "1 symbolic link and 1 socket, FIFO or device" plain
lo_names yes "plain/pipe" "\$'plain/two\nlines'"
lo_check "a FIFO given too" 2 "1 symbolic link" plain plain/pipe
mkfifo "$lo/plain/pipe2"
lo_check "two FIFOs" 1 "1 symbolic link and 2 sockets, FIFOs or devices" plain
# A directory with nothing but links: the line gives the reason for the error
mkdir "$lo/only"
ln -s ../in "$lo/only/in"
lo_status=0
lo_got=$(cd "$lo" && "$script_path" only -o out/only.tar.gz 2>&1 </dev/null) || lo_status=$?
if [ "$lo_status" -ne 2 ] || [[ "$lo_got" != *"$lo_head 1 symbolic link in the input directories (only/in)"* ]]; then
  echo "❌ Directory of links test failed (status $lo_status)"
  printf '%s\n' "$lo_got" | tail -5
  FAILED=1
fi

# From a working directory with too long a path, a directory's own path cannot be found: it is
# not archived whole, with --exclude ignored (#111)
mkdir "$ul/deep"
ul_long=$(printf 'd%.0s' {1..200})
ul_status=0
ul_out=$(
  cd -P "$ul/deep"
  for ((ul_i = 0; ul_i < 25; ul_i++)); do
    mkdir "$ul_long" && cd -P "$ul_long" || exit 9
  done 2>/dev/null
  mkdir in && echo a > in/a.txt && echo b > in/b.log || exit 9
  "$script_path" in --exclude='*.log' -n -o "$ul/deep.tar" 2>&1 </dev/null
) || ul_status=$?
if [ "$ul_status" -ne 2 ] || [ -e "$ul/deep.tar" ] \
  || [[ "$ul_out" != *"Error: The full path of the directory 'in' could not be found."* ]]; then
  echo "❌ Too long path test failed (status $ul_status)"
  printf '%s\n' "$ul_out" | tail -5
  FAILED=1
fi
# From one that was removed, an absolute input is archived: its name lost the leading /, and so
# was looked for in the working directory
mkdir "$ul/gone"
ul_real=$(cd -P "$ul/real" && pwd)
ul_status=0
(cd "$ul/gone" && rmdir "$ul/gone" && "$script_path" "$ul_real" --no-recurse -n -o "$ul/gone.tar" </dev/null >/dev/null 2>&1) || ul_status=$?
ul_got=$(tar -xOf "$ul/gone.tar" 2>/dev/null) || true
if [ "$ul_status" -ne 0 ] || [ "$ul_got" != r ]; then
  echo "❌ Removed working directory test failed (status $ul_status, got '$ul_got')"
  FAILED=1
fi
# Below a directory that may not be read, bash 3.2 can give sub/.. the path "s": not another
# directory's files then. (Where the path is found all the same, as on Linux, it is archived.)
if [ "$(id -u)" -ne 0 ]; then
  mkdir -p "$ul/anc/work/sub" "$ul/anc/work/s"
  echo t > "$ul/anc/work/top.txt"
  echo w > "$ul/anc/work/s/wrong.txt"
  # (and tub/.. the path "t", which is this directory, but not one that find walks)
  mkdir "$ul/anc/work/tub"
  ln -s . "$ul/anc/work/t"
  for ul_arg in sub/.. tub/..; do
    rm -f "$ul/anc.tar"
    ul_status=0
    ul_out=$(cd "$ul/anc/work" && chmod 000 "$ul/anc" && "$script_path" "$ul_arg" "$ul_real/r.txt" -n -o "$ul/anc.tar" 2>&1 </dev/null) || ul_status=$?
    chmod 755 "$ul/anc"
    ul_got=$(tar -tf "$ul/anc.tar" 2>/dev/null | LC_ALL=C sort | tr '\n' '|') || true
    if [ "$ul_status" -eq 2 ] && [ ! -e "$ul/anc.tar" ] \
      && [[ "$ul_out" == *"Error: The full path of the directory '$ul_arg' could not be found."* ]]; then
      continue
    fi
    if [ "$ul_status" -ne 0 ] || [[ "|$ul_got" != *"|s/wrong.txt|top.txt|"* ]]; then
      echo "❌ Working directory below an unreadable one test failed ($ul_arg: status $ul_status, archived '$ul_got')"
      FAILED=1
    fi
  done
fi
rm -rf "$ul"

# 11d2. Test archives are made, and nothing goes to the terminal, without pv, where tar
#       compresses and writes the file itself
nopv_path="$(path_without pv)"
# (compression follows the options, not the name: -n for none)
# The archive is decompressed with the tool its name says, giving a tar ("ustar" at byte 257);
# bsdtar would list it whatever its compression.
for ext in tar.gz tar.bz2 tar.xz tar; do
  case "$ext" in
    tar.bz2) dec=(bzip2 -dc); comp=(--use=bzip2) ;;
    tar.xz) dec=(xz -dc); comp=(--use=xz) ;;
    tar.gz) dec=(gzip -dc); comp=(--use=gzip) ;;
    *) dec=(cat); comp=(-n) ;;
  esac
  nopv_status=0
  nopv_out=$(PATH="$nopv_path" $SCRIPT "$TMP/sample.txt" "${comp[@]}" -o "$TMP/nopv.$ext" 2>&1 </dev/null) || nopv_status=$?
  # The console output is text; an archive written to it would not be
  if [ "$nopv_status" -ne 0 ] || ! "${dec[@]}" < "$TMP/nopv.$ext" 2>/dev/null | tar -tf - 2>/dev/null | grep -q sample.txt \
    || [ "$("${dec[@]}" < "$TMP/nopv.$ext" 2>/dev/null | dd bs=1 skip=257 count=5 2>/dev/null)" != ustar ] \
    || [ "$(printf '%s' "$nopv_out" | LC_ALL=C tr -d '[:print:][:space:]\200-\377' | wc -c)" -ne 0 ]; then
    echo "❌ Archive without pv test failed ($ext: status $nopv_status)"
    FAILED=1
  fi
done

# 11d3. Test a file named like an option (-v.txt) is archived, not read as one, with pv,
#       without pv and split. Archiving "." passes find's names without a directory.
mkdir -p "$TMP/dash-in"
echo v > "$TMP/dash-in/-v.txt"
dash_out="$PWD/$TMP/dash-out"
dash_script="$PWD/$SCRIPT"
for mode in pv plain split; do
  rm -rf "$dash_out" && mkdir -p "$dash_out"
  case_path="$shim_tar_dir/pv:$PATH"
  extra=()
  [ "$mode" = plain ] && case_path="$nopv_path"
  [ "$mode" = split ] && extra=(--split-size=1K)
  dash_status=0
  [ "$mode" = split ] || extra=(--manifest csvhash)
  (cd "$TMP/dash-in" && PATH="$case_path" "$dash_script" . "${extra[@]}" -o "$dash_out/d.tar.gz" </dev/null >/dev/null 2>&1) || dash_status=$?
  # A split archive smaller than a part is one part, listed in d.tar.gz.parts.txt
  listed=$(if [ "$mode" = split ]; then sed 's/ [^ ]*$//' "$dash_out/d.tar.gz.parts.txt" | while IFS= read -r part; do cat "$part"; done
    else cat "$dash_out/d.tar.gz"; fi 2>/dev/null | tar -tzf - 2>/dev/null | sed 's|^\./||')
  # Its manifest row has its size and SHA256 ("v" and a newline)
  # (written "'-v.txt", as a spreadsheet would read -v.txt as a formula: #61)
  row=$( [ "$mode" = split ] || awk -F, -v p="\"'-v.txt\"" '$1 == p { print $3 "," $NF }' "$dash_out/d.tar.gz.csv" 2>/dev/null || true)
  if [ "$dash_status" -ne 0 ] || [ "$listed" != "-v.txt" ] \
    || { [ "$mode" != split ] && [ "$row" != "2,73324e1ab1db72ee9eb4fdf1c90a586d67e00ab58330d1cbfea26ecd0a77fa4d" ]; }; then
    echo "❌ Option-like file name test failed ($mode: status $dash_status, listed '$listed', row '$row')"
    FAILED=1
  fi
done
rm -rf "$TMP/dash-in" "$dash_out"

# tar's default options from the environment do not apply (#134). With TAR_OPTIONS GNU tar would
# leave files out or delete them; with the other two bsdtar would fail on a bad value, making the
# archive or reading it back. Each tar ignores the other's variables, so a case can only fail
# with the tar it is for. (Without compression --verify reads the archive with tar.)
to="$PWD/$TMP/tar-options"
for to_opt in --verify --split-size=1M; do
  for to_env in 'TAR_OPTIONS=--exclude=*.log' TAR_OPTIONS=--remove-files \
    TAR_WRITER_OPTIONS=no-such-option=1 TAR_READER_OPTIONS=hdrcharset=no-such-charset; do
    rm -rf "$to" && mkdir -p "$to/d" "$to/out"
    echo a > "$to/d/a.txt"
    echo b > "$to/d/b.log"
    to_status=0
    to_out=$(cd "$to" && env "$to_env" "$script_path" d -n "$to_opt" --manifest text \
      -o out/o.tar </dev/null 2>&1) || to_status=$?
    # (a split archive smaller than a part is one part, with the archive's own name)
    to_rows=$(tar -tf "$to/out/o.tar" 2>/dev/null | LC_ALL=C sort | tr '\n' ' ' || true)
    if [ "$to_status" -ne 0 ] || [ "$to_rows" != 'd/a.txt d/b.log ' ] \
      || [ "$(cat "$to/d/a.txt" "$to/d/b.log" 2>/dev/null)" != $'a\nb' ] \
      || ! grep -q 'd/a\.txt' "$to/out/o.tar.txt" || ! grep -q 'd/b\.log' "$to/out/o.tar.txt"; then
      echo "❌ tar's own default options test failed ($to_opt, $to_env: status $to_status, archived: $to_rows, left: $(ls "$to/d" | tr '\n' ' '))"
      echo "$to_out" | tail -8
      FAILED=1
    fi
  done
done
rm -rf "$to"
fi

if section notify; then
# 11e. Test the desktop notification gets the archive name as an argument, never inside
#      the AppleScript it runs. An osascript shim records its arguments; notify-send is hidden.
note_dir="$PWD/$TMP/shims-note"
mkdir -p "$note_dir" "$TMP/note"
printf '#!/bin/bash\nprintf "%%s\\n" "$@" > "$NOTE_LOG"\n' > "$note_dir/osascript"
chmod +x "$note_dir/osascript"
note_name='q" & (do shell script "echo x") & "'
note_status=0
env PATH="$note_dir:$(path_without notify-send osascript)" NOTE_LOG="$PWD/$TMP/note.log" \
  $SCRIPT "$TMP/sample.txt" -o "$TMP/note/$note_name.tar.gz" </dev/null >/dev/null 2>&1 || note_status=$?
if [ "$note_status" -ne 0 ] || [ "$(tail -1 "$TMP/note.log" 2>/dev/null)" != "Archive created: $TMP/note/$note_name.tar.gz" ] \
  || head -n 6 "$TMP/note.log" | grep -qF 'shell script'; then
  echo "❌ Notification argument test failed (status $note_status)"
  cat "$TMP/note.log" 2>/dev/null
  FAILED=1
fi
rm -rf "$TMP/note" "$TMP/note.log"
fi

if section manifest; then
# 11f. Test a failed --verify or hash stops the run with exit 2 before anything is written:
#      with --force, the old file is kept and nothing else appears. Shims fail gzip -t,
#      unzip -t, 7z t, sha256sum and shasum. Cancel at the overwrite prompt also exits 2.
check_dir="$PWD/$TMP/shims-check"
mkdir -p "$check_dir"
printf '#!/bin/bash\n[ "$1" = -t ] && exit 1\nexec %q "$@"\n' "$(command -v gzip)" > "$check_dir/gzip"
printf '#!/bin/bash\ncat >/dev/null\nexit 1\n' > "$check_dir/shasum"
cp "$check_dir/shasum" "$check_dir/sha256sum"
command -v unzip >/dev/null 2>&1 && printf '#!/bin/bash\n[ "$1" = -t ] && exit 1\nexec %q "$@"\n' "$(command -v unzip)" > "$check_dir/unzip"
command -v 7z >/dev/null 2>&1 && printf '#!/bin/bash\n[ "$1" = t ] && exit 2\nexec %q "$@"\n' "$(command -v 7z)" > "$check_dir/7z"
chmod +x "$check_dir"/*
echo check-pw > "$TMP/check-key.txt"
# name|shim|options (KEYFILE: a key file)|archive extension
while IFS='|' read -r case_name shim opts ext; do
  [ -z "$case_name" ] && continue
  [ -x "$check_dir/$shim" ] || continue
  case "$opts" in *--7z*|*KEYFILE*) command -v 7z >/dev/null 2>&1 || continue ;; esac
  case "$opts" in *--zip*) command -v zip >/dev/null 2>&1 || continue ;; esac
  opts=${opts//KEYFILE/$TMP/check-key.txt}
  rm -rf "$TMP/check"
  mkdir -p "$TMP/check"
  echo old > "$TMP/check/c.$ext"
  case_status=0
  case_out=$(env PATH="$check_dir:$PATH" $SCRIPT "$TMP/random.bin" $opts --force -o "$TMP/check/c.$ext" 2>&1 </dev/null) || case_status=$?
  if [ "$case_status" -ne 2 ] || [ "$(ls -A "$TMP/check")" != "c.$ext" ] || [ "$(cat "$TMP/check/c.$ext")" != old ]; then
    echo "❌ Failed check test failed ($case_name: status $case_status)"
    echo "$case_out" | tail -5
    ls -A "$TMP/check"
    FAILED=1
  fi
done <<'EOF'
verify-gzip|gzip|--use=gzip --verify|tar.gz
verify-zip|unzip|--zip --verify|zip
verify-7z|7z|--7z --verify|7z
verify-7z-split|7z|--7z --verify --split-size=64K|7z
verify-7z-password|7z|--7z --verify --key-file KEYFILE|7z
verify-zip-password|7z|--zip --verify --key-file KEYFILE|zip
hash|shasum|--hash|tar.gz
hash-split|shasum|--hash --split-size=64K|tar.gz
hash-split-7z|shasum|--7z --hash --split-size=64K|7z
EOF
rm -rf "$TMP/check"
# --verify tests what was built, whatever the output is named; a zip with a password is
# tested with its password
while IFS='|' read -r case_name opts out; do
  [ -z "$case_name" ] && continue
  case "$opts" in *--7z*|*KEYFILE*) command -v 7z >/dev/null 2>&1 || continue ;; esac
  case "$opts" in *--zip*) command -v zip >/dev/null 2>&1 || continue ;; esac
  case "$opts" in *--use=bzip2*) command -v bzip2 >/dev/null 2>&1 || continue ;; esac
  opts=${opts//KEYFILE/$TMP/check-key.txt}
  rm -rf "$TMP/check" && mkdir -p "$TMP/check"
  case_status=0
  case_out=$($SCRIPT "$TMP/sample.txt" $opts --verify -o "$TMP/check/$out" 2>&1 </dev/null) || case_status=$?
  if [ "$case_status" -ne 0 ] || [ ! -s "$TMP/check/$out" ] || ! echo "$case_out" | grep -q "verified successfully\|Everything is Ok"; then
    echo "❌ Verify test failed ($case_name: status $case_status)"
    echo "$case_out" | tail -5
    FAILED=1
  fi
done <<'EOF'
uncompressed|-n|v-plain
7z|--7z|v.7z
zip|--zip|v.zip
bzip2-named-gz|--use=bzip2|v.tar.gz
zip-password|--zip --key-file KEYFILE|v.zip
EOF
rm -rf "$TMP/check" "$TMP/check-key.txt"
# A zip or 7z manifest lists exactly the archived files, names with spaces whole, whatever
# the output is named (a tar named .zip; --zip and --7z refuse another name): the listing
# follows the format built, not the name
mkdir -p "$TMP/man-in/sub"
echo a > "$TMP/man-in/a.txt"
echo b > "$TMP/man-in/sub/b c.txt"
printf 'pw\n' > "$TMP/man-key"
# The CSV row of a.txt gives its path and size (2 bytes), with GNU tar or bsdtar
while IFS='|' read -r case_name tool opts name; do
  command -v "$tool" >/dev/null 2>&1 || continue
  rm -rf "$TMP/check" && mkdir -p "$TMP/check"
  case_status=0
  (cd "$TMP" && "$script_path" man-in --manifest txt $opts -o "check/$name" </dev/null >/dev/null 2>&1 \
    && "$script_path" man-in --manifest csv $opts -o "check/c-$name" </dev/null >/dev/null 2>&1) || case_status=$?
  listed=$(grep -E '^man-in/' "$TMP/check/$name.txt" 2>/dev/null | sort | tr '\n' '|')
  row=$(awk -F, '$1 == "man-in/a.txt" { print $1 "," $3 }' "$TMP/check/c-$name.csv" 2>/dev/null || true)
  # The name with a space has its own size and type too (a solid 7z gave most files no packed
  # size, and zip names with spaces were split, so their rows were blank)
  row2=$(awk -F, '$1 == "man-in/sub/b c.txt" { print $3 "," $5 }' "$TMP/check/c-$name.csv" 2>/dev/null || true)
  if [ "$case_status" -ne 0 ] || [ "$listed" != 'man-in/a.txt|man-in/sub/b c.txt|' ] || [ "$row" != "man-in/a.txt,2" ] \
    || [ "$row2" != "2,file" ]; then
    echo "❌ Manifest listing test failed ($case_name: status $case_status, listed '$listed', rows '$row' '$row2')"
    FAILED=1
  fi
done <<'EOF'
tar|tar|-n|m.tar
tar-gz-named-zip|tar||m.zip
zip|zip|--zip|m.zip
zip-password|7z|--zip --key-file man-key|p.zip
7z|7z|--7z|m.7z
EOF
# csvhash gives a password zip's or 7z's files no hash (they cannot be read without it),
# and a zip's files their SHA256 (a.txt holds "a" and a newline)
while IFS='|' read -r case_name opts expect; do
  command -v 7z >/dev/null 2>&1 || continue
  rm -rf "$TMP/check" && mkdir -p "$TMP/check"
  case_status=0
  out=check/h.out
  case "$opts" in *--7z*) out=check/h.7z ;; *--zip*) out=check/h.zip ;; esac
  (cd "$TMP" && "$script_path" man-in --manifest csvhash $opts -o "$out" </dev/null >/dev/null 2>&1) || case_status=$?
  hash=$(awk -F, '$1 == "man-in/a.txt" { print $NF }' "$TMP"/check/*.csv 2>/dev/null || true)
  if [ "$case_status" -ne 0 ] || ! printf '%s\n' "$hash" | grep -qxE "$expect"; then
    echo "❌ csvhash test failed ($case_name: status $case_status, hash '$hash')"
    FAILED=1
  fi
done <<'EOF'
zip|--zip|87428fc522803d31065e7bce3cf03fe475096631e5e07bbd7a0fde60c4cf25c7
zip-password|--zip --key-file man-key|N/A \(encrypted\)
7z-password|--7z --key-file man-key|N/A \(encrypted\)
EOF
# SIGCHLD (a child's exit) must not make the manifest of a password 7z fail or wait for good
# (#77): bash 3.2 does not retry an open that it interrupts. The shells that write the manifest
# get SIGCHLD every 50 microseconds or so for 2 seconds from the moment its directory is made,
# in each of five runs.
if command -v 7z >/dev/null 2>&1 && perl -MTime::HiRes -e 1 2>/dev/null; then
  rm -rf "$TMP/check" "$TMP/chld-bin" && mkdir -p "$TMP/check" "$TMP/chld-bin"
  cat > "$TMP/chld-bin/mktemp" <<EOF
#!/bin/bash
$(printf '%q' "$(command -v mktemp)") "\$@" || exit
case "\$*" in *manifest.*) ;; *) exit 0 ;; esac
used=$(printf '%q' "$PWD/$TMP/chld-bin/used")
perl -MTime::HiRes=time,usleep -e '\$end = time + 2; open(F, ">", shift); close F;
    while (time < \$end) { kill "CHLD", -getpgrp; usleep 50 }' "\$used" </dev/null >/dev/null 2>&1 &
while [ ! -e "\$used" ]; do sleep 0.01; done
EOF
  chmod +x "$TMP/chld-bin/mktemp"
  for i in 1 2 3 4 5; do
    case_status=0
    rm -rf "$TMP"/check/f.7z* "$TMP/chld-bin/used"
    case_out=$(cd "$TMP" && PATH="$PWD/chld-bin:$PATH" with_watchdog 60 \
      "$script_path" man-in --manifest txt --7z --key-file man-key -o check/f.7z 2>&1) || case_status=$?
    listed=$(grep -E '^man-in/' "$TMP/check/f.7z.txt" 2>/dev/null | sort | tr '\n' '|' || true)
    if [ "$case_status" -ne 0 ] || [ ! -e "$TMP/chld-bin/used" ] || [ "$listed" != 'man-in/a.txt|man-in/sub/b c.txt|' ]; then
      echo "❌ 7z password manifest under SIGCHLD test failed (run $i: status $case_status, listed '$listed')"
      echo "$case_out" | tail -5
      FAILED=1
      break
    fi
  done
  rm -rf "$TMP/chld-bin"
fi
# With both --zip and --7z a 7z is built; --verify and the manifest treat it as one
if command -v 7z >/dev/null 2>&1 && command -v zip >/dev/null 2>&1; then
  rm -rf "$TMP/check" && mkdir -p "$TMP/check"
  case_status=0
  (cd "$TMP" && "$script_path" man-in --zip --7z --verify --manifest txt -o check/b.7z </dev/null >/dev/null 2>&1) || case_status=$?
  listed=$(grep -E '^man-in/' "$TMP/check/b.7z.txt" 2>/dev/null | sort | tr '\n' '|' || true)
  if [ "$case_status" -ne 0 ] || [ "$listed" != 'man-in/a.txt|man-in/sub/b c.txt|' ]; then
    echo "❌ --zip --7z test failed (status $case_status, listed '$listed')"
    FAILED=1
  fi
fi
# A csvhash manifest of a password zip, under --debug, does not trace the password
if command -v 7z >/dev/null 2>&1; then
  rm -rf "$TMP/check" && mkdir -p "$TMP/check"
  printf 'Mark3rPassw0rd\n' > "$TMP/man-key"
  mkdir -p "$TMP/dbg-csvhash"
  debug_out=$(cd "$TMP" && TMPDIR="$PWD/dbg-csvhash" "$script_path" man-in --debug --zip --key-file man-key --manifest csvhash -o check/d.zip 2>&1 </dev/null || true)
  debug_logs=("$TMP"/dbg-csvhash/fancy-tar-debug.*)
  if echo "$debug_out" | grep -q Mark3rPassw0rd || ! echo "$debug_out" | grep -q '^+ ' \
    || [ ! -d "${debug_logs[0]}" ] || grep -rqF Mark3rPassw0rd "$TMP/dbg-csvhash" \
    || ! grep -q 'N/A (encrypted)' "$TMP/check/d.zip.csv" 2>/dev/null; then
    echo "❌ csvhash --debug password test failed"
    FAILED=1
  fi
  rm -rf "$TMP/dbg-csvhash"
fi
# csvhash takes a member's name literally: a*.txt is not also ab.txt, and its row has its
# own size
for star_opts in --7z --zip ""; do
  [ "$star_opts" = --7z ] && ! command -v 7z >/dev/null 2>&1 && continue
  [ "$star_opts" = --zip ] && ! command -v zip >/dev/null 2>&1 && continue
  rm -rf "$TMP/check" "$TMP/star-in" && mkdir -p "$TMP/check" "$TMP/star-in"
  echo star > "$TMP/star-in/a*.txt"
  echo ab > "$TMP/star-in/ab.txt"
  star_name=s.tar
  [ "$star_opts" = --7z ] && star_name=s.7z
  [ "$star_opts" = --zip ] && star_name=s.zip
  (cd "$TMP" && "$script_path" star-in $star_opts --manifest csvhash -o "check/$star_name" </dev/null >/dev/null 2>&1) || true
  row=$(awk -F, '$1 == "star-in/a*.txt" { print $3 "," $NF }' "$TMP/check/$star_name.csv" 2>/dev/null || true)
  if [ "$row" != 5,685b39f996eaa6f3918c4245da42279cec0d5500a44ceafffa930ee91007e74a ]; then
    echo "❌ csvhash wildcard name test failed (${star_opts:-tar}: row '$row')"
    FAILED=1
  fi
  rm -rf "$TMP/check" "$TMP/star-in"
done
# A hard link in a tar has its target's size and hash, and the type hardlink (it was read
# back as empty: size 0, the hash of nothing)
rm -rf "$TMP/check" "$TMP/hl-in" && mkdir -p "$TMP/check" "$TMP/hl-in"
echo hello > "$TMP/hl-in/f1"
ln "$TMP/hl-in/f1" "$TMP/hl-in/f2"
(cd "$TMP" && "$script_path" hl-in --manifest csvhash -o check/h.tar </dev/null >/dev/null 2>&1) || true
hl_rows=$(awk -F, '$1 ~ /^hl-in\/f[12]$/ { print $3 "," $5 "," $NF }' "$TMP/check/h.tar.csv" 2>/dev/null | sort | tr '\n' '|')
hello_hash=5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03
if [ "$hl_rows" != "6,file,$hello_hash|6,hardlink,$hello_hash|" ]; then
  echo "❌ csvhash hard link test failed (rows '$hl_rows')"
  FAILED=1
fi
rm -rf "$TMP/check" "$TMP/hl-in"
# A hard link to a symbolic link has no contents, as the link it names: N/A (symlink), size 0
# (#157). A hard link to a file keeps its hash. tar names the first member with the contents,
# but an archive may hold a link to a link (here a tar wrapper lists sh2 and fh2 so): it is read
# through the first, plain and split.
rm -rf "$TMP/hs" && mkdir -p "$TMP/hs/in" "$TMP/hs/bin"
(cd "$TMP/hs/in" && echo hello > f && ln -s f sl && ln -P sl sh && ln -P sl sh2 && ln f fh && ln f fh2)
cat > "$TMP/hs/bin/tar" <<EOF
#!/bin/bash
case " \$* " in
  *" -tv "*)
    set -o pipefail
    : > $(printf '%q' "$PWD/$TMP/hs/listed")
    $(printf '%q' "$(type -P tar)") "\$@" | sed -e 's/ sh2 link to sl\$/ sh2 link to sh/' -e 's/ fh2 link to f\$/ fh2 link to fh/'
    ;;
  *) exec $(printf '%q' "$(type -P tar)") "\$@" ;;
esac
EOF
chmod +x "$TMP/hs/bin/tar"
# (the wrapper cases mean nothing unless it lists the links so, and the run lists through it)
hs_listed=$(cd "$TMP/hs/in" && tar -cf ../w.tar sl sh sh2 f fh fh2 && PATH="$PWD/../bin:$PATH" LC_ALL=C tar -tv -f ../w.tar 2>&1 || true)
if [[ "$hs_listed" != *" sh2 link to sh"* ]] || [[ "$hs_listed" != *" fh2 link to fh"* ]]; then
  echo "❌ csvhash hard link to a symbolic link test failed (the tar wrapper lists '$hs_listed')"
  FAILED=1
fi
while IFS='|' read -r hs_case hs_wrap hs_opts hs_file; do
  hs_status=0
  rm -f "$TMP/hs/listed"
  # shellcheck disable=SC2086
  hs_out=$(cd "$TMP/hs/in" && PATH="${hs_wrap:+$PWD/../bin:}$PATH" "$script_path" sl sh sh2 f fh fh2 $hs_opts --manifest csvhash \
    -o "../$hs_file" </dev/null 2>&1) || hs_status=$?
  hs_rows=$(awk -F, 'NR > 1 && NF > 8 { print $1 " " $3 " " $5 " " $NF }' "$TMP/hs/$hs_file.csv" 2>/dev/null | tr '\n' '|')
  hs_want="sl 0 symlink N/A (symlink)|sh 0 hardlink N/A (symlink)|sh2 0 hardlink N/A (symlink)|f 6 file $hello_hash"
  hs_want="$hs_want|fh 6 hardlink $hello_hash|fh2 6 hardlink $hello_hash|"
  [ -z "$hs_wrap" ] || [ -e "$TMP/hs/listed" ] || hs_status="$hs_status, not listed through the wrapper"
  if [ "$hs_status" != 0 ] || [ "$hs_rows" != "$hs_want" ]; then
    echo "❌ csvhash hard link to a symbolic link test failed ($hs_case: status $hs_status, rows '$hs_rows')"
    echo "$hs_out" | tail -3
    FAILED=1
  fi
done <<'EOF'
plain||-n|a.tar
split||--split-size=1K|b.tar.gz
link to a link|wrap|-n|c.tar
split link to a link|wrap|--split-size=1K|d.tar.gz
EOF
rm -rf "$TMP/hs"
# An owner or group name with spaces (domain users) leaves the size and date in their columns
# (#156): stored by a tar wrapper here, plain and split, for each tar's own columns
rm -rf "$TMP/os" && mkdir -p "$TMP/os/in" "$TMP/os/bin"
echo hello > "$TMP/os/in/f" && touch -t 200203040506 "$TMP/os/in/f"
if tar --version 2>/dev/null | grep -q 'GNU tar'; then
  os_names="--owner=fancy\ tar\ user:54321 --group=fancy\ tar\ group:54321"
  os_date="2002-03-04 05:06"
else
  os_names="--uname fancy\ tar\ user --gname fancy\ tar\ group"
  os_date="Mar 4 2002"
fi
cat > "$TMP/os/bin/tar" <<EOF
#!/bin/bash
case " \$* " in
  *" -c "*|*" -cf "*) exec $(printf '%q' "$(type -P tar)") $os_names "\$@" ;;
  *) exec $(printf '%q' "$(type -P tar)") "\$@" ;;
esac
EOF
chmod +x "$TMP/os/bin/tar"
while IFS='|' read -r os_case os_opts os_file; do
  os_status=0
  # shellcheck disable=SC2086
  os_out=$(cd "$TMP/os/in" && PATH="$PWD/../bin:$PATH" "$script_path" f $os_opts --manifest csv -o "../$os_file" </dev/null 2>&1) \
    || os_status=$?
  os_row=$(awk -F, 'NR == 2 { print $1 " " $3 " " $8 }' "$TMP/os/$os_file.csv" 2>/dev/null || true)
  # (the test means nothing unless the archive made holds the names; the split set has one part)
  os_listed=$(LC_ALL=C tar -tvf "$TMP/os/$os_file" 2>&1 || true)
  if [ "$os_status" -ne 0 ] || [ "$os_row" != "f 6 $os_date" ] || [[ "$os_listed" != *"fancy tar user"*"fancy tar group"* ]]; then
    echo "❌ Owner name with spaces manifest test failed ($os_case: status $os_status, row '$os_row', listed as '$os_listed')"
    echo "$os_out" | tail -3
    FAILED=1
  fi
done <<'EOF'
plain|-n|a.tar
split|--split-size=1K|b.tar.gz
EOF
rm -rf "$TMP/os"
# The same with the names found by tar in /etc/passwd and /etc/group, and an owner with no
# name. As root in a Linux container only, as the test adds the names to those files and then
# puts them back.
if [ "$(id -u)" -ne 0 ] || [ "$(uname)" != Linux ] || { [ ! -f /.dockerenv ] && [ ! -f /run/.containerenv ]; }; then
  echo "ℹ️  Skipped owner name in /etc/group with spaces manifest test (needs root in a Linux container)"
else
  rm -rf "$TMP/on" && mkdir -p "$TMP/on/in"
  # (the files are put back from these copies, also by cleanup if the run ends before that)
  if ! cp /etc/passwd "$TMP/on/passwd" || ! cp /etc/group "$TMP/on/group"; then
    echo "❌ Owner name in /etc/group with spaces manifest test failed (could not copy /etc/passwd and /etc/group)"
    FAILED=1
  else
    user_db="$TMP/on"
    # (ids no user or group has, as NSS gives them: one for the names, the next for a file whose
    # owner has none)
    on_id=54321
    while getent passwd "$on_id" >/dev/null || getent passwd "$((on_id + 1))" >/dev/null \
      || getent group "$on_id" >/dev/null || getent group "$((on_id + 1))" >/dev/null; do
      on_id=$((on_id + 2))
    done
    echo "fancy tar user:x:$on_id:$on_id::/:/sbin/nologin" >> /etc/passwd
    echo "fancy tar group:x:$on_id:" >> /etc/group
    (cd "$TMP/on/in" && echo hello > named && echo hello > unnamed && chown "$on_id:$on_id" named \
      && chown "$((on_id + 1)):$((on_id + 1))" unnamed && touch -t 200203040506 named unnamed) || true
    # (the test means nothing unless tar lists the names with their spaces)
    on_names=$(cd "$TMP/on/in" && LC_ALL=C tar -cf - named | LC_ALL=C tar -tvf - 2>&1 || true)
    while IFS='|' read -r on_case on_opts on_file; do
      on_status=0
      # shellcheck disable=SC2086
      on_out=$(cd "$TMP/on/in" && "$script_path" named unnamed $on_opts --manifest csv -o "../$on_file" </dev/null 2>&1) \
        || on_status=$?
      on_rows=$(awk -F, 'NR > 1 && NF > 7 { print $1 " " $3 " " $8 }' "$TMP/on/$on_file.csv" 2>/dev/null | tr '\n' '|')
      if [ "$on_status" -ne 0 ] || [ "$on_rows" != "named 6 2002-03-04 05:06|unnamed 6 2002-03-04 05:06|" ] \
        || [[ "$on_names" != *" fancy tar user/fancy tar group "* ]]; then
        echo "❌ Owner name in /etc/group with spaces manifest test failed ($on_case: status $on_status, rows '$on_rows', listed as '$on_names')"
        echo "$on_out" | tail -3
        FAILED=1
      fi
    done <<'EOF'
plain|-n|a.tar
split|--split-size=1K|b.tar.gz
EOF
    if cat "$TMP/on/passwd" > /etc/passwd && cat "$TMP/on/group" > /etc/group; then
      user_db=""
      rm -rf "$TMP/on"
    else
      echo "❌ Owner name in /etc/group with spaces manifest test failed (could not put /etc/passwd and /etc/group back)"
      FAILED=1
    fi
  fi
fi
# A file given twice, as a and ./a, is archived twice; each row has its hash, not the hash
# of both copies (bsdtar matches ./a for a)
rm -rf "$TMP/check" "$TMP/dup-in" && mkdir -p "$TMP/check" "$TMP/dup-in"
echo hello > "$TMP/dup-in/a"
(cd "$TMP/dup-in" && "$script_path" a ./a --manifest csvhash -o ../check/d.tar </dev/null >/dev/null 2>&1) || true
dup_rows=$(awk -F, 'NR > 1 { print $NF }' "$TMP/check/d.tar.csv" 2>/dev/null | tr '\n' '|')
if [ "$dup_rows" != "$hello_hash|$hello_hash|" ]; then
  echo "❌ csvhash duplicate member test failed (hashes '$dup_rows')"
  FAILED=1
fi
rm -rf "$TMP/check" "$TMP/dup-in"
# A name with a comma and a double quote is one quoted CSV field (RFC 4180), so the columns
# after it stay in place: read back with a CSV parser where python3 is installed
for q_opts in "" --zip --7z; do
  [ "$q_opts" = --7z ] && ! command -v 7z >/dev/null 2>&1 && continue
  [ "$q_opts" = --zip ] && ! command -v zip >/dev/null 2>&1 && continue
  rm -rf "$TMP/check" "$TMP/q-in" && mkdir -p "$TMP/check" "$TMP/q-in"
  echo hello > "$TMP/q-in/a,b\"c.txt"
  q_name=q.tar
  [ "$q_opts" = --7z ] && q_name=q.7z
  [ "$q_opts" = --zip ] && q_name=q.zip
  (cd "$TMP" && "$script_path" q-in $q_opts --manifest csvhash -o "check/$q_name" </dev/null >/dev/null 2>&1) || true
  q_row=$(grep -F '"q-in/a,b""c.txt",' "$TMP/check/$q_name.csv" 2>/dev/null || true)
  q_parsed=""
  q_failed=false
  case "$q_row" in
    *",6,"*",file,1,"*",$hello_hash") ;;
    *) q_failed=true ;;
  esac
  if [ "$q_failed" = false ] && command -v python3 >/dev/null 2>&1; then
    q_parsed=$(python3 -I -c 'import csv, sys
rows = [r for r in csv.reader(open(sys.argv[1], newline="")) if r and r[0] == "q-in/a,b\"c.txt"]
print("|".join(rows[0][i] for i in (2, 4, 5, 8)) if len(rows) == 1 and len(rows[0]) == 9 else "bad")' \
      "$TMP/check/$q_name.csv" 2>/dev/null || true)
    [ "$q_parsed" = "6|file|1|$hello_hash" ] || q_failed=true
  fi
  if [ "$q_failed" = true ]; then
    echo "❌ CSV quoting test failed (${q_opts:-tar}: row '$q_row', parsed '$q_parsed')"
    FAILED=1
  fi
  rm -rf "$TMP/check" "$TMP/q-in"
done
# The compression ratio is written with a decimal point in a locale whose decimal mark is a
# comma (1,00 would split the field)
if [ -n "$de_locale" ] && command -v zip >/dev/null 2>&1; then
  rm -rf "$TMP/check" && mkdir -p "$TMP/check"
  (cd "$TMP" && LC_ALL="$de_locale" "$script_path" man-in --zip --manifest csv -o check/de.zip </dev/null >/dev/null 2>&1) || true
  de_row=$(grep '^man-in/a.txt,' "$TMP/check/de.zip.csv" 2>/dev/null || true)
  if ! printf '%s\n' "$de_row" | awk -F, 'NF == 8 && $4 ~ /^[0-9]+\.[0-9][0-9]$/ { ok = 1 } END { exit !ok }'; then
    echo "❌ CSV ratio locale test failed (row '$de_row')"
    FAILED=1
  fi
  rm -rf "$TMP/check"
else
  echo "ℹ️  Skipped CSV ratio locale test (no de_DE.UTF-8 locale or zip)"
fi
rm -rf "$TMP/check" "$TMP/man-in" "$TMP/man-key"

# A manifest that cannot be written (here, tar fails to list the archive) stops the run with
# exit 2 before anything is written
list_dir="$PWD/$TMP/shims-list"
mkdir -p "$list_dir"
cat > "$list_dir/tar" <<EOF
#!/bin/bash
for a in "\$@"; do case "\$a" in -t|-tf) exit 2 ;; esac; done
exec $(printf '%q' "$(command -v tar)") "\$@"
EOF
chmod +x "$list_dir/tar"
rm -rf "$TMP/check" && mkdir -p "$TMP/check"
case_status=0
case_out=$(PATH="$list_dir:$PATH" $SCRIPT "$TMP/sample.txt" --manifest txt -o "$TMP/check/m.tar.gz" 2>&1 </dev/null) || case_status=$?
if [ "$case_status" -ne 2 ] || ! echo "$case_out" | grep -q "Could not write the manifest" \
  || echo "$case_out" | grep -q "Manifest written" || [ -n "$(ls -A "$TMP/check")" ]; then
  echo "❌ Manifest failure test failed (status $case_status)"
  echo "$case_out" | tail -4
  FAILED=1
fi
rm -rf "$TMP/check"
# The same for a zip that cannot be listed (no unzip) and a 7z (7z l fails), and for a split
# parts list that cannot be written (a split shim leaves a directory in its place)
if command -v 7z >/dev/null 2>&1; then
  printf '#!/bin/bash\n[ "$1" = l ] && exit 2\nexec %q "$@"\n' "$(command -v 7z)" > "$list_dir/7z"
fi
mkdir -p "$list_dir/split"
printf '#!/bin/bash\n%q "$@" || exit\nmkdir "${@: -1}parts.txt"\n' "$(command -v split)" > "$list_dir/split/split"
chmod +x "$list_dir/split/split"
[ -f "$list_dir/7z" ] && chmod +x "$list_dir/7z"
# A listing that fails part way: here 7z prints the archive's one entry up to its size, then
# fails (run without its password there is no entry to print, and it does not). With a password
# the listing before it is the empty-password check's, which must pass (its other one, "7z l"
# with -p, is left alone too).
if command -v 7z >/dev/null 2>&1; then
  mkdir -p "$list_dir/partial"
  cat > "$list_dir/partial/7z" <<EOF
#!/bin/bash
if [ "\$1" = l ] && [[ " \$* " != *" -p "* ]]; then
  if [ -e "\$0.checked" ]; then
    $(printf '%q' "$(command -v 7z)") "\$@" | awk '{ print } /^Size = /{ cut = 2; exit } END { exit cut }'
    exit
  fi
  touch "\$0.checked"   # (it stays for the case without a password, which has no check)
fi
exec $(printf '%q' "$(command -v 7z)") "\$@"
EOF
  chmod +x "$list_dir/partial/7z"
fi
while IFS='|' read -r case_name tool case_path opts message; do
  command -v "$tool" >/dev/null 2>&1 || continue
  rm -rf "$TMP/check" && mkdir -p "$TMP/check"
  case_status=0
  out=m.out
  case "$opts" in *--7z*) out=m.7z ;; *--zip*) out=m.zip ;; esac
  case_out=$(PATH="$case_path" $SCRIPT "$TMP/random.bin" $opts -o "$TMP/check/$out" 2>&1 </dev/null) || case_status=$?
  if [ "$case_status" -ne 2 ] || ! echo "$case_out" | grep -q "$message" \
    || echo "$case_out" | grep -qE 'Manifest written|Archive created successfully' || [ -n "$(ls -A "$TMP/check")" ]; then
    echo "❌ Listing failure test failed ($case_name: status $case_status)"
    echo "$case_out" | tail -4
    FAILED=1
  fi
done <<EOF
zip|zip|$(path_without unzip)|--zip --manifest txt|Could not list
7z|7z|$list_dir:$PATH|--7z --manifest csv|Could not list
7z-password|7z|$list_dir/partial:$PATH|--7z --password=pw --manifest csv|Could not list
7z-partial|7z|$list_dir/partial:$PATH|--7z --manifest csv|Could not list
parts-list|split|$list_dir/split:$PATH|--split-size=50K|Could not write the split parts list
EOF
rm -rf "$TMP/check"
# write_manifest fails when the manifest cannot be written (here, its name is a directory)
mkdir -p "$TMP/man-dir" "$TMP/man-src"
echo a > "$TMP/man-src/a.txt"
tar -cf "$TMP/man.tar" -C "$TMP" man-src
man_status=0
(eval "$(sed -n '/^write_manifest() {/,/^}/p; /^verify_kind() {/,/^}/p; /^sha256_command() {/,/^}/p; /^sha256_hex() {/,/^}/p' "$SCRIPT")"; use_zip=false; use_7z=false; split_size=""
  write_manifest "$TMP/man.tar" txt "$TMP/man-dir") 2>/dev/null || man_status=$?
if [ "$man_status" -eq 0 ] || [ -n "$(ls -A "$TMP/man-dir")" ]; then
  echo "❌ write_manifest write failure test failed"
  FAILED=1
fi
# ... and when a write fails partway, as on a full disk: a file size limit (512 bytes, with
# SIGXFSZ ignored so a write fails instead of the shell stopping), where the system enforces it
# Short names keep the archive's listing (about 100 bytes) under the limit; the csvhash
# rows, each with a 64-character hash, go past it
mkdir -p "$TMP/man-src"
for i in $(seq 1 15); do echo "$i" > "$TMP/man-src/f$i.txt"; done
tar -cf "$TMP/man.tar" -C "$TMP" man-src
# (probed with short appends by the shell, as write_manifest writes: macOS lets those pass it)
limit_works=$( (trap '' XFSZ; ulimit -f 1; for i in $(seq 1 100); do echo "line $i of the limit probe" >> "$TMP/limit-probe" || exit 1; done) 2>/dev/null && echo no || echo yes)
if [ "$limit_works" = yes ]; then
  man_status=0
  (eval "$(sed -n '/^write_manifest() {/,/^}/p; /^verify_kind() {/,/^}/p; /^sha256_command() {/,/^}/p; /^sha256_hex() {/,/^}/p' "$SCRIPT")"; use_zip=false; use_7z=false; split_size=""
    trap '' XFSZ; ulimit -f 1; write_manifest "$TMP/man.tar" csvhash "$TMP/man-out.txt") > "$TMP/man-status.txt" 2>/dev/null || man_status=$?
  # (failing at the writes, not at listing the archive)
  if [ "$man_status" -eq 0 ] || grep -q "Could not list" "$TMP/man-status.txt"; then
    echo "❌ write_manifest partial write test failed"
    FAILED=1
  fi
else
  echo "ℹ️  Skipped manifest partial write test (the file size limit is not enforced here)"
fi
rm -rf "$TMP/man-dir" "$TMP/man-src" "$TMP/man.tar" "$TMP/man-out.txt" "$TMP/limit-probe" "$TMP/man-status.txt"
# A file that cannot be read back gets "N/A (unreadable)", not the hash of nothing, and a warning
mkdir -p "$TMP/man-src"
echo a > "$TMP/man-src/a.txt"
tar -cf "$TMP/man.tar" -C "$TMP" man-src
unread_out=$(eval "$(sed -n '/^write_manifest() {/,/^}/p; /^verify_kind() {/,/^}/p; /^sha256_command() {/,/^}/p; /^sha256_hex() {/,/^}/p' "$SCRIPT")"; use_zip=false; use_7z=false; split_size=""
  shown() { echo "$1"; }
  tar() { if [[ "$1" == -xO* ]]; then return 2; fi; command tar "$@"; }
  write_manifest "$TMP/man.tar" csvhash "$TMP/man-out.csv" 2>&1 || true)
if ! grep -q 'man-src/a.txt,.*,N/A (unreadable)$' "$TMP/man-out.csv" 2>/dev/null || ! echo "$unread_out" | grep -q 'could not be read back'; then
  echo "❌ csvhash unreadable file test failed"
  FAILED=1
fi
rm -rf "$TMP/man-src" "$TMP/man.tar" "$TMP/man-out.csv"
# A split archive's manifest lists the whole set, not what its first part gives: z.txt comes
# after a file larger than a part, so it is only in a later part
rm -rf "$TMP/check" "$TMP/sp-in" && mkdir -p "$TMP/check" "$TMP/sp-in"
head -c 150000 /dev/urandom > "$TMP/sp-in/a.bin"
echo z > "$TMP/sp-in/z.txt"
sp_hash() { { sha256sum 2>/dev/null || shasum -a 256; } < "$1" | awk '{print $1}'; }
while IFS='|' read -r sp_tool sp_opts sp_name; do
  if ! command -v "$sp_tool" >/dev/null 2>&1 || { [ "$sp_tool" = zip ] && ! command -v 7z >/dev/null 2>&1; }; then
    echo "ℹ️  Skipped split manifest test ($sp_name: $sp_tool not installed)"
    continue
  fi
  sp_status=0
  (cd "$TMP" && "$script_path" sp-in/a.bin sp-in/z.txt $sp_opts --split-size=64K --manifest csvhash -o "check/$sp_name" \
    </dev/null >/dev/null 2>&1) || sp_status=$?
  sp_rows=$(awk -F, '$1 ~ /^sp-in\// { print $1 "," $3 "," $NF }' "$TMP/check/$sp_name.csv" 2>/dev/null | sort | tr '\n' '|')
  if [ "$sp_status" -ne 0 ] \
    || [ "$sp_rows" != "sp-in/a.bin,150000,$(sp_hash "$TMP/sp-in/a.bin")|sp-in/z.txt,2,$(sp_hash "$TMP/sp-in/z.txt")|" ]; then
    echo "❌ Split manifest test failed ($sp_name: status $sp_status, rows '$sp_rows')"
    FAILED=1
  fi
done <<'EOF'
tar||s.tar.gz
7z|--7z|s.7z
zip|--zip|s.zip
EOF
# A split tar whose middle part cannot be read is not listed without it: uncompressed, with
# parts that hold whole entries, the stream is still a valid tar, and those files would be
# missing from the manifest with no error
if [ "$(id -u)" -eq 0 ]; then
  echo "ℹ️  Skipped split manifest unreadable part test (root reads every file)"
else
  rm -rf "$TMP/mid-in" && mkdir -p "$TMP/mid-in"
  for mid_i in 1 2 3 4 5 6; do head -c 300 /dev/zero | tr '\0' "$mid_i" > "$TMP/mid-in/f$mid_i"; done
  (cd "$TMP" && "$script_path" mid-in --split-size=1K -o check/mid.tar </dev/null >/dev/null 2>&1) || true
  if [ ! -e "$TMP/check/mid.tar.ab" ]; then
    echo "❌ Split manifest unreadable part test failed (no part mid.tar.ab)"
    FAILED=1
  else
    chmod 000 "$TMP/check/mid.tar.ab"
    mid_status=0
    (eval "$(sed -n '/^[a-z_0-9]*() {/,/^}/p' "$SCRIPT")"; use_zip=false; use_7z=false; split_size=1K; password=""
      write_manifest "$TMP/check/mid.tar" csv "$TMP/check/mid.csv") >/dev/null 2>&1 || mid_status=$?
    chmod 644 "$TMP/check/mid.tar.ab"
    if [ "$mid_status" -eq 0 ]; then
      echo "❌ Split manifest unreadable part test failed (status 0)"
      FAILED=1
    fi
  fi
  rm -rf "$TMP/mid-in"
fi
# Nor is one whose decompressor fails (#127): when its output ends between two entries, tar takes
# that as the end of the archive. The entries start at other places with each tar, so the output
# is cut at each of the first blocks, and not at all (cut 999999: only the status says it failed).
rm -rf "$TMP/dec" && mkdir -p "$TMP/dec/bin" "$TMP/dec/in"
echo a > "$TMP/dec/in/a.txt"
echo b > "$TMP/dec/in/b.txt"
cat > "$TMP/dec/bin/gzip" <<EOF
#!/bin/bash
[ "\$1" = -dc ] || exec $(printf '%q' "$(type -P gzip)") "\$@"
$(printf '%q' "$(type -P gzip)") -dc | { head -c "\$CUT"; cat >/dev/null; }
exit 1
EOF
chmod +x "$TMP/dec/bin/gzip"
for dec_case in txt:1024 txt:2048 txt:3072 txt:4096 txt:999999 csv:999999 tree:999999 csvhash:999999; do
  rm -rf "$TMP/dec/o" && mkdir "$TMP/dec/o"
  dec_status=0
  dec_out=$(cd "$TMP/dec" && CUT=${dec_case#*:} PATH="$PWD/bin:$PATH" "$script_path" in/a.txt in/b.txt --use=gzip --split-size=1M \
    --manifest "${dec_case%:*}" -o o/a.tar.gz 2>&1 </dev/null) || dec_status=$?
  if [ "$dec_status" -ne 2 ] || ! echo "$dec_out" | grep -q "Could not list" || [ -n "$(ls -A "$TMP/dec/o")" ]; then
    echo "❌ Split manifest failed decompressor test failed ($dec_case: status $dec_status)"
    FAILED=1
  fi
done
# Each command of the pipeline that fails once it has passed everything on (stubs, so also as
# root), and what comes of it: no manifest, or the number of files without a hash when it fails
# only as a file is read back. first, last: the cat of that part; list: tar, as it lists;
# parts, globs: what looks for the parts; names: the printf of the names listed, which gives none;
# member: tar, as it writes a file; hash: gzip, after the two listings. padded: no failure, but
# more zeros after the archive than a pipe holds, which tar leaves unread.
while IFS='|' read -r dec_name dec_case dec_want; do
  dec_tool=${dec_name##*.}
  case "$dec_tool" in gz) dec_tool=gzip ;; bz2) dec_tool=bzip2 ;; esac
  if [ "$dec_tool" != tar ] && ! command -v "$dec_tool" >/dev/null 2>&1; then
    echo "ℹ️  Skipped split manifest failed command test ($dec_tool not installed)"
    continue
  fi
  rm -rf "$TMP/dec/o" && mkdir "$TMP/dec/o"
  (cd "$TMP/dec" && "$script_path" in/a.txt in/b.txt --split-size=2K -o "o/$dec_name" </dev/null >/dev/null 2>&1) || true
  dec_last=$(LC_ALL=C ls "$TMP/dec/o/$dec_name".[a-z][a-z] 2>/dev/null | tail -1)
  [ "$dec_case" != padded ] || head -c 3000000 /dev/zero >> "$dec_last"
  dec_status=0
  (eval "$(sed -n '/^[a-z_0-9]*() {/,/^}/p' "$SCRIPT")"; use_zip=false; use_7z=false; split_size=2K; password=""
    case "$dec_case" in
      cat) dec_args="" ;;
      first) dec_args="$TMP/dec/o/$dec_name" ;;
      last) dec_args=$dec_last ;;
    esac
    case "$dec_case" in
      gzip|bzip2|xz) eval "$dec_case() { command $dec_case \"\$@\"; return 1; }" ;;
      hash) gzip() { command gzip "$@"; echo >> "$TMP/dec/o/reads"; [ "$(wc -l < "$TMP/dec/o/reads")" -le 2 ]; }
        # (reads to the end, as the real one may stop before gzip fails)
        tar() { if [[ "$1" == -xO* ]]; then command cat >/dev/null; echo x; else command tar "$@"; fi; } ;;
      cat|first|last) cat() { command cat "$@" || return; [ "$*" != "$dec_args" ]; } ;;
      list) tar() { command tar "$@" || return; [[ "$1" != -t* ]] || return 2; } ;;
      parts) tar_split_parts() { printf '%s\0' "$1".[a-z][a-z]; return 1; } ;;
      globs) tar_part_globs() { echo '[a-z][a-z]'; return 1; } ;;
      names) printf() { [ "${2:-}" = "${listing:-}" ] || builtin printf "$@"; } ;;
      member) tar() { if [[ "$1" == -xO* ]]; then dd bs=1 count=1 2>/dev/null; return 2; else command tar "$@"; fi; } ;;
    esac
    write_manifest "$TMP/dec/o/$dec_name" csvhash "$TMP/dec/o/m.csv") >/dev/null 2>&1 || dec_status=$?
  dec_got="no manifest"
  if [ "$dec_status" -eq 0 ]; then
    dec_got=$(grep -c ',N/A (unreadable)$' "$TMP/dec/o/m.csv" 2>/dev/null) || true
  elif [ -e "$TMP/dec/o/m.csv" ]; then
    dec_got="a manifest and status $dec_status"
  fi
  if [ ! -e "$TMP/dec/o/$dec_name" ] || [ "$dec_got" != "$dec_want" ]; then
    echo "❌ Split manifest failed command test failed ($dec_name, $dec_case: $dec_got, not $dec_want)"
    FAILED=1
  fi
done <<'EOF'
a.tar.gz|gzip|no manifest
a.tar.bz2|bzip2|no manifest
a.tar.xz|xz|no manifest
a.tar|cat|no manifest
a.tar|first|no manifest
a.tar|last|no manifest
a.tar.gz|list|no manifest
a.tar|parts|no manifest
a.tar|globs|no manifest
a.tar|names|no manifest
a.tar.gz|hash|2
a.tar.gz|member|2
a.tar|padded|0
EOF
# A tar that stops once it has its file is no failure, also where SIGPIPE is ignored and the
# commands before it end with an error of their own: each file gets its hash. (lastpipe, which
# bash 4.2 and later take from the environment, runs a pipeline's last command in the shell.)
head -c 600000 /dev/urandom > "$TMP/dec/in/c.bin"
for dec_name in a.tar a.tar.gz; do
  rm -rf "$TMP/dec/o" && mkdir "$TMP/dec/o"
  dec_status=0
  (trap '' PIPE; cd "$TMP/dec" && env BASHOPTS=lastpipe "$script_path" in/a.txt in/b.txt in/c.bin --split-size=200K --manifest csvhash -o "o/$dec_name" \
    </dev/null >/dev/null 2>&1) || dec_status=$?
  dec_rows=$(awk -F, '$1 ~ /^in\// { print $1 "," $NF }' "$TMP/dec/o/$dec_name.csv" 2>/dev/null | tr '\n' '|')
  if [ "$dec_status" -ne 0 ] \
    || [ "$dec_rows" != "in/a.txt,$(sp_hash "$TMP/dec/in/a.txt")|in/b.txt,$(sp_hash "$TMP/dec/in/b.txt")|in/c.bin,$(sp_hash "$TMP/dec/in/c.bin")|" ]; then
    echo "❌ Split manifest ignored SIGPIPE test failed ($dec_name: status $dec_status, rows '$dec_rows')"
    FAILED=1
  fi
done
rm -rf "$TMP/dec"
rm -rf "$TMP/check" "$TMP/sp-in"
# 7z and zip take names starting with - or @ as files, not a switch or a list file, when
# they build an archive (split or not, and a password zip), and the manifest lists them and
# hashes them (-v.txt holds "v" and a newline)
if command -v 7z >/dev/null 2>&1; then
  rm -rf "$TMP/check" "$TMP/at-in" && mkdir -p "$TMP/check" "$TMP/at-in"
  echo v > "$TMP/at-in/-v.txt"
  echo a > "$TMP/at-in/@at.txt"
  while IFS='|' read -r at_opts at_name; do
    at_status=0
    # "." gives the names as found, -v.txt and @at.txt
    (cd "$TMP/at-in" && "$script_path" . $at_opts --manifest csvhash -o "../check/$at_name" </dev/null >/dev/null 2>&1) \
      || at_status=$?
    at_listed=$(awk -F, 'NF >= 9 && $1 ~ /[-@]/ && $1 != "Path" { print $1 }' "$TMP/check/$at_name.csv" 2>/dev/null | sort | tr '\n' '|')
    at_hash=$(awk -F, -v p="\"'-v.txt\"" '$1 == p { print $NF }' "$TMP/check/$at_name.csv" 2>/dev/null)
    case "$at_opts" in *password*) at_want="N/A (encrypted)" ;; *) at_want=73324e1ab1db72ee9eb4fdf1c90a586d67e00ab58330d1cbfea26ecd0a77fa4d ;; esac
    # (each Path with a ' in front and quoted, so no spreadsheet reads it as a formula: #61)
    if [ "$at_status" -ne 0 ] || [ "$at_listed" != "\"'-v.txt\"|\"'@at.txt\"|" ] || [ "$at_hash" != "$at_want" ]; then
      echo "❌ 7z and zip option-like name test failed ($at_opts: status $at_status, listed '$at_listed', hash '$at_hash')"
      FAILED=1
    fi
  done <<'EOF'
--7z|n.7z
--7z --split-size=1K|ns.7z
--zip --password=pw|nz.zip
--zip|nzp.zip
--zip --split-size=64K|nzs.zip
EOF
  rm -rf "$TMP/check" "$TMP/at-in"
fi
# From a directory reached through a symlink, paths stay relative: 7z stored bare names
# (a/same.txt and b/same.txt collided, and the run failed) and tar absolute paths
rm -rf "$TMP/check" "$TMP/sym-real" "$TMP/sym-link" && mkdir -p "$TMP/check" "$TMP/sym-real/a" "$TMP/sym-real/b"
echo 1 > "$TMP/sym-real/a/same.txt"
echo 2 > "$TMP/sym-real/b/same.txt"
ln -s "$PWD/$TMP/sym-real" "$TMP/sym-link"
while IFS='|' read -r sym_tool sym_opts sym_name sym_list; do
  command -v "$sym_tool" >/dev/null 2>&1 || continue
  sym_status=0
  (cd "$TMP/sym-link" && "$script_path" a b $sym_opts -o "$PWD/../check/$sym_name" </dev/null >/dev/null 2>&1) || sym_status=$?
  sym_listed=$(cd "$TMP/check" && eval "$sym_list" 2>/dev/null | sort | tr '\n' '|')
  if [ "$sym_status" -ne 0 ] || [ "$sym_listed" != 'a/same.txt|b/same.txt|' ]; then
    echo "❌ Symlinked working directory test failed ($sym_name: status $sym_status, listed '$sym_listed')"
    FAILED=1
  fi
done <<'EOF'
7z|--7z|s.7z|7z l -slt s.7z | sed -n 's/^Path = //p' | grep -v '^s\.7z$'
tar||s.tar|tar -tf s.tar
EOF
# Absolute paths outside the working directory with the same base name: 7z keeps their
# directories (-spf2) instead of storing two bare same.txt, which fails the run
if command -v 7z >/dev/null 2>&1; then
  for abs_opts in "--7z" "--7z --split-size=1K"; do
    rm -f "$TMP/check"/abs.7z*
    abs_status=0
    (cd "$TMP/check" && "$script_path" "$PWD/../sym-real/a" "$PWD/../sym-real/b" $abs_opts -o abs.7z </dev/null >/dev/null 2>&1) \
      || abs_status=$?
    abs_read="$TMP/check/abs.7z"
    [ -e "$abs_read" ] || abs_read="$TMP/check/abs.7z.001"
    abs_listed=$(7z l -slt "$abs_read" 2>/dev/null | sed -n 's/^Path = //p' | grep -E '/(a|b)/same\.txt$' | sed 's|.*/\([ab]/same\.txt\)$|\1|' | sort | tr '\n' '|')
    if [ "$abs_status" -ne 0 ] || [ "$abs_listed" != 'a/same.txt|b/same.txt|' ]; then
      echo "❌ 7z absolute path test failed ($abs_opts: status $abs_status, listed '$abs_listed')"
      FAILED=1
    fi
  done
fi
rm -rf "$TMP/check" "$TMP/sym-real" "$TMP/sym-link"
# write_parts_list fails when the list cannot be written (here, its name is a directory)
eval "$(sed -n '/^write_parts_list() {/,/^}/p; /^file_size() {/,/^}/p' "$SCRIPT")"
shown() { echo "$1"; }
mkdir -p "$TMP/parts-dir"
if write_parts_list "$TMP/parts-dir" "$TMP/random.bin" 2>/dev/null \
  || ! write_parts_list "$TMP/parts-ok" "$TMP/random.bin" || [ "$(cat "$TMP/parts-ok")" != "$TMP/random.bin 200000" ]; then
  echo "❌ write_parts_list test failed"
  FAILED=1
fi
unset -f shown
rm -rf "$TMP/parts-dir" "$TMP/parts-ok"

# The prompt needs a terminal: script gives it one, and passes it the answer. Input sent
# before the prompt may be discarded, so the answer is repeated until the run ends.
if ! command -v script >/dev/null 2>&1 || ! command -v perl >/dev/null 2>&1; then
  echo "ℹ️  Skipped Cancel test (needs perl and script)"
else
  mkdir -p "$TMP/check"
  echo old > "$TMP/check/c.tar.gz"
  rm -f "$TMP/cancel.status"
  run="$(printf '%q ' "$PWD/$SCRIPT" "$TMP/sample.txt" -o "$TMP/check/c.tar.gz") > $(printf '%q' "$TMP/cancel.out") 2>&1; echo \$? > $(printf '%q' "$TMP/cancel.status")"
  if script --version 2>/dev/null | grep -q util-linux; then
    pty=(script -qec "$run" /dev/null)
  else
    pty=(script -q /dev/null bash -c "$run")
  fi
  perl -e '$| = 1; $SIG{PIPE} = sub { exit }; for (1..120) { select(undef, undef, undef, 0.5); print "c\n" }' \
    | perl -e 'alarm 60; exec @ARGV' "${pty[@]}" >/dev/null 2>&1 || true
  if [ "$(cat "$TMP/cancel.status" 2>/dev/null)" != 2 ] || ! grep -q "Operation cancelled" "$TMP/cancel.out" 2>/dev/null \
    || [ "$(ls -A "$TMP/check")" != c.tar.gz ] || [ "$(cat "$TMP/check/c.tar.gz")" != old ]; then
    echo "❌ Cancel test failed (status $(cat "$TMP/cancel.status" 2>/dev/null))"
    tail -5 "$TMP/cancel.out" 2>/dev/null
    FAILED=1
  fi
  rm -rf "$TMP/check" "$TMP/cancel.out" "$TMP/cancel.status"
fi
fi

if section password; then
# 12. Test a password never reaches a tool's command line (visible to other users in ps)
#     or the --debug output, and the archive opens with that password and no other.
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
# Succeed when command $1 opens archive $2 (in $TMP) with password $3
opens_with() {
  (cd "$TMP" && GNUPGHOME="$gnupg_dec" PW="$3" ARCHIVE="$2" bash -o pipefail -c "$1") </dev/null >/dev/null 2>&1
}
# Succeed when --debug wrote its logs into a new directory under $1 and none holds the password
logs_clean() {
  local dirs=("$1"/fancy-tar-debug.*)
  [ -d "${dirs[0]}" ] && ! grep -rqF -- "$secret" "$1"
}
# name|fancy-tar options|file written|command that must open it with $PW, and only with $PW
while IFS='|' read -r name opts written check; do
  missing=$(missing_for "$name")
  if [ -n "$missing" ]; then
    echo "ℹ️  Skipped $name password test (not installed:$missing)"
    continue
  fi
  : > "$argv_log"
  pw_status=0
  mkdir -p "$TMP/dbg-$name"
  pw_out=$(PATH="$shim_dir:$PATH" GNUPGHOME="$gnupg_enc" TMPDIR="$PWD/$TMP/dbg-$name" $SCRIPT "$TMP/sample.txt" $opts \
    --key-file "$TMP/key.txt" --debug -o "$TMP/$written" 2>&1 </dev/null) || pw_status=$?
  archive="$written"
  [ "$name" = "gpg" ] && archive="$archive.gpg"
  # Check the wrong password first, so nothing it could reuse has been cached yet
  if [ "$pw_status" -ne 0 ] || [ ! -s "$argv_log" ] || grep -qF -- "$secret" "$argv_log" \
    || echo "$pw_out" | grep -qF -- "$secret" || ! echo "$pw_out" | grep -q '^+ ' \
    || ! logs_clean "$TMP/dbg-$name" \
    || opens_with "$check" "$archive" "wrong-$secret" || ! opens_with "$check" "$archive" "$secret" \
    || { [ "$name" = "7z" ] && ! echo "$pw_out" | grep -q "Everything is Ok"; } \
    || { [ "$name" = "zip" ] && ! grep -q "^7z a .*-tzip" "$argv_log"; }; then
    echo "❌ Password handling test failed ($name)"
    sed "s/$secret/<secret>/g" "$argv_log"
    FAILED=1
  fi
done <<'EOF'
openssl|--encrypt=openssl|pw-ossl.tar.gz|openssl enc -d -aes-256-cbc -pbkdf2 -in "$ARCHIVE" -pass env:PW | tar -tzf - | grep -q sample.txt
gpg|--encrypt=gpg|pw-gpg.tar.gz|printf '%s\n' "$PW" | gpg --batch $(gpg --dump-options | grep -qx -- --pinentry-mode && echo --pinentry-mode loopback) --passphrase-fd 0 -d "$ARCHIVE" | tar -tzf - | grep -q sample.txt
7z|--7z --verify|pw.7z|7z t -p"$PW" "$ARCHIVE"
zip|--zip|pw.zip|unzip -P "$PW" -t "$ARCHIVE"
EOF

# Every part of an encrypted split archive is encrypted (gpg and openssl once encrypted only
# the first part, and a split 7z got no password), and the joined parts open with the
# password and no other. Nothing is compressed, so a part left unencrypted would show the
# text, which follows a random file so that it lands in a later part.
head -c 150000 /dev/urandom > "$TMP/split-enc.bin"
for i in $(seq 1 300); do echo "plain-marker-$i"; done > "$TMP/split-enc.txt"
while IFS='|' read -r tool opts written joined check; do
  if [ -n "$(missing_for "$tool")" ]; then
    echo "ℹ️  Skipped split $tool encryption test (not installed:$(missing_for "$tool"))"
    continue
  fi
  rm -rf "$TMP/se" && mkdir -p "$TMP/se"
  se_status=0
  se_out=$(GNUPGHOME="$gnupg_enc" $SCRIPT "$TMP/split-enc.bin" "$TMP/split-enc.txt" $opts --split-size=40K \
    --key-file "$TMP/key.txt" -o "$TMP/se/$written" 2>&1 </dev/null) || se_status=$?
  se_parts=$(ls "$TMP/se" | grep -cv '\.parts\.txt$' || true)
  se_plain=$(cd "$TMP/se" && LC_ALL=C grep -la 'plain-marker' -- * 2>/dev/null | grep -v '\.parts\.txt$' || true)
  if [ "$joined" != "-" ]; then
    (cd "$TMP/se" && LC_ALL=C cat "$written" "$written".[a-z][a-z] > "$joined")
  else
    joined="$written.001"
  fi
  if [ "$se_status" -ne 0 ] || [ "$se_parts" -lt 4 ] || [ -n "$se_plain" ] \
    || opens_with "$check" "se/$joined" "wrong-$secret" || ! opens_with "$check" "se/$joined" "$secret"; then
    echo "❌ Split $tool encryption test failed (status $se_status, $se_parts parts, plaintext in: $se_plain)"
    echo "$se_out" | grep -E 'Error|rror:' | head -3
    FAILED=1
  fi
done <<'EOF'
openssl|--encrypt=openssl|s.tar|joined|openssl enc -d -aes-256-cbc -pbkdf2 -in "$ARCHIVE" -pass env:PW | tar -tf - | grep -q split-enc.txt
gpg|--encrypt=gpg|s.tar|joined|printf '%s\n' "$PW" | gpg --batch $(gpg --dump-options | grep -qx -- --pinentry-mode && echo --pinentry-mode loopback) --passphrase-fd 0 -d "$ARCHIVE" | tar -tf - | grep -q split-enc.txt
7z|--7z --compression=0 --verify|s.7z|-|7z t -p"$PW" "$ARCHIVE"
EOF
rm -rf "$TMP/se" "$TMP/split-enc.bin" "$TMP/split-enc.txt"
# A split zip cannot be encrypted (zip -s takes a password only on its command line, and
# gpg or openssl afterwards would encrypt one part), and --manifest cannot read an encrypted
# split tar: each is refused before anything is written
while IFS='|' read -r opts message; do
  rm -rf "$TMP/se" && mkdir -p "$TMP/se"
  se_status=0
  se_out=$($SCRIPT "$TMP/sample.txt" --split-size=40K -o "$TMP/se/r.out" $opts 2>&1 </dev/null) || se_status=$?
  if [ "$se_status" -ne 2 ] || ! echo "$se_out" | grep -qF -- "$message" || [ -n "$(ls -A "$TMP/se")" ]; then
    echo "❌ Refused split encryption test failed ($opts: status $se_status)"
    echo "$se_out" | tail -2
    FAILED=1
  fi
done <<EOF
--zip --key-file $TMP/key.txt -o $TMP/se/z.zip|A split zip archive cannot be encrypted
--zip --encrypt=openssl --key-file $TMP/key.txt -o $TMP/se/z.zip|A split zip archive cannot be encrypted
--zip --encrypt=gpg -o $TMP/se/z.zip|A split zip archive cannot be encrypted
--encrypt=openssl --key-file $TMP/key.txt --manifest txt|--manifest cannot be used with --split-size and --encrypt=openssl
--encrypt=openssl --key-file $TMP/key.txt -o $TMP/se/named.zip|A split zip archive cannot be encrypted
--key-file $TMP/key.txt -o $TMP/se/named.zip|A split zip archive cannot be encrypted
--encrypt=gpg --recipient nobody@example.invalid -o $TMP/se/named.7z|A split 7z archive is encrypted by 7z, not --encrypt=gpg
--encrypt=openssl --key-file $TMP/key.txt -o $TMP/se/named.7z|A split 7z archive is encrypted by 7z, not --encrypt=openssl
EOF
rm -rf "$TMP/se"
# --recipient is gpg public-key encryption: anywhere else it is refused before anything is
# written, rather than dropped (leaving an archive not encrypted for anyone)
mkdir -p "$TMP/se"
while IFS='|' read -r rc_ext opts message; do
  [ "$rc_ext" = 7z ] && [ -n "$(missing_for 7z)" ] && continue
  rc_status=0
  rc_out=$($SCRIPT "$TMP/sample.txt" --recipient nobody@example.invalid $opts -o "$TMP/se/r.$rc_ext" 2>&1 </dev/null) || rc_status=$?
  if [ "$rc_status" -ne 2 ] || ! echo "$rc_out" | grep -qF -- "$message" || [ -n "$(ls -A "$TMP/se")" ]; then
    echo "❌ Refused --recipient test failed ($opts: status $rc_status)"
    echo "$rc_out" | tail -2
    FAILED=1
  fi
done <<EOF
7z|--7z|--recipient cannot be used with --7z
7z|--7z --encrypt=gpg|--recipient cannot be used with --7z
7z|--7z --key-file $TMP/key.txt|--recipient cannot be used with --7z
tar||--recipient is used only with --encrypt=gpg
zip|--zip|--recipient is used only with --encrypt=gpg
tar|--encrypt=openssl --key-file $TMP/key.txt|--recipient is used only with --encrypt=gpg
tar|--key-file $TMP/key.txt|--recipient is used only with --encrypt=gpg
tar|--encrypt=gpg --key-file $TMP/key.txt|--recipient encrypts for gpg keys, not a password
zip|--zip --encrypt=gpg --password=pw|--recipient encrypts for gpg keys, not a password
EOF
rm -rf "$TMP/se"
# A failing gpg or openssl fails the run (its status is not lost in the pipeline), and a
# split 7z that 7z wrote without the password (as p7zip does when it reads the terminal
# instead of the pipe) is refused by the check of its first volume
mkdir -p "$TMP/se-bin" "$TMP/se"
printf '#!/bin/sh\ncat >/dev/null\nexit 1\n' > "$TMP/se-bin/openssl"
chmod +x "$TMP/se-bin/openssl"
fs=0
fo=$(PATH="$PWD/$TMP/se-bin:$PATH" $SCRIPT "$TMP/sample.txt" --encrypt=openssl --key-file "$TMP/key.txt" \
  --split-size=40K -o "$TMP/se/f.tar" 2>&1 </dev/null) || fs=$?
if [ "$fs" -eq 0 ] || ! echo "$fo" | grep -q 'openssl exited with status 1' || [ -n "$(ls -A "$TMP/se")" ]; then
  echo "❌ Failing split encryption test failed (status $fs)"
  echo "$fo" | tail -3
  FAILED=1
fi
if [ -z "$(missing_for 7z)" ]; then
  real7z=$(command -v 7z)
  cat > "$TMP/se-bin/7z" <<SH
#!/bin/bash
args=( )
for a in "\$@"; do
  [ "\$a" = -p ] && [ "\$1" = a ] || args+=("\$a")
done
exec "$real7z" "\${args[@]}"
SH
  chmod +x "$TMP/se-bin/7z"
  head -c 100000 /dev/urandom > "$TMP/se-rand.bin"
  ps=0
  po=$(PATH="$PWD/$TMP/se-bin:$PATH" $SCRIPT "$TMP/se-rand.bin" --7z --split-size=40K --key-file "$TMP/key.txt" \
    -o "$TMP/se/p.7z" 2>&1 </dev/null) || ps=$?
  if [ "$ps" -eq 0 ] || ! echo "$po" | grep -q 'is not protected by it' || [ -n "$(ls -A "$TMP/se")" ]; then
    echo "❌ Unprotected split 7z test failed (status $ps)"
    echo "$po" | tail -3
    FAILED=1
  fi
fi
rm -rf "$TMP/se" "$TMP/se-bin" "$TMP/se-rand.bin"

# A command that fails once the archive is made stops the run (#122): it exits 2, says why and
# writes nothing, and with --force the old files stay. $FAIL names what the shims make fail in
# the staging directory, with status $FAIL_STATUS (0: it does nothing, yet reports success).
# rm still removes directories, except the manifest's and with rm-all.
fs_dir="$PWD/$TMP/failed-step"
mkdir -p "$fs_dir/bin" "$fs_dir/o"
for tool in mv rm gpg openssl split 7z; do
  type -P "$tool" >/dev/null || continue
  cat > "$fs_dir/bin/$tool" <<EOF
#!/bin/bash
case "$tool:\$FAIL:\$*" in
  rm:*rm-all*:*/.fancy-tar.*|rm:rm-manifest:-rf*/.manifest.*) exit 1 ;;
  rm:*:-rf*) ;;
  mv:mv-copies:*/.fancy-tar.*) [ "\$1" != -f ] || shift; exec cp "\$@" ;;
  mv:mv:*/.fancy-tar.*|rm:rm:*/.fancy-tar.*) exit "\${FAIL_STATUS:-1}" ;;
  openssl:*symlink*:enc\ *)
    for arg; do case "\$arg" in */.fancy-tar.*.gz) dir="\${arg%/*}" ;; esac; done
    mv "\$dir" "\$dir.moved" && ln -s $(printf '%q' "$fs_dir/other") "\$dir"
    exit 1 ;;
  gpg:*encrypt*:*--output*|openssl:*encrypt*:enc\ *|split:*split:*) cat >/dev/null; exit "\${FAIL_STATUS:-1}" ;;
  7z:volume:a\ *)
    # Leave no volume
    $(printf '%q' "$(type -P "$tool")") "\$@" || exit
    for arg; do case "\$arg" in */.fancy-tar.*.7z) rm -f "\$arg".0* ;; esac; done
    exit 0 ;;
esac
exec $(printf '%q' "$(type -P "$tool")") "\$@"
EOF
done
chmod +x "$fs_dir/bin"/*
# Run the cases on stdin: tool needed|what fails|its status|output name|message|options
failed_step_cases() {
  local tool fail fail_status name message opts force status out left
  while IFS='|' read -r tool fail fail_status name message opts; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      echo "ℹ️  Skipped failed $fail test for $opts (not installed: $tool)"
      continue
    fi
    for force in "" --force; do
      rm -rf "$fs_dir/o" && mkdir -p "$fs_dir/o"
      if [ -n "$force" ]; then
        echo old > "$fs_dir/o/$name"
        echo old > "$fs_dir/o/$name.sha256"
      fi
      status=0
      out=$(FAIL="$fail" FAIL_STATUS="$fail_status" PATH="$fs_dir/bin:$PATH" $SCRIPT "$TMP/sample.txt" $opts $force \
        -o "$fs_dir/o/$name" 2>&1 </dev/null) || status=$?
      left=$(cd "$fs_dir/o" && ls -A | tr '\n' ' ')
      if [ "$status" -ne 2 ] || ! echo "$out" | grep -qF -- "$message" || [ "$left" != "${force:+$name $name.sha256 }" ] \
        || { [ -n "$force" ] && [ "$(cat "$fs_dir/o/$name" "$fs_dir/o/$name.sha256")" != "$(printf 'old\nold')" ]; }; then
        echo "❌ Failed $fail (status $fail_status) does not stop the run ($name $opts $force: status $status, left: $left)"
        echo "$out" | tail -3
        FAILED=1
      fi
    done
  done
}
failed_step_cases <<EOF
openssl|mv|1|a.tar.gz|Could not finish the encryption|--encrypt=openssl --password=pw --hash
openssl|mv|0|a.tar.gz|Could not finish the encryption|--encrypt=openssl --password=pw
openssl|rm|1|a.tar.gz|Could not remove the working file|--encrypt=openssl --password=pw
openssl|encrypt|0|a.tar.gz|encrypted archive is missing or empty|--encrypt=openssl --password=pw
gpg|rm|1|a.tar.gz|Could not remove the working file|--encrypt=gpg --password=pw --hash
gpg|rm|0|a.tar.gz|Could not remove the working file|--encrypt=gpg --password=pw
gpg|rm|1|a.tar.gz.gpg|Could not remove the working file|--encrypt=gpg --password=pw
gpg|mv|1|a.tar.gz.gpg|Could not rename the archive|--encrypt=gpg --password=pw
gpg|encrypt|0|a.tar.gz|encrypted archive is missing or empty|--encrypt=gpg --password=pw
7z|rm|1|a.7z|Could not remove the working file|--7z --password=pw
7z|rm|1|a.7z|Could not remove the working file|--7z --password=pw --split-size=1M
openssl|mv|1|a.tar.gz|first part of the archive|--encrypt=openssl --password=pw --split-size=1M
openssl|mv|0|a.tar.gz|first part of the archive|--encrypt=openssl --password=pw --split-size=1M
split|mv-copies|0|a.tar.gz|first part of the archive|--split-size=1M
openssl|encrypt|0|a.tar.gz|first part of the archive|--encrypt=openssl --password=pw --split-size=1M
7z|volume|0|a.7z|has no parts|--7z --split-size=1M
split|split|0|a.tar.gz|first part of the archive|--split-size=1M
tar|rm-manifest|1|a.tar.gz|Could not write the manifest|--manifest text
tar|rm-manifest|1|a.tar.gz|Could not write the manifest|--manifest text --split-size=1M
EOF
# When nothing can be removed, the run says so and leaves the file it could not remove empty:
# after encryption, and when encryption itself fails
while IFS='|' read -r tool fail name file; do
  command -v "$tool" >/dev/null 2>&1 || continue
  rm -rf "$fs_dir/o" && mkdir -p "$fs_dir/o"
  fs=0
  fo=$(FAIL="$fail" PATH="$fs_dir/bin:$PATH" $SCRIPT "$TMP/sample.txt" --encrypt="$tool" --password=pw \
    -o "$fs_dir/o/$name" 2>&1 </dev/null) || fs=$?
  file=$(echo "$fs_dir/o"/.fancy-tar.*/"$file")
  if [ "$fs" -ne 2 ] || ! echo "$fo" | grep -q "Could not remove the staging directory" \
    || [ -n "$(ls "$fs_dir/o")" ] || [ ! -e "$file" ] || [ -s "$file" ]; then
    echo "❌ Failed removal of everything does not stop the run ($tool, $fail: status $fs)"
    echo "$fo" | tail -3
    FAILED=1
  fi
done <<EOF
openssl|rm-all|a.tar.gz|a.tar.gz
openssl|rm-all encrypt|a.tar.gz|a.tar.gz
gpg|rm-all encrypt|a.tar.gz.gpg|a.tar.gz.tmp
EOF
# ...and leaves alone a file of the caller's named as its own working files are
mkdir -p "$fs_dir/cwd" "$fs_dir/o2"
echo keep > "$fs_dir/cwd/.tmp"
fs=0
(cd "$fs_dir/cwd" && FAIL="rm-all split" FAIL_STATUS=1 PATH="$fs_dir/bin:$PATH" "$script_path" .tmp --split-size=1M \
  -o "$fs_dir/o2/a.tar.gz" >/dev/null 2>&1 </dev/null) || fs=$?
if [ "$fs" -ne 2 ] || [ "$(cat "$fs_dir/cwd/.tmp" 2>/dev/null)" != keep ]; then
  echo "❌ Failed removal of everything changed a file of the caller's (status $fs)"
  FAILED=1
fi
# A staging directory that is a symlink is left alone
if command -v openssl >/dev/null 2>&1; then
  mkdir -p "$fs_dir/other" "$fs_dir/o3"
  echo keep > "$fs_dir/other/a.tar.gz"
  fs=0
  FAIL="rm-all symlink" PATH="$fs_dir/bin:$PATH" $SCRIPT "$TMP/sample.txt" --encrypt=openssl --password=pw \
    -o "$fs_dir/o3/a.tar.gz" >/dev/null 2>&1 </dev/null || fs=$?
  if [ "$fs" -ne 2 ] || [ ! -d "$(echo "$fs_dir/o3"/.fancy-tar.*.moved)" ] \
    || [ "$(cat "$fs_dir/other/a.tar.gz" 2>/dev/null)" != keep ]; then
    echo "❌ Staging directory that is a symlink test failed (status $fs)"
    FAILED=1
  fi
fi

# --recipient (also unsplit, with names that hold spaces, quotes and $( )), and a split tar
# for --recipient: every part is encrypted to the key, and the joined parts
# decrypt with it. A key that is not trusted is refused before anything is written (gpg in
# batch mode cannot ask whether to use it).
if ! command -v gpg >/dev/null 2>&1; then
  echo "ℹ️  Skipped gpg recipient tests, split and not (not installed: gpg)"
else
  gnupg_own=$(mktemp -d)
  gnupg_other=$(mktemp -d)
  rm -rf "$TMP/se" && mkdir -p "$TMP/se"
  rc_status=0
  for home in "$gnupg_own" "$gnupg_other"; do
    GNUPGHOME="$home" gpg --batch --passphrase '' --quick-gen-key "fancy-tar test <$(basename "$home")@example.invalid>" \
      future-default default never >/dev/null 2>&1 || rc_status=1
  done
  GNUPGHOME="$gnupg_other" gpg --batch --export > "$TMP/se-other.pub" 2>/dev/null || rc_status=1
  GNUPGHOME="$gnupg_own" gpg --batch --import "$TMP/se-other.pub" >/dev/null 2>&1 || rc_status=1
  own_id="$(basename "$gnupg_own")@example.invalid"
  other_id="$(basename "$gnupg_other")@example.invalid"
  if [ "$rc_status" -ne 0 ]; then
    echo "❌ Split gpg recipient test failed (could not make test keys)"
    FAILED=1
  else
    # gpg compresses: random data makes several parts, and the text follows it
    head -c 30000 /dev/urandom > "$TMP/se-rand.bin"
    for i in $(seq 1 3000); do echo "plain-marker-$i"; done > "$TMP/se-in.txt"
    rc_out=$(GNUPGHOME="$gnupg_own" $SCRIPT "$TMP/se-rand.bin" "$TMP/se-in.txt" --encrypt=gpg --recipient "$own_id" \
      --split-size=10K -o "$TMP/se/r.tar" 2>&1 </dev/null) || rc_status=$?
    rc_plain=$(cd "$TMP/se" && LC_ALL=C grep -la 'plain-marker' -- * 2>/dev/null | grep -v '\.parts\.txt$' || true)
    (cd "$TMP/se" && LC_ALL=C cat r.tar r.tar.[a-z][a-z] > joined) 2>/dev/null
    if [ "$rc_status" -ne 0 ] || [ ! -e "$TMP/se/r.tar.ab" ] || [ -n "$rc_plain" ] \
      || ! GNUPGHOME="$gnupg_own" gpg --batch -d "$TMP/se/joined" 2>/dev/null | tar -tf - | grep -q se-in.txt; then
      echo "❌ Split gpg recipient test failed (status $rc_status, plaintext in: $rc_plain)"
      echo "$rc_out" | tail -3
      FAILED=1
    fi
    # Without --split-size, gpg gets each argument as given: an output name with spaces,
    # quotes and $( ) is encrypted under exactly that name, and a recipient is a name only
    rm -rf "$TMP/se" && mkdir -p "$TMP/se"
    odd_name='r $(touch gpg-ran) "q" x.tar'
    rc_status=0
    rc_out=$(cd "$TMP/se" && GNUPGHOME="$gnupg_own" "$script_path" "$OLDPWD/$TMP/se-in.txt" --encrypt=gpg \
      --recipient "$own_id" -o "$odd_name" 2>&1 </dev/null) || rc_status=$?
    # Decrypted to a file: GNU tar detects the compression of a file, not of a pipe
    GNUPGHOME="$gnupg_own" gpg --batch -o "$TMP/se/odd-plain" -d "$TMP/se/$odd_name.gpg" >/dev/null 2>&1 || true
    if [ "$rc_status" -ne 0 ] || [ -e "$TMP/se/gpg-ran" ] || [ ! -s "$TMP/se/$odd_name.gpg" ] \
      || ! tar -tf "$TMP/se/odd-plain" 2>/dev/null | grep -q se-in.txt; then
      echo "❌ gpg recipient argument test failed (status $rc_status)"
      echo "$rc_out" | tail -3
      FAILED=1
    fi
    rm -rf "$TMP/se" && mkdir -p "$TMP/se"
    rc_status=0
    rc_out=$(cd "$TMP/se" && GNUPGHOME="$gnupg_own" "$script_path" "$OLDPWD/$TMP/se-in.txt" --encrypt=gpg \
      --recipient 'nobody$(touch gpg-ran)' -o r.tar 2>&1 </dev/null) || rc_status=$?
    if [ "$rc_status" -ne 2 ] || [ -e "$TMP/se/gpg-ran" ] \
      || ! echo "$rc_out" | grep -qF "Failed to encrypt with GPG public key(s)"; then
      echo "❌ gpg recipient argument test failed (unknown recipient: status $rc_status)"
      FAILED=1
    fi
    rm -rf "$TMP/se" && mkdir -p "$TMP/se"
    rc_status=0
    rc_out=$(GNUPGHOME="$gnupg_own" $SCRIPT "$TMP/se-in.txt" --encrypt=gpg --recipient "$other_id" \
      --split-size=10K -o "$TMP/se/r.tar" 2>&1 </dev/null) || rc_status=$?
    if [ "$rc_status" -ne 2 ] || ! echo "$rc_out" | grep -qF -- "gpg cannot encrypt for every --recipient" \
      || [ -n "$(ls -A "$TMP/se")" ]; then
      echo "❌ Split gpg untrusted recipient test failed (status $rc_status)"
      echo "$rc_out" | tail -3
      FAILED=1
    fi
    # A failed file command stops the run, as above
    GNUPGHOME="$gnupg_own" failed_step_cases <<EOF
gpg|rm|1|a.tar.gz|Could not remove the working file|--encrypt=gpg --recipient $own_id
gpg|rm|0|a.tar.gz|Could not remove the working file|--encrypt=gpg --recipient $own_id
gpg|rm|1|a.tar.gz.gpg|Could not remove the working file|--encrypt=gpg --recipient $own_id
gpg|mv|1|a.tar.gz.gpg|Could not rename the archive|--encrypt=gpg --recipient $own_id
EOF
  fi
  for home in "$gnupg_own" "$gnupg_other"; do
    GNUPGHOME="$home" gpgconf --kill gpg-agent >/dev/null 2>&1 || true
    rm -rf "$home"
  done
  rm -rf "$TMP/se" "$TMP/se-in.txt" "$TMP/se-rand.bin" "$TMP/se-other.pub"
fi
rm -rf "$fs_dir"

# Encryption with no password given and no terminal to ask on is refused before anything is
# written (it once used the fixed password "test")
while IFS='|' read -r tool written opts; do
  if [ -n "$(missing_for "$tool")" ]; then
    echo "ℹ️  Skipped no-terminal password test for $opts (not installed:$(missing_for "$tool"))"
    continue
  fi
  rm -rf "$TMP/nopw" && mkdir -p "$TMP/nopw"
  nopw_status=0
  nopw_out=$($SCRIPT "$TMP/sample.txt" $opts -o "$TMP/nopw/$written" 2>&1 </dev/null) || nopw_status=$?
  # Refused before any work: nothing is archived, then thrown away
  if [ "$nopw_status" -ne 2 ] || ! echo "$nopw_out" | grep -qF -- "--encrypt needs a password, and there is no terminal" \
    || echo "$nopw_out" | grep -q "Archiving files" || [ -n "$(ls -A "$TMP/nopw")" ] || ls -d "$TMP"/nopw/.fancy-tar.* >/dev/null 2>&1; then
    echo "❌ No-terminal password test failed ($opts: status $nopw_status)"
    echo "$nopw_out" | tail -2
    FAILED=1
  fi
done <<'EOF'
openssl|o.tar.gz|--encrypt=openssl
gpg|o.tar.gz|--encrypt=gpg
gpg|o.tar.gz|--encrypt
7z|o.7z|--7z --encrypt
gpg|o.zip|--zip --encrypt
openssl|o.tar.gz|--encrypt=openssl --split-size=1K
7z|o.7z|--7z --encrypt --split-size=1K
EOF
rm -rf "$TMP/nopw"
# --password= or --key-file= with nothing after it is refused, as --password "" is (it once
# wrote a zip or 7z with no password, and exited 0)
for opts in "--zip --password=" "--7z --password=" "--encrypt=openssl --password=" "--zip --key-file=" "--7z --key-file="; do
  rm -rf "$TMP/nopw" && mkdir -p "$TMP/nopw"
  nopw_status=0
  nopw_out=$($SCRIPT "$TMP/sample.txt" $opts -o "$TMP/nopw/o.out" 2>&1 </dev/null) || nopw_status=$?
  if [ "$nopw_status" -ne 2 ] || ! echo "$nopw_out" | grep -qE -- "--password requires a value|--key-file requires a file path" \
    || [ -n "$(ls -A "$TMP/nopw")" ]; then
    echo "❌ Empty --password= or --key-file= test failed ($opts: status $nopw_status)"
    FAILED=1
  fi
done
rm -rf "$TMP/nopw"

# With a terminal, p7zip reads the password from it instead of the pipe: run under a pty
# (with a watchdog, since that used to hang) and check the archive takes the key file's password
if ! command -v perl >/dev/null 2>&1 || ! command -v script >/dev/null 2>&1; then
  echo "ℹ️  Skipped password-with-terminal test (needs perl and script)"
else
  for name in 7z zip; do
    [ -n "$(missing_for "$name")" ] && continue
    run="$(printf '%q ' "$PWD/$SCRIPT" "$TMP/sample.txt" "--$name" --key-file "$TMP/key.txt" -o "$TMP/tty.$name") >/dev/null 2>&1; echo \$? > $(printf '%q' "$TMP/tty.$name.status")"
    if script --version 2>/dev/null | grep -q util-linux; then
      pty=(script -qec "$run" /dev/null)
    else
      pty=(script -q /dev/null bash -c "$run")
    fi
    perl -e 'alarm 60; exec @ARGV' "${pty[@]}" </dev/null >/dev/null 2>&1 || true
    # Without setsid and perl 7z cannot be run without the terminal: the run must refuse,
    # whether the password is given or is to be prompted for (--7z --encrypt), and also for a
    # split set named .7z without --7z
    for how in key prompt split; do
      [ "$how" != key ] && [ "$name" = zip ] && continue
      pw_opts=("--$name" --key-file "$TMP/key.txt")
      [ "$how" = prompt ] && pw_opts=("--$name" --encrypt)
      [ "$how" = split ] && pw_opts=(--split-size=1M --key-file "$TMP/key.txt")
      out="$TMP/nohelper-$how.$name"
      nohelper="PATH=$(printf '%q' "$(path_without setsid perl)") $(printf '%q ' "$PWD/$SCRIPT" "$TMP/sample.txt" "${pw_opts[@]}" -o "$out") > $(printf '%q' "$out.out") 2>&1"
      if script --version 2>/dev/null | grep -q util-linux; then
        nohelper_pty=(script -qec "$nohelper" /dev/null)
      else
        nohelper_pty=(script -q /dev/null bash -c "$nohelper")
      fi
      perl -e 'alarm 30; exec @ARGV' "${nohelper_pty[@]}" </dev/null >/dev/null 2>&1 || true
      if ! grep -q "needs setsid or perl" "$out.out" 2>/dev/null || [ -e "$out" ] || [ -e "$out.001" ]; then
        echo "❌ Password with a terminal and no setsid or perl test failed ($name, $how)"
        cat "$out.out" 2>/dev/null
        FAILED=1
      fi
    done
    check="7z t -p\"\$PW\" \"\$ARCHIVE\""
    [ "$name" = "zip" ] && check="unzip -P \"\$PW\" -t \"\$ARCHIVE\""
    if [ "$(cat "$TMP/tty.$name.status" 2>/dev/null)" != 0 ] \
      || opens_with "$check" "tty.$name" "wrong-$secret" || ! opens_with "$check" "tty.$name" "$secret"; then
      echo "❌ Password with a terminal test failed ($name)"
      FAILED=1
    fi
  done
  # A password typed at the prompt for gpg may be longer than the 128 bytes 7z takes, even
  # with --zip (the zip itself then has no password)
  if command -v gpg >/dev/null 2>&1 && command -v zip >/dev/null 2>&1; then
    long_pw=$(printf 'p%.0s' $(seq 1 129))
    run="GNUPGHOME=$(printf '%q' "$gnupg_enc") $(printf '%q ' "$PWD/$SCRIPT" "$TMP/sample.txt" --zip --encrypt=gpg -o "$TMP/longpw.zip") >/dev/null 2>&1; echo \$? > $(printf '%q' "$TMP/longpw.status")"
    if script --version 2>/dev/null | grep -q util-linux; then
      pty=(script -qec "$run" /dev/null)
    else
      pty=(script -q /dev/null bash -c "$run")
    fi
    # Type the password and its confirmation once the prompt is up
    { sleep 2; printf '%s\n' "$long_pw"; sleep 1; printf '%s\n' "$long_pw"; wait_for "$TMP/longpw.status" 8; } \
      | perl -e 'alarm 30; exec @ARGV' "${pty[@]}" >/dev/null 2>&1 || true
    # Decrypt to a file and test the zip; the first 128 bytes alone must not open it
    gpg_check='rm -f longpw-dec.zip; printf "%s\n" "$PW" | gpg --batch $(gpg --dump-options | grep -qx -- --pinentry-mode && echo --pinentry-mode loopback) --passphrase-fd 0 -o longpw-dec.zip -d "$ARCHIVE" && unzip -tq longpw-dec.zip'
    if [ "$(cat "$TMP/longpw.status" 2>/dev/null)" != 0 ] || ! opens_with "$gpg_check" longpw.zip.gpg "$long_pw" \
      || opens_with "$gpg_check" longpw.zip.gpg "${long_pw:0:128}"; then
      echo "❌ Long password typed for gpg test failed"
      FAILED=1
    fi
  fi
  # An empty password typed at the prompt is refused and asked for again; the archive then
  # takes the password typed next
  if command -v openssl >/dev/null 2>&1; then
    run="$(printf '%q ' "$PWD/$SCRIPT" "$TMP/sample.txt" --encrypt=openssl -o "$TMP/emptypw.tar.gz") > $(printf '%q' "$TMP/emptypw.out") 2>&1; echo \$? > $(printf '%q' "$TMP/emptypw.status")"
    if script --version 2>/dev/null | grep -q util-linux; then
      pty=(script -qec "$run" /dev/null)
    else
      pty=(script -q /dev/null bash -c "$run")
    fi
    { sleep 2; printf '\n'; sleep 1; printf '\n'; sleep 1; printf '%s\n' "$secret"; sleep 1; printf '%s\n' "$secret"; wait_for "$TMP/emptypw.status" 8; } \
      | perl -e 'alarm 30; exec @ARGV' "${pty[@]}" >/dev/null 2>&1 || true
    ossl_check='openssl enc -d -aes-256-cbc -pbkdf2 -in "$ARCHIVE" -pass env:PW | tar -tzf - | grep -q sample.txt'
    if [ "$(cat "$TMP/emptypw.status" 2>/dev/null)" != 0 ] || ! grep -q "cannot be empty" "$TMP/emptypw.out" 2>/dev/null \
      || ! opens_with "$ossl_check" emptypw.tar.gz "$secret" || opens_with "$ossl_check" emptypw.tar.gz ""; then
      echo "❌ Empty password at the prompt test failed (status $(cat "$TMP/emptypw.status" 2>/dev/null))"
      FAILED=1
    fi
    # End of input at the prompt stops the run (it once asked again for ever)
    run="$(printf '%q ' "$PWD/$SCRIPT" "$TMP/sample.txt" --encrypt=openssl -o "$TMP/eofpw.tar.gz") > $(printf '%q' "$TMP/eofpw.out") 2>&1; echo \$? > $(printf '%q' "$TMP/eofpw.status")"
    if script --version 2>/dev/null | grep -q util-linux; then
      pty=(script -qec "$run" /dev/null)
    else
      pty=(script -q /dev/null bash -c "$run")
    fi
    { sleep 2; } | perl -e 'alarm 30; exec @ARGV' "${pty[@]}" >/dev/null 2>&1 || true
    if [ "$(cat "$TMP/eofpw.status" 2>/dev/null)" != 2 ] || ! grep -q "No password entered" "$TMP/eofpw.out" 2>/dev/null \
      || [ -e "$TMP/eofpw.tar.gz" ]; then
      echo "❌ End of input at the password prompt test failed (status $(cat "$TMP/eofpw.status" 2>/dev/null))"
      FAILED=1
    fi
  fi
fi

# If 7z never gets the password (here a shim cuts off its stdin), p7zip writes an archive with
# an empty password and exits 0: the run must fail and leave no archive behind
if [ -z "$(missing_for zip)" ]; then
  nopw_dir="$PWD/$TMP/shims-nopw"
  mkdir -p "$nopw_dir"
  printf '#!/bin/bash\nexec %q "$@" </dev/null\n' "$(command -v 7z)" > "$nopw_dir/7z"
  chmod +x "$nopw_dir/7z"
  # The last case has no extension, so it is written as name.7z: nothing may be left at either
  for out in nopw.7z nopw.zip nopw-noext; do
    opt=--7z
    case "$out" in nopw.zip) opt=--zip ;; esac
    nopw_status=0
    PATH="$nopw_dir:$PATH" $SCRIPT "$TMP/sample.txt" $opt --key-file "$TMP/key.txt" \
      -o "$TMP/$out" </dev/null >/dev/null 2>&1 || nopw_status=$?
    if [ "$nopw_status" -ne 2 ] || [ -e "$TMP/$out" ] || [ -e "$TMP/$out.7z" ]; then
      echo "❌ Password not received by 7z test failed ($out)"
      FAILED=1
    fi
  done
  # The same with pipefail inherited (SHELLOPTS) and a long listing, which a check that
  # stops reading early would cut short
  mkdir -p "$TMP/many"
  for i in $(seq 1 1000); do echo "$i" > "$TMP/many/f$i"; done
  nopw_status=0
  env SHELLOPTS=braceexpand:hashall:interactive-comments:pipefail PATH="$nopw_dir:$PATH" \
    $SCRIPT "$TMP/many" --7z --key-file "$TMP/key.txt" -o "$TMP/nopw-many.7z" </dev/null >/dev/null 2>&1 || nopw_status=$?
  if [ "$nopw_status" -ne 2 ] || [ -e "$TMP/nopw-many.7z" ]; then
    echo "❌ Password not received by 7z test failed (pipefail, many files)"
    FAILED=1
  fi
  # An archive of only empty files has nothing encrypted but its headers: written without
  # the password (empty or plain headers), its names would list without one
  mkdir -p "$TMP/nopw-empty"
  : > "$TMP/nopw-empty/empty.txt"
  nopw_status=0
  PATH="$nopw_dir:$PATH" $SCRIPT "$TMP/nopw-empty" --7z --key-file "$TMP/key.txt" -o "$TMP/nopw-empty.7z" \
    </dev/null >/dev/null 2>&1 || nopw_status=$?
  if [ "$nopw_status" -ne 2 ] || [ -e "$TMP/nopw-empty.7z" ]; then
    echo "❌ Password not received by 7z test failed (only empty files)"
    FAILED=1
  fi
  rm -rf "$TMP/nopw-empty"
  # 7z given another password than the user's writes an archive the user cannot open: the
  # check lists it with the user's, which fails
  other_dir="$PWD/$TMP/shims-other"
  mkdir -p "$other_dir"
  printf '#!/bin/bash\nif [ "$1" = a ]; then printf "other\\nother\\n" | %q "$@"; exit; fi\nexec %q "$@"\n' \
    "$(command -v 7z)" "$(command -v 7z)" > "$other_dir/7z"
  chmod +x "$other_dir/7z"
  nopw_status=0
  PATH="$other_dir:$PATH" $SCRIPT "$TMP/sample.txt" --7z --password=pw -o "$TMP/nopw-other.7z" </dev/null >/dev/null 2>&1 \
    || nopw_status=$?
  if [ "$nopw_status" -ne 2 ] || [ -e "$TMP/nopw-other.7z" ]; then
    echo "❌ Password not received by 7z test failed (another password)"
    FAILED=1
  fi
fi

# An archive whose files are all empty has nothing encrypted for that check to test, and
# must not be refused
if [ -z "$(missing_for zip)" ]; then
  : > "$TMP/empty.txt"
  for name in 7z zip; do
    empty_status=0
    $SCRIPT "$TMP/empty.txt" "--$name" --key-file "$TMP/key.txt" -o "$TMP/empty.$name" \
      </dev/null >/dev/null 2>&1 || empty_status=$?
    if [ "$empty_status" -ne 0 ] || [ ! -f "$TMP/empty.$name" ]; then
      echo "❌ Password archive of an empty file test failed ($name)"
      FAILED=1
    fi
  done
fi

# Ctrl-C while 7z tests or lists the archive (the empty-password check, --verify, and the
# manifest's listing) stops the run and that 7z at once, though 7z runs without a terminal. A
# shim stalls the chosen test and marks when it starts. SIGINT goes to the whole process group,
# as from a terminal; perl undoes the SIGINT-ignore that background jobs get, and gives the run
# its own group.
if [ -z "$(missing_for 7z)" ] && command -v perl >/dev/null 2>&1; then
  slow_dir="$PWD/$TMP/shims-slow"
  mkdir -p "$slow_dir"
  cat > "$slow_dir/7z" <<EOF
#!/bin/bash
# The empty-password check lists a 7z with the password ("7z l", no -p), then the manifest
# does; --verify runs "7z t"
if [ "\$1" = l ] && [[ " \$* " != *" -p "* ]] && [ "\$STALL" = manifest ] && [ ! -e "\$MARK.check" ]; then
  touch "\$MARK.check"
elif { [ "\$STALL" = check ] && [ "\$1" = l ] && [[ " \$* " != *" -p "* ]]; } \
  || { [ "\$STALL" = manifest ] && [ "\$1" = l ] && [[ " \$* " != *" -p "* ]]; } \
  || { [ "\$STALL" = verify ] && [ "\$1" = t ] && [ "\$2" != -p ]; }; then
  touch "\$MARK"
  sleep 20
fi
exec $(printf '%q' "$(command -v 7z)") "\$@"
EOF
  chmod +x "$slow_dir/7z"
  # manifest-term sends SIGTERM to fancy-tar alone, not its group (bash acts on it only once a
  # command in the foreground has finished)
  for stall_case in check verify manifest manifest-term; do
    stall=${stall_case%-term}
    rm -f "$TMP/in-test" "$TMP/in-test.check"
    int_opts=--verify
    [ "$stall" = manifest ] && int_opts="--manifest txt"
    PATH="$slow_dir:$PATH" STALL="$stall" MARK="$PWD/$TMP/in-test" perl -e '$SIG{INT} = "DEFAULT"; setpgrp(0, 0); exec @ARGV' \
      $SCRIPT "$TMP/sample.txt" --7z $int_opts --key-file "$TMP/key.txt" -o "$TMP/int-$stall_case.7z" \
      </dev/null >"$TMP/int.out" 2>&1 &
    int_pid=$!
    for i in $(seq 1 100); do [ -e "$TMP/in-test" ] && break; sleep 0.1; done
    int_start=$SECONDS
    if [ "$stall_case" = manifest-term ]; then
      kill -TERM "$int_pid" 2>/dev/null || true
    else
      kill -INT -"$int_pid" 2>/dev/null || true
    fi
    int_status=0
    wait "$int_pid" || int_status=$?
    int_took=$((SECONDS - int_start))
    sleep 1
    # The shim sleeps 20s: a run that waited for it did not stop at once
    if [ ! -e "$TMP/in-test" ] || [ "$int_status" -eq 0 ] || [ "$int_took" -ge 10 ] \
      || grep -q "Archive created successfully" "$TMP/int.out" \
      || pgrep -f "$TMP/int-$stall_case.7z" >/dev/null 2>&1; then
      echo "❌ Ctrl-C during 7z $stall_case test failed (status $int_status, took ${int_took}s)"
      pkill -f "$TMP/int-$stall_case.7z" 2>/dev/null || true
      FAILED=1
    fi
  done
fi

# A password zip made by 7z stores paths as zip does: absolute inputs keep their directories
# (so equal file names do not collide), and a name starting with @ is a file, not a list
if [ -z "$(missing_for zip)" ]; then
  mkdir -p "$TMP/da" "$TMP/db"
  echo a > "$TMP/da/x.txt"
  echo b > "$TMP/db/x.txt"
  echo c > "$TMP/@at.txt"
  layout_status=0
  (cd "$TMP" && "$OLDPWD/$SCRIPT" "$OLDPWD/$TMP/da/x.txt" "$OLDPWD/$TMP/db/x.txt" @at.txt --zip \
    --key-file key.txt -o layout.zip </dev/null >/dev/null 2>&1) || layout_status=$?
  layout=$(unzip -Z1 "$TMP/layout.zip" 2>/dev/null || true)
  if [ "$layout_status" -ne 0 ] || ! echo "$layout" | grep -q "$TMP/da/x.txt$" \
    || ! echo "$layout" | grep -q "$TMP/db/x.txt$" || ! echo "$layout" | grep -qx "@at.txt"; then
    echo "❌ Password zip layout test failed"
    echo "$layout"
    FAILED=1
  fi
fi

# Without 7z, a password zip falls back to zip -P with a warning; --debug still hides it
if command -v zip >/dev/null 2>&1 && command -v unzip >/dev/null 2>&1; then
  nozip_status=0
  mkdir -p "$TMP/dbg-no7z"
  nozip_out=$(PATH="$(path_without 7z)" TMPDIR="$PWD/$TMP/dbg-no7z" $SCRIPT "$TMP/sample.txt" --zip \
    --key-file "$TMP/key.txt" --debug -o "$TMP/pw-no7z.zip" 2>&1 </dev/null) || nozip_status=$?
  if [ "$nozip_status" -ne 0 ] || ! echo "$nozip_out" | grep -q "7z is not installed" \
    || echo "$nozip_out" | grep -qF -- "$secret" || ! logs_clean "$TMP/dbg-no7z" \
    || opens_with 'unzip -P "$PW" -t "$ARCHIVE"' pw-no7z.zip "wrong-$secret" \
    || ! opens_with 'unzip -P "$PW" -t "$ARCHIVE"' pw-no7z.zip "$secret"; then
    echo "❌ Password zip without 7z test failed"
    echo "$nozip_out" | sed "s/$secret/<secret>/g"
    FAILED=1
  fi
else
  echo "ℹ️  Skipped password zip without 7z test (needs zip and unzip)"
fi

# A password the tools would change is refused before anything is written: they read it
# from a pipe one line at a time, and p7zip on macOS keeps only 128 bytes
long=$(printf 'x%.0s' $(seq 1 129))
while IFS='|' read -r opts pw expected; do
  bad_status=0
  out=bad.out
  # (a split set named .7z is made by 7z without --7z too)
  case "$opts" in *--7z*|*--split-size*) out=bad.7z ;; esac
  bad_out=$($SCRIPT "$TMP/sample.txt" $opts --password "$(printf "$pw")" -o "$TMP/$out" 2>&1 </dev/null) || bad_status=$?
  if [ "$bad_status" -ne 2 ] || ! echo "$bad_out" | grep -q "$expected" || [ -e "$TMP/$out" ] || [ -e "$TMP/$out.001" ]; then
    echo "❌ Refused password test failed ($opts, $expected)"
    echo "$bad_out"
    FAILED=1
  fi
done <<EOF
--encrypt=openssl|a\nb|line break
--encrypt=openssl|a\rb|line break
--7z|$long|longer than 128 bytes
--split-size=1M|$long|longer than 128 bytes
EOF

# The first line of a key file is the password, by byte, also where it is not valid in the
# locale (#160): the archive opens with it, and not with a part of it. Only spaces, tabs and
# line ends are left out of it. Each run gets a directory of its own.
kb="$PWD/$TMP/key-bytes"
mkdir "$kb"
kb_count=0
kb_utf8=""
for kb_locale in C.UTF-8 en_US.UTF-8; do
  [ "$(LC_ALL=$kb_locale locale charmap 2>/dev/null)" != UTF-8 ] || { kb_utf8=$kb_locale; break; }
done
[ -n "$kb_utf8" ] || echo "ℹ️  Skipped the UTF-8 part of the key file test (no UTF-8 locale)"
kb_no7z=$(path_without 7z)
# tools needed|fancy-tar options|file written (+ ends the name given to -o)|command that must open
# it with $PW, and only with $PW
while IFS='|' read -r kb_tools opts written check; do
  missing=$(missing_for "$kb_tools")
  if [ -n "$missing" ]; then
    echo "ℹ️  Skipped key file test with $opts (not installed:$missing)"
    continue
  fi
  # (a zip with such a password is made by zip: 7z takes only ASCII for one)
  kb_path=$PATH
  [ "$opts" != --zip ] || kb_path=$kb_no7z
  for kb_locale in C $kb_utf8; do
    # key file|password|a part of it|whether it is valid UTF-8
    while IFS='|' read -r kb_file kb_pw kb_part kb_valid; do
      kb_count=$((kb_count + 1))
      mkdir "$kb/$kb_count"
      printf "$kb_file" > "$kb/$kb_count/key"
      kb_pw=$(printf "$kb_pw")
      kb_status=0
      kb_out=$(LC_ALL=$kb_locale PATH="$kb_path" GNUPGHOME="$gnupg_enc" $SCRIPT "$TMP/sample.txt" $opts \
        --key-file "$kb/$kb_count/key" -o "$kb/$kb_count/${written%%+*}" 2>&1 </dev/null) || kb_status=$?
      archive="key-bytes/$kb_count/$(echo "$written" | tr -d +)"
      kb_bad=""
      [ "$kb_status" -eq 0 ] || kb_bad=" status $kb_status"
      # (in a UTF-8 locale, as p7zip 16.02 reads a password in UTF-8 its own way in C)
      ! LC_ALL=${kb_utf8:-C} opens_with "$check" "$archive" "$kb_part" || kb_bad="$kb_bad, opens with a part"
      LC_ALL=${kb_utf8:-C} opens_with "$check" "$archive" "$kb_pw" || kb_bad="$kb_bad, does not open"
      # 7z versions read a password that is not UTF-8 in different ways, which a warning says
      kb_warn=false
      [[ "$written" != *.7z* ]] || [ "$kb_valid" = valid ] || kb_warn=true
      case "$kb_out" in *"password is not valid UTF-8"*) kb_warned=true ;; *) kb_warned=false ;; esac
      [ "$kb_warned" = "$kb_warn" ] || kb_bad="$kb_bad, warned: $kb_warned"
      if [ -n "$kb_bad" ]; then
        printf '❌ Key file by byte test failed (%s, %s, %s:%s)\n' "$opts" "$kb_locale" "$kb_file" "$kb_bad"
        FAILED=1
      fi
    done <<'KEYS'
ab\351cd-long\nsecond|ab\351cd-long|ab|odd
\351cd-long|\351cd-long|cd-long|odd
 a\303\251 b\t\342\202\254c\r\n|a\303\251b\342\202\254c|a|valid
KEYS
  done
done <<'EOF'
openssl|--encrypt=openssl|k.tar.gz|openssl enc -d -aes-256-cbc -pbkdf2 -in "$ARCHIVE" -pass env:PW | tar -tzf - | grep -q sample.txt
gpg|--encrypt=gpg|k.tar.gz+.gpg|printf '%s\n' "$PW" | gpg --batch $(gpg --dump-options | grep -qx -- --pinentry-mode && echo --pinentry-mode loopback) --passphrase-fd 0 -d "$ARCHIVE" | tar -tzf - | grep -q sample.txt
7z|--7z|k.7z|7z t -p"$PW" "$ARCHIVE"
7z|--split-size=1M|k.7z+.001|7z t -p"$PW" "$ARCHIVE"
zip unzip|--zip|k.zip|unzip -P "$PW" -t "$ARCHIVE"
EOF
# 7z makes no zip with a password that is not ASCII: the run fails, and writes nothing
mkdir "$kb/zip" "$kb/zip/out"
printf 'ab\351cd-long\n' > "$kb/zip/key"
if [ -z "$(missing_for zip)" ]; then
  kb_status=0
  kb_out=$(LC_ALL=${kb_utf8:-C} $SCRIPT "$TMP/sample.txt" --zip --key-file "$kb/zip/key" -o "$kb/zip/out/k.zip" 2>&1 </dev/null) \
    || kb_status=$?
  if [ "$kb_status" -ne 2 ] || [ -n "$(ls -A "$kb/zip/out")" ] || ! echo "$kb_out" | grep -q "7z makes no zip with a password" \
    || echo "$kb_out" | grep -q "password is not valid UTF-8"; then
    echo "❌ Password zip with a key that is not valid UTF-8 test failed (status $kb_status)"
    FAILED=1
  fi
fi
# A key file that cannot be read whole fails the run
for tool in head tr; do
  mkdir "$kb/$tool" "$kb/$tool/bin" "$kb/$tool/out"
  echo key-secret > "$kb/$tool/key"
  printf '#!/bin/sh\necho ke\nexit 1\n' > "$kb/$tool/bin/$tool"
  chmod +x "$kb/$tool/bin/$tool"
  kb_status=0
  kb_out=$(PATH="$kb/$tool/bin:$PATH" $SCRIPT "$TMP/sample.txt" --encrypt=openssl --key-file "$kb/$tool/key" \
    -o "$kb/$tool/out/k.tar.gz" 2>&1 </dev/null) || kb_status=$?
  if [ "$kb_status" -ne 2 ] || ! echo "$kb_out" | grep -q "Could not read key file" || [ -n "$(ls -A "$kb/$tool/out")" ]; then
    echo "❌ Key file that cannot be read whole test failed ($tool: status $kb_status)"
    FAILED=1
  fi
done
# Nor can a password hold a NUL byte (a binary key, or text in UTF-16), or --password a line
# break, also after a byte that takes the next one with it in an EUC locale (macOS has some)
kb_euc=""
[ "$(LC_ALL=ja_JP.eucJP locale charmap 2>/dev/null)" != eucJP ] || kb_euc=ja_JP.eucJP
[ -n "$kb_euc" ] || echo "ℹ️  Skipped the EUC part of the NUL byte and line break test (no ja_JP.eucJP locale)"
for kb_locale in C $kb_utf8 $kb_euc; do
  for kb_file in 'ab\000cd\n' '\377\376a\000b\000\n\000' '\303\000b\n'; do
    kb_count=$((kb_count + 1))
    mkdir "$kb/$kb_count" "$kb/$kb_count/out"
    printf "$kb_file" > "$kb/$kb_count/key"
    kb_status=0
    kb_out=$(LC_ALL=$kb_locale $SCRIPT "$TMP/sample.txt" --encrypt=openssl --key-file "$kb/$kb_count/key" \
      -o "$kb/$kb_count/out/k.tar.gz" 2>&1 </dev/null) || kb_status=$?
    if [ "$kb_status" -ne 2 ] || ! echo "$kb_out" | grep -q "holds a NUL byte" || [ -n "$(ls -A "$kb/$kb_count/out")" ]; then
      echo "❌ Key file with a NUL byte test failed ($kb_locale, $kb_file: status $kb_status)"
      FAILED=1
    fi
  done
  for kb_pw in 'ab\303\ncd' 'ab\303\rcd'; do
    kb_count=$((kb_count + 1))
    mkdir "$kb/$kb_count"
    kb_status=0
    kb_out=$(LC_ALL=$kb_locale $SCRIPT "$TMP/sample.txt" --encrypt=openssl --password "$(printf "$kb_pw")" \
      -o "$kb/$kb_count/k.tar.gz" 2>&1 </dev/null) || kb_status=$?
    if [ "$kb_status" -ne 2 ] || ! echo "$kb_out" | grep -q "line break" || [ -n "$(ls -A "$kb/$kb_count")" ]; then
      echo "❌ Password with a line break by byte test failed ($kb_locale, $kb_pw: status $kb_status)"
      FAILED=1
    fi
  done
done
# A key file named - is that file, not stdin
if command -v openssl >/dev/null 2>&1; then
  mkdir "$kb/dash"
  echo key-secret > "$kb/dash/-"
  echo in > "$kb/dash/in.txt"
  (cd "$kb/dash" && echo stdin-secret | "$script_path" in.txt --encrypt=openssl --key-file=- -o k.tar.gz) >/dev/null 2>&1 || true
  if ! opens_with 'openssl enc -d -aes-256-cbc -pbkdf2 -in "$ARCHIVE" -pass env:PW | tar -tzf - | grep -q in.txt' key-bytes/dash/k.tar.gz key-secret; then
    echo "❌ Key file named - test failed"
    FAILED=1
  fi
  # One given as a descriptor is read once (macOS reads on from there the second time)
  mkdir "$kb/fd"
  $SCRIPT "$TMP/sample.txt" --encrypt=openssl --key-file=/dev/fd/3 -o "$kb/fd/k.tar.gz" 3< "$TMP/key.txt" </dev/null >/dev/null 2>&1 || true
  if ! opens_with 'openssl enc -d -aes-256-cbc -pbkdf2 -in "$ARCHIVE" -pass env:PW | tar -tzf - | grep -q sample.txt' key-bytes/fd/k.tar.gz "$secret"; then
    echo "❌ Key file given as a descriptor test failed"
    FAILED=1
  fi
fi

# A tar is encrypted only with --encrypt: a password without it is refused before anything is
# written (#161)
ne="$PWD/$TMP/no-encrypt"
mkdir "$ne"
ne_count=0
while IFS='|' read -r opts written; do
  for pw_opts in --password=pw "--password pw" "--key-file $TMP/key.txt" "--key-file=$TMP/key.txt"; do
    ne_count=$((ne_count + 1))
    mkdir "$ne/$ne_count"
    ne_status=0
    ne_out=$($SCRIPT "$TMP/sample.txt" $opts $pw_opts -o "$ne/$ne_count/$written" 2>&1 </dev/null) || ne_status=$?
    if [ "$ne_status" -ne 2 ] || ! echo "$ne_out" | grep -qF -- "--encrypt=gpg or --encrypt=openssl" \
      || [ -n "$(ls -A "$ne/$ne_count")" ]; then
      echo "❌ Password for a tar without --encrypt test failed ($opts $pw_opts, $written: status $ne_status)"
      FAILED=1
    fi
  done
done <<'EOF'
|o.tar.gz
-n|o.tar
--split-size=1M|o.tar.gz
|o.zip
|o.7z
EOF
# A 7z needs no --encrypt, and the summary says whether it is encrypted
if [ -z "$(missing_for 7z)" ]; then
  for opts in --7z --split-size=1M "--7z --split-size=1M"; do
    for pw_opts in "" --password=pw --password== "--key-file $TMP/key.txt"; do
      ne_count=$((ne_count + 1))
      mkdir "$ne/$ne_count"
      ne_status=0
      ne_shown="7z AES-256"
      [ -n "$pw_opts" ] || ne_shown=none
      ne_out=$($SCRIPT "$TMP/sample.txt" $opts $pw_opts -o "$ne/$ne_count/o.7z" 2>&1 </dev/null) || ne_status=$?
      if [ "$ne_status" -ne 0 ] || ! echo "$ne_out" | grep -q "Encryption: $ne_shown"; then
        echo "❌ Encryption shown for a 7z test failed ($opts $pw_opts: status $ne_status)"
        FAILED=1
      fi
    done
  done
  # A split set named only .7z that is renamed, as there is one already, is still a 7z
  mkdir "$ne/renamed"
  echo old > "$ne/renamed/.7z.001"
  ne_status=0
  $SCRIPT "$TMP/sample.txt" --split-size=1M --password=pw --no-prompt -o "$ne/renamed/.7z" </dev/null >/dev/null 2>&1 || ne_status=$?
  if [ "$ne_status" -ne 0 ] || opens_with '7z t -pwrong "$ARCHIVE"' no-encrypt/renamed/_1.7z.001 - \
    || ! opens_with '7z t -ppw "$ARCHIVE"' no-encrypt/renamed/_1.7z.001 -; then
    echo "❌ Renamed split 7z test failed (status $ne_status: $(ls -A "$ne/renamed" | tr '\n' ' '))"
    FAILED=1
  fi
fi
# So is one named only .zip still a zip
if command -v zip >/dev/null 2>&1; then
  mkdir "$ne/renamed-zip"
  echo old > "$ne/renamed-zip/.zip"
  ne_status=0
  $SCRIPT "$TMP/sample.txt" --split-size=64K --no-prompt -o "$ne/renamed-zip/.zip" </dev/null >/dev/null 2>&1 || ne_status=$?
  if [ "$ne_status" -ne 0 ] || ! (cd "$ne/renamed-zip" && zip -sf _1.zip) 2>/dev/null | grep -q sample.txt; then
    echo "❌ Renamed split zip test failed (status $ne_status: $(ls -A "$ne/renamed-zip" | tr '\n' ' '))"
    FAILED=1
  fi
fi
fi

if section publish; then
# 13. Test files written beside the archive never follow a symlink at their name, whether it
#     was there before the run (renamed around, or replaced with --force) or appeared during it
target="$PWD/$TMP/link-target"
while IFS='|' read -r opts suffix; do
  case "$opts" in
    *gpg*) command -v gpg >/dev/null 2>&1 || continue ;;
    *openssl*) command -v openssl >/dev/null 2>&1 || continue ;;
  esac
  for flag in "" "--force"; do
    rm -rf "$TMP/side" && mkdir -p "$TMP/side"
    rm -f "$target"
    ln -s "$target" "$TMP/side/out.tar.gz$suffix"
    side_status=0
    GNUPGHOME="$gnupg_enc" $SCRIPT "$TMP/sample.txt" $opts $flag -o "$TMP/side/out.tar.gz" \
      </dev/null >/dev/null 2>&1 || side_status=$?
    if [ "$side_status" -ne 0 ] || [ -e "$target" ]; then
      echo "❌ Sidecar symlink test failed ($opts ${flag:-no flag}): wrote through the link"
      FAILED=1
    elif [ -z "$flag" ] && { [ ! -L "$TMP/side/out.tar.gz$suffix" ] || ! ls "$TMP/side/out_1.tar.gz"* >/dev/null 2>&1; }; then
      echo "❌ Sidecar symlink test failed ($opts): not renamed around the link"
      FAILED=1
    elif [ -n "$flag" ] && { [ -L "$TMP/side/out.tar.gz$suffix" ] || [ ! -f "$TMP/side/out.tar.gz$suffix" ]; }; then
      echo "❌ Sidecar symlink test failed ($opts --force): link not replaced"
      FAILED=1
    fi
  done
done <<'EOF'
--hash|.sha256
--manifest text|.txt
--split-size=1K|.parts.txt
--split-size=1K --hash|.parts.sha256
--encrypt=gpg --password pw|.gpg
--encrypt=gpg --password pw --hash|.gpg.sha256
--encrypt=openssl --password pw --hash|.sha256
EOF

# A name swapped for a symlink during the run (here by a gzip shim, while compressing) is not
# written through or replaced: the run fails and names the file
race_dir="$PWD/$TMP/shims-race"
mkdir -p "$race_dir"
cat > "$race_dir/gzip" <<EOF
#!/bin/bash
[ -n "\$PLANT" ] && rm -f "\$PLANT" && $(printf '%q' "$(command -v ln)") -s "$target" "\$PLANT"
[ -n "\$PLANT_FIFO" ] && mkfifo "\$PLANT_FIFO"
[ -n "\$GZIP_FAIL" ] && exit 1
exec $(printf '%q' "$(command -v gzip)") "\$@"
EOF
chmod +x "$race_dir/gzip"
# Nothing is published unless everything is: the .sha256, published before the archive, is
# taken back, and the staged files are kept
for plant in race.tar.gz.sha256 race.tar.gz; do
  rm -rf "$TMP/race" && mkdir -p "$TMP/race"
  rm -f "$target"
  race_status=0
  race_out=$(PATH="$race_dir:$PATH" PLANT="$PWD/$TMP/race/$plant" $SCRIPT "$TMP/sample.txt" --use=gzip --hash \
    -o "$TMP/race/race.tar.gz" 2>&1 </dev/null) || race_status=$?
  race_left=$(cd "$TMP/race" && ls -A | grep -v '^\.fancy-tar\.' | tr '\n' ' ')
  if [ "$race_status" -ne 2 ] || [ -e "$target" ] || [ ! -L "$TMP/race/$plant" ] \
    || ! echo "$race_out" | grep -q "$plant' was created while" || [ "$race_left" != "$plant " ] \
    || ! ls "$TMP/race"/.fancy-tar.*/race.tar.gz >/dev/null 2>&1; then
    echo "❌ Symlink created during the run test failed ($plant): left $race_left"
    echo "$race_out"
    FAILED=1
  fi
done
# With --force, a name found before the run is replaced even if it changed meanwhile, never
# followed; a name that was not there is not replaced, and the old archive is kept
for plant in race.tar.gz race.tar.gz.sha256; do
  rm -rf "$TMP/race" && mkdir -p "$TMP/race"
  rm -f "$target"
  echo old > "$TMP/race/race.tar.gz"
  race_status=0
  race_out=$(PATH="$race_dir:$PATH" PLANT="$PWD/$TMP/race/$plant" $SCRIPT "$TMP/sample.txt" --use=gzip --hash \
    --force -o "$TMP/race/race.tar.gz" 2>&1 </dev/null) || race_status=$?
  if [ -e "$target" ]; then
    race_ok=false
  elif [ "$plant" = race.tar.gz ]; then
    race_ok=$([ "$race_status" -eq 0 ] && [ ! -L "$TMP/race/race.tar.gz" ] \
      && tar -tzf "$TMP/race/race.tar.gz" >/dev/null 2>&1 && echo true || echo false)
  else
    race_ok=$([ "$race_status" -ne 0 ] && [ "$(cat "$TMP/race/race.tar.gz")" = old ] && echo true || echo false)
  fi
  if [ "$race_ok" != true ]; then
    echo "❌ Symlink created during a --force run test failed ($plant)"
    echo "$race_out"
    FAILED=1
  fi
done
rm -rf "$TMP/race"

# A run that fails leaves nothing at the final names, and no staging directory
rm -rf "$TMP/fail" && mkdir -p "$TMP/fail"
PATH="$race_dir:$PATH" GZIP_FAIL=1 $SCRIPT "$TMP/sample.txt" --use=gzip --hash -o "$TMP/fail/f.tar.gz" \
  </dev/null >/dev/null 2>&1 || true
if [ -n "$(ls -A "$TMP/fail")" ]; then
  echo "❌ Failed run cleanup test failed"
  ls -A "$TMP/fail"
  FAILED=1
fi
# With --force, the files found before a run that fails are left as they were
echo old > "$TMP/fail/f.tar.gz"
echo old > "$TMP/fail/f.tar.gz.sha256"
PATH="$race_dir:$PATH" GZIP_FAIL=1 $SCRIPT "$TMP/sample.txt" --use=gzip --hash --force -o "$TMP/fail/f.tar.gz" \
  </dev/null >/dev/null 2>&1 || true
if [ "$(cat "$TMP/fail/f.tar.gz" "$TMP/fail/f.tar.gz.sha256" 2>/dev/null)" != "$(printf 'old\nold')" ]; then
  echo "❌ Failed --force run test failed: existing files not kept"
  FAILED=1
fi

# When publishing fails after replacing a file, the files --force replaced are put back
rm -rf "$TMP/back" && mkdir -p "$TMP/back/b.tar.gz.txt"
echo old > "$TMP/back/b.tar.gz"
echo old > "$TMP/back/b.tar.gz.sha256"
back_status=0
$SCRIPT "$TMP/sample.txt" --hash --manifest text --force -o "$TMP/back/b.tar.gz" </dev/null >/dev/null 2>&1 || back_status=$?
if [ "$back_status" -ne 2 ] || [ "$(cat "$TMP/back/b.tar.gz" "$TMP/back/b.tar.gz.sha256" 2>/dev/null)" != "$(printf 'old\nold')" ]; then
  echo "❌ Failed publish test failed: replaced files not put back"
  FAILED=1
fi
rm -rf "$TMP/back"

# An interrupt while publishing (here as the first file is linked into place) takes back
# what was published, puts back what --force replaced, and removes the staged files
int_dir="$PWD/$TMP/shims-int"
mkdir -p "$int_dir"
cat > "$int_dir/ln" <<EOF
#!/bin/bash
kill -INT \$PPID
exec $(printf '%q' "$(command -v ln)") "\$@"
EOF
chmod +x "$int_dir/ln"
rm -rf "$TMP/back" && mkdir -p "$TMP/back"
echo old > "$TMP/back/b.tar.gz"
echo old > "$TMP/back/b.tar.gz.sha256"
back_status=0
# A suite started in the background (bash tests/test.sh &) would pass SIGINT on ignored
PATH="$int_dir:$PATH" perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' $SCRIPT "$TMP/sample.txt" --hash --force -o "$TMP/back/b.tar.gz" </dev/null >/dev/null 2>&1 || back_status=$?
back_left=$(cd "$TMP/back" && ls -A | tr '\n' ' ')
if [ "$back_status" -ne 130 ] || [ "$back_left" != "b.tar.gz b.tar.gz.sha256 " ] \
  || [ "$(cat "$TMP/back/b.tar.gz" "$TMP/back/b.tar.gz.sha256" 2>/dev/null)" != "$(printf 'old\nold')" ]; then
  echo "❌ Interrupted publish test failed: left $back_left"
  FAILED=1
fi
rm -rf "$TMP/back"

# Split parts from an earlier run count as existing files: renamed around, or replaced with
# --force, including parts beyond the new run's last one
head -c 5000 /dev/urandom > "$TMP/random.bin"
rm -rf "$TMP/parts" && mkdir -p "$TMP/parts"
echo old > "$TMP/parts/a.tar.gz.ab"
parts_status=0
$SCRIPT "$TMP/random.bin" --split-size=1K -o "$TMP/parts/a.tar.gz" </dev/null >/dev/null 2>&1 || parts_status=$?
if [ "$parts_status" -ne 0 ] || [ ! -f "$TMP/parts/a_1.tar.gz.ab" ] || [ "$(cat "$TMP/parts/a.tar.gz.ab")" != old ]; then
  echo "❌ Existing split parts test failed (renamed around)"
  FAILED=1
fi
rm -rf "$TMP/parts" && mkdir -p "$TMP/parts"
echo old > "$TMP/parts/a.tar.gz.ab"
echo old > "$TMP/parts/a.tar.gz.az"
parts_status=0
$SCRIPT "$TMP/random.bin" --split-size=1K --force -o "$TMP/parts/a.tar.gz" </dev/null >/dev/null 2>&1 || parts_status=$?
if [ "$parts_status" -ne 0 ] || [ -e "$TMP/parts/a.tar.gz.az" ] || [ -e "$TMP/parts/a_1.tar.gz" ] \
  || ! cat "$TMP/parts/a.tar.gz" "$TMP/parts"/a.tar.gz.a? | tar -tzf - 2>/dev/null | grep -q random.bin; then
  echo "❌ Existing split parts test failed (--force)"
  FAILED=1
fi

# The parts of an earlier split run go when --force writes a single archive at its name
rm -rf "$TMP/parts" && mkdir -p "$TMP/parts"
$SCRIPT "$TMP/random.bin" --split-size=1K -o "$TMP/parts/a.tar.gz" </dev/null >/dev/null 2>&1 || true
parts_status=0
$SCRIPT "$TMP/sample.txt" --force -o "$TMP/parts/a.tar.gz" </dev/null >/dev/null 2>&1 || parts_status=$?
if [ "$parts_status" -ne 0 ] || [ -n "$(cd "$TMP/parts" && ls -A | grep -vx a.tar.gz)" ]; then
  echo "❌ Split replaced by a single archive test failed"
  ls -A "$TMP/parts"
  FAILED=1
fi

# A split run publishes every part, and every printed name and every file's contents use
# the final names
rm -rf "$TMP/parts" && mkdir -p "$TMP/parts"
printed=$($SCRIPT "$TMP/random.bin" --split-size=1K --hash --manifest text --print-filename \
  -o "$TMP/parts/a.tar.gz" </dev/null 2>/dev/null | grep "^$TMP/parts/") || true
printed_ok=true
[ "$(echo "$printed" | grep -c .)" -ge 2 ] || printed_ok=false
while IFS= read -r f; do
  [ -f "$f" ] || printed_ok=false
done <<< "$printed"
if [ "$printed_ok" != true ] || ! (cd "$TMP/parts" && cat a.tar.gz a.tar.gz.a?) | tar -tzf - 2>/dev/null | grep -q random.bin \
  || grep -l '\.fancy-tar\.' "$TMP/parts"/* >/dev/null 2>&1; then
  echo "❌ Split publish test failed"
  echo "$printed"
  FAILED=1
fi

# With --print-filename stdout carries only the name, or a split run's part names, one per
# line, and the status goes to stderr; -o naming that stdout is refused
rm -rf "$TMP/pf" && mkdir -p "$TMP/pf"
pf_status=0
pf_out=$($SCRIPT "$TMP/random.bin" --hash --manifest csv --print-filename -o "$TMP/pf/a b.tar.gz" \
  </dev/null 2>"$TMP/pf-err.txt") || pf_status=$?
if [ "$pf_status" -ne 0 ] || [ "$pf_out" != "$TMP/pf/a b.tar.gz" ] \
  || ! grep -q 'Archive created successfully' "$TMP/pf-err.txt"; then
  echo "❌ --print-filename stdout test failed (status $pf_status, stdout '$pf_out')"
  FAILED=1
fi
pf_status=0
pf_out=$($SCRIPT "$TMP/random.bin" --split-size=1K --print-filename -o "$TMP/pf/s.tar" </dev/null 2>/dev/null) || pf_status=$?
pf_expected=$(sed 's/ [^ ]*$//' "$TMP/pf/s.tar.parts.txt" 2>/dev/null || true)
if [ "$pf_status" -ne 0 ] || [ -z "$pf_expected" ] || [ "$pf_out" != "$pf_expected" ] \
  || [ "$(printf '%s\n' "$pf_out" | grep -c .)" -lt 2 ]; then
  echo "❌ --print-filename split stdout test failed (status $pf_status, stdout '$pf_out')"
  FAILED=1
fi
pf_status=0
pf_out=$($SCRIPT "$TMP/random.bin" --print-filename -o /dev/stdout </dev/null 2>/dev/null) || pf_status=$?
if [ "$pf_status" -ne 2 ] || [ -n "$pf_out" ]; then
  echo "❌ --print-filename -o /dev/stdout test failed (status $pf_status)"
  FAILED=1
fi
# ...and so is -o naming the file that stdout is redirected to, where test -ef sees through
# /dev/fd (macOS gives /dev/fd/N a device of its own)
if (exec 8>"$TMP/pf/probe"; [ "$TMP/pf/probe" -ef /dev/fd/8 ]); then
  pf_status=0
  $SCRIPT "$TMP/random.bin" --print-filename --force -o "$TMP/pf/x.tar" </dev/null >"$TMP/pf/x.tar" 2>"$TMP/pf-err.txt" || pf_status=$?
  if [ "$pf_status" -ne 2 ] || [ -s "$TMP/pf/x.tar" ] || ! grep -q 'prints the archive.s name there' "$TMP/pf-err.txt"; then
    echo "❌ --print-filename -o stdout's file test failed (status $pf_status)"
    FAILED=1
  fi
else
  echo "ℹ️  Skipped --print-filename -o stdout's file test (test -ef does not see through /dev/fd here)"
fi
# --print-filename taken as another option's value (--manifest's) leaves stdout as it is
pf_out=$($SCRIPT "$TMP/sample.txt" --manifest --print-filename -o "$TMP/pf/v.tar" </dev/null 2>/dev/null) || true
if ! printf '%s\n' "$pf_out" | grep -q 'Archive created successfully'; then
  echo "❌ --print-filename as an option value test failed"
  FAILED=1
fi
rm -rf "$TMP/pf" "$TMP/pf-err.txt"

# --hash, a split run's part hashes and csvhash work with whichever of sha256sum, shasum and
# openssl is installed (shasum is Perl's, missing from a minimal Fedora); with none, --hash
# is refused and csvhash marks its files as having no hash tool
for hidden in "shasum" "shasum sha256sum" "sha256sum openssl" "shasum sha256sum openssl"; do
  # A case runs only where a tool it leaves visible is installed (the last one hides all three)
  if [ "$hidden" != "shasum sha256sum openssl" ]; then
    ht_left=false
    for ht_tool in sha256sum shasum openssl; do
      case " $hidden " in *" $ht_tool "*) continue ;; esac
      command -v "$ht_tool" >/dev/null 2>&1 && ht_left=true
    done
    if [ "$ht_left" != true ]; then
      echo "ℹ️  Skipped hash tool fallback test without $hidden (no other hash tool installed)"
      continue
    fi
  fi
  rm -rf "$TMP/hash-tool" && mkdir -p "$TMP/hash-tool"
  hash_path=$(path_without $hidden)
  ht_status=0
  PATH="$hash_path" $SCRIPT "$TMP/sample.txt" --hash --manifest csvhash -o "$TMP/hash-tool/a.tar.gz" \
    </dev/null >"$TMP/hash-tool.log" 2>&1 || ht_status=$?
  if [ "$hidden" = "shasum sha256sum openssl" ]; then
    if [ "$ht_status" -ne 2 ] || [ -e "$TMP/hash-tool/a.tar.gz" ] || [ -e "$TMP/hash-tool/a.tar.gz.sha256" ] \
      || ! grep -q -- '--hash needs sha256sum, shasum or openssl' "$TMP/hash-tool.log"; then
      echo "❌ --hash with no hash tool test failed (status $ht_status)"
      FAILED=1
    fi
    # csvhash still writes the manifest, its files marked as having no hash tool
    ht_status=0
    PATH="$hash_path" $SCRIPT "$TMP/sample.txt" --manifest csvhash -o "$TMP/hash-tool/c.tar.gz" \
      </dev/null >"$TMP/hash-tool.log" 2>&1 || ht_status=$?
    if [ "$ht_status" -ne 0 ] || ! grep -q ',N/A (no hash tool)$' "$TMP/hash-tool/c.tar.gz.csv" 2>/dev/null \
      || ! grep -q 'none is installed' "$TMP/hash-tool.log"; then
      echo "❌ csvhash with no hash tool test failed (status $ht_status)"
      FAILED=1
    fi
    continue
  fi
  PATH="$hash_path" $SCRIPT "$TMP/random.bin" --split-size=64K --hash -o "$TMP/hash-tool/s.tar" \
    </dev/null >>"$TMP/hash-tool.log" 2>&1 || ht_status=$?
  sample_hash=$({ sha256sum 2>/dev/null || shasum -a 256; } < "$TMP/sample.txt" | awk '{ print $1 }')
  if [ "$ht_status" -ne 0 ] \
    || ! sha_check "$TMP/hash-tool/a.tar.gz.sha256" >/dev/null 2>&1 \
    || ! sha_check "$TMP/hash-tool/s.tar.parts.sha256" >/dev/null 2>&1 \
    || ! grep -q ",$sample_hash\$" "$TMP/hash-tool/a.tar.gz.csv" 2>/dev/null; then
    echo "❌ Hash tool fallback test failed (without $hidden: status $ht_status)"
    tail -5 "$TMP/hash-tool.log"
    FAILED=1
  fi
done
rm -rf "$TMP/hash-tool" "$TMP/hash-tool.log"

# Where hard links are not supported, files are moved into place instead
nolink_dir="$PWD/$TMP/shims-nolink"
mkdir -p "$nolink_dir"
printf '#!/bin/sh\nexit 1\n' > "$nolink_dir/ln"
chmod +x "$nolink_dir/ln"
rm -rf "$TMP/nolink" && mkdir -p "$TMP/nolink"
nolink_status=0
PATH="$nolink_dir:$PATH" $SCRIPT "$TMP/sample.txt" --hash -o "$TMP/nolink/a.tar.gz" </dev/null >/dev/null 2>&1 || nolink_status=$?
if [ "$nolink_status" -ne 0 ] || ! sha_check "$TMP/nolink/a.tar.gz.sha256" >/dev/null 2>&1; then
  echo "❌ Publish without hard links test failed"
  FAILED=1
fi
# ...and a name created during that run is still not replaced, and nothing is left published
rm -rf "$TMP/nolink" && mkdir -p "$TMP/nolink"
rm -f "$target"
nolink_status=0
PATH="$nolink_dir:$race_dir:$PATH" PLANT="$PWD/$TMP/nolink/a.tar.gz" $SCRIPT "$TMP/sample.txt" --use=gzip --hash \
  -o "$TMP/nolink/a.tar.gz" </dev/null >/dev/null 2>&1 || nolink_status=$?
if [ "$nolink_status" -ne 2 ] || [ -e "$target" ] || [ -e "$TMP/nolink/a.tar.gz.sha256" ]; then
  echo "❌ Publish without hard links test failed (name created during the run)"
  FAILED=1
fi
rm -rf "$TMP/nolink"

# Writing through the user's own dangling symlink at the output path follows only that link:
# a link put at its target during the run is not followed
rm -rf "$TMP/own" && mkdir -p "$TMP/own"
rm -f "$target"
ln -s own-target "$TMP/own/o.tar.gz"
own_status=0
PATH="$race_dir:$PATH" PLANT="$PWD/$TMP/own/own-target" $SCRIPT "$TMP/sample.txt" --use=gzip \
  -o "$TMP/own/o.tar.gz" </dev/null >/dev/null 2>&1 || own_status=$?
if [ "$own_status" -ne 2 ] || [ -e "$target" ]; then
  echo "❌ Own symlink target test failed: followed a link planted at the target"
  FAILED=1
fi
rm -rf "$TMP/own"

# ...nor a FIFO put there, which would make the run wait for a reader (perl bounds the run)
if command -v perl >/dev/null 2>&1; then
  rm -rf "$TMP/own" && mkdir -p "$TMP/own"
  ln -s own-target "$TMP/own/o.tar.gz"
  own_status=0
  PATH="$race_dir:$PATH" PLANT_FIFO="$PWD/$TMP/own/own-target" perl -e 'alarm 60; exec @ARGV' \
    $SCRIPT "$TMP/sample.txt" --use=gzip -o "$TMP/own/o.tar.gz" </dev/null >/dev/null 2>&1 || own_status=$?
  if [ "$own_status" -eq 0 ] || [ "$own_status" -eq 142 ]; then
    echo "❌ Own symlink target test failed: opened a FIFO planted at the target (status $own_status)"
    FAILED=1
  fi
  rm -rf "$TMP/own"
fi

# The target of that symlink is taken whole, even when its name ends in a line break
rm -rf "$TMP/own" && mkdir -p "$TMP/own"
ln -s "own-target"$'\n' "$TMP/own/o.tar.gz"
if ! $SCRIPT "$TMP/sample.txt" -o "$TMP/own/o.tar.gz" </dev/null >/dev/null 2>&1 \
  || [ ! -f "$TMP/own/own-target"$'\n' ] || [ -e "$TMP/own/own-target" ]; then
  echo "❌ Own symlink target test failed: target name ending in a line break"
  FAILED=1
fi
rm -rf "$TMP/own"

# With --force, a file found before the run that cannot be moved aside (here a directory at
# a name the run does not write) fails the run, and what it replaced is put back
rm -rf "$TMP/back" && mkdir -p "$TMP/back/b.tar.gz.sha256"
echo old > "$TMP/back/b.tar.gz"
back_status=0
$SCRIPT "$TMP/sample.txt" --force -o "$TMP/back/b.tar.gz" </dev/null >/dev/null 2>&1 || back_status=$?
if [ "$back_status" -ne 2 ] || [ "$(cat "$TMP/back/b.tar.gz")" != old ] || [ ! -d "$TMP/back/b.tar.gz.sha256" ]; then
  echo "❌ Unremovable old file test failed"
  FAILED=1
fi
rm -rf "$TMP/back"

# A hidden output name is staged and published like any other
rm -rf "$TMP/hidden" && mkdir -p "$TMP/hidden"
if ! $SCRIPT "$TMP/sample.txt" --hash -o "$TMP/hidden/.h.tar.gz" </dev/null >/dev/null 2>&1 \
  || [ ! -f "$TMP/hidden/.h.tar.gz" ] || [ ! -f "$TMP/hidden/.h.tar.gz.sha256" ]; then
  echo "❌ Hidden output name test failed"
  FAILED=1
fi
# ...including names like the directory that holds replaced files while publishing
echo old > "$TMP/hidden/.replaced"
if ! $SCRIPT "$TMP/sample.txt" --force -o "$TMP/hidden/.replaced" </dev/null >/dev/null 2>&1 \
  || ! tar -tzf "$TMP/hidden/.replaced" >/dev/null 2>&1; then
  echo "❌ Hidden output name test failed (.replaced)"
  FAILED=1
fi

# On a volume without extended attributes macOS keeps those of NAME in ._NAME, also in the
# staging directory (here a gzip shim makes such files). They are not published, and a file
# of the user's that macOS would replace on such a volume stops the run. Files named ._NAME
# are otherwise left alone, and are archives like any other.
sc="$TMP/sidecar"
sc_shims="$PWD/$TMP/shims-sidecar"
mkdir -p "$sc_shims"
cat > "$sc_shims/gzip" <<EOF
#!/bin/bash
for f in \$PLANT; do
  for d in "\$PLANT_IN"/.fancy-tar.*/; do echo staged > "\$d\$f"; done
done
exec $(printf '%q' "$(command -v gzip)") "\$@"
EOF
chmod +x "$sc_shims/gzip"
# Run fancy-tar with the shim making the files $1 in the staging directory, and the options
# that follow, writing into $sc; sets sc_out, sc_status and sc_left (what is in $sc)
run_sidecar() {
  local plant="$1"
  shift
  sc_status=0
  sc_out=$(PATH="$sc_shims:$PATH" PLANT="$plant" PLANT_IN="$PWD/$sc" $SCRIPT "$TMP/sample.txt" --use=gzip "$@" \
    2>&1 </dev/null) || sc_status=$?
  sc_left=$(cd "$sc" && LC_ALL=C ls -A | grep -v '^\.fancy-tar\.' | tr '\n' ' ')
}
sc_failed() {
  echo "❌ Attribute file test failed ($1): exit $sc_status, left $sc_left"
  echo "$sc_out"
  FAILED=1
}
sc_both="._o.tar.gz ._o.tar.gz.sha256"
rm -rf "$sc" && mkdir "$sc"
run_sidecar "$sc_both" --hash -o "$sc/o.tar.gz"
[ "$sc_status" -eq 0 ] && [ "$sc_left" = "o.tar.gz o.tar.gz.sha256 " ] || sc_failed "left out"
# One beside a name that exists does not stop --force...
for f in $sc_both; do printf '\000\005\026\007own' > "$sc/$f"; done
run_sidecar "$sc_both" --hash --force -o "$sc/o.tar.gz"
[ "$sc_status" -eq 0 ] || sc_failed "--force"
# ...but a ._NAME without its NAME stops the run, before anything is put in place, also where
# the archive is written through a symlink
for f in $sc_both ._real.tar.gz; do
  rm -rf "$sc" && mkdir "$sc"
  [ "$f" != ._real.tar.gz ] || ln -s real.tar.gz "$sc/o.tar.gz"
  echo mine > "$sc/$f"
  sc_want=$(cd "$sc" && LC_ALL=C ls -A | tr '\n' ' ')
  run_sidecar "$sc_both" --hash -o "$sc/o.tar.gz"
  if [ "$sc_status" -ne 2 ] || [ "$sc_left" != "$sc_want" ] || [ "$(cat "$sc/$f")" != mine ] \
    || [[ "$sc_out" != *"$f' exists, and macOS would replace it"* ]]; then
    sc_failed "user's $f"
  fi
done
# Where no such file is staged, a ._NAME beside the output means nothing
rm -rf "$sc" && mkdir "$sc"
echo mine > "$sc/._o.tar.gz"
run_sidecar "" --hash -o "$sc/o.tar.gz"
[ "$sc_status" -eq 0 ] && [ "$(cat "$sc/._o.tar.gz")" = mine ] || sc_failed "other volumes"
rm -rf "$sc" && mkdir "$sc"
run_sidecar "" --hash -o "$sc/._o.tar.gz"
[ "$sc_status" -eq 0 ] && [ "$sc_left" = "._o.tar.gz ._o.tar.gz.sha256 " ] || sc_failed "archive named ._NAME"
rm -rf "$sc"

# The same on a real exFAT volume
if [ "$(uname)" = Darwin ]; then
  ex="$PWD/$TMP/exfat"
  mkdir "$ex"
  exfat_mount="$ex"
  if hdiutil create -size 20m -fs ExFAT -volname FTTEST "$ex.dmg" >/dev/null 2>&1 \
    && hdiutil attach -nobrowse -mountpoint "$ex" "$ex.dmg" >/dev/null 2>&1; then
    touch "$ex/probe"
    # (whether a file gets attributes depends on the program that started this one)
    [ -e "$ex/._probe" ] || echo "ℹ️  Skipped the ._NAME files of the exFAT test (new files get no extended attributes here)"
    head -c 250000 /dev/urandom > "$TMP/exfat.bin"
    ex_n=0
    while IFS='|' read -r name opts; do
      case "$opts" in *7z*) command -v 7z >/dev/null 2>&1 || continue ;; esac
      ex_want=$name
      case "$opts" in
        *--split*) ex_want="o.tar.gz o.tar.gz.ab o.tar.gz.sha256" ;;
        *--hash*) ex_want="$name $name.sha256" ;;
        *--manifest*) ex_want="$name $name.csv" ;;
      esac
      ex_n=$((ex_n + 1))
      mkdir "$ex/$ex_n"
      for flag in "" --force; do
        ex_status=0
        ex_out=$($SCRIPT "$TMP/exfat.bin" $opts $flag -o "$ex/$ex_n/$name" 2>&1 </dev/null) || ex_status=$?
        for f in $ex_want; do [ -s "$ex/$ex_n/$f" ] || ex_status="$ex_status, no $f"; done
        case "$opts" in --hash) sha_check "$TMP/exfat/$ex_n/$name.sha256" >/dev/null 2>&1 || ex_status="$ex_status, wrong hash" ;; esac
        if [ "$ex_status" != 0 ] || ls -d "$ex/$ex_n"/.fancy-tar.* >/dev/null 2>&1; then
          echo "❌ exFAT test failed ($name $opts ${flag:-no flag}): exit $ex_status"
          echo "$ex_out"
          FAILED=1
        fi
      done
    done <<'EOF'
o.tar.gz|--hash
o.tar.gz|--manifest csvhash
o.tar.gz|--split-size=100K --hash
._o.tar.gz|--hash
o.7z|--7z --encrypt --password pw --manifest csvhash
EOF
    # A symlink that --force replaces, which has a ._NAME of macOS's too
    mkdir "$ex/link" "$ex/own" "$ex/old"
    ln -s /nonexistent/x "$ex/link/o.tar.gz.sha256"
    ex_status=0
    $SCRIPT "$TMP/sample.txt" --hash --force -o "$ex/link/o.tar.gz" >/dev/null 2>&1 </dev/null || ex_status=$?
    if [ "$ex_status" -ne 0 ] || [ ! -s "$ex/link/o.tar.gz.sha256" ]; then
      echo "❌ exFAT test failed (symlink replaced with --force): exit $ex_status"
      FAILED=1
    fi
    # A file of the user's that macOS would write over, or take along with the old archive
    # (which it does whether or not new files get attributes)
    for d in own old; do
      if [ "$d" = old ]; then
        echo old > "$ex/$d/o.tar.gz"
      elif [ ! -e "$ex/._probe" ]; then
        continue
      fi
      rm -f "$ex/$d/._o.tar.gz"
      echo mine > "$ex/$d/._o.tar.gz"
      ex_status=0
      ex_out=$($SCRIPT "$TMP/sample.txt" --hash --force -o "$ex/$d/o.tar.gz" 2>&1 </dev/null) || ex_status=$?
      if [ "$ex_status" -ne 2 ] || [ "$(cat "$ex/$d/._o.tar.gz")" != mine ] || [ -e "$ex/$d/o.tar.gz.sha256" ] \
        || [[ "$ex_out" != *"._o.tar.gz' exists, and macOS would replace it"* ]] \
        || [ "$(cat "$ex/$d/o.tar.gz" 2>/dev/null)" != "$([ "$d" = own ] || echo old)" ]; then
        echo "❌ exFAT test failed (user's ._NAME, $d): exit $ex_status"
        echo "$ex_out"
        FAILED=1
      fi
    done
    hdiutil detach -force "$ex" >/dev/null 2>&1 && exfat_mount=""
  else
    echo "ℹ️  Skipped exFAT test (no disk image could be made)"
  fi
fi

# Files written beside the archive name it by its final path, never the staging directory
$SCRIPT "$TMP/sample.txt" --hash -o "$TMP/hashname.tar.gz" </dev/null >/dev/null 2>&1 || true
if ! grep -q " $TMP/hashname.tar.gz$" "$TMP/hashname.tar.gz.sha256" 2>/dev/null; then
  echo "❌ Hash file contents test failed"
  cat "$TMP/hashname.tar.gz.sha256" || true
  FAILED=1
fi

# A file that only looks like a split part (name.gz beside name) is not taken
# for an existing output when the run is not split
echo old > "$TMP/notpart.tar.gz"
notpart_out=$($SCRIPT "$TMP/sample.txt" -o "$TMP/notpart.tar" 2>&1 </dev/null) || true
if [ ! -f "$TMP/notpart.tar" ] || [ -e "$TMP/notpart_1.tar" ] || [ "$(cat "$TMP/notpart.tar.gz")" != old ]; then
  echo "❌ Not a split part test failed"
  echo "$notpart_out" | tail -3
  FAILED=1
fi

# A name that exists is renamed by its file name only: a dot in a directory name is not an
# extension, and a name with no extension gets the number at its end
mkdir -p "$TMP/ren/my.dir" "$TMP/ren/a.tar.d"
while IFS='|' read -r taken expected; do
  # (-o naming a directory is refused: see the directory output test)
  echo old > "$TMP/ren/$taken"
  ren_status=0
  ren_out=$(cd "$TMP/ren" && "$OLDPWD/$SCRIPT" "$OLDPWD/$TMP/sample.txt" -o "$taken" 2>&1 </dev/null) || ren_status=$?
  ren_kept=$(cat "$TMP/ren/$taken")
  if [ "$ren_status" -ne 0 ] || [ ! -f "$TMP/ren/$expected" ] || [ "$ren_kept" != old ] \
    || ! echo "$ren_out" | grep -qF "Output file exists, using: $expected"; then
    echo "❌ Rename test failed ($taken: expected $expected)"
    echo "$ren_out" | grep -E 'exists|Error' || true
    FAILED=1
  fi
done <<'EOF'
./backup|./backup_1
my.dir/backup|my.dir/backup_1
a.tar.d/backup|a.tar.d/backup_1
my.dir/x.tar.gz|my.dir/x_1.tar.gz
.hidden|.hidden_1
v1.2.tar.gz|v1.2_1.tar.gz
EOF

# No run left a staging directory behind
leftover=$(find "$TMP" -name '.fancy-tar.*' 2>/dev/null)
if [ -n "$leftover" ]; then
  echo "❌ Staging directory left behind: $leftover"
  FAILED=1
fi
fi

if section version; then
# update_version.sh updates every version, the README's included, on a copy of the files,
# with BSD or GNU sed, keeps the script executable, and fails when one is left behind
uv="$TMP/update-version"
{
  mkdir -p "$uv/debian" "$uv/docs" "$uv/scripts"
  cp VERSION README.md fancy-tar.spec "$uv/"
  cp debian/changelog "$uv/debian/"
  cp docs/fancy-tar.1 "$uv/docs/"
  cp scripts/fancy_tar_progress.sh scripts/update_version.sh "$uv/scripts/"
  echo 9.9.9 > "$uv/VERSION"
  printf '# Future\n\n## [Unreleased]\n- next\n' > "$uv/docs/FUTURE.md"
  uv_status=0
  uv_out=$(cd "$uv" && bash scripts/update_version.sh 2>&1 </dev/null) || uv_status=$?
  if [ "$uv_status" -ne 0 ] || ! grep -q 'badge/version-9.9.9-' "$uv/README.md" \
    || ! grep -q 'download/v9.9.9/fancy-tar_9.9.9-1_all.deb' "$uv/README.md" \
    || grep -oE 'fancy-tar[-_][0-9]+\.[0-9]+\.[0-9]+' "$uv/README.md" | grep -qv '9\.9\.9$' \
    || grep -oE 'download/v[0-9.]+/' "$uv/README.md" | grep -qv '^download/v9\.9\.9/$' \
    || ! grep -qx '^VERSION="9.9.9"' "$uv/scripts/fancy_tar_progress.sh" || [ ! -x "$uv/scripts/fancy_tar_progress.sh" ] \
    || [ "$(sed -n 3p "$uv/docs/FUTURE.md")" != "## [Unreleased]" ] || [ -n "$(sed -n 4p "$uv/docs/FUTURE.md")" ] \
    || ! sed -n 5p "$uv/docs/FUTURE.md" | grep -qE '^## \[9\.9\.9\] - [0-9]{4}-[0-9]{2}-[0-9]{2}$'; then
    echo "❌ update_version.sh test failed (status $uv_status)"
    echo "$uv_out" | tail -8
    FAILED=1
  fi
  # A version the script cannot update (here the README badge, removed) fails it
  grep -v 'badge/version-' "$uv/README.md" > "$uv/README.new" && mv "$uv/README.new" "$uv/README.md"
  uv_status=0
  uv_out=$(cd "$uv" && bash scripts/update_version.sh 2>&1 </dev/null) || uv_status=$?
  if [ "$uv_status" -eq 0 ] || ! echo "$uv_out" | grep -q 'README.md: expected 9.9.9, found not found'; then
    echo "❌ update_version.sh missed-update test failed"
    FAILED=1
  fi
}
rm -rf "$uv"
fi

if section names; then
# Names starting with -: an output under a directory named -dir (given as ./-dir), with the
# files written beside it; the default name taken from an input named -in.txt (-in.tar.gz
# and so on); and a directory holding a file named -l, which is read as "./-l" or "-l"
dash="$PWD/$TMP/dash"
rm -rf "$dash" && mkdir -p "$dash/-dir" "$dash/tree"
echo dash-content > "$dash/-in.txt"
echo l-content > "$dash/tree/-l"
echo other > "$dash/tree/other.txt"
for dash_fmt in tar zip 7z; do
  dash_opts=()
  case "$dash_fmt" in
    zip) [ -n "$(missing_for zip)" ] && continue; dash_opts=(--zip) ;;
    7z) [ -n "$(missing_for 7z)" ] && continue; dash_opts=(--7z) ;;
  esac
  rm -f "$dash"/-in.tar* "$dash"/-in.zip "$dash"/-in.7z
  dash_status=0
  dash_out=$(cd "$dash" && "$script_path" ./-in.txt "${dash_opts[@]}" -o "./-dir/a.$dash_fmt" --manifest txt --hash --verify \
    2>&1 </dev/null) || dash_status=$?
  [ "$dash_status" -eq 0 ] && { (cd "$dash" && "$script_path" ./-in.txt "${dash_opts[@]}" </dev/null >/dev/null 2>&1) || dash_status=$?; }
  [ "$dash_status" -eq 0 ] && { (cd "$dash/tree" && "$script_path" . "${dash_opts[@]}" -o "../t.$dash_fmt" --manifest txt \
    </dev/null >/dev/null 2>&1) || dash_status=$?; }
  if [ "$dash_status" -ne 0 ] || [ ! -s "$dash/-dir/a.$dash_fmt" ] || ! grep -q -- '-in.txt' "$dash/-dir/a.$dash_fmt.txt" \
    || [ ! -s "$dash/-dir/a.$dash_fmt.sha256" ] || [ -z "$(cd "$dash" && ls -- -in.*[!t] 2>/dev/null | grep -v '^-in\.txt$')" ] \
    || ! grep -q -- '-l' "$dash/t.$dash_fmt.txt"; then
    echo "❌ Leading-dash name test failed ($dash_fmt, status $dash_status)"
    echo "$dash_out" | tail -3
    FAILED=1
  fi
done
# -o followed by an option (a forgotten name) is refused, not taken as the name
dash_status=0
dash_out=$(cd "$dash" && "$script_path" -o --zip x.zip ./-in.txt 2>&1 </dev/null) || dash_status=$?
if [ "$dash_status" -ne 2 ] || ! echo "$dash_out" | grep -qF -- "-o requires a file name" || [ -e "$dash/--zip" ] \
  || [ -n "$(cd "$dash" && ls -- --zip* 2>/dev/null)" ]; then
  echo "❌ -o with an option for its value test failed (status $dash_status)"
  FAILED=1
fi
rm -rf "$dash"

# -o naming a directory (an existing one, or any name ending in /) is refused and nothing is
# written, rather than a hidden archive inside it (somedir/.zip) or a renamed one beside it;
# with --zip or --7z, -o somedir is somedir.zip or somedir.7z beside the directory
odir="$PWD/$TMP/odir"
rm -rf "$odir" && mkdir -p "$odir/somedir"
echo odir > "$odir/f.txt"
for odir_fmt in tar zip 7z; do
  odir_opts=()
  case "$odir_fmt" in
    zip) [ -n "$(missing_for zip)" ] && continue; odir_opts=(--zip) ;;
    7z) [ -n "$(missing_for 7z)" ] && continue; odir_opts=(--7z) ;;
  esac
  odir_names=(somedir/ "$odir/somedir/" newdir/ newdir/.)
  [ "$odir_fmt" = tar ] && odir_names+=(somedir "$odir/somedir")
  for odir_name in "${odir_names[@]}"; do
    odir_status=0
    odir_out=$(cd "$odir" && "$script_path" f.txt "${odir_opts[@]}" -o "$odir_name" 2>&1 </dev/null) || odir_status=$?
    if [ "$odir_status" -ne 2 ] || ! echo "$odir_out" | grep -qF "must be a file name, not a directory" \
      || [ -n "$(ls -A "$odir/somedir")" ] || [ "$(cd "$odir" && ls -A | tr '\n' ' ')" != "f.txt somedir " ]; then
      echo "❌ Directory output test failed ($odir_fmt -o $odir_name: status $odir_status)"
      echo "$odir_out" | tail -2
      FAILED=1
    fi
  done
  if [ "$odir_fmt" != tar ]; then
    odir_status=0
    (cd "$odir" && "$script_path" f.txt "${odir_opts[@]}" -o somedir </dev/null >/dev/null 2>&1) || odir_status=$?
    if [ "$odir_status" -ne 0 ] || [ ! -s "$odir/somedir.$odir_fmt" ] || [ -n "$(ls -A "$odir/somedir")" ]; then
      echo "❌ Directory output test failed ($odir_fmt -o somedir should write somedir.$odir_fmt: status $odir_status)"
      FAILED=1
    fi
    rm -f "$odir/somedir.$odir_fmt"
  fi
done
# A default name (no -o) that is a directory is still renamed, and --force does not move a
# file into a directory found at a name it would replace
mkdir -p "$odir/indir" "$odir/indir.tar" "$odir/out.tar.sha256"
echo in > "$odir/indir/in.txt"
odir_status=0
(cd "$odir" && "$script_path" indir -n --no-prompt </dev/null >/dev/null 2>&1) || odir_status=$?
if [ "$odir_status" -ne 0 ] || [ ! -s "$odir/indir_1.tar" ] || [ -n "$(ls -A "$odir/indir.tar")" ]; then
  echo "❌ Directory at the default name test failed (status $odir_status)"
  FAILED=1
fi
odir_status=0
odir_out=$(cd "$odir" && "$script_path" f.txt -o out.tar --hash --force 2>&1 </dev/null) || odir_status=$?
if [ "$odir_status" -ne 2 ] || ! echo "$odir_out" | grep -qF "Cannot overwrite 'out.tar.sha256': it is a directory" \
  || [ -e "$odir/out.tar" ] || [ -n "$(ls -A "$odir/out.tar.sha256")" ]; then
  echo "❌ --force over a directory test failed (status $odir_status)"
  FAILED=1
fi
# A symlink to a directory there is replaced, as any file is, and the directory is untouched
rm -rf "$odir/out.tar.sha256"
mkdir -p "$odir/linked"
ln -s linked "$odir/out.tar.sha256"
odir_status=0
(cd "$odir" && "$script_path" f.txt -n -o out.tar --hash --force </dev/null >/dev/null 2>&1) || odir_status=$?
if [ "$odir_status" -ne 0 ] || [ -L "$odir/out.tar.sha256" ] || [ ! -s "$odir/out.tar.sha256" ] \
  || [ -n "$(ls -A "$odir/linked")" ]; then
  echo "❌ --force over a symlink to a directory test failed (status $odir_status)"
  FAILED=1
fi
rm -rf "$odir"

# --files-from, with no input arguments (as the README shows it): a line is one pattern, so
# "list dir/*.txt" is not split into a file "list" and "dir/*.txt"; a listed file named -n
# is kept (echo would print nothing for it). Archiving a directory as . keeps -n and a name
# with spaces at both ends, with and without --exclude.
ff="$PWD/$TMP/ff"
rm -rf "$ff" && mkdir -p "$ff/list dir" "$ff/tree"
echo a > "$ff/list dir/a.txt"
echo b > "$ff/list dir/b c.txt"
echo decoy > "$ff/list"
echo n > "$ff/-n"
printf '%s\n' 'list dir/*.txt' '-n' '# a comment' > "$ff/files.txt"
echo n > "$ff/tree/-n"
echo s > "$ff/tree/ sp "
echo k > "$ff/tree/k.txt"
ff_status=0
(cd "$ff" && "$script_path" --files-from files.txt -o out.tar </dev/null >/dev/null 2>&1) || ff_status=$?
ff_list=$(tar -tf "$ff/out.tar" 2>/dev/null | LC_ALL=C sort | tr '\n' '|')
if [ "$ff_status" -ne 0 ] || [ "$ff_list" != "-n|list dir/a.txt|list dir/b c.txt|" ]; then
  echo "❌ --files-from test failed (status $ff_status, archived: $ff_list)"
  FAILED=1
fi
for ff_opts in "" "--exclude nothing-matches"; do
  ff_status=0
  (cd "$ff/tree" && "$script_path" . $ff_opts -o ../tree.tar </dev/null >/dev/null 2>&1) || ff_status=$?
  ff_list=$(tar -tf "$ff/tree.tar" 2>/dev/null | sed 's|^\./||' | LC_ALL=C sort | tr '\n' '|')
  if [ "$ff_status" -ne 0 ] || [ "$ff_list" != " sp |-n|k.txt|" ]; then
    echo "❌ Directory walk name test failed (${ff_opts:-no options}: status $ff_status, archived: $ff_list)"
    FAILED=1
  fi
  rm -f "$ff/tree.tar"
done
# A list with CRLF line ends and no newline after its last line, a [12] pattern, and a
# directory (skipped, with a warning); --exclude=-n excludes the file named -n
echo c1 > "$ff/f1.c"
echo c2 > "$ff/f2.c"
echo literal > "$ff/g[1].c"
echo g1 > "$ff/g1.c"
printf 'f[12].c\r\ng[1].c\r\ntree\r\nlist dir/a.txt' > "$ff/crlf.txt"
ff_status=0
ff_out=$(cd "$ff" && "$script_path" --files-from crlf.txt -o crlf.tar 2>&1 </dev/null) || ff_status=$?
ff_list=$(tar -tf "$ff/crlf.tar" 2>/dev/null | LC_ALL=C sort | tr '\n' '|')
if [ "$ff_status" -ne 0 ] || [ "$ff_list" != "f1.c|f2.c|g[1].c|list dir/a.txt|" ] \
  || ! echo "$ff_out" | grep -qF "Skipped 'tree' from --files-from: not a file"; then
  echo "❌ --files-from CRLF list test failed (status $ff_status, archived: $ff_list)"
  FAILED=1
fi
ff_status=0
(cd "$ff/tree" && "$script_path" . --exclude=-n -o ../ex.tar </dev/null >/dev/null 2>&1) || ff_status=$?
ff_list=$(tar -tf "$ff/ex.tar" 2>/dev/null | sed 's|^\./||' | LC_ALL=C sort | tr '\n' '|')
if [ "$ff_status" -ne 0 ] || [ "$ff_list" != " sp |k.txt|" ]; then
  echo "❌ --exclude=-n test failed (status $ff_status, archived: $ff_list)"
  FAILED=1
fi
rm -rf "$ff"

# A file given twice, by --files-from patterns that overlap or as a file and its directory, is
# archived once by every format, where it comes first, and the file count, the total size, the
# --verbose list and the manifest have it once (#131). Names that awk could take for one number
# are separate files, and so are two that are not valid UTF-8, or that differ in case (in a tar,
# where the file system takes them).
tw="$PWD/$TMP/twice"
rm -rf "$tw" && mkdir -p "$tw/in" "$tw/num"
printf 'pp' > "$tw/in/p.txt"
printf 'qqq' > "$tw/in/q r.txt"
printf 'zzzz' > "$tw/z.txt"
printf 'a' > "$tw/a.txt"
printf '%s\n' z.txt 'in/*' 'in/p.*' z.txt a.txt 'in/q r.txt' > "$tw/list"
while IFS='|' read -r tw_out tw_opts; do
  tw_tool=${tw_out##*.}
  [[ "$tw_tool" == zip || "$tw_tool" == 7z ]] || tw_tool=tar
  if ! command -v "$tw_tool" >/dev/null 2>&1; then
    echo "ℹ️  Skipped file given twice test ($tw_opts: $tw_tool not installed)"
    continue
  fi
  for tw_case in list inputs; do
    if [ "$tw_case" = list ]; then
      tw_args=(--files-from list)
    else
      tw_args=(z.txt in/p.txt in z.txt a.txt ./in)
    fi
    rm -rf "$tw/out" && mkdir "$tw/out"
    tw_status=0
    tw_text=$(cd "$tw" && "$script_path" "${tw_args[@]}" $tw_opts --verbose --manifest csvhash -o "out/$tw_out" </dev/null 2>&1) || tw_status=$?
    tw_rows=$(awk -F, '$0 == "" { exit } NR > 1 { print $1 "," $3 "," ($NF ~ /^[0-9a-f]+$/ && length($NF) == 64 ? "hash" : $NF) }' "$tw/out/$tw_out.csv" 2>/dev/null || true)
    # (after an empty line a split set's manifest says how to open it; zip and 7z may store the
    # files in another order)
    tw_want=$'z.txt,4,hash\nin/p.txt,2,hash\nin/q r.txt,3,hash\na.txt,1,hash'
    if [ "$tw_tool" != tar ]; then
      tw_rows=$(printf '%s\n' "$tw_rows" | LC_ALL=C sort)
      tw_want=$(printf '%s\n' "$tw_want" | LC_ALL=C sort)
    fi
    if [ "$tw_status" -ne 0 ] || [ "$tw_rows" != "$tw_want" ] \
      || [[ "$tw_text" != *"Total files: 4"* || "$tw_text" != *"Total size: 10B"* ]] \
      || { [[ "$tw_out" == o.tar* ]] && [[ "$tw_text" != *"[004/004]"* ]]; }; then
      echo "❌ File given twice test failed ($tw_out $tw_opts, $tw_case: status $tw_status, rows: ${tw_rows//$'\n'/|})"
      printf '%s\n' "$tw_text" | tail -5
      FAILED=1
    fi
  done
done <<'EOF'
o.tar|
o.tar.gz|
o.tar.gz|--exclude=nothing*
o.tar.gz|--include=*.txt
s.tar.gz|--split-size=1M
o.zip|--zip
s.zip|--zip --split-size=1M
o.7z|--7z
s.7z|--7z --split-size=1M
EOF
tw_names=(1 01 1.0)
if { : > "$tw/num/"$'b\xe9' && : > "$tw/num/"$'b\xe8'; } 2>/dev/null; then
  tw_names+=($'b\xe9' $'b\xe8')
fi
: > "$tw/num/r"
tw_names+=(r)
if [ ! -e "$tw/num/R" ]; then
  : > "$tw/num/R"
  tw_names+=(R)
fi
tw_status=0
(cd "$tw/num" && : > 1 && : > 01 && : > 1.0 && "$script_path" "${tw_names[@]}" "${tw_names[@]}" -n -o ../num.tar </dev/null >/dev/null 2>&1) || tw_status=$?
tw_rows=$(tar -tf "$tw/num.tar" 2>/dev/null || true)
if [ "$tw_status" -ne 0 ] || [ "$(printf '%s\n' "$tw_rows" | LC_ALL=C sort -u | grep -c . || true)" -ne ${#tw_names[@]} ] \
  || [ "$(printf '%s\n' "$tw_rows" | grep -c . || true)" -ne ${#tw_names[@]} ]; then
  echo "❌ Names alike given twice test failed (status $tw_status, archived: ${tw_rows//$'\n'/|})"
  FAILED=1
fi
# With GAWK_PERSIST_FILE gawk would remember the names of the last run, and leave the files out:
# no awk gets it (a shim fails when it does)
mkdir "$tw/bin"
printf '#!/bin/bash\n[ -z "${GAWK_PERSIST_FILE+x}" ] || exit 1\nexec %q "$@"\n' "$(type -P awk)" > "$tw/bin/awk"
chmod +x "$tw/bin/awk"
tw_status=0
(cd "$tw" && PATH="$tw/bin:$PATH" GAWK_PERSIST_FILE="$tw/heap" "$script_path" a.txt a.txt z.txt -n -o heap.tar </dev/null >/dev/null 2>&1) || tw_status=$?
tw_rows=$(tar -tf "$tw/heap.tar" 2>/dev/null || true)
if [ "$tw_status" -ne 0 ] || [ "$tw_rows" != $'a.txt\nz.txt' ]; then
  echo "❌ GAWK_PERSIST_FILE test failed (status $tw_status, archived: ${tw_rows//$'\n'/|})"
  FAILED=1
fi
rm -rf "$tw"

# File names holding backslashes: a\e.txt and a\\e.txt are two files, each archived under
# its own name with its own content (GNU tar read a backslash in a name as an escape, and
# stored the second as a hard link to the first), plain and split, with a manifest
bs="$PWD/$TMP/bs"
rm -rf "$bs" && mkdir -p "$bs/in" "$bs/out"
printf one > "$bs/in/a\\e.txt"
printf two > "$bs/in/a\\\\e.txt"
for bs_case in plain split; do
  bs_opts=()
  [ "$bs_case" = split ] && bs_opts=(--split-size=64K)
  rm -rf "$bs/out" "$bs"/b.tar* && mkdir -p "$bs/out"
  bs_status=0
  (cd "$bs" && "$script_path" in -n "${bs_opts[@]}" -o b.tar --manifest csvhash </dev/null >/dev/null 2>&1) || bs_status=$?
  # (|| true: under set -e a failed extraction or a missing file would end the suite
  # rather than be reported below)
  (cd "$bs" && cat b.tar $([ "$bs_case" = split ] && echo b.tar.[a-z][a-z]) 2>/dev/null | tar -xf - -C out) 2>/dev/null || true
  bs_one=$(cat "$bs/out/in/a\\e.txt" 2>/dev/null || true)
  bs_two=$(cat "$bs/out/in/a\\\\e.txt" 2>/dev/null || true)
  # Each content's hash is in the manifest once (bsdtar lists the names with their
  # backslashes escaped, GNU tar as they are, so the rows are not matched by name)
  bs_hash_one=$(printf one | { sha256sum 2>/dev/null || shasum -a 256; } | awk '{print $1}')
  bs_hash_two=$(printf two | { sha256sum 2>/dev/null || shasum -a 256; } | awk '{print $1}')
  if [ "$bs_status" -ne 0 ] || [ "$bs_one" != one ] || [ "$bs_two" != two ] || [ -z "$bs_hash_one" ] \
    || [ "$(grep -cF "$bs_hash_one" "$bs/b.tar.csv")" != 1 ] || [ "$(grep -cF "$bs_hash_two" "$bs/b.tar.csv")" != 1 ]; then
    echo "❌ Backslash name test failed ($bs_case: status $bs_status, contents '$bs_one' '$bs_two')"
    FAILED=1
  fi
done
rm -rf "$bs"

# csvhash gives each member its own content's hash, also for names a tool would read as
# something else: a control character or a tab (which bsdtar lists as \001 or \t, patterns
# for the names "001" and "t"), a zip member named -x or -d (unzip options), and 7z members
# starting with - or @ with a space at their end (a list file trims it): "-a " has its own
# hash, and "@b " its own or none (p7zip cannot read it), never that of "@b"
ch="$PWD/$TMP/ch"
rm -rf "$ch" && mkdir -p "$ch/t" "$ch/z" "$ch/s"
ch_hash() { printf %s "$1" | { sha256sum 2>/dev/null || shasum -a 256; } | awk '{print $1}'; }
printf one > "$ch/t/$(printf 'a\001b')"
printf two > "$ch/t/a001b"
printf tab > "$ch/t/$(printf 'c\td')"
printf ctd > "$ch/t/ctd"
ch_status=0
(cd "$ch/t" && "$script_path" . -n -o ../t.tar --manifest csvhash </dev/null >/dev/null 2>&1) || ch_status=$?
if [ "$ch_status" -ne 0 ] || [ "$(grep -c "$(ch_hash one)" "$ch/t.tar.csv")" != 1 ] \
  || [ "$(grep -c "$(ch_hash two)" "$ch/t.tar.csv")" != 1 ] || [ "$(grep -c "$(ch_hash tab)" "$ch/t.tar.csv")" != 1 ] \
  || [ "$(grep -c "$(ch_hash ctd)" "$ch/t.tar.csv")" != 1 ]; then
  echo "❌ csvhash control character name test failed (status $ch_status)"
  FAILED=1
fi
if [ -z "$(missing_for zip)" ]; then
  printf xx > "$ch/z/-x"
  printf dd > "$ch/z/-d"
  printf nn > "$ch/z/n.txt"
  ch_status=0
  (cd "$ch/z" && "$script_path" ./-x ./-d n.txt --zip -o ../z.zip --manifest csvhash </dev/null >/dev/null 2>&1) || ch_status=$?
  if [ "$ch_status" -ne 0 ] || [ "$(grep -c "$(ch_hash xx)" "$ch/z.zip.csv")" != 1 ] \
    || [ "$(grep -c "$(ch_hash dd)" "$ch/z.zip.csv")" != 1 ] || [ "$(grep -c "$(ch_hash nn)" "$ch/z.zip.csv")" != 1 ]; then
    echo "❌ csvhash zip -x/-d name test failed (status $ch_status)"
    FAILED=1
  fi
fi
if [ -z "$(missing_for 7z)" ]; then
  printf aa > "$ch/s/-a"
  printf sp > "$ch/s/-a "
  printf bb > "$ch/s/@b"
  printf bs > "$ch/s/@b "
  ch_status=0
  (cd "$ch/s" && "$script_path" ./-a "./-a " ./@b "./@b " --7z -o ../s.7z --manifest csvhash </dev/null >/dev/null 2>&1) || ch_status=$?
  if [ "$ch_status" -ne 0 ] || [ "$(grep -c "$(ch_hash aa)" "$ch/s.7z.csv")" != 1 ] \
    || [ "$(grep -c "$(ch_hash sp)" "$ch/s.7z.csv")" != 1 ] || [ "$(grep -c "$(ch_hash bb)" "$ch/s.7z.csv")" != 1 ] \
    || ! grep -qE '^"'"'"'@b ",.*('"$(ch_hash bs)"'|N/A \(unreadable\))$' "$ch/s.7z.csv"; then
    echo "❌ csvhash 7z trimmed name test failed (status $ch_status)"
    FAILED=1
  fi
fi
# Names that end in \037, also two of them or nothing else, beside the name without it: each row
# has its own full name and hash, where 7z lists the archive (--7z, a split zip) too (#146)
mkdir "$ch/u"
ch_us=$'\037'
for ch_name in p "p$ch_us" "p$ch_us$ch_us" "$ch_us"; do
  printf '<%s>' "$ch_name" > "$ch/u/$ch_name"
done
head -c 150000 /dev/urandom > "$ch/u/big"
for ch_case in 7z split-7z split-zip; do
  case "$ch_case" in
    7z) ch_opts="--7z"; ch_out=u.7z ;;
    split-7z) ch_opts="--7z --split-size=64K"; ch_out=us.7z ;;
    split-zip) ch_opts="--zip --split-size=64K"; ch_out=us.zip ;;
  esac
  ch_missing=$(missing_for "${ch_case#split-}")
  if [ -n "$ch_missing" ]; then
    echo "ℹ️  Skipped \\037 name test ($ch_case: no$ch_missing)"
    continue
  fi
  ch_status=0
  (cd "$ch/u" && "$script_path" . $ch_opts -o "../$ch_out" --manifest csvhash </dev/null >/dev/null 2>&1) || ch_status=$?
  ch_want=$(for ch_name in p "p$ch_us" "p$ch_us$ch_us" "$ch_us"; do
    printf '%s,%s\n' "$ch_name" "$(ch_hash "<$ch_name>")"
  done | LC_ALL=C sort)
  ch_got=$(LC_ALL=C awk -F, '!NF { exit } NR > 1 && $1 != "big" { print $1 "," $NF }' "$ch/$ch_out.csv" | LC_ALL=C sort)
  if [ "$ch_status" -ne 0 ] || [ "$ch_got" != "$ch_want" ]; then
    echo "❌ csvhash \\037 name test failed ($ch_case: status $ch_status, rows below)"
    printf '%s\n' "$ch_got" | cat -v
    FAILED=1
  fi
done
rm -rf "$ch"

# Names with double quotes, a single quote, or spaces at either end, in a directory given
# as input, reach every format whole: each file is archived under its own name with its own
# content, and the manifest lists it
qn="$PWD/$TMP/qn"
for qn_fmt in tar zip 7z; do
  qn_opts=()
  qn_tools=""
  case "$qn_fmt" in
    zip) qn_tools="zip unzip"; qn_opts=(--zip) ;;
    7z) qn_tools="7z"; qn_opts=(--7z) ;;
  esac
  qn_missing=""
  for qn_tool in $qn_tools; do
    command -v "$qn_tool" >/dev/null 2>&1 || qn_missing="$qn_missing $qn_tool"
  done
  if [ -n "$qn_missing" ]; then
    echo "ℹ️  Skipped quoted and spaced name test for $qn_fmt (not installed:$qn_missing)"
    continue
  fi
  rm -rf "$qn" && mkdir -p "$qn/in" "$qn/out"
  printf q > "$qn/in/\"quoted\""
  printf a > "$qn/in/it's"
  printf t > "$qn/in/spaced "
  printf l > "$qn/in/ lead"
  qn_status=0
  (cd "$qn" && "$script_path" in -n "${qn_opts[@]}" -o "o.$qn_fmt" --manifest txt </dev/null >/dev/null 2>&1) || qn_status=$?
  # (|| true: under set -e a failed extraction or a missing file would end the suite
  # rather than be reported below)
  case "$qn_fmt" in
    tar) tar -xf "$qn/o.tar" -C "$qn/out" 2>/dev/null || true ;;
    zip) (cd "$qn/out" && unzip -q ../o.zip) </dev/null >/dev/null 2>&1 || true ;;
    7z) (cd "$qn/out" && 7z x -y ../o.7z) </dev/null >/dev/null 2>&1 || true ;;
  esac
  qn_got=""
  for qn_name in '"quoted"' "it's" 'spaced ' ' lead'; do
    qn_got+="$(cat "$qn/out/in/$qn_name" 2>/dev/null || true)"
    grep -qxF "in/$qn_name" "$qn/o.$qn_fmt.txt" 2>/dev/null || qn_got+="-"
  done
  if [ "$qn_status" -ne 0 ] || [ "$qn_got" != qatl ]; then
    echo "❌ Quoted and spaced name test failed ($qn_fmt: status $qn_status, got '$qn_got')"
    FAILED=1
  fi
done
rm -rf "$qn"

# A name with a line break in it is refused with exit 2 and nothing written, in a directory
# given as input (with and without --no-recurse, and when --include leaves it out) and given
# itself, for every format. (The files a and b are there so that only the refusal can stop
# the run.)
lb="$PWD/$TMP/lb"
rm -rf "$lb" && mkdir -p "$lb/in/d"
lb_name=$'in/d/a\nb'
echo a > "$lb/in/d/a"
echo b > "$lb/b"
echo ab > "$lb/$lb_name"
for lb_fmt in tar zip 7z; do
  if [ "$lb_fmt" != tar ] && ! command -v "$lb_fmt" >/dev/null 2>&1; then
    echo "ℹ️  Skipped line break name test for $lb_fmt (not installed)"
    continue
  fi
  for lb_case in recurse first no-recurse include argument; do
    case "$lb_case" in
      recurse) lb_args=(in) ;;
      first) lb_args=(in b) ;;
      no-recurse) lb_args=(in/d --no-recurse) ;;
      include) lb_args=(in --include=a) ;;
      argument) lb_args=(in/d/a "$lb_name") ;;
    esac
    [ "$lb_fmt" = tar ] || lb_args+=("--$lb_fmt")
    lb_status=0
    lb_out=$(cd "$lb" && "$script_path" "${lb_args[@]}" -n -o "o.$lb_fmt" 2>&1 </dev/null) || lb_status=$?
    if [ "$lb_status" -ne 2 ] || [ -e "$lb/o.$lb_fmt" ] \
      || ! echo "$lb_out" | grep -F "Error: A name with a line break in it cannot be archived: \$'" | grep -qF "in/d/a\\nb'"; then
      echo "❌ Line break name test failed ($lb_fmt, $lb_case: status $lb_status)"
      FAILED=1
    fi
    rm -f "$lb/o.$lb_fmt"
  done
done
# An argument is refused by the name given, also when it is a symlink to a name without one
ln -s d "$lb/in/to"$'\n'
lb_status=0
lb_out=$(cd "$lb" && "$script_path" "in/to"$'\n' -n -o l.tar 2>&1 </dev/null) || lb_status=$?
if [ "$lb_status" -ne 2 ] || [ -e "$lb/l.tar" ] || ! echo "$lb_out" | grep -qF "archived: \$'in/to\\n'"; then
  echo "❌ Line break symlink argument test failed (status $lb_status)"
  FAILED=1
fi
rm -f "$lb/in/to"$'\n'
# --files-from replaces the inputs, so a name in them is not refused
echo b > "$lb/list.txt"
lb_status=0
(cd "$lb" && "$script_path" in "$lb_name" --files-from list.txt -n -o f.tar </dev/null >/dev/null 2>&1) || lb_status=$?
lb_list=$(tar -tf "$lb/f.tar" 2>/dev/null | tr '\n' '|')
if [ "$lb_status" -ne 0 ] || [ "$lb_list" != "b|" ]; then
  echo "❌ Line break name with --files-from test failed (status $lb_status, archived: $lb_list)"
  FAILED=1
fi
# One in a directory's name counts too, but not below the level --no-recurse lists
mkdir -p "$lb/up/x"$'\n'"y" "$lb/y"
echo k > "$lb/up/x"$'\n'"y/k"
echo x > "$lb/up/x"
echo k > "$lb/y/k"
lb_status=0
lb_out=$(cd "$lb" && "$script_path" up -n -o up.tar 2>&1 </dev/null) || lb_status=$?
if [ "$lb_status" -ne 2 ] || [ -e "$lb/up.tar" ] || ! echo "$lb_out" | grep -qF "up/x\\ny/k'"; then
  echo "❌ Line break in a directory name test failed (status $lb_status)"
  FAILED=1
fi
lb_status=0
(cd "$lb" && "$script_path" up --no-recurse -n -o flat.tar </dev/null >/dev/null 2>&1) || lb_status=$?
lb_list=$(tar -tf "$lb/flat.tar" 2>/dev/null | tr '\n' '|')
if [ "$lb_status" -ne 0 ] || [ "$lb_list" != "up/x|" ]; then
  echo "❌ --no-recurse level test failed (status $lb_status, archived: $lb_list)"
  FAILED=1
fi
# A directory with a line break at the end of its name ("e" and a line break) is not taken for
# the one without (e): given as input, it is refused by its whole name; as the working
# directory it is refused as well, and e's files and its own file f are archived as such. Also
# without realpath.
lb_e="$lb/e"$'\n'
mkdir "$lb/e" "$lb_e" "$lb/e/f"
printf theirs > "$lb/e/same"
printf theirs > "$lb/e/f/g"
printf own > "$lb_e/same"
printf own > "$lb_e/f"
for lb_path in "$PATH" "$(path_without realpath)"; do
  # (CDPATH makes cd print the directory)
  lb_status=0
  lb_out=$(cd "$lb" && CDPATH=. PATH="$lb_path" "$script_path" in -n -o c.tar 2>&1 </dev/null) || lb_status=$?
  if [ "$lb_status" -ne 2 ] || [ -e "$lb/c.tar" ] || ! echo "$lb_out" | grep -qF "cannot be archived"; then
    echo "❌ Line break name with CDPATH test failed (status $lb_status)"
    FAILED=1
  fi
  rm -f "$lb/c.tar"
  for lb_case in input working; do
    lb_dir=$lb lb_arg="e"$'\n'
    [ "$lb_case" = working ] && lb_dir=$lb_e lb_arg=.
    lb_status=0
    lb_out=$(cd "$lb_dir" && PATH="$lb_path" "$script_path" "$lb_arg" -n -o "$lb/e.tar" 2>&1 </dev/null) || lb_status=$?
    if [ "$lb_status" -ne 2 ] || [ -e "$lb/e.tar" ] || ! echo "$lb_out" | grep -F "cannot be archived" | grep -qF "e\\n"; then
      echo "❌ Directory name ending in a line break test failed ($lb_case: status $lb_status)"
      FAILED=1
    fi
    rm -f "$lb/e.tar"
  done
  for lb_arg in ../e f; do
    lb_want=own
    [ "$lb_arg" = ../e ] && lb_want=theirstheirs
    lb_status=0
    (cd "$lb_e" && PATH="$lb_path" "$script_path" "$lb_arg" -n -o "$lb/e.tar" </dev/null >/dev/null 2>&1) || lb_status=$?
    lb_got=$(tar -xOf "$lb/e.tar" 2>/dev/null || true)
    if [ "$lb_status" -ne 0 ] || [ "$lb_got" != "$lb_want" ]; then
      echo "❌ Input from a directory ending in a line break test failed ($lb_arg: status $lb_status, got '$lb_got')"
      FAILED=1
    fi
    rm -f "$lb/e.tar"
  done
done
rm -rf "$lb"

# Names that are not valid UTF-8, such as one ending in an incomplete character, are each kept
# as they are in a UTF-8 locale: archived, listed in the manifest, matched by --exclude and
# --include, and in a --files-from list. (Not on macOS, whose file systems refuse them. bash 5.0 to 5.2 can read such names
# wrongly; with other versions this passes in any case.)
ic="$TMP/ic"
rm -rf "$ic" && mkdir -p "$ic/in"
ic_n1=$(printf 'n1\303')
if [ "$(LC_ALL=C.UTF-8 locale charmap 2>/dev/null)" != UTF-8 ]; then
  echo "ℹ️  Skipped incomplete UTF-8 name test (no C.UTF-8 locale)"
elif ! (: > "$ic/in/$ic_n1") 2>/dev/null; then
  echo "ℹ️  Skipped incomplete UTF-8 name test (this file system refuses such names)"
else
  for ic_i in 2 3 4; do
    : > "$ic/in/$(printf 'n%s\342\202' "$ic_i")"
    : > "$ic/in/a$ic_i.log"
  done
  # (a .log file first and the others last, so that both a name in between and the last count)
  ic_names=(in/a2.log "in/$ic_n1" in/a3.log in/a4.log)
  for ic_i in 2 3 4; do ic_names+=("in/$(printf 'n%s\342\202' "$ic_i")"); done
  printf '%s\r\n' "${ic_names[@]}" > "$ic/list.txt"
  # A directory and a file with names bash changes when it takes a part off them, or (5.1) puts
  # them in an array
  ic_odd=$(printf 'o\177\342\\\201\201')
  ic_ctl=$(printf 'c\001\177')
  mkdir -p "$ic/odd/$ic_odd/$ic_ctl"
  : > "$ic/odd/$ic_odd/$ic_ctl/f"
  : > "$ic/odd/$ic_odd/$ic_odd"
  : > "$ic/odd/$ic_ctl"
  printf '%s\r\n' "odd/$ic_odd/$ic_odd" "odd/$ic_ctl" > "$ic/odd.txt"
  while IFS='|' read -r ic_case ic_want ic_opts; do
    case "$ic_case" in
      directory) ic_args=(odd) ;;
      subdirectory) ic_args=("odd/$ic_odd/$ic_ctl") ;;
      arguments) ic_args=("odd/$ic_odd/$ic_odd" "odd/$ic_ctl") ;;
      files-from) ic_args=(--files-from odd.txt) ;;
    esac
    ic_status=0
    (cd "$ic" && LC_ALL=C.UTF-8 "$script_path" "${ic_args[@]}" $ic_opts -n -o o.tar </dev/null >/dev/null 2>&1) || ic_status=$?
    ic_got=$(tar -tf "$ic/o.tar" 2>/dev/null | grep -ac '^odd/' || true)
    if [ "$ic_status" -ne 0 ] || [ "$ic_got" != "$ic_want" ]; then
      echo "❌ Not UTF-8 name test failed ($ic_case $ic_opts: status $ic_status, archived $ic_got of $ic_want)"
      FAILED=1
    fi
    rm -f "$ic"/o.*
  done <<'ODD'
directory|3|
directory|3|--split-size=64K
subdirectory|1|
arguments|2|
files-from|2|
ODD
  for ic_case in directory arguments files-from exclude exclude-two include zip; do
    ic_args=(in) ic_want=7 ic_out=o.tar
    case "$ic_case" in
      arguments) ic_args=("${ic_names[@]}") ;;
      files-from) ic_args=(--files-from list.txt) ;;
      exclude) ic_args+=('--exclude=*.log'); ic_want=4 ;;
      exclude-two) ic_args+=("--exclude=$ic_n1" '--exclude=n[234]*'); ic_want=3 ;;
      include) ic_args+=("--include=$ic_n1" '--include=n[234]*'); ic_want=4 ;;
      zip)
        if ! command -v zip >/dev/null 2>&1 || ! command -v unzip >/dev/null 2>&1; then
          echo "ℹ️  Skipped incomplete UTF-8 name test for zip (not installed)"
          continue
        fi
        ic_args=("${ic_names[@]}" --zip); ic_out=o.zip ;;
    esac
    ic_status=0
    (cd "$ic" && LC_ALL=C.UTF-8 "$script_path" "${ic_args[@]}" -n -o "$ic_out" --manifest txt </dev/null >/dev/null 2>&1) || ic_status=$?
    # (|| true: under set -e a missing archive would end the suite rather than be reported)
    if [ "$ic_case" = zip ]; then
      ic_got=$(unzip -Z1 "$ic/$ic_out" 2>/dev/null | grep -ac '^in/' || true)
    else
      ic_got=$(tar -tf "$ic/$ic_out" 2>/dev/null | grep -ac '^in/' || true)
    fi
    ic_rows=$(LC_ALL=C grep -ac '^in/' "$ic/$ic_out.txt" 2>/dev/null || true)
    if [ "$ic_status" -ne 0 ] || [ "$ic_got" != "$ic_want" ] || [ "$ic_rows" != "$ic_want" ]; then
      echo "❌ Incomplete UTF-8 name test failed ($ic_case: status $ic_status, archived $ic_got and listed $ic_rows of $ic_want)"
      FAILED=1
    fi
    rm -f "$ic"/o.*
  done
  # A locale the system does not have is warned of by bash itself, not again for every name
  ic_warned=$( (cd "$ic" && LC_ALL=xx_YY.UTF-8 "$script_path" in/a2.log in/a3.log in/a4.log --exclude=zz -n -o o.tar </dev/null 2>&1 >/dev/null) | grep -c setlocale || true)
  ic_once=$( (cd "$ic" && LC_ALL=xx_YY.UTF-8 "$script_path" in/a2.log --exclude=zz -n -o p.tar </dev/null 2>&1 >/dev/null) | grep -c setlocale || true)
  if [ "$ic_warned" != "$ic_once" ]; then
    echo "❌ Unknown locale warning test failed ($ic_warned warnings for three files, $ic_once for one)"
    FAILED=1
  fi
fi
rm -rf "$ic"

# --exclude and --include match a name that is not valid in the locale by byte, and ? and [...] a
# whole character of one that is valid (#110). Each file holds a letter of its own, and a run is
# checked by the letters in its archive. (The names that are not UTF-8 are left out where the file
# system refuses them, as on macOS.)
bp="$TMP/bp"
rm -rf "$bp" && mkdir -p "$bp/in"
bp_e=$(printf '\303\251')          # e with an acute accent
bp_cut=$(printf '\342\\\201\201')  # four bytes that bash on Linux can take for two characters
printf p > "$bp/in/p.txt"
printf e > "$bp/in/caf$bp_e"
bp_odd=false
if (: > "$bp/in/y$bp_cut") 2>/dev/null; then
  bp_odd=true
  printf y > "$bp/in/y$bp_cut"
  printf x > "$bp/in/$(printf 'x\177')$bp_cut.log"
  mkdir -p "$bp/d$bp_cut"
  printf d > "$bp/d$bp_cut/caf$bp_e"
fi
bp_utf8=""
for bp_locale in C.UTF-8 en_US.UTF-8; do
  [ "$(LC_ALL=$bp_locale locale charmap 2>/dev/null)" != UTF-8 ] || { bp_utf8=$bp_locale; break; }
done
# bp_check <locale> <letters wanted, with y and x where those names can be> <arguments...>
bp_check() {
  local locale="$1" want="$2" status=0 got
  shift 2
  [ "$bp_odd" = true ] || want=$(printf '%s' "$want" | tr -d xy)
  rm -f "$bp/o.tar"
  (cd "$bp" && LC_ALL=$locale "$script_path" "$@" -n -o o.tar </dev/null >/dev/null 2>&1) || status=$?
  got=$(tar -xOf "$bp/o.tar" 2>/dev/null | fold -w 1 | LC_ALL=C sort | tr -d '\n' || true)
  if [ "$status" -ne 0 ] || [ "$got" != "$want" ]; then
    printf '❌ Pattern by byte or character test failed (%s, %q: status %s, archived "%s", not "%s")\n' \
      "$locale" "$*" "$status" "$got" "$want"
    FAILED=1
  fi
}
for bp_locale in C $bp_utf8; do
  # ? and [...] on an accent: one character in UTF-8, two bytes in C
  if [ "$bp_locale" = C ]; then bp_one=epxy bp_two=pxy; else bp_one=pxy bp_two=epxy; fi
  bp_check $bp_locale $bp_one in "--exclude=caf?"
  bp_check $bp_locale $bp_one in "--exclude=caf[${bp_e}z]"
  bp_check $bp_locale $bp_two in "--exclude=caf??"
  bp_check $bp_locale pxy in "--exclude=caf$bp_e"
  # A pattern that is not valid matches every name by byte, and leaves the others as they are
  bp_check $bp_locale $bp_one in "--exclude=$(printf 'zz\342*')" "--exclude=caf?"
  bp_x=$(printf 'caf[\303\\\251]?')
  bp_check $bp_locale pxy in "--exclude=$bp_x"
  bp_check $bp_locale e in --include "$bp_x"
  if [ "$bp_locale" = C ]; then bp_one=p; else bp_one=ep; fi
  bp_check $bp_locale $bp_one in "--include=caf?" "--include=p*"
  [ "$bp_odd" = true ] || continue
  bp_x=$(printf 'x\177\342*')
  bp_check $bp_locale epy in "--exclude=$bp_x"
  bp_check $bp_locale x in "--include=$bp_x"
  bp_check $bp_locale epx in '--exclude=y????'
  bp_check $bp_locale epxy in '--exclude=y??'
  bp_check $bp_locale y in '--include=y????'
  bp_check $bp_locale epx in "--exclude=$(printf 'y[\342]*')"
  bp_check $bp_locale px in '--exclude=caf*' '--exclude=y????'
  bp_x=$(printf 'y\342\\\\\201\201') # (the whole name, its backslash quoted)
  bp_check $bp_locale epx in "--exclude=$bp_x"
  bp_check $bp_locale epx in --exclude "$bp_x"
  bp_check $bp_locale y in "--include=$bp_x"
done
# The name of a file is valid or not whatever its directory is
if [ "$bp_odd" = true ] && [ -n "$bp_utf8" ]; then
  bp_check $bp_utf8 d "d$bp_cut" "--include=caf?"
fi
[ -n "$bp_utf8" ] || echo "ℹ️  Skipped the UTF-8 part of the pattern test (no UTF-8 locale)"
[ "$bp_odd" = true ] || echo "ℹ️  Skipped the names that are not UTF-8 in the pattern test (this file system refuses them)"
rm -rf "$bp"

# The value of an option given as --name=value is used as given, also one that is not valid in the
# locale and has a backslash after a character cut short (#132): an archive opens with the
# password given, and a file of that name is found.
ov="$TMP/ov"
rm -rf "$ov" && mkdir -p "$ov"
echo "option value" > "$ov/in.txt"
ov_bad=$(printf 'x\177')$bp_cut
# ov_check <locale> <password the archive opens with, or - for a plain tar> <arguments...>
ov_check() {
  local locale="$1" pw="$2" status=0 got
  shift 2
  rm -f "$ov/o.tar"
  (cd "$ov" && LC_ALL=$locale "$script_path" "$@" -n -o o.tar </dev/null >/dev/null 2>&1) || status=$?
  if [ "$pw" = - ]; then
    got=$(tar -xOf "$ov/o.tar" in.txt 2>/dev/null || true)
  else
    got=$(PW="$pw" openssl enc -d -aes-256-cbc -pbkdf2 -in "$ov/o.tar" -pass env:PW 2>/dev/null \
      | tar -xOf - in.txt 2>/dev/null || true)
  fi
  if [ "$status" -ne 0 ] || [ "$got" != "option value" ]; then
    printf '❌ Option value test failed (%s, %q: status %s)\n' "$locale" "$*" "$status"
    FAILED=1
  fi
}
for bp_locale in C $bp_utf8; do
  if command -v openssl >/dev/null 2>&1; then
    for ov_pw in "p$ov_bad" "a=b %s\\n \$x" "caf$bp_e\\"; do
      ov_check $bp_locale "$ov_pw" in.txt --encrypt=openssl "--password=$ov_pw"
      ov_check $bp_locale "$ov_pw" in.txt --encrypt=openssl --password "$ov_pw"
    done
  fi
  [ "$bp_odd" = true ] || continue
  echo in.txt > "$ov/l$ov_bad"
  ov_check $bp_locale - "--files-from=l$ov_bad"
  if command -v openssl >/dev/null 2>&1; then
    echo key-secret > "$ov/k$ov_bad"
    ov_check $bp_locale key-secret in.txt --encrypt=openssl "--key-file=k$ov_bad"
  fi
done
command -v openssl >/dev/null 2>&1 || echo "ℹ️  Skipped the password part of the option value test (openssl not installed)"
[ -n "$bp_utf8" ] || echo "ℹ️  Skipped the UTF-8 part of the option value test (no UTF-8 locale)"
[ "$bp_odd" = true ] || echo "ℹ️  Skipped the file names of the option value test (this file system refuses them)"
rm -rf "$ov"
fi

if section many-files; then
# A directory whose names together pass ARG_MAX is archived whole (#62): tar, zip and 7z get
# the names in a list file, not as arguments, split or not, with --exclude applied. The
# paths are long (three 200-character directories, well within macOS's 1024-byte PATH_MAX),
# so a few thousand empty files are enough. "trail " goes to 7z as an argument (7z would trim
# it in a list) and to zip in the list. p7zip 16.02 cannot read a split zip whose list of
# files starts before its last part, as this one's does, so there zip joins it first (zip -s 0
# can join a set wrongly, but then the names differ, and the test fails).
many="$TMP/many"
rm -rf "$many" && mkdir -p "$many"
many_dir=in
for many_i in 1 2 3; do
  many_dir="$many_dir/$(printf 'd%.0s' {1..200})$many_i"
done
mkdir -p "$many/$many_dir"
many_count=$(( $(getconf ARG_MAX) / (${#many_dir} + 12) + 100 ))
# (ARG_MAX follows the stack limit on Linux: ulimit -s unlimited would ask for millions)
[ "$many_count" -gt 20000 ] && many_count=20000
for ((many_i = 0; many_i < many_count; many_i++)); do
  : > "$many/$many_dir/f$many_i.txt"
done
for many_i in 1 2 3 4 5; do
  : > "$many/$many_dir/f$many_i.skip"
done
: > "$many/$many_dir/trail "
(cd "$many" && find in -type f | LC_ALL=C sort > all.lst && grep -v '\.skip$' all.lst > kept.lst)
while IFS='|' read -r many_tool many_opts many_out; do
  if ! command -v "$many_tool" >/dev/null 2>&1 \
    || { [[ "$many_opts" == *--zip*--split* ]] && ! command -v 7z >/dev/null 2>&1; } \
    || { [[ "$many_opts" == *--zip* ]] && ! command -v unzip >/dev/null 2>&1; }; then
    echo "ℹ️  Skipped many files test ($many_opts: not installed)"
    continue
  fi
  rm -f "$many"/o.*
  many_status=0
  (set -f; cd "$many" && "$script_path" in $many_opts -o "$many_out" </dev/null >run.log 2>&1) || many_status=$?
  # (|| true: under set -e a failed listing would end the suite rather than be reported below)
  case "$many_opts" in
    *--zip*--split*)
      if 7z </dev/null 2>/dev/null | grep 'p7zip Version 16\.02' >/dev/null; then
        zip -q -s 0 "$many/$many_out" --out "$many/joined.zip" </dev/null >/dev/null 2>&1 || true
        unzip -Z1 "$many/joined.zip" 2>/dev/null
      else
        7z l -slt "$many/$many_out" </dev/null 2>/dev/null | sed -n '/^----------/,$ s/^Path = //p'
      fi
      ;;
    *--zip*) unzip -Z1 "$many/$many_out" 2>/dev/null ;;
    *--7z*--split*) 7z l -slt "$many/$many_out.001" </dev/null 2>/dev/null | sed -n '/^----------/,$ s/^Path = //p' ;;
    *--7z*) 7z l -slt "$many/$many_out" </dev/null 2>/dev/null | sed -n '/^----------/,$ s/^Path = //p' ;;
    *--split*) cat "$many/$many_out" "$many/$many_out".[a-z][a-z] 2>/dev/null | tar -tzf - 2>/dev/null ;;
    *) tar -tzf "$many/$many_out" 2>/dev/null ;;
  esac | LC_ALL=C sort > "$many/got.lst" || true
  many_want=all.lst
  [[ "$many_opts" == *--exclude* ]] && many_want=kept.lst
  if [ "$many_status" -ne 0 ] || ! cmp -s "$many/got.lst" "$many/$many_want"; then
    echo "❌ Many files test failed ($many_opts: status $many_status, $(wc -l < "$many/got.lst") of $(wc -l < "$many/$many_want") names)"
    tail -3 "$many/run.log"
    FAILED=1
  fi
done <<'EOF'
tar||o.tar.gz
tar|--exclude=*.skip|o.tar.gz
tar|--split-size=64K|o.tar.gz
zip|--zip|o.zip
zip|--zip --exclude=*.skip|o.zip
zip|--zip --split-size=64K|o.zip
7z|--7z|o.7z
7z|--7z --exclude=*.skip|o.7z
7z|--7z --split-size=64K|o.7z
EOF
rm -rf "$many"

# Files given as arguments start no process each (#73): realpath, which took most of the run
# with thousands, is run only for a directory, to walk it. Files, links and directories given
# together are archived whole, with realpath and without it.
args="$TMP/many-args"
rm -rf "$args" && mkdir -p "$args/bin" "$args/in/sub dir" "$args/in/real"
for args_i in 1 2 3 4 5 6 7 8; do echo "$args_i" > "$args/in/f $args_i.txt"; done
echo a > "$args/in/sub dir/a.txt"
echo b > "$args/in/real/b.txt"
ln -s "f 1.txt" "$args/in/file-link"
ln -s real "$args/in/dir-link"
cat > "$args/bin/realpath" <<'EOF'
#!/bin/sh
echo "$1" >> "$REALPATH_LOG"
if [ -d "$1" ]; then cd "$1" && pwd -P; else echo "$1"; fi
EOF
chmod +x "$args/bin/realpath"
# (a link to a directory is walked under the directory's own name)
args_want="in/f 1.txt|in/f 2.txt|in/f 3.txt|in/f 4.txt|in/f 5.txt|in/f 6.txt|in/f 7.txt|in/f 8.txt|in/file-link|in/real/b.txt|in/sub dir/a.txt|"
for args_case in with without; do
  args_path="$PWD/$args/bin:$PATH"
  args_calls="in/dir-link|in/sub dir|"
  [ "$args_case" = without ] && { args_path=$(path_without realpath); args_calls=""; }
  : > "$args/realpath.log"
  args_status=0
  (cd "$args" && CDPATH="" PATH="$args_path" REALPATH_LOG="$PWD/realpath.log" "$script_path" in/f*.txt in/file-link \
    in/dir-link "in/sub dir" -o "$args_case.tar.gz" </dev/null >run.log 2>&1) || args_status=$?
  args_got=$(tar -tzf "$args/$args_case.tar.gz" 2>/dev/null | LC_ALL=C sort | tr '\n' '|') || true
  args_ran=$(LC_ALL=C sort "$args/realpath.log" | tr '\n' '|')
  if [ "$args_status" -ne 0 ] || [ "$args_got" != "$args_want" ] || [ "$args_ran" != "$args_calls" ]; then
    echo "❌ Many arguments test failed ($args_case realpath: status $args_status, got '$args_got', realpath ran for '$args_ran')"
    tail -3 "$args/run.log"
    FAILED=1
  fi
done
rm -rf "$args"
fi

if section names; then
# Names a list file would change are still archived whole, by each tool that reads a list
# (#62): - (zip reads stdin for it, and GNU stat measures stdin), -C (tar's chdir, read as a
# name with --null), a carriage return (7z splits the line there, and zip drops it), a
# U+FEFF or U+FFFE (p7zip rejects the list), and on Linux a name that is not UTF-8 (7-Zip
# cannot read it from a list); and é and café, which 7z takes from a list only when the
# locale is UTF-8 or named C or POSIX and 7z does not say Utf16=off. 7z runs in a UTF-8
# locale when there is one, in C, and in Latin-1, where 7z would encode a UTF-8 café from a
# list as caf\xe9, the other file (which macOS cannot make, so that check bites on Linux).
# p7zip 16.02 in a UTF-8 locale reads caf\xe9 as café, so the run must be refused and write
# nothing, and then goes without caf\xe9 (#88, #102). The next test has café not selected.
# --include keeps the .txt files only. The run archives . from inside the directory, so
# that the names are given bare (-, not ./-).
le="$TMP/list-edge"
le_names=(- -C $'cr\rx.txt' $'bom\xef\xbb\xbfx.txt' $'nc\xef\xbf\xbex.txt' $'\xc3\xa9.txt' $'caf\xc3\xa9.txt' $'\xf0\x9f\x98\x80.txt' 'ok.txt')
le_utf8=$(locale -a 2>/dev/null | grep -i -m1 -E '^(C|en_US)\.utf-?8$' || true)
le_latin1=""
for le_l in de_DE.ISO8859-1 de_DE.iso88591 de_DE en_US.ISO8859-1; do
  case "$(LC_ALL=$le_l locale charmap 2>/dev/null)" in
    ISO-8859-1|ISO8859-1) le_latin1=$le_l; break ;;
  esac
done
while IFS='|' read -r le_fmt le_opts le_locale; do
  if ! command -v "$le_fmt" >/dev/null 2>&1 \
    || { [ "$le_fmt" = zip ] && ! command -v 7z >/dev/null 2>&1; }; then
    echo "ℹ️  Skipped list edge name test ($le_opts: not installed)"
    continue
  fi
  [ "$le_locale" = utf8 ] && le_locale=$le_utf8
  [ "$le_locale" = latin1 ] && le_locale=$le_latin1
  if [ -z "$le_locale" ]; then
    echo "ℹ️  Skipped list edge name test ($le_opts: no UTF-8 or Latin-1 locale)"
    continue
  fi
  rm -rf "$le" && mkdir -p "$le/in" "$le/out"
  le_i=0
  for le_name in "${le_names[@]}" $'caf\xe9.txt' skip.log; do
    { printf "%s-$le_i" "$le_name" > "$le/in/$le_name"; } 2>/dev/null || true
    le_i=$((le_i + 1))
  done
  le_bad=""
  if [ "$le_fmt" = 7z ] && [ -e "$le/in/"$'caf\xe9.txt' ] \
    && ! (mkdir "$le/probe" && cd "$le/probe" && : > $'caf\xe9.txt' \
      && LC_ALL=$le_locale 7z a -spf2 ../probe.7z $'caf\xe9.txt') </dev/null >/dev/null 2>&1; then
    echo "ℹ️  List edge name test leaves out caf\\xe9.txt ($le_opts in $le_locale: this 7z reads it as café.txt)"
    if (cd "$le/in" && LC_ALL=$le_locale "$script_path" . $le_opts --include='*.txt' -o ../refused.7z \
      </dev/null >../refused.log 2>&1) || ! grep -q 'not valid UTF-8 as another name' "$le/refused.log" \
      || ls "$le"/refused.7z* >/dev/null 2>&1; then
      le_bad+=" (not refused: caf\\xe9.txt)"
    fi
    rm -f "$le/in/"$'caf\xe9.txt'
  fi
  le_status=0
  (cd "$le/in" && LC_ALL=$le_locale "$script_path" . $le_opts --include='*.txt' --include=- --include=-C \
    -o "../o.$le_fmt" </dev/null >../run.log 2>&1) || le_status=$?
  # (extracted in the same locale, as p7zip writes a name outside ASCII by it)
  case "$le_opts" in
    -n) LC_ALL=$le_locale tar -xf "$le/o.tar" -C "$le/out" 2>/dev/null || true ;;
    *--password*) (cd "$le/out" && LC_ALL=$le_locale 7z x -y -ppw-le ../o.$le_fmt) </dev/null >/dev/null 2>&1 || true ;;
    *--split*) (cd "$le/out" && LC_ALL=$le_locale 7z x -y ../o.$le_fmt.001) </dev/null >/dev/null 2>&1 || true ;;
    *) (cd "$le/out" && LC_ALL=$le_locale 7z x -y ../o.$le_fmt) </dev/null >/dev/null 2>&1 || true ;;
  esac
  le_i=0
  for le_name in "${le_names[@]}" $'caf\xe9.txt' skip.log; do
    if [ -e "$le/in/$le_name" ] && [ "$le_name" != skip.log ]; then
      [ "$(cat "$le/out/$le_name" 2>/dev/null)" = "$le_name-$le_i" ] || le_bad+=" $(printf %q "$le_name")"
    fi
    le_i=$((le_i + 1))
  done
  [ -e "$le/out/skip.log" ] && le_bad+=" skip.log"
  # The total counts every file but skip.log, - included (GNU stat would give stdin's size)
  le_total=$(cd "$le/in" && cat -- ./- ./-C ./*.txt 2>/dev/null | wc -c | tr -d ' ')
  le_shown=$(cd "$le" && eval "$(sed -n '/^human_readable_size() {/,/^}/p; /^format_size() {/,/^}/p' "$script_path")" \
    && human_readable_size "$le_total")
  grep -qF "Total size: $le_shown" "$le/run.log" || le_bad+=" (total not $le_shown)"
  if [ "$le_status" -ne 0 ] || [ -n "$le_bad" ]; then
    echo "❌ List edge name test failed ($le_opts in $le_locale: status $le_status, wrong:$le_bad)"
    FAILED=1
  fi
done <<'EOF'
tar|-n|C
zip|--zip|C
zip|--zip --password=pw-le|C
7z|--7z|utf8
7z|--7z|C
7z|--7z|latin1
7z|--7z --split-size=1K|utf8
EOF
rm -rf "$le"
# Make $1/7z, which plays p7zip: it reads \xe9 as é
misreading_7z() {
  cat > "$1/7z" <<EOF
#!/bin/bash
args=( )
for arg; do
  args+=("\$(printf '%s' "\$arg" | LC_ALL=C sed \$'s/\\xe9/\\xc3\\xa9/g')")
done
exec $(printf %q "$(command -v 7z)") "\${args[@]}"
EOF
  chmod +x "$1/7z"
}
# A name that is not valid UTF-8, with the file p7zip reads it as beside it (caf\xe9.txt and
# café.txt), is archived itself or, when 7z reads it as the other, refused with exit 2, named, and
# nothing written (#102). Shims play a 7z that reads Latin-1 names as p7zip does, so that this
# runs with any 7z (also found by a relative PATH), and one whose check of a name fails. A run of
# only café.txt is not refused.
mn="$PWD/$TMP/misread"
rm -rf "$mn" && mkdir -p "$mn/in/d" "$mn/p7zip" "$mn/broken"
mn_name=$'caf\xe9.txt'
if [ -z "$le_utf8" ] || ! command -v 7z >/dev/null 2>&1 \
  || ! { printf right > "$mn/in/$mn_name"; } 2>/dev/null || [ "$(LC_ALL=C ls "$mn/in")" != "$mn_name"$'\nd' ]; then
  echo "ℹ️  Skipped misread name test (no 7z or UTF-8 locale, or a name cannot be made here)"
else
  printf right > "$mn/in/d/$mn_name"
  printf wrong | tee "$mn/in/café.txt" > "$mn/in/d/café.txt"
  mn_7z=$(printf %q "$(command -v 7z)")
  misreading_7z "$mn/p7zip"
  printf '#!/bin/bash\n[ "${1-}" != h ] || exit 7\nexec %s "$@"\n' "$mn_7z" > "$mn/broken/7z"
  chmod +x "$mn/broken/7z"
  # What the installed 7z archives for the name
  (cd "$mn/in" && LC_ALL=$le_utf8 7z a -spf2 -spd ../real.7z "$mn_name") </dev/null >/dev/null 2>&1 || true
  mn_real=$(LC_ALL=$le_utf8 7z e -so "$mn/real.7z" </dev/null 2>/dev/null) || true
  while IFS='|' read -r mn_tool mn_out mn_opts; do
    if [[ "$mn_opts" == *--zip* ]] && ! command -v zip >/dev/null 2>&1; then
      echo "ℹ️  Skipped misread name test ($mn_opts: zip not installed)"
      continue
    fi
    mn_want=""
    case "$mn_tool" in
      p7zip|../p7zip) mn_want="not valid UTF-8 as another name" ;;
      broken) mn_want="Could not find out how" ;;
      installed) [ "$mn_real" = right ] || mn_want="not valid UTF-8 as another name" ;;
    esac
    [ "$mn_opts" = --zip ] && mn_want=""
    mn_path="$mn/$mn_tool"
    [[ "$mn_tool" == ../* ]] && mn_path=$mn_tool
    for mn_src in "$mn_name" d café.txt; do
      rm -rf "$mn/out" && mkdir "$mn/out"
      mn_args=("$mn_src") mn_bad="" mn_status=0
      [ "$mn_src" = d ] && mn_args+=(--exclude=café.txt)
      (cd "$mn/in" && PATH="$mn_path:$PATH" LC_ALL=$le_utf8 "$script_path" "${mn_args[@]}" $mn_opts \
        --verify --manifest csv -o "../out/$mn_out" </dev/null >../run.log 2>&1) || mn_status=$?
      if [ -n "$mn_want" ] && [ "$mn_src" != café.txt ]; then
        [ "$mn_status" -eq 2 ] || mn_bad+=" (status $mn_status)"
        [ -z "$(ls -A "$mn/out")" ] || mn_bad+=" (wrote a file)"
        grep -q "$mn_want" "$mn/run.log" && LC_ALL=C grep -aqE $'(351|\xe9)\\.txt' "$mn/run.log" || mn_bad+=" (message)"
      else
        mn_first="$mn/out/$mn_out"
        [ -e "$mn_first" ] || mn_first+=.001
        mn_got=$(LC_ALL=$le_utf8 7z e -so -ppw "$mn_first" </dev/null 2>/dev/null) || true
        [ "$mn_status" -eq 0 ] || mn_bad+=" (status $mn_status)"
        [ "$mn_got" = "$([ "$mn_src" = café.txt ] && echo wrong || echo right)" ] || mn_bad+=" (archived '$mn_got')"
      fi
      if [ -n "$mn_bad" ]; then
        echo "❌ Misread name test failed ($mn_tool 7z, $mn_opts, $(printf %q "$mn_src"):$mn_bad)"
        FAILED=1
      fi
    done
  done <<'EOF'
installed|o.7z|--7z
installed|o.7z|--7z --split-size=1K
installed|o.zip|--zip --password=pw
p7zip|o.7z|--7z
p7zip|o.7z|--7z --password=pw
p7zip|o.7z|--7z --split-size=1K
p7zip|o.7z|--7z --split-size=1K --password=pw
p7zip|o.7z|--split-size=1K
p7zip|o.zip|--zip --password=pw
p7zip|o.zip|--zip
../p7zip|o.7z|--7z
broken|o.7z|--7z
EOF
  # Which names count as not valid: each kind of bad sequence, in a file's or a directory's name,
  # and none of the valid ones at the edges. 21 are refused, so the last is only counted.
  mkdir -p "$mn/names/good" "$mn/names/bad-dir"$'\xe9'
  : > "$mn/names/bad-dir"$'\xe9/ok.txt'
  for mn_seq in $'\x80' $'\xbf' $'\xc1\xbf' $'\xc3' $'\xe0\x80\x80' $'\xe2\x82' $'\xed\xa0\x80' \
    $'\xf0\x80\x80\x80' $'\xf0\x9f\x98' $'\xf4\x90\x80\x80' $'\xf5\x80\x80\x80' $'\xfe' $'\xff' \
    $'\xc3\xa9\xe9' $'\xe9\xc3\xa9' $'\xc3\\\xa9'; do
    : > "$mn/names/bad-$mn_seq.txt"
  done
  for mn_seq in $'bad-end\xc3' $'bad-end\xe2\x82' $'bad-end\xf0\x9f\x98' $'bad-\xe9 end '; do
    : > "$mn/names/$mn_seq"
  done
  for mn_seq in $'\x01' $'\x7f' $'\xc2\x80' $'\xdf\xbf' $'\xe0\xa0\x80' $'\xe2\x82\xac' $'\xed\x9f\xbf' \
    $'\xee\x80\x80' $'\xef\xbf\xbd' $'\xf0\x90\x80\x80' $'\xf3\xa0\x84\x80' $'\xf4\x8f\xbf\xbf'; do
    : > "$mn/names/good/good-$mn_seq.txt"
  done
  mn_status=0 mn_good=0 mn_bad=""
  (cd "$mn/names" && PATH="$mn/p7zip:$PATH" LC_ALL=$le_utf8 "$script_path" . --7z -o ../bad.7z \
    </dev/null >../run.log 2>&1) || mn_status=$?
  mn_shown=$(LC_ALL=C grep -ac '^   .*bad-' "$mn/run.log") || true
  [ "$mn_status" -eq 2 ] && [ "$mn_shown" -eq 20 ] && grep -q '^   and 1 more$' "$mn/run.log" \
    || mn_bad+=" (status $mn_status, $mn_shown names shown)"
  LC_ALL=C grep -aq 'good-' "$mn/run.log" && mn_bad+=" (a valid name shown)"
  (cd "$mn/names" && PATH="$mn/p7zip:$PATH" LC_ALL=$le_utf8 "$script_path" good --7z -o ../good.7z \
    </dev/null >/dev/null 2>&1) || mn_good=$?
  [ "$mn_good" -eq 0 ] || mn_bad+=" (valid names: status $mn_good)"
  if [ -n "$mn_bad" ]; then
    echo "❌ Misread name test failed (kinds of name:$mn_bad)"
    FAILED=1
  fi
fi
rm -rf "$mn"
# An output path that is not valid UTF-8, with the directory p7zip reads it as beside it (c\xe9 and
# cé): the archive is written there or, when 7z reads the path as the other, refused with exit 2,
# the path shown, and nothing left anywhere (#137). Likewise for a relative output in such a
# working directory, but not for one that leads out of it. A path with .. is checked as 7z gets
# it, by its full path (#166): link/d/.. is c\xe9, and cé/../c\xe9/.. is not. Shims play p7zip, as
# above, and a 7z whose check of a name fails.
# (macOS can make no such directory, but the cases without one run there.)
mo="$PWD/$TMP/misread-output"
mo_dir=$'c\xe9'
if [ -z "$le_utf8" ] || ! command -v 7z >/dev/null 2>&1; then
  echo "ℹ️  Skipped misread output path test (no 7z or UTF-8 locale)"
else
  rm -rf "$mo" && mkdir -p "$mo/p7zip" "$mo/broken" "$mo/probe"
  mo_7z=$(printf %q "$(command -v 7z)")
  misreading_7z "$mo/p7zip"
  printf '#!/bin/bash\n[ "${1-}" != h ] || exit 7\nexec %s "$@"\n' "$mo_7z" > "$mo/broken/7z"
  chmod +x "$mo/broken/7z"
  mo_has_dir=false
  { mkdir "$mo/probe/$mo_dir" && [ "$(LC_ALL=C ls "$mo/probe")" = "$mo_dir" ]; } 2>/dev/null && mo_has_dir=true
  [ "$mo_has_dir" = true ] || echo "ℹ️  Misread output path test leaves out the cases with a directory (it cannot be made here)"
  # Whether the installed 7z writes where it is told
  echo hi > "$mo/probe/f"
  (cd "$mo/probe" && LC_ALL=$le_utf8 7z a $'x\xe9.7z' f) </dev/null >/dev/null 2>&1 || true
  mo_installed=refused
  [ "$(LC_ALL=C ls "$mo/probe" | LC_ALL=C grep -ax $'x\xe9.7z')" != $'x\xe9.7z' ] || mo_installed=written
  [ "$mo_installed" = written ] || echo "ℹ️  Misread output path test: no 7z here reads such a path right, so that it still writes there is not tested"
  while IFS='|' read -r mo_tool mo_cwd mo_out mo_file mo_want mo_opts; do
    [[ "$mo_opts" != *--zip* ]] || command -v zip >/dev/null 2>&1 || continue
    # C stands for the directory, X for a file name, PWD for the working directory
    mo_cwd=${mo_cwd/C/$mo_dir} mo_out=${mo_out/C/$mo_dir} mo_file=${mo_file/C/$mo_dir}
    mo_out=${mo_out/X/$'x\xe9'} mo_file=${mo_file/X/$'x\xe9'}
    if [ "$mo_has_dir" = true ]; then
      rm -rf "$mo/work" && mkdir -p "$mo/work/$mo_dir/d" "$mo/work/cé/$mo_dir"
      ln -s "$mo_dir" "$mo/work/link"
    else
      [[ "$mo_cwd$mo_out" != *"$mo_dir"* && "$mo_cwd$mo_out" != *link* ]] || continue
      rm -rf "$mo/work" && mkdir -p "$mo/work/cé"
    fi
    echo hi > "$mo/f"
    [ "$mo_want" != installed ] || mo_want=$mo_installed
    mo_path=$PATH mo_status=0 mo_bad=""
    [ "$mo_tool" = installed ] || mo_path="$mo/$mo_tool:$PATH"
    mo_before=$(cd "$mo/work" && find . | LC_ALL=C sort)
    (cd "$mo/work/$mo_cwd" && PATH="$mo_path" LC_ALL=$le_utf8 "$script_path" "$mo/f" $mo_opts \
      -o "${mo_out/PWD/$PWD}" </dev/null >"$mo/run.log" 2>&1) || mo_status=$?
    [ "$mo_want" = refused ] || rm -f "$mo/work"/*.parts.txt "$mo/work"/*/*.parts.txt
    mo_after=$(cd "$mo/work" && find . | LC_ALL=C sort)
    if [ "$mo_want" = refused ]; then
      [ "$mo_status" -eq 2 ] || mo_bad+=" (status $mo_status)"
      [ "$mo_after" = "$mo_before" ] || mo_bad+=" (something was left)"
      mo_why="This 7z reads"
      [ "$mo_tool" != broken ] || mo_why="Could not find out how"
      grep -q "$mo_why.*another place than the output path" "$mo/run.log" \
        && grep -vF /.fancy-tar. "$mo/run.log" | grep '^   \$.*\\351' | grep -qE "/(o|x\\\\351)\.(7z|zip)'\$" || mo_bad+=" (message)"
    else
      [ "$mo_status" -eq 0 ] || mo_bad+=" (status $mo_status)"
      [ "$mo_after" = "$(printf '%s\n' "$mo_before" "./$mo_file" | LC_ALL=C sort)" ] || mo_bad+=" (not just the archive was written)"
    fi
    if [ -n "$mo_bad" ]; then
      echo "❌ Misread output path test failed ($mo_tool 7z, $mo_opts, in $(printf %q "$mo_cwd"), -o $(printf %q "$mo_out"):$mo_bad)"
      FAILED=1
    fi
  done <<'EOF'
p7zip|.|X.7z||refused|--7z
p7zip|.|X.7z||refused|--7z --password=pw
p7zip|.|X.7z||refused|--7z --split-size=1K
p7zip|.|X.7z||refused|--split-size=1K
p7zip|.|X.zip||refused|--zip --password=pw
p7zip|.|o.7z|o.7z|written|--7z
p7zip|.|C/o.7z||refused|--7z
p7zip|.|PWD/C/o.7z||refused|--7z
p7zip|.|C/o.7z||refused|--7z --split-size=1K
p7zip|.|C/o.zip||refused|--zip --password=pw
p7zip|.|C/o.zip|C/o.zip|written|--zip
p7zip|.|C/o.tar.gz|C/o.tar.gz|written|--use=gzip
p7zip|C|o.7z||refused|--7z
p7zip|link|o.7z||refused|--7z
p7zip|C|../o.7z|o.7z|written|--7z
p7zip|C|././../o.7z|o.7z.001|written|--7z --split-size=1M
p7zip|.|link/o.7z|C/o.7z|written|--7z
p7zip|C|../cé/o.7z|cé/o.7z|written|--7z
p7zip|.|cé/../C/../cé/o.7z|cé/o.7z|written|--7z
p7zip|cé/C|../o.7z|cé/o.7z|written|--7z
p7zip|C|PWD/../o.7z|o.7z|written|--7z
p7zip|C/d|../../o.7z|o.7z|written|--7z
p7zip|.|C//../o.7z|o.7z|written|--7z
broken|.|X.7z||refused|--7z
installed|.|C/o.7z|C/o.7z|installed|--7z
installed|.|C/o.zip|C/o.zip|installed|--zip --password=pw
installed|C|o.7z|C/o.7z|installed|--7z
installed|C|PWD/../o.7z|o.7z|written|--7z
installed|cé/C|../o.7z|cé/o.7z|written|--7z
p7zip|.|cé/../C/o.7z||refused|--7z
p7zip|.|link/d/../o.7z||refused|--7z
p7zip|.|link/d/../o.zip||refused|--zip --password=pw
EOF
fi
rm -rf "$mo"
# An output path in which .. follows a symbolic link, here one that leads out of the working
# directory, or an empty name (a//.., which p7zip 16.02 takes out as text too): when 7z makes the
# archive, it is written where the system reads the path, the messages show the path as given,
# and nothing else is left in either directory (#166). The paths without .. are as before. Each
# row has a new directory.
if ! command -v 7z >/dev/null 2>&1; then
  echo "ℹ️  Skipped .. output path test (no 7z)"
else
  dt_row=0
  while IFS='|' read -r dt_out dt_files dt_opts; do
    [[ "$dt_opts" != *--zip* ]] || command -v zip >/dev/null 2>&1 || continue
    dt_row=$((dt_row + 1))
    dt="$PWD/$TMP/dotdot-output-$dt_row"
    mkdir -p "$dt/work/a" "$dt/outside/sub"
    ln -s "$dt/outside/sub" "$dt/work/link"
    echo hi > "$dt/f"
    dt_before=$(cd "$dt" && find . | LC_ALL=C sort)
    dt_status=0 dt_bad=""
    (cd "$dt/work" && "$script_path" "$dt/f" $dt_opts -o "$dt_out" \
      </dev/null >"$dt.log" 2>&1) || dt_status=$?
    [ "$dt_status" -eq 0 ] || dt_bad+=" (status $dt_status)"
    dt_want=$dt_before
    for dt_file in $dt_files; do
      dt_want=$(printf '%s\n' "$dt_want" "./$dt_file" | LC_ALL=C sort)
    done
    [ "$(cd "$dt" && find . | LC_ALL=C sort)" = "$dt_want" ] || dt_bad+=" (not just the archive was written there)"
    dt_archive=${dt_files%% *}
    [ "$(7z e -so -ppw "$dt/$dt_archive" </dev/null 2>/dev/null)" = hi ] || dt_bad+=" (archive)"
    grep -qxF "✅ Archive created successfully: $dt_out" "$dt.log" || dt_bad+=" (message)"
    if [[ "$dt_opts" == *--hash* ]]; then
      { grep -q "  $dt_out\$" "$dt/$dt_archive.sha256" \
        && (cd "$dt/work" && sha_check "$dt/$dt_archive.sha256") >/dev/null 2>&1; } || dt_bad+=" (hash file)"
    fi
    if [ -n "$dt_bad" ]; then
      echo "❌ .. output path test failed ($dt_opts, -o $dt_out:$dt_bad)"
      FAILED=1
    fi
  done <<'EOF'
link/../o.7z|outside/o.7z|--7z
link/../o.7z|outside/o.7z|--7z --password=pw
link/../o.zip|outside/o.zip|--zip --password=pw
link/../o.7z|outside/o.7z.001 outside/o.7z.parts.txt|--7z --split-size=1K
link/../o.7z|outside/o.7z outside/o.7z.sha256 outside/o.7z.csv|--7z --password=pw --hash --manifest csv --verify
a//../o.7z|work/o.7z|--7z
link/./../sub/../o.7z|outside/o.7z|--7z
link/o.7z|outside/sub/o.7z|--7z
../o.7z|o.7z|--7z
link/../o.zip|outside/o.zip|--zip
EOF
  # One whose directory cannot be found stops the run with exit 2, and nothing is left; the
  # message says why (GNU realpath finds a path whose last name is missing)
  dt="$PWD/$TMP/dotdot-output-missing"
  mkdir -p "$dt/work/child"
  echo hi > "$dt/f"
  dt_before=$(cd "$dt" && find . | LC_ALL=C sort)
  for dt_dir in nosuch/.. child/../nosuch; do
    dt_status=0
    (cd "$dt/work" && "$script_path" "$dt/f" --7z -o "$dt_dir/o.7z" </dev/null >"$dt.log" 2>&1) || dt_status=$?
    if [ "$dt_status" -ne 2 ] || [ "$(cd "$dt" && find . | LC_ALL=C sort)" != "$dt_before" ] \
      || ! grep -qF "Cannot find the full path of '$dt_dir'" "$dt.log" || ! grep -qF "cd: $dt_dir: " "$dt.log"; then
      echo "❌ .. output path test failed (a directory that does not exist, $dt_dir: status $dt_status)"
      FAILED=1
    fi
  done
  # A link in the output path that leads elsewhere once 7z has made the archive (a shim moves
  # it): the run fails, and the file of that name in either directory is left as it was
  dt="$PWD/$TMP/dotdot-output-moved"
  mkdir -p "$dt/work/child" "$dt/other/sub" "$dt/bin"
  ln -s child "$dt/work/link"
  echo old > "$dt/work/o.7z"
  echo keep > "$dt/other/o.7z"
  echo hi > "$dt/f"
  printf '#!/bin/bash\n%q "$@"\ns=$?\n[ "${1-}" != a ] || ln -sfn %q %q\nexit $s\n' \
    "$(command -v 7z)" "$dt/other/sub" "$dt/work/link" > "$dt/bin/7z"
  chmod +x "$dt/bin/7z"
  dt_status=0
  (cd "$dt/work" && PATH="$dt/bin:$PATH" "$script_path" "$dt/f" --7z --force -o link/../o.7z \
    </dev/null >"$dt.log" 2>&1) || dt_status=$?
  if [ "$dt_status" -eq 0 ] || [ "$(cat "$dt/work/o.7z")" != old ] || [ "$(cat "$dt/other/o.7z")" != keep ] \
    || ! grep -q "'link/\.\.' no longer leads to the directory" "$dt.log"; then
    echo "❌ .. output path test failed (a link moved during the run: status $dt_status)"
    FAILED=1
  fi
fi
# A name holding * or ? goes into an archive made by 7z as a name, not as a pattern: files it
# would match beside it, one left out with --exclude and a symlink (which a directory's
# listing leaves out), are not archived (#108). The name ending in a space is one
# seven_zip_names gives on the command line rather than in the list. The command --debug
# prints has -spd as well (a split run's is written out apart from the one run). p7zip looks
# a directory up as a pattern even with -spd, and takes the first match on disk: the order
# varies, so there are several, also nested ones, each with two siblings (their files differ in
# size), and two such directories archived with the one they match. The decomposed accent is one p7zip on macOS does not find
# from a list in a directory with such names unless it is composed (hence the sed). One file is
# given twice, as 7z stores it once there. A name on
# the command line keeps its directory when that starts with @ or -, and csvhash reads the
# file back by it (it hashes none in an archive with a password). ./ changes neither which file is found (./top, with files that a? would
# match) nor where one in such a directory is stored; PERL_UNICODE does not change names. On
# macOS the accent is also given composed, which is the same file, also with a GNU stat first
# in PATH (a shim that takes -c %s but not -f %l). So are r/h and x1*/f, which
# 7z would refuse twice, and x3*/f has a double slash. p7zip cannot always archive a file given
# as ./q/h beside such a directory, and 7-Zip 26 not when a file there has its name: the run
# then says what to do. A file deleted before 7z
# reads it, which 7z leaves out there with exit 0, fails the run: a 7z shim deletes it. A file
# stored twice (by ./ as well) does not make up for it.
if command -v 7z >/dev/null 2>&1; then
  wc_dir="$TMP/wild"
  mkdir -p "$TMP/wild-bin" "$TMP/wild-stat"
  if [ "$(uname)" = Darwin ]; then
    printf '#!/bin/bash\n[ "$1" = -c ] || exit 1\nshift 2\nexec /usr/bin/stat -f %%z "$@"\n' > "$TMP/wild-stat/stat"
    chmod +x "$TMP/wild-stat/stat"
  fi
  wc_path="$PWD/$TMP/wild-stat:$PATH"
  printf '#!/bin/bash\n[ "$1" != a ] || rm -f "$GONE_DIR"/gone*\nexec %q "$@"\n' "$(command -v 7z)" > "$TMP/wild-bin/7z"
  chmod +x "$TMP/wild-bin/7z"
  wc_want='-e/t :4|@e/t :4|a?/f:6|d/*/f:6|d/a*.txt:7|d/b?.txt:7|d/c* :4|d/caf-accent:6|d/plain.txt:10|d/q?/f:6|d/qz/f:7|'
  for wc_i in 1 2 3 4 5 6 7 8; do
    wc_want+="n$wc_i*/u?/f:6|"
  done
  for wc_i in 1 2 3 4 5 6 7 8; do
    wc_want+="p/u$wc_i?/f:6|"
  done
  wc_want+='r/h:3|top:3|x1*/f:6|x2*/f:6|x3*/f:6|'
  while IFS='|' read -r wc_name wc_opts; do
    rm -rf "$wc_dir" && mkdir -p "$wc_dir/tmp" "$wc_dir/d/*" "$wc_dir/d/q?" "$wc_dir/d/qz"
    echo other > "$wc_dir/other"
    for wc_file in 'a*.txt' 'b?.txt' 'c* ' plain.txt a1.txt b1.txt 'c1 '; do
      echo "$wc_file" > "$wc_dir/d/$wc_file"
    done
    for wc_file in a2.txt b2.txt 'c2 '; do
      ln -s ../other "$wc_dir/d/$wc_file"
    done
    echo plain > "$wc_dir/d/"$'cafe\xcc\x81.txt'
    printf wanted | tee "$wc_dir/d/*/f" > "$wc_dir/d/q?/f"
    printf sibling > "$wc_dir/d/qz/f"
    wc_args=()
    for wc_i in 1 2 3 4 5 6 7 8; do
      mkdir -p "$wc_dir/n$wc_i*/u?" "$wc_dir/p/u$wc_i?"
      printf wanted | tee "$wc_dir/n$wc_i*/u?/f" > "$wc_dir/p/u$wc_i?/f"
      for wc_file in "n$wc_i!/uz" "n${wc_i}z/uz" "p/u$wc_i!" "p/u${wc_i}z"; do
        mkdir -p "$wc_dir/$wc_file"
        printf sibling > "$wc_dir/$wc_file/f"
      done
      wc_args+=("n$wc_i*" "p/u$wc_i?")
    done
    mkdir "$wc_dir/a?" "$wc_dir/x1*" "$wc_dir/x2*" "$wc_dir/x3*" "$wc_dir/r"
    printf wanted | tee "$wc_dir/a?/f" "$wc_dir/x1*/f" "$wc_dir/x2*/f" > "$wc_dir/x3*/f"
    for wc_file in ab 'a!' az top r/h; do
      printf top > "$wc_dir/$wc_file"
    done
    wc_args+=('a?' ./top './x1*/f' 'x1*/./f' '././x2*/f' 'x3*//f' r/h r/h)
    [ ! -e "$wc_dir/d/"$'caf\xc3\xa9.txt' ] || wc_args+=($'d/caf\xc3\xa9.txt')
    for wc_file in @e -e; do
      mkdir "$wc_dir/$wc_file"
      printf edge > "$wc_dir/$wc_file/t "
    done
    wc_status=0
    (cd "$wc_dir" && TMPDIR="$PWD/tmp" PATH="$wc_path" PERL_UNICODE=O "$script_path" d 'd/a*.txt' @e ./-e "${wc_args[@]}" $wc_opts --manifest csvhash --debug --exclude a1.txt \
      --exclude b1.txt --exclude 'c1 ' -o "$wc_name" </dev/null >run.log 2>&1) || wc_status=$?
    wc_first="$wc_dir/$wc_name"
    [ -e "$wc_first" ] || wc_first="$wc_first.001"
    wc_got=$(7z l -ba -slt -spd -ppw "$wc_first" </dev/null 2>/dev/null \
      | LC_ALL=C awk '/^Path = / { path = substr($0, 8) } /^Size = / { print path ":" $3 }' \
      | LC_ALL=C sed 's|^d/caf.*\.txt:|d/caf-accent:|' | LC_ALL=C sort | tr '\n' '|')
    wc_hash=$(LC_ALL=C grep -a '@e/t ' "$wc_dir/$wc_name.csv" 2>/dev/null | grep -cE ',"?[0-9a-f]{64}"?$' || true)
    wc_printed=$(grep -A1 '^🔧 Creating .*:$' "$wc_dir/run.log" | grep -c ' 7z a .*-spd ' || true)
    if [ "$wc_status" -ne 0 ] || [ "$wc_got" != "$wc_want" ] || [ "$wc_printed" -ne 1 ] \
      || { [[ "$wc_opts" != *password* ]] && [ "$wc_hash" -ne 1 ]; }; then
      echo "❌ 7z wildcard name test failed ($wc_opts: status $wc_status, stored '$wc_got', printed with -spd: $wc_printed, hashed: $wc_hash)"
      FAILED=1
    fi
    mkdir -p "$wc_dir/g" "$wc_dir/out"
    wc_status=0
    wc_out=$(cd "$wc_dir" && printf x | tee r/ab 'r/a!' 'r/a?' > r/az && "$script_path" ./r/h 'a?' $wc_opts \
      -o "out/$wc_name" </dev/null 2>&1) || wc_status=$?
    if [ "$wc_status" -ne 2 ] || [ -n "$(ls -A "$wc_dir/out")" ] \
      || [[ "$wc_out" != *"Give the path without ./ or ../"* ]]; then
      echo "❌ 7z ./ path test failed ($wc_opts: status $wc_status)"
      echo "$wc_out" | tail -5
      FAILED=1
    fi
    rm -rf "$wc_dir/out" && mkdir "$wc_dir/out"
    echo kept > "$wc_dir/g/kept.txt"
    echo gone > "$wc_dir/g/gone*.txt"
    wc_status=0
    wc_out=$(PATH="$PWD/$TMP/wild-bin:$PATH" GONE_DIR="$PWD/$wc_dir/g" $SCRIPT "$wc_dir/g" "./$wc_dir/g/kept.txt" $wc_opts \
      -o "$wc_dir/out/$wc_name" </dev/null 2>&1) || wc_status=$?
    if [ "$wc_status" -ne 2 ] || [ -n "$(ls -A "$wc_dir/out")" ] \
      || [[ "$wc_out" != *"7z left 1 of 3 files out"*"cannot be found"*"gone*.txt'"* ]]; then
      echo "❌ 7z deleted file test failed ($wc_opts: status $wc_status)"
      echo "$wc_out" | tail -5
      FAILED=1
    fi
  done <<'EOF'
w.7z|--7z
w.7z|--7z --password=pw
w.7z|--7z --split-size=1K
w.7z|--7z --split-size=1K --password=pw
w.zip|--zip --password=pw
EOF
  rm -rf "$wc_dir" "$TMP/wild-bin" "$TMP/wild-stat"
else
  echo "ℹ️  Skipped 7z wildcard name test (7z not installed)"
fi
fi

if section manifest; then
# A CSV Path starting with =, +, -, @, ', a tab or a carriage return gets a ' in front of it
# and is quoted, so a spreadsheet does not read it as a formula (#61), and dropping one ' gives
# the name back ('=y is not read as =y); one with such a character later (a=b, sub/-y) is
# written as it was. The run archives . from inside the directory, so that the names are
# given bare. A name starting with a tab or a carriage return is checked for zip only where
# 7z is installed (unzip shows those characters as ^I and ^M, and the names come from 7z).
# csvhash, so the hash column comes after the prefixed Path.
fx="$TMP/formula"
while IFS='|' read -r fx_tool fx_opts fx_out; do
  if ! command -v "$fx_tool" >/dev/null 2>&1; then
    echo "ℹ️  Skipped CSV formula test ($fx_out: $fx_tool not installed)"
    continue
  fi
  rm -rf "$fx" && mkdir -p "$fx/in/sub"
  for fx_name in '=1+1.txt' '+b' '-x' '@a' '=q"x' "'=y" 'a=b' sub/-y; do
    printf x > "$fx/in/$fx_name"
  done
  fx_want=('"'"'"'=1+1.txt",' '"'"'"'+b",' '"'"'"'-x",' '"'"'"'@a",' '"'"'"'=q""x",' "\"''=y\"," 'a=b,' 'sub/-y,')
  if [ "$fx_tool" != zip ] || command -v 7z >/dev/null 2>&1; then
    for fx_name in $'\t''t' $'\r''r'; do
      { printf x > "$fx/in/$fx_name"; } 2>/dev/null && fx_want+=("\"'$fx_name\",")
    done
  fi
  fx_status=0
  (cd "$fx/in" && "$script_path" . $fx_opts --manifest csvhash -o "../$fx_out" </dev/null >/dev/null 2>&1) || fx_status=$?
  fx_bad=""
  for fx_line in "${fx_want[@]}"; do
    awk -v s="$fx_line" 'index($0, s) == 1 { found = 1 } END { exit !found }' "$fx/$fx_out.csv" 2>/dev/null \
      || fx_bad+=" $(printf %q "$fx_line")"
  done
  if [ "$fx_status" -ne 0 ] || [ -n "$fx_bad" ]; then
    echo "❌ CSV formula test failed ($fx_out: status $fx_status, missing:$fx_bad)"
    FAILED=1
  fi
done <<'EOF'
tar||o.tar.gz
zip|--zip|o.zip
7z|--7z|o.7z
EOF
rm -rf "$fx"
# A name holding a tab, a carriage return or DEL, or a \, ^ or $, gets its row under the
# name as stored, with its own hash (#67), and so does a hard link to one. bsdtar lists such
# a name escaped (a tab as \t), and unzip shows a tab as ^I, as it shows a name holding "^I",
# and DEL as ?, as it shows del? (on Linux in a UTF-8 locale it shows DEL as the bytes C1 BF
# or as ??, and finds it only as C1 BF, #88: the -utf8 cases); libarchive reads a
# pattern's first ^ and last $ as anchors. A zip's exact names come from 7z. Without them (no
# 7z, or a 7z that fails), a name unzip shows with ^ and a letter, or shows as it shows
# another member, keeps that form and gets no hash, never another member's. Each row is
# "Path|SHA256".
cn="$TMP/ctl-names"
rm -rf "$cn" && mkdir -p "$cn/in" "$cn/fail-7z"
printf '#!/bin/sh\nexit 1\n' > "$cn/fail-7z/7z"
chmod +x "$cn/fail-7z/7z"
# (DEL and \001 from printf: bash 3.2 puts \001 before them in a $'...' inside an array)
cn_del=$(printf '\177')
cn_soh=$(printf '\001')
# (x<001>5: bsdtar lists it as x\0015, which printf %b would read as x<CR>)
cn_names=($'\t''t' $'in\tner' '^It' 'b\sl' $'cr\r' "del$cn_del" 'del?' 'end$' '^lead' "x${cn_soh}5")
cn_data=(tab inner lit bsl cr del qm end lead oct)
cn_made=true
for ((cn_i = 0; cn_i < ${#cn_names[@]}; cn_i++)); do
  { printf '%s' "${cn_data[$cn_i]}" > "$cn/in/${cn_names[$cn_i]}"; } 2>/dev/null || cn_made=false
done
# (The link's target is listed escaped too: x\0015)
ln "$cn/in/x${cn_soh}5" "$cn/in/hl"$'\t'"k" 2>/dev/null || cn_made=false
cn_names+=($'hl\tk')
cn_inner=33bf6fbd7cd8379785a21e233d8e09f824e7bab459168a96312c1c882c1d7e1f
cn_end="end\$|361e48d0308f20e32dba5fb56328baf18d72ef0ccb43b84f5c262d2a6a1fc6c8
^lead|e3456bc1f4d270f4a97933758645fdc21e39642b31ca343c1818f7972ac27906"
cn_exact="\"'"$'\t'"t\"|7508386a20565f5cbc526eee8b3c9f39edeecd576ee90cb3dbb5ce5ac3fe9566
in"$'\t'"ner|$cn_inner
hl"$'\t'"k|65e10716f363b5a652c29abf06e4ec50b64951850bf239ce56e5ae4b278b2fbf
^It|a3c7f8cabebcea5261cb9ffe51a847d6d74fe8c90c76d886d4748c8f74119383
b\\sl|9869bf660fcd599baf1b9781ccd17796a0509f17a1b3af41e37192f538cccfd3
\"cr"$'\r'"\"|2b6bdfb2a0c30eaf5b7e128575ecc13354d74315c22edafa1141ea3445cefc5d
del$cn_del|75e3090289e2955dfaecfe21eabbe80b7146ab62339454a3dcd1a0ca53111381
del?|1dc1a057de09d1ce65500de53bc00ce231d9656c934cf73844f62646957152df
x${cn_soh}5|65e10716f363b5a652c29abf06e4ec50b64951850bf239ce56e5ae4b278b2fbf
$cn_end"
cn_utf8=$(locale -a 2>/dev/null | grep -i -m1 -E '^(C|en_US)\.utf-?8$' || true)
while IFS='|' read -r cn_case cn_opts cn_need; do
  cn_missing=""
  for cn_tool in $cn_need; do
    command -v "$cn_tool" >/dev/null 2>&1 || cn_missing+=" $cn_tool"
  done
  if [ "$cn_made" = false ] || [ -n "$cn_missing" ]; then
    echo "ℹ️  Skipped control character name test ($cn_case:${cn_missing:- a name cannot be made here})"
    continue
  fi
  cn_locale=${LC_ALL:-}
  if [[ "$cn_case" == *-utf8 ]]; then
    if [ -z "$cn_utf8" ]; then
      echo "ℹ️  Skipped control character name test ($cn_case: no UTF-8 locale)"
      continue
    fi
    cn_locale=$cn_utf8
  fi
  cn_path=$PATH
  [[ "$cn_case" == zip-no-7z* ]] && cn_path=$(path_without 7z)
  [ "$cn_case" = zip-7z-fails ] && cn_path="$PWD/$cn/fail-7z:$PATH"
  cn_file="$PWD/$cn/$cn_case.tar"
  [ -n "$cn_opts" ] && cn_file="$PWD/$cn/$cn_case.zip"
  cn_status=0
  cn_out=$(cd "$cn/in" && LC_ALL="$cn_locale" PATH="$cn_path" "$script_path" "${cn_names[@]}" $cn_opts --manifest csvhash -o "$cn_file" </dev/null 2>&1) \
    || cn_status=$?
  cn_rows=$(LC_ALL=C awk -F, 'NR > 1 { print $1 "|" $NF }' "$cn_file.csv" 2>/dev/null | LC_ALL=C sort || true)
  cn_want=$cn_exact
  if [[ "$cn_case" == zip-no-7z* ]] || [ "$cn_case" = zip-7z-fails ]; then
    cn_note="N/A (name not exactly readable)"
    [[ "$cn_case" == zip-no-7z* ]] && cn_note="N/A (name not exactly readable without 7z)"
    cn_want=$cn_end
    for cn_shown in '^It' '^It' 'in^Iner' 'hl^Ik' 'cr^M' 'x^A5'; do
      cn_want+=$'\n'"$cn_shown|$cn_note"
    done
    # (del? has its hash where unzip shows the other del name apart from it: as it is or as
    # C1 BF, with its hash too, or as ??, which no member is found by)
    cn_del_shown=$(LC_ALL="$cn_locale" unzip -Z1 "$cn_file" 2>/dev/null | LC_ALL=C grep '^del' | LC_ALL=C grep -vxF 'del?' || true)
    cn_qm=$(printf '%s\n' "$cn_exact" | LC_ALL=C grep -F 'del?|')
    cn_del_hash=$(printf '%s\n' "$cn_exact" | LC_ALL=C sed -n "s/^del$cn_del|//p")
    case "$cn_del_shown" in
      "") cn_want+=$'\n'"del?|$cn_note"$'\n'"del?|$cn_note" ;;
      'del??') cn_want+=$'\n'"$cn_qm"$'\n'"del??|$cn_note" ;;
      *) cn_want+=$'\n'"$cn_qm"$'\n'"$cn_del_shown|$cn_del_hash" ;;
    esac
    # (b\sl is read by 7z alone)
    cn_rows=$(printf '%s\n' "$cn_rows" | LC_ALL=C grep -v '^b\\sl|' || true)
    # (all names but the last two and b\sl count, unless unzip shows DEL as it is)
    cn_count=8
    [ "$cn_del_shown" = "del$cn_del" ] && cn_count=7
    echo "$cn_out" | grep -q " $cn_count name(s) in the manifest may not be exact: unzip can show" \
      && echo "$cn_out" | grep -q "^   $(printf '%s\n' "$cn_want" | grep -cF "$cn_note") file(s) have no SHA256 for that reason" \
      || cn_status="$cn_status, wrong or no warning"
  fi
  cn_want=$(printf '%s\n' "$cn_want" | LC_ALL=C sort)
  if [ "$cn_status" != 0 ] || [ "$cn_rows" != "$cn_want" ]; then
    echo "❌ Control character name test failed ($cn_case: status $cn_status, rows $(printf %q "$cn_rows"))"
    echo "$cn_out" | tail -3
    FAILED=1
  fi
done <<'EOF'
tar||
zip|--zip|zip 7z
zip-utf8|--zip|zip 7z
zip-no-7z|--zip|zip
zip-no-7z-utf8|--zip|zip
zip-7z-fails|--zip|zip
EOF
# A link's target may hold a line break, or a second line that holds the next member's name: the
# manifest of a tar is the one a link with a plain target gets, with each entry's own size, date
# and attributes (#154). Each target has its own directory, as the files have the same names.
# (The sizes of a split set's parts, after the entries, differ with the target.)
lt="$TMP/link-target"
rm -rf "$lt" && mkdir -p "$lt/plain" "$lt/break" "$lt/name"
head -c 3000 /dev/urandom > "$lt/big"
for lt_case in plain break name; do
  case "$lt_case" in
    plain) lt_target=x ;;
    break) lt_target=$'x\ny' ;;
    name) lt_target=$'x\n1 2 3 4 5 b.txt' ;;
  esac
  (cd "$lt/$lt_case" && echo target > "$lt_target" && ln -s "$lt_target" link && echo hello > b.txt \
    && cp ../big big && chmod 640 b.txt big && ln b.txt hard \
    && touch -h -t 200102030405 link && touch -t 200203040506 b.txt big)
done
while IFS='|' read -r lt_run lt_format lt_file lt_files lt_opts lt_want; do
  for lt_case in plain break name; do
    lt_status=0
    # shellcheck disable=SC2086
    lt_out=$(cd "$lt/$lt_case" && "$script_path" $lt_files $lt_opts --manifest "$lt_format" -o "$lt_file" </dev/null 2>&1) \
      || lt_status=$?
    lt_rows=$(sed '/^Split archive parts/,$d' "$lt/$lt_case/$lt_file.${lt_format%hash}" 2>/dev/null || true)
    if [ "$lt_case" = plain ]; then
      lt_plain=$lt_rows
      # (what the others are compared with is itself right)
      if [ "$lt_format" = txt ]; then
        lt_got=$(printf '%s\n' "$lt_plain" | grep -x 'b\.txt' || true)
      else
        lt_got=$(printf '%s\n' "$lt_plain" | awk -F, '$1 ~ /^(link|b\.txt|hard)$/ { printf "%s%s %s %s %s", (n++ ? "," : ""), $1, $3, $5, ($5 == "file" ? $7 : substr($7, 1, 1)) }')
      fi
      [ "$lt_got" = "$lt_want" ] || lt_status="$lt_status, entries $lt_got"
    elif [ "$lt_rows" != "$lt_plain" ]; then
      lt_status="$lt_status, entries $(printf %q "$lt_rows"), not $(printf %q "$lt_plain")"
    fi
    if [ "$lt_status" != 0 ]; then
      echo "❌ Link target manifest test failed ($lt_run, $lt_case: status $lt_status)"
      echo "$lt_out" | tail -3
      FAILED=1
    fi
  done
done <<'EOF'
csv|csv|a.tar|link b.txt|-n|link 0 symlink l,b.txt 6 file -rw-r-----
hard link|csv|b.tar|link b.txt hard|-n|link 0 symlink l,b.txt 6 file -rw-r-----,hard 6 hardlink h
txt|txt|c.tar.gz|link b.txt hard||b.txt
split|csvhash|d.tar.gz|link b.txt hard big|--split-size=1K|link 0 symlink l,b.txt 6 file -rw-r-----,hard 6 hardlink h
EOF
# The names are right whatever tar escapes in its listings: with an LC_TIME that is not
# installed, which makes tar itself fall back to the C locale (the two listings must agree on
# how 日 is shown), in the C locale, and with TAR_OPTIONS set, which is ignored (#154, #134)
le="$TMP/listing-escapes"
rm -rf "$le" && mkdir -p "$le"
# (no é, as macOS splits it in two)
le_names=(new1 123 'a日本b' 'b\sl' '日\303')
le_want=$(cd "$le" && for le_name in "${le_names[@]}"; do
  printf '%s' "$le_name" > "$le_name"
  echo "$le_name|$(openssl dgst -sha256 < "$le_name" | sed 's/.*= //')"
done)
while IFS='|' read -r le_case le_env; do
  if [[ "$le_env" == *UTF8* ]]; then
    if [ -z "$cn_utf8" ]; then
      echo "ℹ️  Skipped listing escapes test ($le_case: no UTF-8 locale)"
      continue
    fi
    le_env=${le_env/UTF8/$cn_utf8}
  fi
  le_status=0
  # shellcheck disable=SC2086
  le_out=$(cd "$le" && env -u LC_ALL -u LC_CTYPE $le_env "$script_path" "${le_names[@]}" \
    -n --manifest csvhash -o "$le_case.tar" </dev/null 2>&1) || le_status=$?
  le_rows=$(LC_ALL=C awk -F, 'NR > 1 { print $1 "|" $NF }' "$le/$le_case.tar.csv" 2>/dev/null || true)
  if [ "$le_status" != 0 ] || [ "$le_rows" != "$le_want" ]; then
    echo "❌ Listing escapes test failed ($le_case: status $le_status, rows $(printf %q "$le_rows"))"
    echo "$le_out" | tail -3
    FAILED=1
  fi
done <<'EOF'
c-locale|LANG=C
lc-time|LANG=UTF8 LC_TIME=xx_YY.UTF-8
quote-chars|LANG=UTF8 TAR_OPTIONS=--quote-chars=n1ab
EOF
# Every format says how many names may not be exact, also for a zip with a password, and only
# csvhash speaks of hashes (#104). Here a 7z that lists other names leaves unzip's: t^Ib, q? and
# a#U00e9 count, plain and C#Label do not (q? and a#U00e9 are exact, but look like changed
# names; unzip finds them, so they have their hashes).
ne="$TMP/name-notice"
rm -rf "$ne" && mkdir -p "$ne/in" "$ne/bin"
ne_7z=$(command -v 7z || true)
ne_zip=$(command -v zip || true)
ne_unzip=$(command -v unzip || true)
ne_made=true
for ne_name in $'t\tb' 'q?' 'a#U00e9' 'C#Label' plain; do
  { printf x > "$ne/in/$ne_name"; } 2>/dev/null || ne_made=false
done
cat > "$ne/bin/7z" <<EOF
#!/bin/sh
case " \$* " in
  *" -slt "*) "$ne_7z" "\$@" | sed 's/^Path = [tqaC].*/Path = other/' ;;
  *) exec "$ne_7z" "\$@" ;;
esac
EOF
chmod +x "$ne/bin/7z"
# Print the counts in the notices of output $1
ne_counts() {
  echo "$1" | sed -n 's/.*  \([0-9]*\) name(s) in the manifest may not be exact: \(unzip\) can show .* no listing by 7z confirms them.*/\1 \2/p
    s/.*  \([0-9]*\) name(s) in the manifest may not be exact: \(7z\) can list .*/\1 \2/p
    s/^   \([0-9]*\) file(s) have no SHA256 for that reason.*/\1 unnamed/p
    s/.*  \([0-9]*\) file(s) have no SHA256 in the manifest: they could not be read.*/\1 unread/p' | tr '\n' ' '
}
while IFS='|' read -r ne_format ne_opts ne_want; do
  if [ "$ne_made" = false ] || [ -n "$(missing_for zip)" ]; then
    echo "ℹ️  Skipped inexact name notice test ($ne_format $ne_opts: no zip, unzip or 7z, or a name cannot be made here)"
    continue
  fi
  rm -f "$ne"/o.zip*
  ne_status=0
  ne_out=$(cd "$ne/in" && PATH="$PWD/../bin:$PATH" "$script_path" $'t\tb' 'q?' 'a#U00e9' 'C#Label' plain --zip $ne_opts \
    --manifest "$ne_format" -o ../o.zip </dev/null 2>&1) || ne_status=$?
  ne_got=$(ne_counts "$ne_out")
  if [ "$ne_status" -ne 0 ] || [ "$ne_got" != "$ne_want " ] || ! grep -qF 't^Ib' "$ne"/o.zip.*; then
    echo "❌ Inexact name notice test failed ($ne_format $ne_opts: status $ne_status, got '$ne_got')"
    echo "$ne_out" | tail -3
    FAILED=1
  fi
done <<'EOF'
text||3 unzip
tree||3 unzip
csv||3 unzip
csvhash||3 unzip 1 unnamed
text|--password=pw|3 unzip
csvhash|--password=pw|3 unzip
EOF
# csvhash gives the name as the reason only when no file is found by it: 7z (which reads a name
# with a \) finds nothing and exits 0, and unzip fails to read q? (status 3)
rm -rf "$ne/in" && mkdir -p "$ne/in"
for ne_name in 'b\q?' 'q?'; do
  { printf x > "$ne/in/$ne_name"; } 2>/dev/null || ne_made=false
done
cat > "$ne/bin/7z" <<EOF
#!/bin/sh
case " \$* " in
  *" -slt "*) exit 1 ;;
  " e "*) exit 0 ;;
  *) exec "$ne_7z" "\$@" ;;
esac
EOF
cat > "$ne/bin/unzip" <<EOF
#!/bin/sh
[ "\$1" = -p ] && exit 3
exec "$ne_unzip" "\$@"
EOF
chmod +x "$ne/bin/7z" "$ne/bin/unzip"
if [ "$ne_made" = false ] || [ -n "$(missing_for zip)" ]; then
  echo "ℹ️  Skipped missing hash reason test (no zip, unzip or 7z, or a name cannot be made here)"
else
  rm -f "$ne"/o.zip*
  ne_status=0
  ne_out=$(cd "$ne/in" && PATH="$PWD/../bin:$PATH" "$script_path" 'b\q?' 'q?' --zip --manifest csvhash -o ../o.zip </dev/null 2>&1) || ne_status=$?
  ne_got=$(ne_counts "$ne_out")
  if [ "$ne_status" -ne 0 ] || [ "$ne_got" != "1 unread 2 unzip 1 unnamed " ] \
    || ! grep -q '^b\\q?,.*,N/A (name not exactly readable)$' "$ne/o.zip.csv" || ! grep -q '^q?,.*,N/A (unreadable)$' "$ne/o.zip.csv"; then
    echo "❌ Missing hash reason test failed (status $ne_status, got '$ne_got')"
    echo "$ne_out" | tail -3
    FAILED=1
  fi
fi
rm -f "$ne/bin/7z" "$ne/bin/unzip"
# In an ASCII locale unzip can show é as ?? or as #U00e9 (a zip 7z made, on Fedora): a name that
# is not in the manifest as stored is counted, and is the reason its file has no hash. A 7z gets
# no such notice.
ne_cafe=$'caf\xc3\xa9'
rm -rf "$ne/in" && mkdir -p "$ne/in"
{ printf x > "$ne/in/$ne_cafe"; } 2>/dev/null || ne_made=false
for ne_opts in --zip "--zip --password=pw" --7z; do
  if [ "$ne_made" = false ] || [ -n "$(missing_for zip)" ]; then
    echo "ℹ️  Skipped inexact name in an ASCII locale test ($ne_opts: no zip, unzip or 7z, or a name cannot be made here)"
    continue
  fi
  rm -f "$ne"/o.*
  ne_status=0
  ne_out=$(cd "$ne/in" && LC_ALL=C "$script_path" "$ne_cafe" $ne_opts --manifest csvhash -o ../o </dev/null 2>&1) || ne_status=$?
  ne_want="" ne_hash=2d711642b726b04401627ca9fbac32f5c8530fb1903cc4db02258717921a4881
  if [ "$ne_opts" != --7z ] && ! LC_ALL=C grep -q "^$ne_cafe," "$ne"/o.*.csv 2>/dev/null; then
    ne_want="1 unzip 1 unnamed " ne_hash="N/A (name not exactly readable)"
  fi
  [[ "$ne_opts" == *password* ]] && ne_want=${ne_want% 1 unnamed } ne_want=${ne_want:+$ne_want } ne_hash="N/A (encrypted)"
  ne_got=$(ne_counts "$ne_out")
  if [ "$ne_status" -ne 0 ] || [ "$ne_got" != "$ne_want" ] || { [ "$ne_opts" != --7z ] && ! LC_ALL=C grep -qF ",$ne_hash" "$ne"/o.*.csv; }; then
    echo "❌ Inexact name in an ASCII locale test failed ($ne_opts: status $ne_status, got '$ne_got', not '$ne_want')"
    echo "$ne_out" | tail -3
    FAILED=1
  fi
done
# A split zip's names come from 7z, which may list one that is not ASCII otherwise than zip
# stored it (as p7zip does): the notice counts those, and no name listed as stored, also one
# with a tab, which zip may show as ^I. Where zip cannot list the set, every name that is not
# ASCII counts. The 7z here lists caf<é> as ne_lists says, and cup<é><tab> as stored, and
# finds both by their stored names only (p7zip may not). (big: zip_is_complete counts a set
# zip -sf fails on only with two parts)
rm -rf "$ne/in" && mkdir -p "$ne/in/sub"
ne_cup=$'cup\xc3\xa9\tz'
for ne_name in "$ne_cafe" "$ne_cup" $'t\tb' '^It' 'q?' 'b\sl' sub/plain; do
  { printf x > "$ne/in/$ne_name"; } 2>/dev/null || ne_made=false
done
head -c 100000 /dev/urandom > "$ne/in/big"
cat > "$ne/bin/7z" <<EOF
#!/bin/sh
for name; do :; done
case " \$* " in
  " e "*)
    case "\$name" in
      "\$ne_cafe"|"\$ne_cup") printf x ;;
      ca*|cu*) ;;
      *) exec "$ne_7z" "\$@" ;;
    esac
    ;;
  *" -slt "*) "$ne_7z" "\$@" | LC_ALL=C sed "s/^Path = caf.*/Path = \$ne_lists/; s/^Path = cup.*/Path = \$ne_cup/" ;;
  *) exec "$ne_7z" "\$@" ;;
esac
EOF
cat > "$ne/bin/zip" <<EOF
#!/bin/sh
[ -n "\$ne_no_sf" ] && [ "\$1" = -sf ] && exit 1
exec "$ne_zip" "\$@"
EOF
chmod +x "$ne/bin/7z" "$ne/bin/zip"
for ne_case in exact changed ascii alike no-sf; do
  if [ "$ne_made" = false ] || [ -z "$ne_7z" ] || [ -z "$ne_zip" ]; then
    echo "ℹ️  Skipped split zip name notice test ($ne_case: no zip or 7z, or a name cannot be made here)"
    continue
  fi
  ne_lists=$ne_cafe ne_no_sf="" ne_want="1 7z"
  case "$ne_case" in
    exact) ne_want="" ;;
    changed) ne_lists=$'caf\xc3\x83\xc2\xa9' ;;
    ascii) ne_lists='caf?' ;;
    alike) ne_lists=$ne_cup ne_want="2 7z" ;;
    no-sf) ne_no_sf=1 ne_want="2 7z" ;;
  esac
  rm -f "$ne"/o.z*
  ne_status=0
  ne_out=$(cd "$ne/in" && ne_lists="$ne_lists" ne_cafe="$ne_cafe" ne_cup="$ne_cup" ne_no_sf=$ne_no_sf PATH="$PWD/../bin:$PATH" "$script_path" . \
    --zip --split-size=64K --manifest csvhash -o ../o.zip </dev/null 2>&1) || ne_status=$?
  # (the member is not found by the changed name, and not looked up by one listed twice)
  ne_row=2d711642b726b04401627ca9fbac32f5c8530fb1903cc4db02258717921a4881 ne_rows=1
  case "$ne_case" in
    changed|ascii) ne_row="N/A (name not exactly readable)" ne_want+=" 1 unnamed" ;;
    alike) ne_row="N/A (name not exactly readable)" ne_rows=2 ne_want+=" 2 unnamed" ;;
  esac
  ne_got=$(ne_counts "$ne_out" | sed 's/ $//')
  if [ "$ne_status" -ne 0 ] || [ "$ne_got" != "$ne_want" ] \
    || [ "$(LC_ALL=C grep -F "$ne_lists," "$ne/o.zip.csv" | LC_ALL=C grep -cF ",$ne_row")" != "$ne_rows" ]; then
    echo "❌ Split zip name notice test failed ($ne_case: status $ne_status, got '$ne_got')"
    echo "$ne_out" | tail -3
    FAILED=1
  fi
done
rm -rf "$ne"
# In a UTF-8 locale, where Linux's unzip takes DEL for the bytes C1 BF: a DEL name alone gets
# its exact name and hash, also beside one unzip may show the same way (d??); a name holding
# C1 BF, as a GBK one can, keeps its hash where unzip shows it as it is; and beside a DEL name
# that differs only there, neither gets a hash, as unzip reads both files for either (#88).
cn_one=7692c3ad3540bb803c020b3aee66cd8887123234ea0c6e7143c0add73ff431ed
cn_two=3fc4ccfe745870e2c0d99f71f30ff0656c8dedd41cc1d7d3d376b0dbe685e2f3
for cn_case in alone beside gbk twins; do
  cn_second="" cn_want=""
  case "$cn_case" in
    alone) cn_first="d$cn_del" cn_want="d$cn_del|$cn_one" ;;
    beside) cn_first="d$cn_del" cn_second='d??' cn_want="d$cn_del|$cn_one"$'\n'"d??|$cn_two" ;;
    gbk) cn_first=$'\xca\xfd\xc1\xbf' ;;
    twins) cn_first="d$cn_del" cn_second=$'d\xc1\xbf' ;;
  esac
  rm -rf "$cn" && mkdir -p "$cn/in"
  if [ -z "$cn_utf8" ] || ! command -v zip >/dev/null 2>&1 || ! command -v 7z >/dev/null 2>&1 \
    || ! { printf one > "$cn/in/$cn_first"; } 2>/dev/null \
    || { [ -n "$cn_second" ] && ! { printf two > "$cn/in/$cn_second"; } 2>/dev/null; }; then
    echo "ℹ️  Skipped DEL and C1 BF name test ($cn_case: no zip, 7z or UTF-8 locale, or a name cannot be made here)"
    continue
  fi
  cn_status=0
  (cd "$cn/in" && LC_ALL=$cn_utf8 "$script_path" "$cn_first" ${cn_second:+"$cn_second"} --zip --manifest csvhash \
    -o ../o.zip </dev/null >/dev/null 2>&1) || cn_status=$?
  cn_rows=$(LC_ALL=C awk -F, 'NR > 1 { print $1 "|" $NF }' "$cn/o.zip.csv" 2>/dev/null | LC_ALL=C sort || true)
  cn_ok=true
  if [ -n "$cn_want" ]; then
    [ "$cn_rows" = "$(printf '%s\n' "$cn_want" | LC_ALL=C sort)" ] || cn_ok=false
  elif [ "$cn_case" = gbk ]; then
    [ "$(LC_ALL=$cn_utf8 unzip -Z1 "$cn/o.zip" 2>/dev/null)" != "$cn_first" ] \
      || [ "$cn_rows" = "$cn_first|$cn_one" ] || cn_ok=false
  else
    [ "$(printf '%s\n' "$cn_rows" | LC_ALL=C grep -c '|N/A (name not exactly readable)$')" -eq 2 ] || cn_ok=false
  fi
  if [ "$cn_status" -ne 0 ] || [ "$cn_ok" = false ]; then
    echo "❌ DEL and C1 BF name test failed ($cn_case: status $cn_status, rows $(printf %q "$cn_rows"))"
    FAILED=1
  fi
done
rm -rf "$cn"
fi

if section publish; then
# A run leaves alone a directory and a PID file named by run_dir and untied_file in the
# environment, and does not signal the process group that file names
ev="$TMP/env-untied"
if command -v perl >/dev/null 2>&1; then
  mkdir -p "$ev/keep"
  # The helper writes the PID file only once it leads its own process group, and records a
  # TERM it receives in $ev/hit
  perl -e '$SIG{TERM} = sub { open(my $m, ">", $ARGV[1]); exit 1 };
    setpgrp(0, 0) or die; open(my $f, ">", "$ARGV[0].tmp") or die; print $f "$$\n"; close $f;
    rename("$ARGV[0].tmp", $ARGV[0]) or die; sleep 600' "$ev/keep/pid" "$ev/hit" >/dev/null 2>&1 &
  ev_pid=$!
  for ev_i in $(seq 1 50); do
    [ -s "$ev/keep/pid" ] && break
    sleep 0.1
  done
  if [ "$(cat "$ev/keep/pid" 2>/dev/null)" != "$ev_pid" ]; then
    echo "❌ Inherited run_dir test failed (its helper process did not start)"
    FAILED=1
  else
    ev_status=0
    run_dir="$PWD/$ev/keep" untied_file="$PWD/$ev/keep/pid" \
      $SCRIPT "$TMP/sample.txt" -o "$ev/o.tar.gz" </dev/null >/dev/null 2>&1 || ev_status=$?
    # Give a TERM sent at fancy-tar's exit time to reach the helper
    for ev_i in $(seq 1 10); do
      [ -e "$ev/hit" ] && break
      sleep 0.1
    done
    printf '%s\n' "$ev_pid" > "$ev/want"
    if [ "$ev_status" -ne 0 ] || ! cmp -s "$ev/want" "$ev/keep/pid" \
      || [ -e "$ev/hit" ] || ! kill -0 "$ev_pid" 2>/dev/null; then
      echo "❌ Inherited run_dir test failed (status $ev_status)"
      FAILED=1
    fi
  fi
  kill "$ev_pid" 2>/dev/null || true
  wait "$ev_pid" 2>/dev/null || true
  rm -rf "$ev"
else
  echo "ℹ️  Skipped inherited run_dir test (needs perl)"
fi
fi

if section temp-files; then
# A run leaves nothing in the temporary directory, whether it succeeds, fails or is
# interrupted (#78), except the logs --debug keeps. A shim sends each mktemp call that names
# no place to $tf/left (macOS's ignores TMPDIR). Other shims stall or fail one tool, in the
# call that does the work, not in one that asks for its version.
# (the physical path, as fancy-tar gives its own directories)
tf="$(pwd -P)/$TMP/temp-files"
mkdir -p "$tf/in" "$tf/shim" "$tf/left" "$tf/o"
head -c 300000 /dev/urandom > "$tf/in/random.bin"
tf_mktemp=$(type -P mktemp)
cat > "$tf/shim/mktemp" <<EOF
#!/bin/bash
[ "\$FAIL" = mktemp ] && exit 1
case "\$*" in
  ""|-d)
    left=$(printf '%q' "$tf/left")
    made=\$($(printf '%q' "$tf_mktemp") "\$@" -- "\${LEFT:-\$left}/tmp.XXXXXX") || exit 1
    [[ "\$STALL" = mktemp* ]] && { echo x > $(printf '%q' "$tf/mark"); $(printf '%q' "$tf/wait-go"); }
    # A log that cannot be opened: there is a directory at its name
    # or one on a full disk
    case "\$FAIL" in
      log-*) mkdir "\$made/\${FAIL#log-}" ;;
      full-*) ln -s /dev/full "\$made/\${FAIL#full-}" ;;
    esac
    echo "\$made"
    exit 0
    ;;
  *.fancy-tar.XXXXXX)
    # The staging directory, beside the output
    [ "\$FAIL" = staging ] && exit 1
    made=\$($(printf '%q' "$tf_mktemp") "\$@") || exit 1
    [[ "\$STALL" = staging* ]] && { echo x > $(printf '%q' "$tf/mark"); $(printf '%q' "$tf/wait-go"); }
    echo "\$made"
    exit 0
    ;;
esac
exec $(printf '%q' "$tf_mktemp") "\$@"
EOF
# Wait until the test makes $tf/go, for at most 20 seconds
cat > "$tf/wait-go" <<EOF
#!/bin/bash
for ((i = 0; i < 200; i++)); do [ -e $(printf '%q' "$tf/go") ] && exit; sleep 0.1; done
EOF
chmod +x "$tf/wait-go"
for tf_tool in find tar zip split; do
  type -P "$tf_tool" >/dev/null || continue
  cat > "$tf/shim/$tf_tool" <<EOF
#!/bin/bash
case "$tf_tool \$*" in
  tar*--null*|find*|zip*-@*|split*)
    [ "\$FAIL" = $tf_tool ] && exit 2
    [ "\$STALL" = late-$tf_tool ] && { echo x > $(printf '%q' "$tf/mark"); $(printf '%q' "$tf/wait-go"); printf '/a\0/b\0'; echo x > $(printf '%q' "$tf/late-done"); exit 0; }
    # The run's own list of files comes last in the listing
    [ "\$LIST_LAST" = $tf_tool ] && { for v in -v -e; do $(printf '%q' "$(type -P "$tf_tool")") "\$@" | tr '\0' '\n' | grep \$v '/all_files\.txt\$' | tr '\n' '\0'; done; exit 1; }
    [ "\$STALL" = $tf_tool ] && { echo x > $(printf '%q' "$tf/mark"); exec sleep 20; }
    ;;
esac
exec $(printf '%q' "$(type -P "$tf_tool")") "\$@"
EOF
done
# A second Ctrl-C, as the run removes its directories
cat > "$tf/shim/rm" <<EOF
#!/bin/bash
[[ "\$STALL" = *-twice ]] && { kill -INT 0; sleep 0.2; }
exec $(printf '%q' "$(type -P rm)") "\$@"
EOF
chmod +x "$tf/shim"/*
# Check that run $1 ended with status $2, as $3, and left nothing in the temporary directory
tf_check() {
  local left
  left=$(ls -A "$tf/left" | tr '\n' ' ')
  if [ "$2" != "$3" ] || [ -n "$left" ]; then
    echo "❌ Temporary files test failed ($1: status $2, expected $3; left: $left)"
    FAILED=1
  fi
  rm -rf "$tf/left" "$tf/o"
  mkdir -p "$tf/left" "$tf/o"
}
# name|tool needed|tool made to fail|expected status|options
while IFS='|' read -r tf_name tf_tool tf_fail tf_want tf_opts; do
  if ! command -v "$tf_tool" >/dev/null 2>&1; then
    echo "ℹ️  Skipped $tf_name temporary files test (needs $tf_tool)"
    continue
  fi
  tf_status=0
  FAIL="$tf_fail" TMPDIR="$tf/left" PATH="$tf/shim:$PATH" $SCRIPT "$tf/in" $tf_opts \
    </dev/null >/dev/null 2>&1 || tf_status=$?
  tf_check "$tf_name" "$tf_status" "$tf_want"
done <<EOF
tar|tar||0|-o $TMP/temp-files/o/a.tar.gz
zip|zip||0|--zip -o $TMP/temp-files/o/a.zip
7z|7z||0|--7z -o $TMP/temp-files/o/a.7z
split|split||0|--split-size=100K -o $TMP/temp-files/o/a.tar.gz
stream|tar||0|-o /dev/null
no match|tar||2|--include nothing -o $TMP/temp-files/o/a.tar.gz
failed tar|tar|tar|2|-o $TMP/temp-files/o/a.tar.gz
failed zip|zip|zip|2|--zip -o $TMP/temp-files/o/a.zip
failed split|split|split|2|--split-size=100K -o $TMP/temp-files/o/a.tar.gz
EOF
# The run leaves alone a file descriptor 8 its caller opened (it uses that number itself)
tf_names=$(PATH="$tf/shim:$PATH" $SCRIPT "$tf/in" -o /dev/fd/8 8>&1 </dev/null >/dev/null 2>&1 | tar -tzf - 2>/dev/null \
  | sed 's|.*/||' | tr '\n' ' ' || true)
if [ "$tf_names" != "random.bin " ]; then
  echo "❌ Temporary files test failed (-o /dev/fd/8: archived $tf_names)"
  FAILED=1
fi
tf_check "-o /dev/fd/8" 0 0
# When mktemp fails, the run says so before it lists any file
tf_status=0
tf_out=$(FAIL=mktemp PATH="$tf/shim:$PATH" $SCRIPT "$tf/in" -o "$tf/o/a.tar.gz" </dev/null 2>&1) || tf_status=$?
if [ "$tf_out" != "Error: Could not create a temporary directory." ]; then
  echo "❌ Temporary files test failed (failed mktemp: $tf_out)"
  FAILED=1
fi
tf_check "failed mktemp" "$tf_status" 2
# A background shell of the run that ends with the run's own exit trap leaves the directories
# alone (#115). In bash 5.1 one does, rarely, when a signal comes as it starts. Here two do: the
# progress display, in the ps it calls (it has the trap set with the staging directory), and a
# shell of the job that runs tar (it has cleanup_on_exit), which first waits for the display's.
if [ -z "$(unset BASHPID; /bin/bash -c 'echo "$BASHPID"')" ]; then
  echo "ℹ️  Skipped exit trap in a background shell test (bash 3.2 cannot tell its shells apart)"
else
  mkdir "$tf/trap"
  tf_status=0
  tf_out=$(
    # (the file that says so is written once the trap has done its work)
    end_with_trap() {
      local inherited
      inherited=$(trap -p EXIT)
      ( eval "$inherited"; exit 143 )
      printf '%s\n' "$inherited" > "$TF_TRAP/$1"
    }
    ps() {
      if [ "$1" = -p ]; then
        end_with_trap ps
        return 1
      fi
      command ps "$@"
    }
    tar() {
      if [[ " $* " == *" --null "* ]]; then
        for ((i = 0; i < 600; i++)); do [ ! -e "$TF_TRAP/ps" ] || break; sleep 0.1; done
        end_with_trap tar
      fi
      command tar "$@"
    }
    export -f end_with_trap ps tar
    TF_TRAP="$tf/trap" TMPDIR="$tf/left" PATH="$tf/shim:$PATH" $SCRIPT "$tf/in" --hash -o "$tf/o/a.tar.gz" </dev/null 2>&1
  ) || tf_status=$?
  if ! grep -q keep_stage "$tf/trap/ps" 2>/dev/null || ! grep -q cleanup_on_exit "$tf/trap/tar" 2>/dev/null; then
    echo "❌ Temporary files test failed (exit trap in a background shell: not run in both shells)"
    FAILED=1
  elif [ ! -s "$tf/o/a.tar.gz" ] || [ ! -s "$tf/o/a.tar.gz.sha256" ]; then
    echo "❌ Temporary files test failed (exit trap in a background shell: $(printf '%s\n' "$tf_out" | tail -n 2))"
    FAILED=1
  fi
  tf_check "exit trap in a background shell" "$tf_status" 0
fi
# Nor is anything written without a staging directory
tf_status=0
tf_out=$(FAIL=staging PATH="$tf/shim:$PATH" $SCRIPT "$tf/in" -o "$tf/o/a.tar.gz" </dev/null 2>&1) || tf_status=$?
if [ -n "$(ls -A "$tf/o")" ] || ! printf '%s\n' "$tf_out" | grep -q 'Error: Cannot create a working directory in'; then
  echo "❌ Temporary files test failed (failed mktemp for the staging directory: $(printf '%s\n' "$tf_out" | tail -n 1))"
  FAILED=1
fi
tf_check "failed mktemp for the staging directory" "$tf_status" 2
# A log that cannot be opened stops the run, and what --force would replace stays
for tf_case in progress.log:tar.gz split.out:tar.gz zip.log:zip 7z.log:7z; do
  tf_ext=${tf_case#*:}
  case "$tf_ext" in
    zip|7z) tf_opts="--$tf_ext" ;;
    *) tf_opts="" ;;
  esac
  [ "${tf_case%:*}" = split.out ] && tf_opts=--split-size=100K
  if [ "$tf_ext" != tar.gz ] && ! command -v "$tf_ext" >/dev/null 2>&1; then
    echo "ℹ️  Skipped unwritable ${tf_case%:*} test (needs $tf_ext)"
    continue
  fi
  echo old > "$tf/o/a.$tf_ext"
  tf_status=0
  tf_out=$(FAIL="log-${tf_case%:*}" PATH="$tf/shim:$PATH" $SCRIPT "$tf/in" $tf_opts --force -o "$tf/o/a.$tf_ext" \
    </dev/null 2>&1) || tf_status=$?
  if [ "$(cat "$tf/o/a.$tf_ext" 2>/dev/null)" != old ] || ! printf '%s\n' "$tf_out" | grep -q 'Error: Could not write to'; then
    echo "❌ Temporary files test failed (unwritable ${tf_case%:*}: $(printf '%s\n' "$tf_out" | tail -n 1))"
    FAILED=1
  fi
  tf_check "unwritable ${tf_case%:*}" "$tf_status" 2
done
# Interrupted while a tool works: Ctrl-C and Ctrl-\ reach the whole process group, SIGTERM and
# SIGHUP only fancy-tar. It does not wait for the tool, which is stalled for 20 seconds. In the mktemp
# and staging cases (#107: the temporary and the staging directory), mktemp has made the
# directory but not printed its name yet, and the run ends once the test lets it go on
# (-twice: with a second Ctrl-C during the cleanup). find is stalled while the files are
# listed.
if command -v perl >/dev/null 2>&1; then
  for tf_case in mktemp:INT mktemp:TERM mktemp-twice:INT staging:INT staging:TERM staging:HUP staging-twice:INT staging:QUIT find:INT find:TERM find:QUIT tar:INT tar:TERM zip:INT zip:TERM split:INT split:TERM; do
    tf_tool=${tf_case%:*}
    if [[ "$tf_tool" != staging* ]] && ! command -v "${tf_tool%-twice}" >/dev/null 2>&1; then
      echo "ℹ️  Skipped interrupted $tf_tool temporary files test (needs $tf_tool)"
      continue
    fi
    case "$tf_tool" in
      zip) tf_opts="--zip -o $TMP/temp-files/o/a.zip" ;;
      split) tf_opts="--split-size=100K -o $TMP/temp-files/o/a.tar.gz" ;;
      *) tf_opts="-o $TMP/temp-files/o/a.tar.gz" ;;
    esac
    rm -f "$tf/mark" "$tf/go"
    STALL="$tf_tool" TMPDIR="$tf/left" PATH="$tf/shim:$PATH" \
      perl -e '$SIG{INT} = $SIG{HUP} = $SIG{QUIT} = "DEFAULT"; setpgrp(0, 0); exec @ARGV' $SCRIPT "$tf/in" $tf_opts \
      </dev/null >/dev/null 2>&1 &
    tf_pid=$!
    wait_for "$tf/mark" 10
    # (also check that the run does put its files there)
    if [ ! -s "$tf/mark" ] || [ -z "$(ls -A "$tf/left")" ]; then
      echo "❌ Temporary files test failed (interrupted $tf_tool: it did not start, or used another directory)"
      FAILED=1
    fi
    tf_start=$SECONDS
    case "${tf_case#*:}" in
      INT) tf_want=130; kill -INT -"$tf_pid" 2>/dev/null || true ;;
      HUP) tf_want=129; kill -HUP "$tf_pid" 2>/dev/null || true ;;
      QUIT) tf_want=131; kill -QUIT -"$tf_pid" 2>/dev/null || true ;;
      *) tf_want=143; kill -TERM "$tf_pid" 2>/dev/null || true ;;
    esac
    # (only a stalled mktemp looks at it)
    : > "$tf/go"
    tf_status=0
    wait "$tf_pid" 2>/dev/null || tf_status=$?
    if [ $((SECONDS - tf_start)) -ge 10 ]; then
      echo "❌ Temporary files test failed (interrupted $tf_case: took $((SECONDS - tf_start))s to stop)"
      FAILED=1
    fi
    # The stalled tool, which a signal to fancy-tar alone leaves running
    kill -KILL -"$tf_pid" 2>/dev/null || true
    if [ -n "$(ls -A "$tf/o")" ]; then
      echo "❌ Temporary files test failed (interrupted $tf_case: left $(ls -A "$tf/o" | tr '\n' ' ')beside the output)"
      FAILED=1
    fi
    tf_check "interrupted $tf_case" "$tf_status" "$tf_want"
  done
else
  echo "ℹ️  Skipped interrupted temporary files tests (needs perl)"
fi
# A run ended by SIGTERM while it lists files or splits does not hold its stdout open until
# the tools it started end: a reader of it gets the end of the output at once
command -v perl >/dev/null 2>&1 && for tf_tool in find split; do
  rm -f "$tf/mark"
  rm -f "$tf/pipe"
  mkfifo "$tf/pipe"
  cat "$tf/pipe" > /dev/null &
  tf_reader=$!
  STALL="$tf_tool" TMPDIR="$tf/left" PATH="$tf/shim:$PATH" \
    perl -e 'setpgrp(0, 0); exec @ARGV' $SCRIPT "$tf/in" --split-size=100K -o "$tf/o/a.tar.gz" \
    </dev/null >"$tf/pipe" 2>/dev/null &
  tf_pid=$!
  wait_for "$tf/mark" 10
  kill -TERM "$tf_pid" 2>/dev/null || true
  tf_status=0
  wait "$tf_pid" 2>/dev/null || tf_status=$?
  for tf_i in $(seq 1 50); do
    kill -0 "$tf_reader" 2>/dev/null || break
    sleep 0.1
  done
  if [ ! -s "$tf/mark" ] || kill -0 "$tf_reader" 2>/dev/null; then
    echo "❌ Temporary files test failed ($tf_tool ended by SIGTERM: its stdout stays open)"
    FAILED=1
  fi
  kill -KILL -"$tf_pid" 2>/dev/null || true
  wait "$tf_reader" 2>/dev/null || true
  tf_check "$tf_tool with a reader" "$tf_status" 143
done
# A run that is interrupted stops the commands it runs in the background and waits for them
# before it removes its directories (#84, and #112 for runs that do not split): no command is
# still running once it has exited, its directories are there for as long as a command is, and
# none stays. What --force would replace stays. In turn, for a split run:
# - parts: split goes on making parts and ignores SIGTERM. parts-int: the same with Ctrl-C;
#   parts-twice: with a SIGHUP while it stops the job; parts-shell: the shell of the
#   background job is killed, not fancy-tar; parts-both: then fancy-tar gets SIGTERM too,
#   while it stops what that shell had started.
# - names: the 7z that is asked for its version while the list of names is written stalls.
# - add: the 7z that archives, in a session of its own, takes a moment to stop.
# And for a run that does not split, where the stalled tool takes a moment to stop:
# - run-TOOL: the tool that archives, compresses or encrypts (run-7z-key and run-zip-key: 7z
#   with a password, in a session of its own; run-gpg-key: gpg with a recipient;
#   run-gpg-ask, and add-gpg-ask for a split run: the gpg that checks whether it would ask).
# - stream: tar, with the archive going to /dev/null.
# - check, list, test: the 7z that checks that an archive has the password, lists it for the
#   manifest, and tests it for --verify. check-zip: the 7z that lists a zip with a password.
# - The same without a password (#119): list-TOOL lists the archive for the manifest, read-tar
#   reads a file back from it for csvhash (read-split: from the parts), test-TOOL tests it for --verify, hash is the
#   checksum for --hash, and count the zip that counts the files in a zip.
mkdir "$tf/stop"
echo secret > "$tf/key"
tf_sha=sha256sum
type -P sha256sum >/dev/null || tf_sha=shasum
for tf_tool in split 7z tar pv gzip zip unzip openssl gpg "$tf_sha"; do
  type -P "$tf_tool" >/dev/null || continue
  cat > "$tf/stop/$tf_tool" <<EOF
#!/bin/bash
dirs=($(printf '%q' "$tf/left")/tmp.* $(printf '%q' "$tf/o")/.fancy-tar.*)
check_dirs() {
  local d
  for d in "\${dirs[@]}"; do [ -d "\$d" ] || echo "\$d" > $(printf '%q' "$tf/early"); done
}
# (7z is asked for its version before the directories are made, too)
[ -d "\${dirs[\${#dirs[@]}-1]}" ] || [ "\$STALL" = stream ] || exec $(printf '%q' "$(type -P "$tf_tool")") "\$@"
stop_slowly() {
  sleep 0.3
  check_dirs
  echo x > $(printf '%q' "$tf/stopped")
  exit 1
}
[ "\$STALL" != stream ] || dirs=("\${dirs[0]}")
case "$tf_tool:\$STALL:\$*" in
  split:parts*|7z:names:) trap '' TERM HUP ;;
  7z:add:a\ *|7z:run-7z*:a\ *|7z:run-zip-key:a\ *|7z:check:l\ *|7z:test:t\ *) trap stop_slowly TERM ;;
  tar:run-tar:*--null*|tar:stream:*--null*|pv:run-pv:*|gzip:run-gzip:*|zip:run-zip:*-@*|openssl:run-openssl:enc\ *|gpg:run-gpg:*--symmetric*) trap stop_slowly TERM ;;
  7z:list-7z:l\ *|7z:test-7z:t\ *|7z:check-zip:l\ *|unzip:list-zip:-Z1\ *|unzip:test-zip:-t\ *) trap stop_slowly TERM ;;
  tar:list-tar:-t\ *|tar:read-tar:-xO*|tar:read-split:-xO*|gzip:test-gzip:-t\ *|zip:count:-sf\ *|$tf_sha:hash:*) trap stop_slowly TERM ;;
  # (the listing for the manifest goes to a pipe)
  7z:list:l\ *) [ -p /dev/fd/1 ] || exec $(printf '%q' "$(type -P "$tf_tool")") "\$@"; trap stop_slowly TERM ;;
  gpg:run-gpg-key:*\ /dev/null\ *) exit 0 ;;
  gpg:run-gpg-ask:*\ /dev/null\ *|gpg:add-gpg-ask:*\ /dev/null\ *) trap stop_slowly TERM ;;
  gpg:run-gpg-key:*--recipient*) trap stop_slowly TERM ;;
  7z:stdin:a\ *|tar:stdin:*--null*) { cat || echo "(cannot be read)"; } > $(printf '%q' "$tf/stdin"); exec $(printf '%q' "$(type -P "$tf_tool")") "\$@" </dev/null ;;
  *) exec $(printf '%q' "$(type -P "$tf_tool")") "\$@" ;;
esac
echo "\$TMPDIR" > $(printf '%q' "$tf/tmpdir")
echo \$\$ > $(printf '%q' "$tf/mark")
for ((i = 0; i < 8000; i++)); do
  [ "$tf_tool" = split ] && : > "\${@: -1}late\$i"
  check_dirs
  sleep 0.005
done 2>/dev/null
EOF
  chmod +x "$tf/stop/$tf_tool"
done
# The state of process $1, as ps gives it (T: stopped, Z: dead but not reaped)
tf_state() {
  ps -o stat= -p "$1" 2>/dev/null | tr -d ' ' || true
}
# Set tf_tool to the tool that case $1 stalls, tf_out to the name of the output and tf_opts to
# the options. Fails, with tf_needs set, if a tool is not installed.
tf_job_case() {
  local key="--key-file $TMP/temp-files/key" tool
  tf_tool=7z
  tf_out=a.7z
  tf_opts="--7z $key"
  case "$1" in
    parts*) tf_tool=split; tf_out=a.tar.gz; tf_opts=--split-size=100K ;;
    names|add) tf_opts+=" --split-size=100K" ;;
    run-tar|run-pv|run-gzip) tf_tool=${1#run-}; tf_out=a.tar.gz; tf_opts=--use=gzip ;;
    stream) tf_tool=tar; tf_out=a.tar.gz ;;
    run-zip) tf_tool=zip; tf_out=a.zip; tf_opts=--zip ;;
    run-zip-key) tf_out=a.zip; tf_opts="--zip $key" ;;
    run-7z) tf_opts=--7z ;;
    run-openssl) tf_tool=openssl; tf_out=a.tar.gz; tf_opts="--use=gzip --encrypt=openssl $key" ;;
    run-gpg) tf_tool=gpg; tf_out=a.tar.gz.gpg; tf_opts="--use=gzip --encrypt=gpg $key" ;;
    add-gpg-ask) tf_tool=gpg; tf_out=a.tar.gz; tf_opts="--split-size=100K --encrypt=gpg --recipient nobody" ;;
    run-gpg-key|run-gpg-ask) tf_tool=gpg; tf_out=a.tar.gz.gpg; tf_opts="--use=gzip --encrypt=gpg --recipient nobody" ;;
    list) tf_opts+=" --manifest csv" ;;
    test) tf_opts+=" --verify" ;;
    list-7z) tf_opts="--7z --manifest csv" ;;
    test-7z) tf_opts="--7z --verify" ;;
    check-zip) tf_out=a.zip; tf_opts="--zip $key" ;;
    list-zip) tf_tool=unzip; tf_out=a.zip; tf_opts="--zip --manifest csv" ;;
    test-zip) tf_tool=unzip; tf_out=a.zip; tf_opts="--zip --verify" ;;
    count) tf_tool=zip; tf_out=a.zip; tf_opts=--zip ;;
    list-tar) tf_tool=tar; tf_out=a.tar.gz; tf_opts="--manifest csv" ;;
    read-tar) tf_tool=tar; tf_out=a.tar.gz; tf_opts="--manifest csvhash" ;;
    read-split) tf_tool=tar; tf_out=a.tar.gz; tf_opts="--split-size=100K --manifest csvhash" ;;
    test-gzip) tf_tool=gzip; tf_out=a.tar.gz; tf_opts="--use=gzip --verify" ;;
    hash) tf_tool=$tf_sha; tf_out=a.tar.gz; tf_opts=--hash ;;
  esac
  tf_opts+=" -o $TMP/temp-files/o/${tf_out%.gpg}"
  [ "$1" != stream ] || tf_opts="-o /dev/null"
  tf_needs=""
  for tool in "$tf_tool" perl ps; do
    command -v "$tool" >/dev/null 2>&1 || tf_needs+=" $tool"
  done
  case "$1" in list-zip|test-zip) command -v zip >/dev/null 2>&1 || tf_needs+=" zip" ;; esac
  # (without pv, tar compresses itself)
  [ "$1" != run-gzip ] || command -v pv >/dev/null 2>&1 || tf_needs+=" pv"
  [ -z "$tf_needs" ]
}
# Start a run in a process group of its own, as tf_pid, with the tool for case $1 stalled (see
# tf_job_case), and set tf_stalled to the tool's PID. Fails if the tool does not start.
tf_stall() {
  rm -f "$tf/mark" "$tf/early" "$tf/stopped"
  echo old > "$tf/o/$tf_out"
  STALL="$1" TMPDIR="$tf/left" PATH="$tf/stop:$tf/shim:$PATH" \
    perl -e '$SIG{INT} = $SIG{QUIT} = "DEFAULT"; setpgrp(0, 0); exec @ARGV' $SCRIPT "$tf/in" --force $tf_opts \
    </dev/null >/dev/null 2>&1 &
  tf_pid=$!
  wait_for "$tf/mark" 60
  tf_stalled=$(cat "$tf/mark" 2>/dev/null || true)
  [ -n "$tf_stalled" ]
}
# case[:signal] (SIGTERM if none is given; INT and QUIT go to the whole process group, as Ctrl-C
# and Ctrl-\ do; CONT: SIGTERM and then SIGCONT at once, as timeout does)
for tf_case in parts parts-int parts-twice parts-shell parts-both names add \
  run-tar run-tar:INT run-tar:HUP run-tar:QUIT run-pv run-gzip run-zip run-zip:INT run-zip:HUP run-zip-key run-7z run-7z:INT \
  run-7z-key run-7z-key:INT run-openssl run-openssl:INT run-gpg run-gpg-key run-gpg-ask add-gpg-ask check list list:INT test \
  list-7z list-7z:INT test-7z check-zip list-zip test-zip count list-tar read-tar read-tar:INT read-tar:QUIT read-split test-gzip hash hash:INT \
  stream stream:HUP run-tar:CONT parts:CONT run-zip:CONT; do
  tf_signal=${tf_case#*:}
  [ "$tf_signal" != "$tf_case" ] || tf_signal=TERM
  tf_case=${tf_case%:*}
  if ! tf_job_case "$tf_case"; then
    echo "ℹ️  Skipped stopped job test ($tf_case: not installed:$tf_needs)"
    continue
  fi
  tf_bad=""
  tf_want=143
  tf_stall "$tf_case" || tf_bad+=" $tf_tool did not start;"
  tf_start=$SECONDS
  case "$tf_case" in
    parts-int) tf_want=130; kill -INT -"$tf_pid" 2>/dev/null || true ;;
    parts-shell|parts-both)
      # It leads the process group of the job (without one, do not kill another group's leader)
      tf_want=2
      tf_shell=$(ps -o pgid= -p "${tf_stalled:-0}" 2>/dev/null | tr -d ' ' || true)
      if [ -n "$tf_shell" ] && [ "$tf_shell" != "$tf_pid" ]; then
        kill -KILL "$tf_shell" 2>/dev/null || true
      else
        tf_bad+=" the job has no process group;"
        kill -TERM "$tf_pid" 2>/dev/null || true
      fi
      ;;
    *)
      case "$tf_signal" in
        INT) tf_want=130; kill -INT -"$tf_pid" 2>/dev/null || true ;;
        QUIT) tf_want=131; kill -QUIT -"$tf_pid" 2>/dev/null || true ;;
        HUP) tf_want=129; kill -HUP "$tf_pid" 2>/dev/null || true ;;
        CONT) kill -TERM "$tf_pid" 2>/dev/null || true; kill -CONT "$tf_pid" 2>/dev/null || true ;;
        *) kill -TERM "$tf_pid" 2>/dev/null || true ;;
      esac ;;
  esac
  case "$tf_case" in
    parts-twice) sleep 0.5; kill -HUP "$tf_pid" 2>/dev/null || true ;;
    parts-both) sleep 1; tf_want=143; kill -TERM "$tf_pid" 2>/dev/null || true ;;
  esac
  tf_status=0
  wait "$tf_pid" 2>/dev/null || tf_status=$?
  # (on a busy machine the second signal may be seen first)
  [ "$tf_case:$tf_status" = parts-twice:129 ] && tf_want=129
  tf_took=$((SECONDS - tf_start))
  case "$(tf_state "${tf_stalled:-0}")" in
    ""|Z*) ;;
    *) tf_bad+=" $tf_tool was still running;"
       kill -KILL "$tf_stalled" 2>/dev/null || true ;;
  esac
  [ ! -e "$tf/early" ] || tf_bad+=" $(cat "$tf/early") was removed first;"
  # (a tar that is stopped on macOS leaves a file in TMPDIR, so a job that makes one has its own)
  case "$tf_case" in
    parts*|run-tar|stream)
      [[ "$(cat "$tf/tmpdir" 2>/dev/null)" == "$tf/left"/tmp.* ]] || tf_bad+=" the job's TMPDIR is not its own;" ;;
  esac
  case "$tf_case" in
    parts*|names) ;;
    *) [ -e "$tf/stopped" ] || tf_bad+=" $tf_tool got no time to stop;" ;;
  esac
  [ "$(ls -A "$tf/o")" = "$tf_out" ] || tf_bad+=" left beside the output: $(ls -A "$tf/o" | tr '\n' ' ');"
  [ "$(cat "$tf/o/$tf_out" 2>/dev/null)" = old ] || tf_bad+=" the old $tf_out did not stay;"
  # (a run that waits for the tool takes over 40 seconds)
  [ "$tf_took" -lt 20 ] || tf_bad+=" took ${tf_took}s;"
  if [ -n "$tf_bad" ]; then
    echo "❌ Temporary files test failed (stopped job, $tf_case by $tf_signal:$tf_bad)"
    FAILED=1
  fi
  tf_check "stopped job, $tf_case" "$tf_status" "$tf_want"
done
# A signal right after the launch, when the shell has not stored the job's PID yet: a DEBUG trap
# from $BASH_ENV sends it just before that. It is tried for a split run too.
cat > "$tf/launch.sh" <<'EOF'
unset BASH_ENV
set -T
# (case, as bash 3.2 loses PIPESTATUS to a command run here)
trap 'case "$BASH_COMMAND" in "archive_pid=\$!") echo $! > "$LAUNCHED"; kill -TERM $$ ;; esac' DEBUG
EOF
for tf_case in run-tar parts; do
  if ! tf_job_case "$tf_case"; then
    echo "ℹ️  Skipped signal right after the launch test ($tf_case: not installed:$tf_needs)"
    continue
  fi
  rm -f "$tf/mark" "$tf/early" "$tf/stopped" "$tf/launched"
  tf_status=0
  BASH_ENV="$tf/launch.sh" LAUNCHED="$tf/launched" STALL="$tf_case" TMPDIR="$tf/left" PATH="$tf/stop:$tf/shim:$PATH" \
    $SCRIPT "$tf/in" --force $tf_opts </dev/null >/dev/null 2>&1 || tf_status=$?
  [ -s "$tf/launched" ] || tf_status="$tf_status, no signal was sent"
  # The job's process group (its tool may not have started)
  tf_job=$(cat "$tf/launched" 2>/dev/null || true)
  if [ -n "$tf_job" ] && ps -A -o pgid= -o stat= | awk -v g="$tf_job" '$1 == g && $2 !~ /^Z/ { n++ } END { exit !n }'; then
    tf_status="$tf_status, the job was still running"
    kill -KILL -- -"$tf_job" 2>/dev/null || true
  fi
  [ ! -e "$tf/early" ] || tf_status="$tf_status, $(cat "$tf/early") was removed first"
  [ -z "$(ls -A "$tf/o")" ] || tf_status="$tf_status, left beside the output: $(ls -A "$tf/o" | tr '\n' ' ')"
  tf_check "signal right after the launch, $tf_case" "$tf_status" 143
done
# What zip leaves out, and the reason for a failed manifest, go through a file in the temporary
# directory. When that is full, the run says that messages may be missing. (/dev/full stands for
# the file there, and a cat shim reads it as empty: reading it never ends.)
if [ -e /dev/full ] && command -v zip >/dev/null 2>&1 && command -v perl >/dev/null 2>&1; then
  mkdir "$tf/full-cat"
  printf '#!/bin/bash\n[[ "$*" != */job.out ]] || exit 0\nexec %q "$@"\n' "$(type -P cat)" > "$tf/full-cat/cat"
  chmod +x "$tf/full-cat/cat"
  for tf_case in "0|--zip" "2|--zip --manifest csv"; do
    mkfifo "$tf/left-out"
    tf_status=0
    FAIL=full-job.out TMPDIR="$tf/left" PATH="$tf/full-cat:$tf/shim:$(path_without unzip)" with_watchdog 60 $SCRIPT "$tf/in" "$tf/left-out" ${tf_case#*|} -o "$tf/o/a.zip" \
      </dev/null >"$tf/full.out" 2>&1 || tf_status=$?
    rm -f "$tf/left-out"
    grep -q 'messages may be missing' "$tf/full.out" || tf_status="$tf_status, no message"
    tf_check "full job.out, ${tf_case#*|}" "$tf_status" "${tf_case%%|*}"
  done
else
  echo "ℹ️  Skipped full job.out test (needs /dev/full, zip and perl)"
fi
# When no more processes can be started, the run says so (root has no such limit on Linux)
if [ "$(id -u)" -ne 0 ]; then
  cat > "$tf/limit.sh" <<'EOF'
unset BASH_ENV
set -T
trap 'case "$BASH_COMMAND" in "set -m") ulimit -Su 1 ;; esac' DEBUG
EOF
  tf_status=0
  BASH_ENV="$tf/limit.sh" TMPDIR="$tf/left" PATH="$tf/shim:$PATH" $SCRIPT "$tf/in" -o "$tf/o/a.tar.gz" \
    </dev/null >"$tf/limit.out" 2>&1 || tf_status=$?
  [ "$tf_status" -eq 0 ] || tf_status=failed
  grep -q 'Could not start a process' "$tf/limit.out" || tf_status="$tf_status, $(tail -n 1 "$tf/limit.out")"
  # (nor could it start rm)
  rm -rf "$tf/left"/* "$tf/o"/.fancy-tar.*
  tf_check "no more processes" "$tf_status" failed
else
  echo "ℹ️  Skipped no more processes test (root has no such limit)"
fi
# A zip that 7z made without the password is refused when the check of it cannot run 7z either
# (pid: a directory is where the check would record the PID of its 7z), or 7z fails there for
# another reason than the password (error)
if command -v 7z >/dev/null 2>&1 && { command -v setsid || command -v perl; } >/dev/null 2>&1; then
  mkdir "$tf/empty"
  cat > "$tf/empty/7z" <<EOF
#!/bin/bash
case "\$UNCHECKED:\$*" in
  *:a\ *) ;;
  error:t\ *\ -p\ *) echo "ERROR: CRC Failed : Wrong password : a"; exit 2 ;;
  *) exec $(printf '%q' "$(type -P 7z)") "\$@" ;;
esac
printf '\n\n' | $(printf '%q' "$(type -P 7z)") "\$@"
status=\$?
[ "\$UNCHECKED" = error ] || for dir in $(printf '%q' "$tf/left")/tmp.*; do rm -f "\$dir/pid"; mkdir "\$dir/pid"; done
[ "\$status" -ne 0 ] || echo x > $(printf '%q' "$tf/mark")
exit \$status
EOF
  chmod +x "$tf/empty/7z"
  for tf_case in pid error; do
    rm -f "$tf/mark"
    tf_status=0
    UNCHECKED="$tf_case" TMPDIR="$tf/left" PATH="$tf/empty:$tf/shim:$PATH" $SCRIPT "$tf/in" --zip --key-file "$tf/key" -o "$tf/o/a.zip" \
      </dev/null >"$tf/empty.out" 2>&1 || tf_status=$?
    [ ! -e "$tf/o/a.zip" ] || tf_status="$tf_status, wrote a zip"
    if [ ! -s "$tf/mark" ]; then
      echo "ℹ️  Skipped unchecked zip password test (this 7z takes no empty password)"
    elif ! grep -q 'could not test' "$tf/empty.out"; then
      tf_status="$tf_status, $(tail -n 1 "$tf/empty.out")"
    fi
    tf_check "unchecked zip password, $tf_case" "$tf_status" 2
  done
  # A password that 7z did not read does not reach the rm of the file with its PID
  mkdir "$tf/unread"
  printf '#!/bin/bash\nexit 2\n' > "$tf/unread/7z"
  cat > "$tf/unread/rm" <<EOF
#!/bin/bash
case "\$*" in */pid) echo "stdin: \$(cat)" > $(printf '%q' "$tf/unread/seen") ;; esac
exec $(printf '%q' "$(type -P rm)") "\$@"
EOF
  chmod +x "$tf/unread"/*
  tf_status=0
  TMPDIR="$tf/left" PATH="$tf/unread:$tf/shim:$PATH" $SCRIPT "$tf/in" --7z --key-file "$tf/key" -o "$tf/o/a.7z" \
    </dev/null >/dev/null 2>&1 || tf_status=$?
  [ "$(cat "$tf/unread/seen" 2>/dev/null)" = "stdin: " ] || tf_status="$tf_status, rm got something on stdin"
  tf_check "unread password" "$tf_status" 2
else
  echo "ℹ️  Skipped unchecked zip password test (needs 7z, and setsid or perl)"
fi
# Ctrl-Z pauses the background job of a run too, also a 7z in a session of its own, and fg
# continues it, each time. (Two in a row count as one.)
# Wait until process $2 is ($1 = T) or is not ($1 = !T) stopped, for at most 10 seconds
tf_wait_state() {
  local i now
  for ((i = 0; i < 100; i++)); do
    now=$(tf_state "$2")
    case "$1:$now" in T:T*) return 0 ;; !T:T*) ;; !T:?*) return 0 ;; esac
    sleep 0.1
  done
  return 1
}
for tf_case in parts add run-tar run-zip run-7z-key list read-tar; do
  if ! tf_job_case "$tf_case"; then
    echo "ℹ️  Skipped paused run test ($tf_case: not installed:$tf_needs)"
    continue
  fi
  tf_bad=""
  if tf_stall "$tf_case"; then
    for tf_i in 1 2; do
      kill -TSTP -"$tf_pid" 2>/dev/null || true
      [ "$tf_i" = 1 ] || kill -TSTP -"$tf_pid" 2>/dev/null || true
      tf_wait_state T "$tf_pid" || tf_bad+=" fancy-tar was not paused ($tf_i);"
      tf_wait_state T "$tf_stalled" || tf_bad+=" $tf_tool was not paused ($tf_i);"
      kill -CONT -"$tf_pid" 2>/dev/null || true
      tf_wait_state !T "$tf_stalled" || tf_bad+=" $tf_tool was not continued ($tf_i);"
      tf_wait_state !T "$tf_pid" || tf_bad+=" fancy-tar did not go on ($tf_i);"
      # (and they stay so)
      sleep 0.5
      case "$(tf_state "$tf_pid"):$(tf_state "$tf_stalled")" in T*|*:T*) tf_bad+=" paused again ($tf_i);" ;; esac
    done
    # Ended while it is paused, as by kill %1: the tool still gets to act on SIGTERM
    kill -TSTP -"$tf_pid" 2>/dev/null || true
    tf_wait_state T "$tf_pid" || tf_bad+=" fancy-tar was not paused (3);"
  else
    tf_bad=" $tf_tool did not start;"
  fi
  if [ -n "$tf_bad" ]; then
    echo "❌ Temporary files test failed (paused run, $tf_case:$tf_bad)"
    FAILED=1
    # (a stopped fancy-tar would not act on SIGTERM)
    [ -z "$tf_stalled" ] || kill -KILL "$tf_stalled" 2>/dev/null || true
    kill -KILL -"$tf_pid" 2>/dev/null || true
  fi
  kill -TERM "$tf_pid" 2>/dev/null || true
  kill -CONT "$tf_pid" 2>/dev/null || true
  tf_status=0
  wait "$tf_pid" 2>/dev/null || tf_status=$?
  if [ "$tf_case" != parts ] && [ -z "$tf_bad" ] && [ ! -e "$tf/stopped" ]; then
    echo "❌ Temporary files test failed (ended while paused, $tf_case: $tf_tool got no time to stop)"
    FAILED=1
  fi
  tf_check "paused run, $tf_case" "$tf_status" 143
done
# A run works when its caller has closed stderr, and its background job does not read stdin
for tf_opts in "--split-size=100K -o a.tar.gz" "--use=gzip -o a.tar.gz" "--zip -o a.zip" "--7z -o a.7z" "--7z --split-size=100K -o a.7z"; do
  tf_tool=tar
  case "$tf_opts" in --zip*) tf_tool=zip ;; --7z*) tf_tool=7z ;; esac
  if ! command -v "$tf_tool" >/dev/null 2>&1; then
    echo "ℹ️  Skipped closed stderr and stdin tests (needs $tf_tool: $tf_opts)"
    continue
  fi
  tf_status=0
  TMPDIR="$tf/left" PATH="$tf/shim:$PATH" $SCRIPT "$tf/in" ${tf_opts% *} "$tf/o/${tf_opts##* }" \
    </dev/null >/dev/null 2>&- || tf_status=$?
  case "$tf_opts" in
    *--split-size*gz) cat "$tf/o"/a.tar.gz "$tf/o"/a.tar.gz.a? | gzip -t 2>/dev/null ;;
    *.zip)
      if command -v unzip >/dev/null 2>&1; then
        unzip -t "$tf/o/a.zip" </dev/null >/dev/null 2>&1
      else
        zip -sf "$tf/o/a.zip" </dev/null 2>/dev/null | grep 'Total 1 ' >/dev/null
      fi ;;
    *.7z) 7z t "$(ls "$tf/o"/a.7z* | head -n 1)" </dev/null >/dev/null 2>&1 ;;
    *) gzip -t "$tf/o/a.tar.gz" 2>/dev/null ;;
  esac || tf_status="$tf_status, no good archive"
  tf_check "run without stderr, $tf_opts" "$tf_status" 0
  [ "$tf_tool" != zip ] || continue   # (zip reads the list of names there)
  rm -f "$tf/stdin"
  tf_status=0
  echo hello | STALL=stdin TMPDIR="$tf/left" PATH="$tf/stop:$tf/shim:$PATH" $SCRIPT "$tf/in" \
    ${tf_opts% *} "$tf/o/${tf_opts##* }" >/dev/null 2>&1 || tf_status=$?
  if [ ! -e "$tf/stdin" ] || [ -s "$tf/stdin" ]; then
    echo "❌ Temporary files test failed ($tf_opts: $tf_tool read '$(cat "$tf/stdin" 2>/dev/null)' from stdin)"
    FAILED=1
  fi
  tf_check "stdin of a run, $tf_opts" "$tf_status" 0
done
# Run the shell command $1 on a terminal of its own, with what is shown there in tty.out, for at
# most 2 minutes. It writes its result to tty-status. $2, if given, is a command that types there.
tf_on_terminal() {
  local pty
  if script --version 2>/dev/null | grep -q util-linux; then
    pty=(script -qefc "$1" /dev/null)
  else
    pty=(script -q /dev/null bash -c "$1")
  fi
  rm -f "$tf/tty-status"
  if [ -n "$2" ]; then
    "$2" | TMPDIR="$tf/left" perl -e '$SIG{INT} = $SIG{QUIT} = "DEFAULT"; alarm 120; exec @ARGV' "${pty[@]}" >"$tf/tty.out" 2>&1 || true
  else
    TMPDIR="$tf/left" perl -e 'alarm 120; exec @ARGV' "${pty[@]}" </dev/null >"$tf/tty.out" 2>&1 || true
  fi
}
# On a terminal that stops background jobs which write to it (stty tostop), a run still ends:
# --debug makes the job write there all along. What the job writes is shown there, and so is
# pv's progress, in the width of the terminal.
if command -v perl >/dev/null 2>&1 && command -v script >/dev/null 2>&1; then
  for tf_case in "split --debug --split-size=100K -o a.tar.gz" "tar --debug --verify --hash --manifest csvhash -o a.tar.gz" "pv -o a.tar.gz" \
    "zip --zip -o a.zip" "7z --7z --key-file $TMP/temp-files/key --verify --manifest csv -o a.7z" \
    "openssl --encrypt=openssl --key-file $TMP/temp-files/key -o a.tar.gz" \
    "gpg --encrypt=gpg --key-file $TMP/temp-files/key -o a.tar.gz"; do
    tf_tool=${tf_case%% *}
    if ! command -v "$tf_tool" >/dev/null 2>&1; then
      echo "ℹ️  Skipped run with stty tostop test (needs $tf_tool)"
      continue
    fi
    tf_opts=${tf_case#* }
    tf_run="stty cols 97 tostop; PATH=$(printf '%q' "$tf/shim"):\$PATH $(printf '%q ' "$script_path" "$tf/in" ${tf_opts% *} "$tf/o/${tf_opts##* }"); echo \$? > $(printf '%q' "$tf/tty-status")"
    tf_on_terminal "$tf_run"
    tf_status=$(cat "$tf/tty-status" 2>/dev/null || true)
    case "$tf_tool" in
      split) tf_want='split_success=true' ;;
      tar) tf_want='pipeline_status' ;;
      pv) tf_want='[0-9]%' ;;
      7z) tf_want='Everything is Ok' ;;
      *) tf_want='Archive created successfully' ;;
    esac
    if ! grep -q "$tf_want" "$tf/tty.out"; then
      echo "❌ Temporary files test failed ($tf_tool run with stty tostop: '$tf_want' is not shown)"
      FAILED=1
    fi
    if [ "$tf_tool" = pv ] && [ "$(tr '\r' '\n' < "$tf/tty.out" | LC_ALL=C awk '/[0-9]%/ { n = length($0) } END { print n + 0 }')" -lt 90 ]; then
      echo "❌ Temporary files test failed (pv's progress is not as wide as the terminal)"
      FAILED=1
    fi
    rm -rf "$tf/left"/fancy-tar-debug.*
    tf_check "$tf_tool run with stty tostop" "${tf_status:-did not end}" 0
  done
  # A run started with & does not write to such a terminal, and ends there too. Brought to the
  # front with fg, it shows pv's progress while the archive is made: gzip waits until that is
  # seen, for at most a minute.
  if command -v pv >/dev/null 2>&1 && command -v gzip >/dev/null 2>&1; then
    mkdir "$tf/wait"
    cat > "$tf/wait/gzip" <<EOF
#!/bin/bash
# (read first: pv 1.6 shows nothing while its output is blocked)
cat > $(printf '%q' "$tf/wait/data")
echo x > $(printf '%q' "$tf/mark")
for ((i = 0; i < 600; i++)); do
  [ -e $(printf '%q' "$tf/go") ] && break
  if [ "\$UNTIL" = progress ]; then
    grep '[0-9]%' $(printf '%q' "$tf/tty.out") >/dev/null && { echo x > $(printf '%q' "$tf/seen"); break; }
  fi
  sleep 0.1
done
exec $(printf '%q' "$(type -P gzip)") "\$@" < $(printf '%q' "$tf/wait/data")
EOF
    chmod +x "$tf/wait/gzip"
    # (relative names: tar warns about others, and a run writing that there is stopped)
    tf_run="PATH=$(printf '%q' "$tf/wait:$tf/shim"):\$PATH $(printf '%q ' "$script_path" in --use=gzip -o o/a.tar.gz)"
    for tf_case in bg fg; do
      rm -f "$tf/mark" "$tf/go" "$tf/seen" "$tf/bg-pid"
      if [ "$tf_case" = fg ]; then
        tf_job="UNTIL=progress $tf_run >/dev/null & echo \$! > $(printf '%q' "$tf/bg-pid"); while [ ! -s $(printf '%q' "$tf/mark") ]; do sleep 0.1; done; sleep 0.5; fg"
      else
        tf_job="$tf_run >/dev/null & echo \$! > $(printf '%q' "$tf/bg-pid"); while [ ! -s $(printf '%q' "$tf/mark") ]; do sleep 0.1; done; sleep 0.5; : > $(printf '%q' "$tf/go"); wait \$(cat $(printf '%q' "$tf/bg-pid"))"
      fi
      tf_on_terminal "cd $(printf '%q' "$tf"); stty tostop; set -m; $tf_job; echo \$? > $(printf '%q' "$tf/tty-status")"
      tf_status=$(cat "$tf/tty-status" 2>/dev/null || true)
      # (a run that was stopped is still there)
      [ -n "$tf_status" ] || kill -KILL "$(cat "$tf/bg-pid" 2>/dev/null)" 2>/dev/null || true
      [ "$tf_case" = bg ] || [ -s "$tf/seen" ] || tf_status="$tf_status, pv's progress was not shown meanwhile"
      [ -s "$tf/o/a.tar.gz" ] || tf_status="$tf_status, no archive"
      tf_check "run in the background of a terminal, $tf_case" "${tf_status:-did not end}" 0
    done
  else
    echo "ℹ️  Skipped runs in the background of a terminal tests (needs pv and gzip)"
  fi
  # An archive written to such a terminal, not compressed, as gzip refuses to write to one
  tf_on_terminal "stty tostop; PATH=$(printf '%q' "$tf/shim"):\$PATH $(printf '%q ' "$script_path" "$tf/key") -n -o /dev/fd/3 3>/dev/tty >/dev/null 2>&1; echo \$? > $(printf '%q' "$tf/tty-status")"
  tf_status=$(cat "$tf/tty-status" 2>/dev/null || true)
  LC_ALL=C grep -a ustar "$tf/tty.out" >/dev/null || tf_status="$tf_status, no archive was written"
  tf_check "archive to a terminal" "${tf_status:-did not end}" 0
  # A compressed one is refused, by any name of the terminal, whatever compresses it: pigz
  # refuses to write there but exits 0 (as this one does), and without pv tar compresses itself
  mkdir "$tf/pigz"
  printf '#!/bin/sh\necho "Usage: pigz"\ncat >/dev/null\n' > "$tf/pigz/pigz"
  chmod +x "$tf/pigz/pigz"
  ln -s /dev/tty "$tf/tty-link"
  for tf_mode in pv plain; do
    [ "$tf_mode" = plain ] || command -v pv >/dev/null 2>&1 || continue
    tf_path="$tf/pigz:$tf/shim:$PATH"
    [ "$tf_mode" = pv ] || tf_path="$tf/pigz:$tf/shim:$(path_without pv)"
    # ("tty" is the name that command prints, such as /dev/pts/3)
    for tf_case in pigz:/dev/tty gzip:/dev/tty pigz:/dev/fd/3 pigz:tty "pigz:$tf/tty-link"; do
      tf_name=$(printf '%q' "${tf_case#*:}")
      [ "$tf_name" != tty ] || tf_name='"$(tty)"'
      rm -f "$tf/tty-stdout"
      tf_on_terminal "PATH=$(printf '%q' "$tf_path") $(printf '%q ' "$script_path" "$tf/key" "--use=${tf_case%%:*}") -o $tf_name 3>/dev/tty >$(printf '%q' "$tf/tty-stdout") 2>&1; echo \$? > $(printf '%q' "$tf/tty-status")"
      tf_status=$(cat "$tf/tty-status" 2>/dev/null || echo did not end)
      grep "Output '/.*' is a terminal" "$tf/tty-stdout" >/dev/null 2>&1 || tf_status="$tf_status, not refused"
      tf_check "compressed archive to a terminal, $tf_mode, $tf_case" "$tf_status" 2
    done
  done
  # On Linux a device is known by its number, not by opening it, which can rewind a tape: one
  # with the number of a tape drive (here /dev/tty, by what stat says) is not refused
  if [ "$(uname)" = Linux ]; then
    mkdir "$tf/tape"
    printf '#!/bin/bash\ncase "$*" in *%%t*) echo 9 ;; *%%T*) echo 0 ;; *) PATH=${PATH#*:} exec stat "$@" ;; esac\n' > "$tf/tape/stat"
    chmod +x "$tf/tape/stat"
    tf_on_terminal "PATH=$(printf '%q' "$tf/tape:$tf/pigz:$tf/shim"):\$PATH $(printf '%q ' "$script_path" "$tf/key") --use=pigz -o /dev/tty >$(printf '%q' "$tf/tty-stdout") 2>&1; echo \$? > $(printf '%q' "$tf/tty-status")"
    tf_status=$(cat "$tf/tty-status" 2>/dev/null || echo did not end)
    grep "is a terminal" "$tf/tty-stdout" >/dev/null 2>&1 && tf_status="$tf_status, refused"
    tf_check "compressed archive to a tape drive" "$tf_status" 0
  fi
  # A run in the background of such a terminal shows a message of gzip and ends. While fancy-tar
  # shows it, it ignores SIGTTOU; no command it starts does, also when SIGTERM comes just then.
  if command -v pv >/dev/null 2>&1 && command -v gzip >/dev/null 2>&1; then
    mkdir "$tf/ttou"
    printf '#!/bin/bash\necho "a message" >&2\nsleep 0.5\nPATH=${PATH#*:} exec gzip "$@"\n' > "$tf/ttou/gzip"
    for tf_tool in sleep rm; do
      cat > "$tf/ttou/$tf_tool" <<EOF
#!/bin/bash
perl -e 'print "$tf_tool ", \$SIG{TTOU} || "DEFAULT", "\n"' >> $(printf '%q' "$tf/ttou.log")
PATH=\${PATH#*:} exec $tf_tool "\$@"
EOF
    done
    chmod +x "$tf/ttou"/*
    cat > "$tf/ttou.sh" <<'EOF'
unset BASH_ENV
set -T
trap 'case "$BASH_COMMAND" in "printf '"'%s'"' \"\$text\""*) kill -TERM $$ ;; esac' DEBUG
EOF
    tf_run="PATH=$(printf '%q' "$tf/ttou"):\$PATH $(printf '%q' "$script_path") in --use=gzip -o o/a.tar.gz >/dev/null"
    for tf_case in message:0 signal:143; do
      rm -f "$tf/ttou.log"
      if [ "$tf_case" = message:0 ]; then
        tf_job="stty tostop; $tf_run & wait \$!"
      else
        tf_job="BASH_ENV=$(printf '%q' "$tf/ttou.sh") $tf_run"
      fi
      tf_on_terminal "cd $(printf '%q' "$tf"); set -m; $tf_job; echo \$? > tty-status"
      tf_status=$(cat "$tf/tty-status" 2>/dev/null || true)
      # (a run that was stopped is still there)
      [ -n "$tf_status" ] || pkill -KILL -f "$tf/ttou" 2>/dev/null || true
      [ "$tf_case" != message:0 ] || grep -q 'a message' "$tf/tty.out" || tf_status="$tf_status, no message"
      grep -q '^rm DEFAULT' "$tf/ttou.log" 2>/dev/null || tf_status="$tf_status, no rm was seen"
      ! grep -q IGNORE "$tf/ttou.log" 2>/dev/null || tf_status="$tf_status, a command ignored SIGTTOU"
      tf_check "SIGTTOU while output is shown, ${tf_case%:*}" "${tf_status:-did not end}" "${tf_case#*:}"
    done
  fi
  # On a terminal: with a ps that fails, pv's progress is shown; with a date that has no %N, the
  # time counts seconds; and with noclobber from the environment, the archive is written
  mkdir "$tf/odd"
  cat > "$tf/odd/ps" <<'EOF'
#!/bin/bash
[ "$ODD" = ps ] || PATH=${PATH#*:} exec ps "$@"
echo "ps: unrecognized option: p" >&2
exit 1
EOF
  cat > "$tf/odd/date" <<'EOF'
#!/bin/bash
[ "$ODD:$*" = date:+%s.%N ] && set -- +%s.N
PATH=${PATH#*:} exec date "$@"
EOF
  cat > "$tf/odd/zip" <<'EOF'
#!/bin/bash
[ "$ODD" != date ] || sleep 2.2
PATH=${PATH#*:} exec zip "$@"
EOF
  chmod +x "$tf/odd"/*
  for tf_case in "ps pv -o o/a.tar.gz" "date zip --zip -o o/a.zip" "noclobber tar -o o/a.tar.gz" "noclobber zip --zip -o o/a.zip"; do
    read -r tf_case tf_tool tf_opts <<< "$tf_case"
    if ! command -v "$tf_tool" >/dev/null 2>&1; then
      echo "ℹ️  Skipped run with another $tf_case test (no $tf_tool)"
      continue
    fi
    tf_run="$(printf '%q' "$script_path") in $tf_opts"
    [ "$tf_case" != noclobber ] || tf_run="set -o noclobber; export SHELLOPTS; $tf_run"
    tf_on_terminal "cd $(printf '%q' "$tf"); export ODD=$tf_case PATH=$(printf '%q' "$tf/odd"):\$PATH; $tf_run; echo \$? >| tty-status"
    tf_status=$(cat "$tf/tty-status" 2>/dev/null || true)
    case "$tf_case" in
      ps) LC_ALL=C grep -a '[0-9]%' "$tf/tty.out" >/dev/null || tf_status="$tf_status, no progress" ;;
      date) LC_ALL=C grep -a 'with zip.*0m 0[2-9]' "$tf/tty.out" >/dev/null || tf_status="$tf_status, no time" ;;
    esac
    [ -n "$(ls "$tf/o")" ] || tf_status="$tf_status, no archive"
    tf_check "run with another $tf_case, $tf_tool" "${tf_status:-did not end}" 0
  done
  # A run that ends at its password prompt, where read has turned echo off, leaves the settings of
  # the terminal as they were (#148), and so does one that gets its password. The key, or the
  # signal to fancy-tar alone, comes once echo is off. A run that is ended after Ctrl-Z leaves
  # alone the settings of what is in front then: here, those of a shell's line editor. (Only with
  # bash 3.2: bash 5 sets the terminal back itself as read ends, and so is stopped again there.)
  if command -v openssl >/dev/null 2>&1; then
    tf_type() {
      wait_for "$tf/noecho" 60
      sleep 0.5
      printf "$tf_keys"
      wait_for "$tf/tty-status" 60
    }
    cat > "$tf/prompt.sh" <<'EOF'
# (traps that do nothing: the key goes to this shell too)
trap : INT QUIT
stty -g > before
{
  for ((i = 0; i < 600; i++)); do
    if stty -a </dev/tty | grep -qw -- -echo; then echo x > noecho; break; fi
    sleep 0.1
  done
  case "$1" in TERM|HUP) sleep 0.5; kill -s "$1" "$(cat run-pid)" ;; esac
} &
run=(bash -c 'echo $$ > run-pid; exec "$@"' bash "$2" in --encrypt=openssl -o o/a.tar.gz)
if [ "$1" = paused ]; then
  # What a shell with job control does, which bash 3.2 does only when it is interactive
  perl -MPOSIX -e '
    my $pid = fork;
    $SIG{TTOU} = "IGNORE";
    if (!$pid) { setpgrp(0, 0); tcsetpgrp(0, $$); $SIG{TTOU} = "DEFAULT"; exec @ARGV }
    waitpid($pid, WUNTRACED);
    tcsetpgrp(0, getpgrp());
    system("stty -echo -icanon; stty -g > before");
    kill "TERM", $pid;
    kill "CONT", $pid;
    waitpid($pid, 0);
    exit($? >> 8)' "${run[@]}"
else
  "${run[@]}"
fi
status=$?
stty -g > after
echo "$status" > tty-status
EOF
    for tf_case in 'INT:130:\003' 'QUIT:131:\034' TERM:143: HUP:129: 'paused:143:\032' 'typed:0:secret\nsecret\n'; do
      IFS=: read -r tf_case tf_want tf_keys <<< "$tf_case"
      if [ "$tf_case" = paused ] && [ "$(/bin/bash -c 'echo "${BASH_VERSINFO[0]}"')" -ge 4 ]; then
        echo "ℹ️  Skipped password prompt after Ctrl-Z test (bash 5 sets the terminal back itself)"
        continue
      fi
      rm -f "$tf/noecho" "$tf/run-pid" "$tf/before" "$tf/after"
      tf_on_terminal "cd $(printf '%q' "$tf"); PATH=$(printf '%q' "$tf/shim"):\$PATH exec bash prompt.sh $tf_case $(printf '%q' "$script_path")" tf_type
      tf_status=$(cat "$tf/tty-status" 2>/dev/null || true)
      # (a run that was stopped is still there)
      [ -n "$tf_status" ] || kill -KILL "$(cat "$tf/run-pid" 2>/dev/null)" 2>/dev/null || true
      [ -s "$tf/noecho" ] || tf_status="$tf_status, it did not come to the prompt"
      { [ -s "$tf/before" ] && cmp -s "$tf/before" "$tf/after"; } || tf_status="$tf_status, the terminal's settings changed"
      if [ "$tf_case" = typed ]; then
        [ "$(ls -A "$tf/o")" = a.tar.gz ] || tf_status="$tf_status, in o: $(ls -A "$tf/o" | tr '\n' ' ')"
      else
        [ -z "$(ls -A "$tf/o")" ] || tf_status="$tf_status, left beside the output: $(ls -A "$tf/o" | tr '\n' ' ')"
      fi
      tf_check "password prompt, $tf_case" "${tf_status:-did not end}" "$tf_want"
    done
  else
    echo "ℹ️  Skipped password prompt on a terminal tests (needs openssl)"
  fi
else
  echo "ℹ️  Skipped runs with stty tostop and password prompt on a terminal tests (needs perl and script)"
fi
# A listing that goes on after SIGTERM ended the run does not look for the removed list
rm -f "$tf/mark" "$tf/go"
STALL=late-find TMPDIR="$tf/left" PATH="$tf/shim:$PATH" $SCRIPT "$tf/in" -o "$tf/o/a.tar.gz" \
  </dev/null >"$tf/late.out" 2>&1 &
tf_pid=$!
wait_for "$tf/mark" 10
kill -TERM "$tf_pid" 2>/dev/null || true
tf_status=0
wait "$tf_pid" 2>/dev/null || tf_status=$?
: > "$tf/go"
wait_for "$tf/late-done" 20
# (time for the reader of the names to get them)
sleep 1
if [ ! -s "$tf/late-done" ] || grep -q 'No such file' "$tf/late.out"; then
  echo "❌ Temporary files test failed (late listing: $(tail -n 1 "$tf/late.out"))"
  FAILED=1
fi
tf_check "late listing" "$tf_status" 143
# The temporary directory inside the source: the run's own files are not archived
tf_status=0
echo keep > "$tf/left/keep.txt"
PATH="$tf/shim:$PATH" $SCRIPT "$tf/left" -o "$tf/o/a.tar.gz" </dev/null >/dev/null 2>&1 || tf_status=$?
tf_names=$(tar -tzf "$tf/o/a.tar.gz" 2>/dev/null | sed 's|.*/||' | tr '\n' ' ')
if [ "$tf_names" != "keep.txt " ]; then
  echo "❌ Temporary files test failed (temporary directory in the source: archived $tf_names)"
  FAILED=1
fi
rm -f "$tf/left/keep.txt"
tf_check "temporary directory in the source" "$tf_status" 0
# Nor with --files-from, when a pattern matches them
tf_status=0
echo keep > "$tf/left/keep.txt"
printf '%s\n' "$TMP/temp-files/left/*.txt" "$TMP/temp-files/left/*/*" > "$tf/list"
PATH="$tf/shim:$PATH" $SCRIPT --files-from "$tf/list" -o "$tf/o/a.tar.gz" </dev/null >/dev/null 2>&1 || tf_status=$?
tf_names=$(tar -tzf "$tf/o/a.tar.gz" 2>/dev/null | sed 's|.*/||' | tr '\n' ' ')
if [ "$tf_names" != "keep.txt " ]; then
  echo "❌ Temporary files test failed (temporary directory in --files-from: archived $tf_names)"
  FAILED=1
fi
rm -f "$tf/left/keep.txt"
tf_check "temporary directory in --files-from" "$tf_status" 0
# A relative temporary directory whose name starts with a dash
mkdir "$tf/-dash"
tf_status=0
tf_out=$(cd "$tf" && LEFT=-dash PATH="$tf/shim:$PATH" "$script_path" in --split-size=100K -o o/a.tar.gz </dev/null 2>&1) || tf_status=$?
if [ -n "$(ls -A "$tf/-dash")" ] || ! printf '%s\n' "$tf_out" | grep -q 'Split archive created successfully'; then
  echo "❌ Temporary files test failed (-dash: left $(ls -A "$tf/-dash" | tr '\n' ' '))"
  FAILED=1
fi
tf_check "-dash" "$tf_status" 0
# A list of names or patterns that cannot be written in full stops the run with exit 2 (#83):
# it went on with the names written, as if they were all, or without some exclude patterns
mkdir "$tf/full" "$tf/few"
for ((i = 1; i <= 100; i++)); do
  : > "$tf/full/$(printf '%058d' "$i")"
  printf '%063d\n' "$i"
done > "$tf/patterns"
echo a > "$tf/few/a.txt"
echo b > "$tf/few/b.txt"
(cd "$tf" && printf '%s\n' full/* > full-names && echo 'full/*' > full-pattern && echo few/a.txt > few-names)
# Run the script in $tf (or $tf_dir), with the options given after the name of the case, and
# check that it stops because of the list, and leaves nothing
tf_unwritable() {
  local name="$1" status=0 out
  shift
  out=$(cd "${tf_dir:-$tf}" && TMPDIR="$tf/left" PATH="$tf/shim:$PATH" "${tf_run[@]}" "$script_path" "$@" </dev/null 2>&1) || status=$?
  if ! printf '%s\n' "$out" | grep -q 'Error: Could not write the list of files to archive' || [ -n "$(ls -A "$tf/o")$(ls "$tf/full" | grep '^tmp')" ]; then
    echo "❌ Temporary files test failed (unwritable list, $name: status $status, left: $(ls -A "$tf/o"; ls "$tf/full" | grep '^tmp'); $(printf '%s\n' "$out" | tail -n 1))"
    FAILED=1
  fi
  # find fails too, when the loop that reads it ends: that is not the reason
  if [[ "$out" == *"could not be listed completely"* ]]; then
    echo "❌ Temporary files test failed (unwritable list, $name: find is blamed as well)"
    FAILED=1
  fi
  tf_check "unwritable list, $name" "$status" 2
}
# A file size limit of 2 or 4 KB stands in for a full disk. Each line is 64 bytes, so the lists
# were cut between two names. Each pattern list is cut before the pattern that counts.
tf_limited() { (trap '' XFSZ; ulimit -f 4; "$@"); }
tf_run=(tf_limited)
tf_args=()
while IFS= read -r line; do tf_args+=(--exclude "$line"); done < "$tf/patterns"
tf_unwritable "exclude patterns" "${tf_args[@]}" --exclude b.txt few -o o/a.tar.gz
tf_unwritable "include patterns" --include a.txt "${tf_args[@]/#--exclude/--include}" --include b.txt few -o o/a.tar.gz
tf_unwritable "no-recursion" --no-recursion full -o o/a.tar.gz
# The run's own list, in the source, ends the listing: passing over it hid the failed writes
LEFT="$tf/full" LIST_LAST=find tf_unwritable "directory" full -o o/a.tar.gz
tf_dir="$tf/few" LEFT="$tf/full" LIST_LAST=find tf_unwritable "directory elsewhere" "$tf/full" -o "$tf/o/a.tar.gz"
# --files-from replaces the arguments: they are not written, so it does not matter that they
# would not fit
tf_status=0
tf_out=$(cd "$tf" && TMPDIR="$tf/left" PATH="$tf/shim:$PATH" tf_limited "$script_path" full --files-from few-names \
  -o o/a.tar.gz </dev/null 2>&1) || tf_status=$?
if printf '%s\n' "$tf_out" | grep -q 'write error'; then
  echo "❌ Temporary files test failed (arguments ignored for --files-from: they were written to the list)"
  FAILED=1
fi
tf_check "arguments ignored for --files-from" "$tf_status" 0
tf_args=()
for i in "$tf/full"/*; do tf_args+=("full/${i##*/}"); done
tf_unwritable "arguments" "${tf_args[@]}" -o o/a.tar.gz
# The copy of a --files-from list without carriage returns
tf_unwritable "files-from copy" --files-from full-names -o o/a.tar.gz
# macOS applies the limit to a file kept open, but not to one opened again for each name
(while IFS= read -r line; do tf_limited printf '%s\n' "$line" >> "$tf/probe"; done < "$tf/patterns") 2>/dev/null || true
if [ "$(uname)" = Darwin ] && cmp -s "$tf/patterns" "$tf/probe"; then
  echo "ℹ️  Skipped unwritable list tests for names from --files-from (macOS does not limit their writes)"
else
  # The pattern's 60 names fit, and the 20 names after it do not
  { echo 'full/*[0-5]?'; sed -n '61,80p' "$tf/full-names"; } > "$tf/few-full-names"
  tf_unwritable "files-from" --files-from few-full-names -o o/a.tar.gz
  tf_unwritable "files-from pattern" --files-from full-pattern -o o/a.tar.gz
fi
# A --files-from list that cannot be read is named as such
if [ "$(id -u)" -eq 0 ]; then
  echo "ℹ️  Skipped unreadable --files-from list test (root reads every file)"
else
  cp "$tf/few-names" "$tf/unreadable"
  chmod 000 "$tf/unreadable"
  tf_status=0
  tf_out=$(cd "$tf" && TMPDIR="$tf/left" PATH="$tf/shim:$PATH" "$script_path" --files-from unreadable -o o/a.tar.gz </dev/null 2>&1) || tf_status=$?
  if ! printf '%s\n' "$tf_out" | grep -qF "Error: File list 'unreadable' cannot be read"; then
    echo "❌ Temporary files test failed (unreadable --files-from list: $(printf '%s\n' "$tf_out" | tail -n 1))"
    FAILED=1
  fi
  tf_check "unreadable --files-from list" "$tf_status" 2
fi
# A list that cannot be opened: there is a directory at its name
tf_run=(env)
FAIL=log-left_out.txt tf_unwritable "left_out.txt" few -o o/a.tar.gz
FAIL=log-exclude_list.txt tf_unwritable "exclude_list.txt" --exclude b.txt few -o o/a.tar.gz
FAIL=log-temp_list.txt tf_unwritable "temp_list.txt, exclude" --exclude b.txt few -o o/a.tar.gz
FAIL=log-temp_list.txt tf_unwritable "temp_list.txt, include" --include a.txt few -o o/a.tar.gz
FAIL=log-once_list.txt tf_unwritable "once_list.txt" few -o o/a.tar.gz
for tf_tool in zip 7z; do
  if ! command -v "$tf_tool" >/dev/null 2>&1; then
    echo "ℹ️  Skipped unwritable list test (--$tf_tool: needs $tf_tool)"
    continue
  fi
  FAIL=log-names.lst tf_unwritable "names.lst, $tf_tool" "--$tf_tool" few -o "o/a.$tf_tool"
done
# The filtered list on a full disk. A file that is left out comes last, as that hid the failure.
if [ -e /dev/full ] && command -v timeout >/dev/null 2>&1; then
  tf_run=(timeout 20)
  FAIL=full-temp_list.txt tf_unwritable "full temp_list.txt, exclude" --exclude b.txt few/a.txt few/b.txt -o o/a.tar.gz
  FAIL=full-temp_list.txt tf_unwritable "full temp_list.txt, include" --include a.txt few/a.txt few/b.txt -o o/a.tar.gz
  FAIL=full-once_list.txt tf_unwritable "full once_list.txt" few/a.txt few/b.txt -o o/a.tar.gz
else
  echo "ℹ️  Skipped unwritable list tests for temp_list.txt and once_list.txt on a full disk (needs /dev/full and timeout)"
fi
# --debug keeps its logs, in its own directory, and nothing else stays
for tf_tool in zip 7z; do
  if ! command -v "$tf_tool" >/dev/null 2>&1; then
    echo "ℹ️  Skipped --debug --$tf_tool temporary files test (needs $tf_tool)"
    continue
  fi
  tf_status=0
  TMPDIR="$tf/left" PATH="$tf/shim:$PATH" $SCRIPT "$tf/in" "--$tf_tool" --debug -o "$tf/o/a.$tf_tool" \
    </dev/null >/dev/null 2>&1 || tf_status=$?
  tf_left=$(ls -A "$tf/left" | sed 's/\.[^.]*$//' | tr '\n' ' ')
  if [ "$tf_left" != "fancy-tar-debug " ] \
    || [ ! -s "$tf/left"/fancy-tar-debug.*/"$tf_tool.log" ] \
    || [ ! -f "$tf/left"/fancy-tar-debug.*/progress.log ]; then
    echo "❌ Temporary files test failed (--debug --$tf_tool: left: $tf_left)"
    FAILED=1
  fi
  rm -rf "$tf/left"/fancy-tar-debug.*
  tf_check "--debug --$tf_tool" "$tf_status" 0
done
rm -rf "$tf"
fi

if section archiver-errors; then
# 14. A failed zip or 7z says why (#82). The stand-ins print what the tools do, so that this
#     also runs as root and without them.
ae="$PWD/$TMP/archiver-errors"
mkdir -p "$ae/bin" "$ae/in"
echo data > "$ae/in/a.txt"
# $1: what case_out must hold, $2: what it must not, as basic regular expressions, one a line
ae_check() {
  local name="$1" want="$2" unwanted="$3" pat bad=""
  [ "$case_status" -eq 2 ] || bad="status $case_status"
  while IFS= read -r pat; do
    [ -z "$pat" ] || echo "$case_out" | grep -q -e "$pat" || bad="$bad; missing: $pat"
  done <<< "$want"
  while IFS= read -r pat; do
    [ -z "$pat" ] || ! echo "$case_out" | grep -q -e "$pat" || bad="$bad; unwanted: $pat"
  done <<< "$unwanted"
  if [ -n "$bad" ]; then
    echo "❌ Archiver error test failed ($name: $bad)"
    echo "$case_out" | tail -30
    FAILED=1
  fi
}
for tool in zip 7z; do
  printf '#!/bin/bash\n[ $# -eq 0 ] || cat %q\nexit "$AE_EXIT"\n' "$ae/$tool.txt" > "$ae/bin/$tool"
  chmod +x "$ae/bin/$tool"
done
# zip names the unreadable file among its progress lines, far from the end
{
  for ((i = 0; i < 30; i++)); do echo "  adding: before$i (stored 0%)"; done
  printf '  adding: locked\nzip warning: Permission denied\n\tzip warning: could not open for reading: lo\033[31mck\302\233ed\302\251\n'
  for ((i = 0; i < 30; i++)); do echo "  adding: after$i (stored 0%)"; done
  printf '\nzip warning: Not all files were readable\n'
} > "$ae/zip.txt"
case_status=0
case_out=$(env PATH="$ae/bin:$PATH" AE_EXIT=18 $SCRIPT "$ae/in" --zip -o "$ae/a.zip" 2>&1 </dev/null) || case_status=$?
ae_check zip "Error: zip exited with status 18
could not open for reading: lo?\[31mck?ed©
Not all files were readable
nothing was written to" "adding:
not shown"
# A UTF-8 name is given whole in the C locale too, though some of its bytes are \200 to \237
printf '\tzip warning: could not open for reading: \303\211t\303\251 \346\227\245\342\202\254\302\2332J.txt\n' > "$ae/zip.txt"
case_status=0
case_out=$(env PATH="$ae/bin:$PATH" LC_ALL=C AE_EXIT=18 $SCRIPT "$ae/in" --zip -o "$ae/a.zip" 2>&1 </dev/null) || case_status=$?
ae_check "zip, C locale" "could not open for reading: Été 日€?2J\.txt" ""
# 7z's banner, scan and password prompts are left out, and an error after a prompt is kept
{
  printf '\np7zip Version 17.05 (locale=utf8,Utf16=on)\n7-Zip 26.06 (arm64) : Copyright (c) 1999-2026 Igor Pavlov : 2026-11-06\n'
  printf ' 64-bit arm_v:8-A locale=C.UTF-8 Threads:10 OPEN_MAX:4096\n\nScanning the drive:\n'
  printf '1 folder, 2 files, 4 bytes (1 KiB)\n\nCreating archive: WARNINGS for files/x.7z\n\n'
  printf 'Add new data to archive: 1 folder, 2 files, 4 bytes (1 KiB)\n\nItems to compress: 3\n\n'
  printf 'Enter password (will not be echoed):Verify password (will not be echoed) :System ERROR:\n'
  printf 'errno=28 : No space left on device\n\nFiles read from disk: 2\nArchive size: 219 bytes (1 KiB)\n'
} > "$ae/7z.txt"
for opts in "--7z -o $TMP/archiver-errors/a.7z" "--7z --password Sekret77 -o $TMP/archiver-errors/a.7z" \
  "--zip --password Sekret77 -o $TMP/archiver-errors/a.zip"; do
  case_status=0
  case_out=$(env PATH="$ae/bin:$PATH" AE_EXIT=2 $SCRIPT "$ae/in" $opts 2>&1 </dev/null) || case_status=$?
  ae_check "7z, $opts" "Error: 7z exited with status 2
^   System ERROR:
No space left on device" "Copyright
p7zip Version
Items to compress
Files read from disk
Archive size
locale=
Scanning
1 folder
Creating archive:
Add new data
will not be echoed
Sekret77"
done
# p7zip 17.05 can exit 0 on a full disk (#100). When the zip then cannot be listed, and less than
# the 4 MB that 7z writes at once is free, the run says that the disk may be full
mkdir -p "$ae/full"
cat > "$ae/full/7z" <<'EOF'
#!/bin/bash
[ "$1" = a ] || exit 2
for a; do case "$a" in *.zip) echo cut > "$a" ;; esac; done
printf 'Scanning the drive:\n1 file, 5 bytes (1 KiB)\n\nEverything is Ok\n'
EOF
# (df answers only for the directory the zip is in)
cat > "$ae/full/df" <<'EOF'
#!/bin/bash
[ -n "$DF_LINE" ] && [ -f "${!#}/full.zip" ] || exit 1
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n%s\n' "$DF_LINE"
EOF
chmod +x "$ae/full/7z" "$ae/full/df"
while IFS='|' read -r name df_line want unwanted; do
  case_status=0
  case_out=$(env PATH="$ae/full:$PATH" DF_LINE="$df_line" $SCRIPT "$ae/in" --zip --password Sekret77 -o "$ae/full.zip" 2>&1 </dev/null) || case_status=$?
  ae_check "full disk, $name" "Error: 7z could not list '.*full\.zip', so it cannot be checked
$want
nothing was written to" "$unwanted"
  if [ -e "$ae/full.zip" ]; then
    echo "❌ Archiver error test failed (full disk, $name: a zip was left)"
    FAILED=1
  fi
done <<'EOF'
none left|/dev/disk4 5080 5080 0 100% /x|^       The disk may be full: it has no space left\.$|
reserved blocks|/dev/disk4 5080 5080 -20 101% /x|^       The disk may be full: it has no space left\.$|
a little left|/dev/disk4 5080 4244 836 84% /x|^       The disk may be full: it has only 836 KB left\.$|
names with spaces|my 4096 50% disk 5080 985 4095 20% /a 7 50% b|^       The disk may be full: it has only 4095 KB left\.$|
space left|/dev/disk4 9000 4904 4096 55% /x||may be full
much left|/dev/disk4 976490576 10 976490566 1% /x||may be full
not known|/dev/disk4 0 0 0 - /x||may be full
df fails|||may be full
EOF
# At most 20 lines, the last ones
for ((i = 1; i <= 50; i++)); do printf 'error line %d.\n\n----------------\n' "$i"; done > "$ae/7z.txt"
case_status=0
case_out=$(env PATH="$ae/bin:$PATH" AE_EXIT=2 $SCRIPT "$ae/in" --7z -o "$ae/a.7z" 2>&1 </dev/null) || case_status=$?
ae_check "20 lines" "(30 earlier lines not shown
error line 31\.
error line 50\." "error line 30\."
# A file name that looks like a line left out is kept whole, also where 7z gives it alone
for name in '  adding: x' 'Creating archive: x' 'Enter password (will not be echoed):x'; do
  printf '\nScan WARNINGS for files and folders:\n\n%s : No such file\n----------------\nScan WARNINGS: 1\n\nWARNING: Permission denied\n%s\n\nFiles read from disk: 1\n\nWARNINGS for files:\n\n%s : Permission denied\n----------------\nWARNING: Cannot open 1 file\n\nItems to compress: 1\n\nERROR: e\n%s\n\nSystem ERROR:\n%s\n' \
    "$name" "$name" "$name" "$name" "$name" > "$ae/7z.txt"
  printf '  adding: a\n\tzip warning: could not open for reading: %s\n' "$name" > "$ae/zip.txt"
  for tool in 7z zip; do
    want="^   $name : No such file\$
^   $name\$
^   $name : Permission denied\$"
    [ "$tool" = zip ] && want="could not open for reading: $name\$"
    case_status=0
    case_out=$(env PATH="$ae/bin:$PATH" AE_EXIT=2 $SCRIPT "$ae/in" --$tool -o "$ae/a.$tool" 2>&1 </dev/null) || case_status=$?
    ae_check "$tool, file named $name" "$want" "Files read from disk
Items to compress
^   ---"
    if [ "$tool" = 7z ] && [ "$(echo "$case_out" | grep -c "^   $name\$")" -ne 3 ]; then
      echo "❌ Archiver error test failed (7z, file named $name: not given after each heading)"
      echo "$case_out" | tail -30
      FAILED=1
    fi
  done
done
# Killed before it wrote anything
: > "$ae/7z.txt"
case_status=0
case_out=$(env PATH="$ae/bin:$PATH" AE_EXIT=137 $SCRIPT "$ae/in" --7z -o "$ae/a.7z" 2>&1 </dev/null) || case_status=$?
ae_check "no reason" "Error: 7z exited with status 137
(7z gave no reason)"
echo "error line 1." > "$ae/7z.txt"
# With --debug the log is kept, so its name is given
case_status=0
case_out=$(env PATH="$ae/bin:$PATH" TMPDIR="$ae" AE_EXIT=2 $SCRIPT "$ae/in" --7z --debug -o "$ae/a.7z" 2>&1 </dev/null) || case_status=$?
ae_check "debug" "^Error: 7z exited with status 2; its output is in .*/fancy-tar-debug\..*/7z\.log"
kept=$(echo "$case_out" | sed -n 's/^Error: 7z exited.* is in //p')
if ! grep -q "error line 1\." "$kept" 2>/dev/null; then
  echo "❌ Archiver error test failed (the log --debug names is missing)"
  FAILED=1
fi
# The tools themselves, on an unreadable file (root reads it anyway). A zip with a password is
# below.
if [ "$(id -u)" -ne 0 ]; then
  echo locked > "$ae/in/locked.txt"
  chmod 000 "$ae/in/locked.txt"
  for opts in "--zip -o $TMP/archiver-errors/a.zip" "--7z -o $TMP/archiver-errors/a.7z" \
    "--7z --password Sekret77 -o $TMP/archiver-errors/a.7z"; do
    tool=${opts%% *}
    tool=${tool#--}
    if ! command -v "$tool" >/dev/null 2>&1; then
      echo "ℹ️  Skipped unreadable input test for $tool (not installed)"
      continue
    fi
    case_status=0
    case_out=$($SCRIPT "$ae/in" $opts 2>&1 </dev/null) || case_status=$?
    ae_check "unreadable, $opts" "Error: $tool exited with status
Permission denied
locked\.txt" "adding:
Copyright
Scanning
will not be echoed
Sekret77"
  done
  # p7zip never returns from making a zip with such a file (#99), so fancy-tar does not start 7z
  # then, with any version of it. The check does not open a FIFO, which would block, and
  # names a file that looks readable but does not open: a socket, or (Linux) /proc/1/maps.
  if ! command -v 7z >/dev/null 2>&1 || ! command -v perl >/dev/null 2>&1; then
    echo "ℹ️  Skipped unreadable input test for a zip with a password (needs 7z and perl)"
  else
    mkdir "$ae/pw-bin" "$ae/pw-out"
    printf '#!/bin/bash\ncase "$1" in a) echo started >> %q ;; esac\nexec %q "$@"\n' \
      "$ae/pw-started" "$(command -v 7z)" > "$ae/pw-bin/7z"
    chmod +x "$ae/pw-bin/7z"
    echo locked > "$ae/in/-locked 2.txt"
    chmod 000 "$ae/in/-locked 2.txt"
    mkfifo "$ae/pw-fifo"
    # (from there, as a socket's path must be short)
    (cd "$ae" && perl -MSocket -e 'socket(S, PF_UNIX, SOCK_STREAM, 0) && bind(S, sockaddr_un("pw-socket")) or die "socket: $!\n"') || true
    for extra in "" "$ae/pw-fifo" "$ae/pw-socket" /proc/1/maps; do
      case "$extra" in
        */pw-socket)
          [ -S "$extra" ] || { echo "ℹ️  Skipped unreadable socket test (could not make one)"; continue; } ;;
        /proc/*) [ -r "$extra" ] && ! { true < "$extra"; } 2>/dev/null || continue ;;
      esac
      extra_want=""
      case "$extra" in ""|*/pw-fifo) ;; *) extra_want="/${extra##*/}'" ;; esac
      case_status=0
      case_out=$(PATH="$ae/pw-bin:$PATH" with_watchdog 30 $SCRIPT "$ae/in" ${extra:+"$extra"} --zip --password Sekret77 \
        -o "$ae/pw-out/a.zip" 2>&1) || case_status=$?
      ae_check "unreadable, --zip with a password${extra:+, and $extra}" "Error: Some files to archive cannot be found .* or read:
/in/locked\.txt'
/in/-locked 2\.txt'
$extra_want
nothing was written to" "Compressing with
pw-fifo'
Sekret77"
      if [ -e "$ae/pw-started" ] || [ -n "$(ls -A "$ae/pw-out")" ]; then
        echo "❌ Unreadable file test failed for a zip with a password${extra:+ and $extra} (7z was started, or a file was left)"
        FAILED=1
      fi
    done
    # The same run with those files left out makes the zip, with 7z
    case_status=0
    case_out=$(PATH="$ae/pw-bin:$PATH" with_watchdog 60 $SCRIPT "$ae/in" --exclude '*locked*' --zip --password Sekret77 \
      -o "$ae/pw-out/a.zip" 2>&1) || case_status=$?
    if [ "$case_status" -ne 0 ] || [ ! -s "$ae/pw-out/a.zip" ] || [ ! -e "$ae/pw-started" ]; then
      echo "❌ Zip with a password without its unreadable files test failed (status $case_status)"
      echo "$case_out" | tail -5
      FAILED=1
    fi
    chmod 600 "$ae/in/-locked 2.txt"
  fi
  chmod 600 "$ae/in/locked.txt"
else
  echo "ℹ️  Skipped unreadable input test for zip and 7z (root reads every file)"
fi
fi

if section verbose; then
# --verbose lists each file and its size in the same format as before, without starting a
# process for each file (#65). Shims log each ls, basename, awk, bc and stat call: only stat
# may name a file being archived, in a call or two for them all, and awk and bc together
# stay far below one call per file (the progress display makes a few). Then a stat that
# cannot read one file gives n/a for that file alone, and in a locale with a decimal comma
# sizes keep their value and a decimal point.
vb="$TMP/verbose"
mkdir -p "$vb/in/sub dir" "$vb/in2" "$vb/in3" "$vb/shim" "$vb/shim2"
: > "$vb/in/empty"
head -c 999 /dev/zero > "$vb/in/b999"
head -c 1000 /dev/zero > "$vb/in/k1"
head -c 1999 /dev/zero > "$vb/in/k1.9"
head -c 1234000 /dev/zero > "$vb/in/sub dir/m1.2"
echo x > "$vb/in/-dash"
echo y > "$vb/in/sp ace"
for vb_i in $(seq 1 300); do
  echo "$vb_i" > "$vb/in/vf-$vb_i"
done
cp "$vb/in/b999" "$vb/in/k1" "$vb/in/sp ace" "$vb/in2/"
cp "$vb/in/k1.9" "$vb/in/sub dir/m1.2" "$vb/in3/"
for vb_cmd in ls basename awk bc stat; do
  printf '#!/bin/bash\nprintf "%%s %%s\\n" %q "$*" >> %q\nexec %q "$@"\n' \
    "$vb_cmd" "$PWD/$vb/calls" "$(type -P "$vb_cmd")" > "$vb/shim/$vb_cmd"
done
# This stat skips a name ending in /k1, and fails when no name is left
printf '#!/bin/bash\nargs=()\nfor a in "$@"; do case "$a" in */k1) ;; *) args+=("$a") ;; esac; done\n[ "${args[${#args[@]}-1]}" = -- ] && exit 1\nexec %q "${args[@]}"\n' \
  "$(type -P stat)" > "$vb/shim2/stat"
chmod +x "$vb/shim"/* "$vb/shim2/stat"
# Whether output $1 has the line "[NNN/$2] Processing: $3"
vb_has() {
  printf '%s\n' "$1" | awk -v s="/$2] Processing: $3" \
    'substr($0, 1, 1) == "[" && substr($0, 5) == s && substr($0, 2, 3) ~ /^[0-9][0-9][0-9]$/ { f = 1 } END { exit !f }'
}
# The number of "[NNN/$2] Processing:" lines in output $1
vb_count() {
  printf '%s\n' "$1" | grep -c "^\[[0-9][0-9][0-9]/$2\] Processing: " || true
}
vb_status=0
vb_out=$(env PATH="$PWD/$vb/shim:$PATH" $SCRIPT "$vb/in" --verbose -o "$vb/o.tar.gz" </dev/null 2>&1) || vb_status=$?
vb_bad=""
for vb_line in 'empty (0B)' 'b999 (999B)' 'k1 (1.0KB)' 'k1.9 (1.9KB)' 'm1.2 (1.2MB)' '-dash (2B)' 'sp ace (2B)' 'vf-300 (4B)'; do
  vb_has "$vb_out" 307 "$vb_line" || vb_bad+=" [$vb_line]"
done
vb_lines=$(vb_count "$vb_out" 307)
vb_named=$(grep -E '^(ls|basename|awk|bc) ' "$vb/calls" | grep -cF 'verbose/in/' || true)
vb_stats=$(grep -E '^stat ' "$vb/calls" | grep -cF 'verbose/in/' || true)
vb_tools=$(grep -cE '^(awk|bc) ' "$vb/calls" || true)
if [ "$vb_status" -ne 0 ] || [ -n "$vb_bad" ] || [ "$vb_lines" -ne 307 ] || [ "$vb_named" -ne 0 ] \
  || [ "$vb_stats" -ge 10 ] || [ "$vb_tools" -ge 50 ]; then
  echo "❌ Verbose listing test failed (status $vb_status, lines $vb_lines, other calls naming a file $vb_named, stat calls naming a file $vb_stats, awk and bc calls $vb_tools, missing:$vb_bad)"
  FAILED=1
fi
vb_status=0
vb_out=$(env PATH="$PWD/$vb/shim2:$PATH" $SCRIPT "$vb/in2" --verbose -o "$vb/o2.tar.gz" </dev/null 2>&1) || vb_status=$?
vb_bad=""
for vb_line in 'k1 (n/a)' 'b999 (999B)' 'sp ace (2B)'; do
  vb_has "$vb_out" 003 "$vb_line" || vb_bad+=" [$vb_line]"
done
vb_lines=$(vb_count "$vb_out" 003)
if [ "$vb_status" -ne 0 ] || [ -n "$vb_bad" ] || [ "$vb_lines" -ne 3 ]; then
  echo "❌ Verbose listing unreadable size test failed (status $vb_status, lines $vb_lines, missing:$vb_bad)"
  FAILED=1
fi
if [ -n "$de_locale" ]; then
  vb_status=0
  vb_out=$(LC_ALL="$de_locale" $SCRIPT "$vb/in3" --verbose -o "$vb/o3.tar.gz" </dev/null 2>&1) || vb_status=$?
  vb_bad=""
  for vb_line in 'k1.9 (1.9KB)' 'm1.2 (1.2MB)'; do
    vb_has "$vb_out" 002 "$vb_line" || vb_bad+=" [$vb_line]"
  done
  printf '%s\n' "$vb_out" | grep -qF 'Total size: 1.2MB' || vb_bad+=" [Total size: 1.2MB]"
  # Nor does any other size line (the archive size, the progress line) get a comma
  printf '%s\n' "$vb_out" | grep -qE '[0-9],[0-9]+[KMGTP]?B' && vb_bad+=" [a size with a comma]"
  if [ "$vb_status" -ne 0 ] || [ -n "$vb_bad" ]; then
    echo "❌ Verbose listing locale test failed ($de_locale: status $vb_status, missing:$vb_bad)"
    FAILED=1
  fi
else
  echo "ℹ️  Skipped verbose listing locale test (no de_DE.UTF-8 locale)"
fi
# The header's total is cut to one decimal place like the size in the listing, not rounded (#74)
while IFS='|' read -r vb_bytes vb_size; do
  head -c "$vb_bytes" /dev/zero > "$vb/total"
  vb_status=0
  vb_out=$($SCRIPT "$vb/total" --verbose -o "$vb/o4.tar.gz" -f </dev/null 2>&1) || vb_status=$?
  if [ "$vb_status" -ne 0 ] || ! vb_has "$vb_out" 001 "total ($vb_size)" \
    || ! printf '%s\n' "$vb_out" | grep -qxF "📦 Total size: $vb_size"; then
    echo "❌ Total size test failed ($vb_bytes bytes: status $vb_status, expected $vb_size, $(printf '%s\n' "$vb_out" | grep -F 'Total size: ' || true))"
    FAILED=1
  fi
done <<'EOF'
999|999B
1999|1.9KB
999999|999.9KB
1299999|1.2MB
EOF
rm -rf "$vb"
fi

if section completion; then
# Bash completion completes the value after an option that takes one (#172), in the word after
# it and after --name=, with and without the bash-completion package's _filedir. Bash 3.2 keeps
# --name=VALUE as one word and later versions split it at the =: both are given here.
cpl="$TMP/completion"
mkdir -p "$cpl/kdir"
: > "$cpl/key file.txt"
: > "$cpl/g*"
: > "$cpl/gh"
: > "$cpl/cafe"
# Names with a : or =, a quote or a backslash (#176)
mkdir "$cpl/my dir"
: > "$cpl/my dir/a:b.txt"
: > "$cpl/z="
: > "$cpl/y="
: > "$cpl/y=1"
mkdir "$cpl/w="
: > "$cpl/my dir/e=m:c.txt"
: > "$cpl/q\"uote"
: > "$cpl/quo'te"
: > "$cpl/back\\slash"
cat > "$cpl/check.sh" <<'EOF'
source "$1"
bad=0
# want EXPECTED WORD... : complete the last WORD after the others. The line has no space beside
# a WORD that is : or =, as bash 4 and later split it there, unless $line gives another one.
# $2 of the function is what readline replaces: the end of the word after an unquoted : or =
# The cursor is $after characters before the end of the line.
line=""
after=0
want() {
  local expected="$1" got w end glue=1
  shift
  COMP_WORDS=(fancy-tar "$@")
  COMP_CWORD=$#
  COMP_LINE="fancy-tar "
  for w in "$@"; do
    case "$w" in
      :|=) glue=1 ;;
      *) [ -n "$glue" ] || COMP_LINE="$COMP_LINE "; glue="" ;;
    esac
    COMP_LINE="$COMP_LINE$w"
  done
  [ -z "$line" ] || COMP_LINE="$line"
  COMP_POINT=$((${#COMP_LINE} - after))
  if [ "$after" -gt 0 ]; then
    w="${COMP_LINE:0:COMP_POINT}"
    w="${w##* }"
  fi
  case "$w" in
    [\'\"]*) end="${w:1}" ;;
    *\\[:=]*) end="$w" ;;
    *) end="${w##*[:=]}" ;;
  esac
  COMPREPLY=()
  _fancy_tar fancy-tar "$end"
  got=$(printf '%s\n' "${COMPREPLY[@]}" | LC_ALL=C sort | tr '\n' '|')
  if [ "$got" != "$expected" ]; then
    echo "after [$*]: got [$got], expected [$expected]"
    bad=1
  fi
}
# both EXPECTED --name VALUE: --name=VALUE as one word and split at the =
both() {
  want "$1" "$2=$3"
  want "$1" "$2" = "$3"
}
if [ "$(complete -p fancy-tar fancytar ftar 2>&1)" != "$(printf 'complete -F _fancy_tar %s\n' fancy-tar fancytar ftar)" ]; then
  echo "not registered: $(complete -p fancy-tar fancytar ftar 2>&1)"
  bad=1
fi
_filedir() { COMPREPLY=("FILES:$cur"); }
for opt in -o --output --key-file --files-from; do
  want 'FILES:k|' "$opt" k
  want 'FILES:|' "$opt" ""
done
for opt in --key-file --files-from; do
  both 'FILES:k|' "$opt" k
done
# Nothing for a password or a pattern
for opt in --password --exclude --include; do
  want '|' "$opt" ""
  want '|' "$opt" --he
  both '|' "$opt" ""
done
want 'csv|csvhash|' --manifest c
# (gpg here lists one key)
gpg() { printf 'tru::1:0:0:3:1:5\npub:u:255:22:ABCD0123ABCD0123:1:::u:::scESC:\n'; }
want 'ABCD0123ABCD0123|' --recipient A
want '|' --recipient --he
unset -f gpg
both '7|' --compression 7
both 'pigz|' --use pi
both '100M|1G|' --split-size 1
both 'openssl|' --encrypt o
want 'gpg|openssl|' --encrypt =
both '|' --manifest c
want 'FILES:k|' --7z k
want 'FILES:k|' k
want '--help|' --he
# --version, -v and --self-test only as the first word, where the script takes them
want '--self-test|' --sel
want '|' k --sel
want '|' k --vers
want '--encrypt|--encrypt=|' --enc
# A lone --name= comes with its values, so that no space is put after the =
want '--compression=0|--compression=1|--compression=2|--compression=3|--compression=4|--compression=5|--compression=6|--compression=7|--compression=8|--compression=9|' --com
# Without bash-completion
unset -f _filedir
want 'kdir|key file.txt|' -o k
both 'kdir|key file.txt|' --key-file k
want 'kdir|key file.txt|' k
# The word as typed, with a backslash or a quote; a * in it is not a pattern
want 'key file.txt|' -o 'key\ f'
want 'key file.txt|' -o "'key f"
want 'g*|' -o 'g\*'
want 'g*|' -o 'g*'
# A : or = in a value: the word after it is part of the same value, and readline replaces only
# what comes after it. As one word (bash 3.2) and split (bash 4 and later)
want '|' --password ab:c
want '|' --password ab : c
want '|' --password ab = c
want '|' --password = ab : c
want '|' k : c --sel
want 'b.txt|' -o 'my\ dir/a:'
want 'b.txt|' -o 'my\ dir/a' :
want 'b.txt|' 'my\ dir/a' : b
both 'b.txt|' --key-file 'my\ dir/a:'
want 'b.txt|' --key-file = 'my\ dir/a' :
want 'm:c.txt|' --key-file = 'my\ dir/e' = m
want 'c.txt|' --key-file = 'my\ dir/e' = m : c
want 'my dir/a:b.txt|' -o 'my\ dir/a\:'
want 'my dir/a:b.txt|' -o "'my dir/a:"
# Nothing for a name typed in full. The empty rest of it is kept for a directory, which gets
# its / that way, and beside a longer name, which would be inserted if it were the only one
count() { [ "${#COMPREPLY[@]}" -eq "$1" ] || { echo "$2: ${#COMPREPLY[@]} names, expected $1"; bad=1; }; }
want '|' -o 'z' =
count 0 "a file typed in full"
want '|' -o 'w' =
count 1 "a directory typed in full"
want '|1|' -o 'y' =
# Only what is before the cursor counts
after=2
want 'b.txt|' -o 'my\ dir/a' : b.t
want 'kdir|key file.txt|' -o kxx
after=1
want 'cafe|' -o ca :
want '|' --password ca :
want '--compression=0|--compression=1|--compression=2|--compression=3|--compression=4|--compression=5|--compression=6|--compression=7|--compression=8|--compression=9|' --comp =
after=0
# Bash splits ="ab: into =" and ab:
line='fancy-tar --password="cafe'
want '|' --password '="' cafe
# With spaces, a : or = is a word of its own
line="fancy-tar --password : k"
want 'kdir|key file.txt|' --password : k
line=""
# Quotes and backslashes are read as bash reads them
want 'q"uote|' -o 'q\"u'
want 'q"uote|' -o "'q\"u"
want 'q"uote|' -o '"q\"u'
want "quo'te|" -o "quo\\'t"
want "quo'te|" -o "\"quo't"
want 'back\slash|' -o 'back\\s'
want 'back\slash|' -o "'back\\s"
want 'key file.txt|' -o 'key" f'
# With bash-completion: its function gives the words, and _filedir the names
_filedir() { COMPREPLY=("${cur}FILES"); }
_get_comp_words_by_ref() {
  [ "$# $*" = "5 -n =: cur prev cword" ] || { echo "unexpected: $*"; bad=1; }
  cur="$ref_cur" prev="$ref_prev" cword=2
}
ref_cur='d/a:b' ref_prev=--key-file
want 'bFILES|' --key-file d/a : b
ref_cur='--key-file=d/e=m' ref_prev=k
want 'mFILES|' k --key-file = d/e = m
ref_cur='ab:c' ref_prev=--password
want '|' --password ab : c
unset -f _filedir _get_comp_words_by_ref
# A byte that is not valid in a UTF-8 locale is kept: the whole word is still matched (cafe
# would match one cut short)
if [ -n "$2" ]; then
  export LC_ALL="$2"
  want '|' -o "$(printf 'caf\351')"
fi
exit "$bad"
EOF
cpl_file="$PWD/completions/fancy-tar.bash"
cpl_utf8=$(locale -a 2>/dev/null | grep -iE '\.utf-?8$' | head -n 1 || true)
[ -n "$cpl_utf8" ] || echo "ℹ️  Skipped the byte case of the bash completion test (no UTF-8 locale)"
cpl_status=0
cpl_out=$(cd "$cpl" && "$BASH" check.sh "$cpl_file" "$cpl_utf8" 2>&1 </dev/null) || cpl_status=$?
if [ "$cpl_status" -ne 0 ]; then
  echo "❌ Bash completion test failed"
  printf '%s\n' "$cpl_out" | head -20
  FAILED=1
fi
rm -rf "$cpl"
fi

if section short-options; then
# Every place that lists fancy-tar's short options lists those it takes, and no others (#175)
so="$TMP/short-options"
mkdir -p "$so/dir"
echo a > "$so/dir/a.txt"
# One letter per line on stdin, to one line of sorted letters
so_line() { LC_ALL=C sort -u | tr -d '\n'; }
so_taken=$(
  cd "$so" >/dev/null
  for c in {a..z} {A..Z} {0..9}; do
    so_out=$(bash "$script_path" "-$c" 2>&1 </dev/null) || true
    [[ "$so_out" == *"Unknown option -$c"* ]] || echo "$c"
  done | so_line
)
# so_check PLACE LETTERS
so_check() {
  if [ "$2" != "$so_taken" ] || [ -z "$2" ]; then
    echo "❌ Short options in $1: [$2], but fancy-tar takes [$so_taken]"
    FAILED=1
  fi
}
so_check --help "$(bash "$script_path" --help | sed -n 's/^  -\([A-Za-z0-9]\)[ ,].*/\1/p' | so_line)"
so_check "the man page" "$(sed -n -e 's/\\-/-/g' -e 's/^\.B -\([A-Za-z0-9]\)\(,.*\)\{0,1\}$/\1/p' docs/fancy-tar.1 | so_line)"
so_check "the README" "$(sed -n 's/^- `-\([A-Za-z0-9]\)[`,].*/\1/p' README.md | so_line)"
so_check "the zsh completion" "$(sed -n "s/^  '-\([A-Za-z0-9]\)\[.*/\1/p" completions/fancy-tar.zsh | so_line)"
for c in fancy-tar fancytar ftar; do
  so_check "the fish completion of $c" "$(sed -n "s/^complete -c $c -s \([A-Za-z0-9]\) .*/\1/p" completions/fancy-tar.fish | so_line)"
done
so_check "the bash completion" "$(
  source completions/fancy-tar.bash
  COMP_WORDS=(fancy-tar -) COMP_CWORD=1 COMP_LINE="fancy-tar -" COMP_POINT=11
  _fancy_tar fancy-tar -
  printf '%s\n' "${COMPREPLY[@]}" | sed -n 's/^-\([A-Za-z0-9]\)$/\1/p' | so_line
)"
# With -s, zsh offers to join short options (-nf), which fancy-tar does not take
if grep -q '_arguments.* -s' completions/fancy-tar.zsh; then
  echo "❌ The zsh completion joins short options"
  FAILED=1
fi
# -t shows the tree, as --tree does, and makes the archive
for c in -t --tree; do
  so_status=0
  (cd "$so" && bash "$script_path" "$c" dir -o "x$c.tar") > "$so/out$c" 2>&1 </dev/null || so_status=$?
  if [ "$so_status" -ne 0 ] || [ ! -s "$so/x$c.tar" ] || ! grep -q '^  *a\.txt$' "$so/out$c"; then
    echo "❌ $c did not show the tree and make the archive (exit $so_status)"
    FAILED=1
  fi
done
fi

if section tree; then
# --tree prints each directory once, with its files below it (#178)
tv="$TMP/tree-view"
mkdir -p "$tv/dir/left/deep" "$tv/dir/right"
echo a > "$tv/dir/left/report.txt"
echo b > "$tv/dir/right/report.txt"
echo c > "$tv/dir/left/deep/c.txt"
echo t > "$tv/top.txt"
tv_odd=$(printf 'odd\033[31m\302\233 \303\251.txt')
echo o > "$tv/dir/$tv_odd"
# tv_tree ARG...: the tree fancy-tar prints for these arguments
tv_tree() {
  (cd "$tv" && bash "$script_path" --tree -n "$@" -o tree.tar --force 2>/dev/null </dev/null) \
    | LC_ALL=C sed -n '/File structure:$/,/^$/p' | sed -e 1d -e '$d'
}
# tv_check WHAT EXPECTED ACTUAL
tv_check() {
  if [ "$2" != "$3" ]; then
    echo "❌ --tree with $1 printed:"
    printf '%s\n' "$3" | cat -v
    FAILED=1
  fi
}
# Files given as arguments, whose order is known
tv_check "files" "  top.txt
  dir/
    left/
      report.txt
      deep/
        c.txt
    right/
      report.txt
  ./
    top.txt" "$(tv_tree top.txt dir/left/report.txt dir/left/deep/c.txt dir//right/report.txt ./top.txt)"
# The same part of a path in another directory is another directory
mkdir -p "$tv/x/same" "$tv/y/same"
echo 1 > "$tv/x/same/f"
echo 2 > "$tv/y/same/f"
tv_check "directories of the same name" "  x/
    same/
      f
  y/
    same/
      f" "$(tv_tree x y)"
# Control characters cannot reach the terminal; other bytes are as they are
tv_check "an odd name" "  dir/
    $(printf 'odd?[31m? \303\251.txt')" "$(tv_tree "dir/$tv_odd")"
# (and two directories are not taken for one when they are then shown alike)
tv_tab=$(printf 'a\tb')
mkdir -p "$tv/$tv_tab" "$tv/a?b"
echo 1 > "$tv/$tv_tab/1"
echo 2 > "$tv/a?b/2"
tv_check "directories shown alike" "  a?b/
    1
  a?b/
    2" "$(tv_tree "$tv_tab/1" 'a?b/2')"
# In a directory the order is find's: each directory is there once, and each file below its own
tv_out=$(tv_tree dir)
tv_check "a directory, sorted," "$(printf '%s\n' '  dir/' '    left/' '    right/' '      report.txt' \
  '      report.txt' '      deep/' '        c.txt' "    $(printf 'odd?[31m? \303\251.txt')" | LC_ALL=C sort)" \
  "$(printf '%s\n' "$tv_out" | LC_ALL=C sort)"
tv_check "a directory, below right/," '      report.txt' "$(printf '%s\n' "$tv_out" | LC_ALL=C sed -n '/right\/$/{n;p;}')"
fi

# Final cleanup
cleanup
echo
if [ "$FAILED" -ne 0 ]; then
  echo "⚠️ Some tests failed"
elif [ -n "$only" ]; then
  echo "✅ Passed, but this was not the whole suite (only: $only)"
else
  echo "✅ All tests passed!"
fi
exit "$FAILED"
