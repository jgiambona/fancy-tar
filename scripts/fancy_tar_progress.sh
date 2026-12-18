#!/bin/bash
VERSION="1.10.0"

# zip takes default options from these. Some would change what goes into the archive (-x) or
# delete the files archived (-m), so they do not apply to the zip fancy-tar runs.
unset ZIPOPT ZIP

# tar takes default options from these, which do not apply either. GNU tar reads TAR_OPTIONS
# (--exclude would leave files out, --remove-files would delete the files archived), bsdtar the
# other two (a bad value can fail the run, and some change the names listed).
unset TAR_OPTIONS TAR_WRITER_OPTIONS TAR_READER_OPTIONS

# gawk would keep its variables there from one run to the next, so the names of an earlier run
# would count as given twice and be left out
unset GAWK_PERSIST_FILE

# SHELLOPTS in the environment can turn noclobber on: > could then not write a file again
set +C

# Pre-scan for --debug flag to enable debug output as early as possible
for arg in "$@"; do
    if [[ "$arg" == "--debug" ]]; then
        DEBUG=1
        break
    fi
done

# With --print-filename, stdout carries only the archive's name (or its parts' names), for a
# script to read: everything else fancy-tar and the tools it runs print goes to stderr. fd 9
# keeps the real stdout for the names.
names_fd_open=false
for arg in "$@"; do
    if [[ "$arg" == "--print-filename" ]]; then
        exec 9>&1 1>&2
        names_fd_open=true
        break
    fi
done

# Help function - must be defined before argument parsing
show_help() {
  echo "Usage: fancy-tar [options] <files...>"
  echo ""
  echo "Options:"
  echo "  -o, --output <file>    Specify output file name (a file, not a directory)"
  echo "  -n                     Do not use gzip compression"
  echo "  -x                     Open the output folder when done"
  echo "  -t, --tree            Show hierarchical file structure before archiving"
  echo "  --no-recursion|--no-recurse Do not include directory contents (shallow archive)"
  echo "  --no-prompt           Skip all interactive prompts (use defaults)"
  echo "  --hash                Output SHA256 hash file alongside the archive"
  echo "  --encrypt[=method]    Encrypt archive with gpg (default) or openssl"
  echo "  --recipient <id>      Recipient ID for GPG public key encryption (can be specified multiple times;"
  echo "                        needs --encrypt=gpg, not with --7z)"
  echo "  --password <pass>     Password to use for encryption (if supported); visible to other"
  echo "                        users in ps, so prefer the prompt or --key-file. A tar also needs"
  echo "                        --encrypt=gpg or --encrypt=openssl"
  echo "  --key-file <file>     Read encryption password from file (if supported; as --password)"
  echo "  --verify              Verify the archive after creation"
  echo "  --split-size=<size>   Split the archive into smaller parts (e.g., 100M, 1G)"
  echo "  --zip                 Create a .zip archive (with optional password); the output"
  echo "                        name must end in .zip (.zip is added to one without an extension)"
  echo "  --7z                  Create a .7z archive (with optional password); the output"
  echo "                        name must end in .7z (.7z is added to one without an extension)"
  echo "                       • Uses AES-256 encryption when password is provided"
  echo "                       • Encrypts both file contents and headers"
  echo "                       • Supports solid compression"
  echo "  --compression=<0-9>   Set 7z compression level (0=store, 9=ultra)"
  echo "                       • 0: Store (no compression)"
  echo "                       • 1: Fastest"
  echo "                       • 5: Normal (default)"
  echo "                       • 9: Ultra (very slow)"
  echo "  --use=<tool>          Force specific compression tool:"
  echo "                       • gzip/pigz: Use gzip or parallel gzip"
  echo "                       • bzip2/pbzip2/lbzip2: Use bzip2 or parallel variants"
  echo "                       • xz/pxz: Use xz or parallel xz"
  echo "                       • If not specified, automatically uses parallel tools when available"
  echo "  --manifest <format>   Generate a manifest file listing the contents of the archive. Formats:"
  echo "                       • tree: Hierarchical tree view (.txt)"
  echo "                       • text: Flat list of all files (.txt)"
  echo "                       • csv: CSV with columns: Path, Compressed Size, Uncompressed Size, Compression Ratio, File Type, Depth, Attributes, Timestamp (.csv)"
  echo "                       • csvhash: Like csv, but also includes a SHA256 hash per file (.csv)"
  echo "                       In csv and csvhash, a Path starting with = + - @ ', a tab or a carriage"
  echo "                       return gets a ' in front, so a spreadsheet does not read it as a formula"
  echo "  --exclude <pattern>   Exclude files matching the pattern (can be used multiple times)"
  echo "  --include <pattern>   Include only files matching the pattern (can be used multiple times)"
  echo "  --files-from <file>   Read list of files to include from the specified file"
  echo "  --verbose             Show each file being processed with file count [001/234]"
  echo "  -f, --force           Automatically overwrite any existing output file or split parts without prompting"
  echo "  -h, --help            Show this help message"
  echo "  -v, --version         Show version information (only as the first argument)"
  echo ""
  echo "Examples:"
  echo "  fancy-tar file1.txt file2.txt -o archive.tar.gz"
  echo "  fancy-tar --zip --password secret -o archive.zip folder/"
  echo "  fancy-tar --7z --compression=9 -o archive.7z large_folder/"
  echo "  fancy-tar --split-size=100M -o archive.tar.gz huge_folder/"
  echo "  fancy-tar --verify -o archive.tar.gz important_files/"
  echo "  fancy-tar --use=gzip -o archive.tar.gz files/"  # Force gzip instead of pigz"
  echo "  fancy-tar --manifest csvhash -o archive.tar.gz files/"  # Generate CSV with SHA256 hashes"
  echo ""
  echo "Exit status: 0 on success; 1 when the archive was written but tar reported a problem"
  echo "      with the files (some may be incomplete in it); 2 on any failure, when"
  echo "      nothing is written to the output names (a device or pipe output may have received"
  echo "      part of the archive). An interrupted run exits 128 plus the signal number."
  echo ""
  echo "Note: When using --split-size, the archive will be split into multiple parts"
  echo "      with the specified size. For example, with --split-size=100M, a 500MB"
  echo "      archive would be split into 5 parts of 100MB each."
  exit 0
}

# Debug logging function
# Usage: debug_log "message"
debug_log() {
    if [ -n "$DEBUG" ]; then
        echo "DEBUG: $*" | tee -a "$debug_dir/debug.log"
    fi
}

# Function to show commands being executed
# Usage: show_command "description" "command" [args...]
show_command() {
    local description="$1"
    shift
    local cmd=("$@")
    
    if [ -n "$DEBUG" ]; then
        echo "🔧 $description:"
        echo "   ${cmd[*]}"
        echo
    fi
}

# The command that prints the SHA256 of stdin: sha256sum, shasum (Perl's, which a minimal
# Fedora lacks) or openssl, whichever is installed first; nothing if none is
sha256_command() {
    if command -v sha256sum >/dev/null 2>&1; then
        echo sha256sum
    elif command -v shasum >/dev/null 2>&1; then
        echo "shasum -a 256"
    elif command -v openssl >/dev/null 2>&1; then
        echo "openssl dgst -sha256 -r"
    fi
}

# Print the SHA256 of stdin in hex. Fails when no tool is installed or it fails.
sha256_hex() {
    local cmd sum IFS=$' \t\n'
    cmd=$(sha256_command)
    [ -n "$cmd" ] || return 1
    # Split into the command and its options (at spaces, whatever IFS the caller has)
    sum=$($cmd) || return 1
    sum=${sum%% *}
    [[ "$sum" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s\n' "$sum"
}

# Print the test test_archive runs on what was built (not on the output's name): zip, 7z,
# gzip, bzip2, xz or tar; nothing for a compressor it has no test for
verify_kind() {
    # 7z first: with both --7z and --zip, a 7z archive is built
    if [ "$use_7z" = true ]; then
        echo 7z
    elif [ "$use_zip" = true ]; then
        echo zip
    else
        case "$compression_tool" in
            "") echo tar ;;
            gzip|pigz) echo gzip ;;
            bzip2|pbzip2|lbzip2) echo bzip2 ;;
            xz|pxz) echo xz ;;
        esac
    fi
}

# Run the test verify_kind names ($2) on archive $1
test_archive() {
  case "$2" in
    zip) unzip -t "$1" ;;
    7z) $seven_zip_env 7z t "$1" ;;
    gzip) gzip -t "$1" ;;
    bzip2) bzip2 -t "$1" ;;
    xz) xz -t "$1" ;;
    *) tar -tf "$1" ;;
  esac >/dev/null 2>&1
}

# Test archive $1 with the test verify_kind names ($2), as a job (see start_job)
verify_archive() {
  local archive="$1" kind="$2"
  echo "🔍 Verifying archive..."
  start_job /dev/null test_archive "$archive" "$kind"
  wait_job || {
    echo "❌ Archive verification failed ($kind)"
    return 1
  }
  echo "✅ Archive verified successfully"
  return 0
}

# Print $1 quoted for pasting into bash or zsh: in single quotes, which neither expands
# (printf %q leaves # and ~ to zsh's extendedglob and a leading = to its EQUALS option, and
# in bash 3.2 also a leading ~, and splits multibyte characters). A name with a control
# character keeps printf %q's $'...' form, so it stays on one line. A leading - gets ./ so
# that it is not read as an option.
paste_quote() {
    local s="$1" q="'\\''"
    [[ "$s" == -* ]] && s="./$s"
    case "$s" in
        *[[:cntrl:]]*) printf '%q\n' "$s" ;;
        *) printf "'%s'\n" "${s//\'/$q}" ;;
    esac
}

# Print, one per line in the order split wrote them, a glob for each suffix width that tar
# split $1 has parts of. The parts after the first (split's .aa is renamed to the archive
# name) are .ab, .ac, ...: BSD split goes on to .zz and stops; GNU split goes from .yz to
# .zaaa ... .zyzz, then .zzaaaa ... and so on, each width two letters wider. The C locale
# matches the ranges by byte.
tar_part_globs() {
    local zs="" more="" pat parts LC_ALL=C
    shopt -s nullglob
    parts=("$1".[a-z][a-z])
    [ ${#parts[@]} -gt 0 ] && echo '[a-z][a-z]'
    while :; do
        zs="${zs}z"
        more="$more[a-z]"
        pat="$zs[a-y][a-z]$more"
        parts=("$1".$pat)
        [ ${#parts[@]} -gt 0 ] || break
        echo "$pat"
    done
    shopt -u nullglob
}

# True when $1 is a tar part suffix GNU split uses past .yz: k z's, then a letter up to y,
# then k + 1 more letters (zaaa, zzaaaa, ...)
is_wide_tar_suffix() {
    local zs="${1%%[!z]*}" LC_ALL=C
    local rest="${1#"$zs"}"
    [ ${#zs} -ge 1 ] && [ ${#rest} -eq $((${#zs} + 2)) ] && [[ "$rest" =~ ^[a-y][a-z]+$ ]]
}

# Print the parts of tar split $1 after the first, NUL-separated, in the order split wrote
# them (the C locale sorts each glob by byte). Fails if they cannot be listed.
tar_split_parts() {
    local pat f globs LC_ALL=C
    globs=$(tar_part_globs "$1") || return 1
    shopt -s nullglob
    # (line by line, without a here-document, which may need a temporary file)
    while [ -n "$globs" ]; do
        pat=${globs%%$'\n'*}
        globs=${globs#"$pat"}
        globs=${globs#$'\n'}
        for f in "$1".$pat; do
            printf '%s\0' "$f"
        done
    done
    shopt -u nullglob
}

# Print the file name the printed commands join tar split $1 into: combined_archive, unless
# that is the archive's own name, however it is spelled (the join would empty its first part)
join_target() {
    if [ "$(basename -- "$(shown "$1")")" = combined_archive ]; then
        echo combined_archive.joined
    else
        echo combined_archive
    fi
}

# Print the command that tests joined tar archive $2, compressed as archive name $1 says
tar_test_command() {
    case "$1" in
        *.gz)  echo "gzip -t $2   # or   tar -tf $2" ;;
        *.bz2) echo "bzip2 -t $2   # or   tar -tf $2" ;;
        *.xz)  echo "xz -t $2   # or   tar -tf $2" ;;
        *)     echo "tar -tf $2" ;;
    esac
}

# Print the shell command, with the names quoted, that opens split archive $1: for zip and
# 7z the command that extracts it, which reads the other parts itself (unzip cannot read a
# split zip, and "zip -s 0" often exits 0 having joined one into a damaged zip; see also
# old_7z_note), and for tar the command that joins the parts into file $2: the archive name,
# then a glob for each suffix width that has parts (see tar_part_globs), as a glob matching
# nothing fails (and the archive name alone would also take in the .sha256 and part lists).
# The globs expand in the C locale, where they sort in the order split wrote the parts (in
# others, such as Czech, "ch" sorts after "h"). 7z gets -spd, so that a * or ? in the name
# is not taken as its own wildcard.
split_open_command() {
    local name pat cmd
    name=$(paste_quote "$(shown "$1")")
    case "$1" in
        *.7z)  echo "7z x -spd $name.001" ;;
        *.zip) echo "7z x -spd $name" ;;
        *)
            cmd="cat $name"
            while IFS= read -r pat; do
                cmd="$cmd $name.$pat"
            done < <(tar_part_globs "$1")
            echo "(LC_ALL=C; $cmd > $2)"
            ;;
    esac
}

# Print a sentence saying that p7zip 16.02 cannot open split zip $1, or fail when it can: it
# looks for the zip's list of files (its central directory) in the last part only, and fails
# when that starts in an earlier one. The end record, the last 22 bytes of the .zip part (zip
# writes no comment after it), holds the number of its own part, then that of the part where
# the list starts. p7zip 17.05 and 7-Zip 26 read such sets.
old_7z_note() {
    local end
    end=( $(tail -c 22 2>/dev/null < "$1" | od -An -v -tu1) )
    [ "${end[*]:0:4}" = "80 75 5 6" ] && [ "${end[*]:4:2}" != "${end[*]:6:2}" ] || return 1
    echo "p7zip 16.02 (Ubuntu 22.04) cannot open this set: use p7zip 17.05 or a current 7-Zip."
}

# Turn the exit statuses of a tar pipeline (as PIPESTATUS lists them, tar's first) into
# one: 0 when every command succeeded; 3 when GNU tar warned (exit 1: a file changed
# or shrank while it was read) and the rest succeeded, so the archive was written but may
# hold some files incomplete (one that is gone is an error, exit 2, as tar gets every file
# by name); otherwise 1, naming the command that failed. $1 names the commands, separated
# by spaces. Any other tar's non-zero exit, and any other command that failed, is a
# failure. When several failed, the last one is named: those before it may have failed only
# as it stopped reading (SIGPIPE).
pipeline_status() {
    local names=($1) tar_status=$2 i=1 s failed=""
    shift 2
    for s in "$@"; do
        [ "$s" -eq 0 ] || failed="${names[$i]:-a command after tar} exited with status $s"
        i=$((i + 1))
    done
    if [ -n "$failed" ]; then
        echo "Error: $failed." >&2
        return 1
    fi
    case "$tar_status" in
        0) return 0 ;;
        1) tar --version 2>/dev/null | grep -q 'GNU tar' && return 3 ;;
    esac
    echo "Error: tar exited with status $tar_status." >&2
    return 1
}

# Print the numbered parts of a 7z or zip set, NUL-separated and in order: $1 followed by
# $2 digits (name.7z.001, ...; name.z01, ...), then by one digit more once those run out
# (name.7z.1000, name.z100, ...), and so on while there are any
numbered_parts() {
    local digits="" i f found nullglob_was LC_ALL=C
    for ((i = 0; i < $2; i++)); do
        digits="$digits[0-9]"
    done
    shopt -q nullglob && nullglob_was=true || nullglob_was=false
    shopt -s nullglob
    while :; do
        found=false
        for f in "$1"$digits; do
            found=true
            printf '%s\0' "$f"
        done
        [ "$found" = true ] || break
        digits="$digits[0-9]"
    done
    [ "$nullglob_was" = true ] || shopt -u nullglob
}

# Print the size in bytes of file $1 (? if it cannot be read)
file_size() {
    local n
    # wc may print a count before it fails to read the whole file
    n=$({ wc -c < "$1"; } 2>/dev/null) || n=""
    n=${n//[!0-9]/}
    echo "${n:-?}"
}

# Write parts list $1: for each part named in the other arguments, its name, a space and its
# size. Fails if the list cannot be written.
write_parts_list() {
    local list="$1" f
    shift
    {
        for f in "$@"; do
            echo "$(shown "$f") $(file_size "$f")" || return 1
        done
    } > "$list"
}

# Print the total size of the parts in parts list $1 (lines of a name, a space and its size,
# the name perhaps with spaces) and their count: the total is n/a when a line has no size,
# and printed whole (older mawk prints 5e+09 for a large total)
parts_total() {
    awk '$NF !~ /^[0-9]+$/ { bad = 1 } { total += $NF }
        END { if (bad || NR == 0) print "n/a", NR; else printf "%.0f %d\n", total, NR }' "$1" 2>/dev/null
}

# Write the names given (after tool $1, zip or 7z, and list file $2) to list file $2, a name
# a line, which zip reads with -@ on stdin and 7z as @$2 (with -scsUTF-8), so that a long
# list does not pass ARG_MAX (#62). seven_zip_files gets the names the list would change, for
# the command line:
# - for both, a name with a carriage return or a line break (7z splits the line there, and
#   zip drops it), and - (zip reads stdin for it);
# - for 7z, a name with a space, tab or quote at either end (it trims them, and the quotes
#   around a line), or a U+FEFF or U+FFFE (p7zip rejects the list); and one that is not
#   UTF-8 (7-Zip cannot read it from a list). 7z finds a list name by encoding it in the
#   locale's character set, so one that is not ASCII stays off the list too unless the
#   locale's character set is UTF-8 or its name is C or POSIX (where 7-Zip uses UTF-8; a
#   named ASCII locale such as en_US.ASCII it does not), and 7z does not say Utf16=off
#   (p7zip 16.02 when its own locale is not UTF-8). Under Latin-1 a UTF-8 name would find
#   another file. iconv -c drops the bytes that are not UTF-8, and tr those not ASCII (also
#   without iconv), so the names they change are those.
# On the command line 7z reads -name as a switch and @name as a list file (p7zip has no --), so
# a name starting with - or @ is given as -i!name (as ./@dir/name it would be stored as name
# alone). zip reads -name as an option, and stores ./name without the ./.
# Each "7z a" gets -spd, or 7z would read a name holding * or ?, in the list or on the command
# line, as a pattern and add the other files it matches (#108).
# p7zip still looks up a directory named like that as a pattern, and takes the first match, so
# that a?/f could be read from ab/f. It reads the names in the directory above, and compares
# them as they are, when it is also to look for a name with a * there: each such directory
# gets one, too long to exist. (Not for a path with .., whose directories p7zip opens as they
# are.) In a directory read that way, also for a file's name holding * or ?, any 7z leaves out
# a file it does not find without a word: see seven_zip_is_complete, which takes the number of
# names from $2.count. Elsewhere it refuses a file given as a and ./a. So with such a name in the
# run, the names are first made alike, and each is given once: one slash for several; no ./
# before a name alone or in a path through such a directory (7z would look in the directory
# again for it, and store ./a?/f as f); and on macOS in composed form (NFC), as p7zip compares
# them there, which opens the same files (perl may be told by the environment to read or write
# other than bytes). Other paths with ./ or ../ stay: see seven_zip_path_hint.
seven_zip_names() {
    local tool="$1" list="$2" f kept none about="" names=( )
    shift 2
    seven_zip_files=( )
    if [ "$tool" = 7z ]; then
        about=$($seven_zip_env 7z </dev/null 2>/dev/null)
        echo $# > "$list.count" || return 1
    fi
    if [ "$tool" = 7z ] && printf '%s\n' "$@" | LC_ALL=C grep '[*?]' >/dev/null; then
        printf '%s\n' "$@" | LC_ALL=C sed -e 's|//*|/|g' -e 's|^\(\./\)\{1,\}\([^/]*\)$|\2|' \
            -e '/[*?].*\//!b' -e ':a' -e 's|/\./|/|' -e 'ta' -e 's|^\./||' > "$list.names" || return 1
        if [ "$(uname)" = Darwin ] && env -u PERL5OPT -u PERL_UNICODE -u PERLIO perl -MUnicode::Normalize -ne '
                my $name = $_;
                if (utf8::decode($name)) { $name = NFC($name); utf8::encode($name); $_ = $name }
                print' < "$list.names" > "$list.nfc" 2>/dev/null; then
            # Some volumes (HFS+) keep two forms of a name as two files, which 7z cannot both
            # be given: only two forms of one file (with one name) may become one. By its path,
            # as a GNU stat may come first in PATH.
            LC_ALL=C awk 'NR == FNR { raw[FNR] = $0; next }
                !($0 in first) { first[$0] = raw[FNR]; next }
                first[$0] != raw[FNR] { print first[$0]; print raw[FNR] }' \
                "$list.names" "$list.nfc" > "$list.twins" || return 1
            while { IFS= LC_ALL=C read -r f && IFS= LC_ALL=C read -r kept; } 2>/dev/null; do
                if ! [ "$f" -ef "$kept" ] || [ "$(/usr/bin/stat -f %l -- "$f" 2>/dev/null)" != 1 ]; then
                    echo "Error: 7z cannot archive two files whose names differ only in how an accent is stored:"
                    printf '   %s\n' "$(paste_quote "$f")" "$(paste_quote "$kept")"
                    return 1
                fi
            done < "$list.twins" || return 1
            mv -f "$list.nfc" "$list.names" || return 1
            rm -f "$list.twins"
        fi
        LC_ALL=C awk '!($0 in seen) { seen[$0]; print }' "$list.names" > "$list.once" || return 1
        while { IFS= LC_ALL=C read -r f; } 2>/dev/null; do
            names+=("$f")
        done < "$list.once" || return 1
        echo ${#names[@]} > "$list.count" || return 1
        set -- "${names[@]}"
        rm -f "$list.names" "$list.nfc" "$list.once"
        if [[ "$about" == *p7zip* ]]; then
            printf '%s\n' "$@" | LC_ALL=C awk -F/ '
                /^\.\.\// || /\/\.\.\// { next }
                { dir = ""
                  for (i = 1; i < NF; i++) {
                      if ($i ~ /[*?]/ && !(dir in seen)) { seen[dir]; print dir }
                      dir = dir $i "/"
                  } }' > "$list.dirs" || return 1
            printf -v none '*%0300d' 0
            names=( )
            while { IFS= LC_ALL=C read -r f; } 2>/dev/null; do
                names+=("$f$none")
            done < "$list.dirs" || return 1
            set -- "$@" "${names[@]}"
            rm -f "$list.dirs"
        fi
    fi
    printf '%s\0' "$@" > "$list.all" || return 1
    local utf8_list=false
    if [ "$tool" = 7z ] && [[ "$about" != *Utf16=off* ]]; then
        case "$(locale charmap 2>/dev/null)" in
            UTF-8|utf8) utf8_list=true ;;
        esac
        case "$(locale 2>/dev/null | sed -n 's/^LC_CTYPE=//p' | tr -d '"')" in
            C|POSIX) utf8_list=true ;;
        esac
    fi
    if [ "$tool" = zip ]; then
        : > "$list.kept"
    elif [ "$utf8_list" = true ] && command -v iconv >/dev/null 2>&1; then
        iconv -c -f UTF-8 -t UTF-8 < "$list.all" > "$list.kept" 2>/dev/null
    else
        LC_ALL=C tr -d '\200-\377' < "$list.all" > "$list.kept" || return 1
    fi
    for f in "$@"; do
        IFS= read -r -d '' kept <&4 || kept=""
        [ "$tool" = zip ] && kept=$f
        case "$f" in
            -|*$'\r'*|*$'\n'*) kept="" ;;
        esac
        if [ "$tool" = 7z ]; then
            case "$f" in
                [[:space:]\"]*|*[[:space:]\"]|*$'\xef\xbb\xbf'*|*$'\xef\xbf\xbe'*) kept="" ;;
            esac
        fi
        if [ "$kept" = "$f" ]; then
            printf '%s\n' "$f" >&5 || return 1
        else
            case "$f" in
                -*|@*) [ "$tool" = 7z ] && f="-i!$f" || f="./$f" ;;
            esac
            seven_zip_files+=("$f")
        fi
    done 4< "$list.kept" 5> "$list" || return 1
    rm -f "$list.all" "$list.kept"
}

# Write the names given (after list file $1) to list file $1, each ended by a NUL, for tar
# --null -T, so that a long list does not pass ARG_MAX. GNU tar and bsdtar read every name
# there as it is: with --null neither reads a name as an option (-C), and GNU tar is given
# --no-unquote before it (see tar_create_opts).
tar_names() {
    local list="$1"
    shift
    printf '%s\0' "$@" > "$list"
}

# Run a command that has no controlling terminal (see no_terminal), in a job (see start_job).
# The command records its PID in $untied_file while it is still in the job's process group, and
# only then starts its own session, where the PID is also its process group. So once stop_job
# has emptied the job's group, a command that left it is always recorded. Exits 125 when the
# PID cannot be recorded, and the command does not run.
run_untied() {
    if [ ${#no_terminal[@]} -eq 0 ]; then
        "$@"
        return
    fi
    /bin/sh -c 'echo "$$" > "$1" || exit 125; shift; exec "$@"' \
        sh "$untied_file" "${no_terminal[@]}" "$@"
    local status=$?
    # (its stdin may still hold a password)
    rm -f "$untied_file" </dev/null
    return $status
}

# In a job: run 7z with the arguments after $1, with the password on its stdin $1 times (0: an
# empty stdin) and its errors in its output
seven_zip_fed() {
    local times="$1"
    shift
    feed_password "$times" | run_untied $seven_zip_env 7z "$@" 2>&1
}

# Fill the array named $1 with the command that encrypts a split tar archive on a pipe, as
# --encrypt asks (gpg reads a password on file descriptor 3, or encrypts for --recipient;
# openssl reads it on file descriptor 3), or leave it empty
split_encrypt_command() {
    local -a cmd=( )
    case "$encrypt_method" in
        gpg)
            if [ ${#recipients[@]} -gt 0 ]; then
                cmd=(gpg --batch --encrypt)
                local r
                for r in "${recipients[@]}"; do
                    cmd+=(--recipient "$r")
                done
            else
                cmd=(gpg --symmetric --cipher-algo AES256 --batch --passphrase-fd 3)
                if gpg --dump-options 2>/dev/null | grep -qx -- '--pinentry-mode'; then
                    cmd+=(--pinentry-mode loopback)
                fi
            fi
            cmd+=(--output -)
            ;;
        openssl)
            cmd=(openssl enc -aes-256-cbc -salt -pbkdf2 -pass fd:3)
            ;;
    esac
    eval "$1=(\"\${cmd[@]}\")"
}

# Compress stdin to stdout with command $1 (a command and its options), or copy it
split_compress() {
    if [ -n "$1" ]; then
        $1
    else
        cat
    fi
}

# Encrypt stdin to stdout with the command given (from split_encrypt_command), the password
# on file descriptor 3, or copy it when no command is given
split_encrypt() {
    if [ $# -eq 0 ]; then
        cat
    elif [ "$1" = gpg ] && [ ${#recipients[@]} -gt 0 ]; then
        "$@"
    else
        "$@" 3< <(feed_password)
    fi
}

# Print the command that decrypts joined split archive $1 into file $2, as --encrypt
# encrypted it, or nothing when it is not encrypted
decrypt_command() {
    case "$encrypt_method" in
        gpg) echo "gpg --decrypt --output $(paste_quote "$2") $(paste_quote "$1")" ;;
        openssl) echo "openssl enc -d -aes-256-cbc -pbkdf2 -in $(paste_quote "$1") -out $(paste_quote "$2")" ;;
    esac
}

# Put the files to archive that zip leaves out, with a warning, in zip_skipped: FIFOs and
# devices, also given through a link. The others go in zip_files, also a socket, on which zip
# fails.
sort_zip_files() {
    local f
    zip_files=( ) zip_skipped=( )
    for f in "${FILTERED_FILES[@]}"; do
        if [ -p "$f" ] || [ -c "$f" ] || [ -b "$f" ]; then
            zip_skipped+=("$f")
        else
            zip_files+=("$f")
        fi
    done
}

# Name the files in zip_skipped, if any
report_zip_skipped() {
    local f
    [ ${#zip_skipped[@]} -gt 0 ] || return 0
    echo "⚠️  zip cannot store a FIFO or a device. Left out of the archive:"
    for f in "${zip_skipped[@]}"; do
        printf '   %s\n' "$(paste_quote "$f")"
    done
}

# Check that zip archive $1, as zip made it, has an entry for every file to archive. zip looks
# at a file again after -MM has matched it, and leaves one that went away in between out
# without a word. A file given twice is stored once, also when given as - and ./- (other names
# given with and without ./ zip refuses).
zip_is_complete() {
    local expected stored status=0
    sort_zip_files
    expected=$(set -o pipefail; printf '%s\n' "${zip_files[@]}" | LC_ALL=C sed 's|^\./||' | LC_ALL=C sort -u | wc -l) || expected=""
    stored=$(set -o pipefail; zip -sf "$1" </dev/null 2>/dev/null | LC_ALL=C sed -n 's/^Total \([0-9][0-9]*\) entr.*/\1/p' | tail -1) || stored=""
    if [ -z "$stored" ]; then
        stored=$(split_zip_count "$1") || status=$?
    fi
    # (only now: bash 3.2 keeps what it could not write, on a full disk, and adds it to the output
    # of the next command substitution. So the counts must also be numbers.)
    report_zip_skipped
    if [ "$status" -eq 2 ]; then
        echo "Error: zip wrote a wrong part number in this split zip, so 7z could not open it."
        echo "   This depends on where the last part starts: try another --split-size."
        return 1
    elif [[ ! "$expected" =~ ^[[:space:]]*[0-9]+$ || ! "$stored" =~ ^[0-9]+$ ]]; then
        echo "Error: Could not count the files in the zip archive."
        return 1
    elif [ "$stored" -lt "$expected" ]; then
        echo "Error: zip left $((expected - stored)) of $((expected)) files out of the archive."
        return 1
    fi
}

# Print the number in the bytes given, the lowest first
little_endian() {
    local i n=0
    for ((i = $#; i > 0; i--)); do
        n=$((n * 256 + ${!i}))
    done
    echo "$n"
}

# Print how many entries split zip $1 has, from its end record: the last 22 bytes, as zip writes
# no comment after it. Returns 2 when the record gives a wrong number for the part it is in,
# which zip writes when only the end records fall in the last part (no 7z opens such a set),
# and 1 when the record does not agree with the parts in another way.
# This is for the good sets zip -sf fails on: when the first header of the list of files (the
# central directory) does not fit in a part, zip starts the next part with it, but records the
# end of the part before (#142).
# With more than 65,535 files, or an offset of 4 GB, the numbers are in a zip64 record (56
# bytes). zip writes it before its locator (20 bytes) and the end record, all in one part.
split_zip_count() {
    local f size parts=( ) end e last first entries length offset after=22 left=0 i header
    while IFS= read -r -d '' f; do
        parts+=("$f")
    done < <(numbered_parts "${1%.zip}.z" 2)
    last=${#parts[@]}
    [ "$last" -gt 0 ] || return 1
    parts+=("$1")
    end=( $(tail -c 98 2>/dev/null < "$1" | od -An -v -tu1) )
    e=$((${#end[@]} - 22))
    [ "$e" -ge 0 ] && [ "${end[*]:e:4}" = "80 75 5 6" ] || return 1
    [ "$(little_endian "${end[@]:e + 4:2}")" -eq "$last" ] || return 2
    if [ "$e" -eq 76 ] && [ "${end[*]:56:4}" = "80 75 6 7" ]; then
        [ "${end[*]:0:4}" = "80 75 6 6" ] || return 1
        [ "$(little_endian "${end[@]:16:4}")" -eq "$last" ] || return 2
        first=$(little_endian "${end[@]:20:4}") entries=$(little_endian "${end[@]:32:8}")
        length=$(little_endian "${end[@]:40:8}") offset=$(little_endian "${end[@]:48:8}") after=98
    else
        first=$(little_endian "${end[@]:e + 6:2}") entries=$(little_endian "${end[@]:e + 10:2}")
        length=$(little_endian "${end[@]:e + 12:4}") offset=$(little_endian "${end[@]:e + 16:4}")
    fi
    # The list must end where the end records start. Its first header must be at the recorded
    # offset or, when that is the end of a part, at the start of the next part.
    for ((i = first; i <= last; i++)); do
        size=$(file_size "${parts[i]}")
        [ "$size" != "?" ] || return 1
        left=$((left + size))
    done
    [ $((left - offset)) -eq $((length + after)) ] || return 1
    header=( $({ tail -c +$((offset + 1)) "${parts[first]}"; [ "$first" -eq "$last" ] || cat "${parts[first + 1]}"; } 2>/dev/null | head -c 4 | od -An -v -tu1) )
    [ "${header[*]}" = "80 75 1 2" ] || return 1
    echo "$entries"
}

# Check in the output of "7z a", file $1, that 7z found every file to archive: $2 has their
# number. It can leave one out and still exit 0 (see seven_zip_names). It prints how many it
# found after "Scanning the drive:", as "1 file, 2 bytes" or "1 folder, 3 files, 2 bytes".
seven_zip_is_complete() {
    local expected found
    expected=$(tr -cd 0-9 < "$2" 2>/dev/null)
    found=$(LC_ALL=C awk '
        scanned && /^([0-9]+ folders?, )?[0-9]+ files?, / { sub(/^[0-9]+ folders?, /, ""); print $1; exit }
        /^Scanning the drive/ { scanned = 1 }' "$1" 2>/dev/null)
    if [ -z "$expected" ] || [ -z "$found" ]; then
        echo "Error: Could not count the files 7z archived."
        return 1
    elif [ "$found" -lt "$expected" ]; then
        echo "Error: 7z left $((expected - found)) of $((expected)) files out of the archive."
        echo "   Beside a name holding * or ?, some 7z versions do not find a file given through a"
        echo "   symlink to a directory, or in another letter case: give its real path."
        return 1
    fi
}

# Function to create split archive (as a job, see start_job)
create_split_archive() {
    # (macOS's tar leaves a temporary file there when it is stopped)
    export TMPDIR="$run_dir"
    local output="$1"
    local split_size="$2"
    shift 2
    local input_files
    input_files=("$@")
    echo "📦 Creating split archive..."
    echo "   • Split size: $split_size"

    # Check for required tools
    if [[ "$output" == *.zip ]]; then
        if ! command -v zip >/dev/null 2>&1; then
            echo "Error: 'zip' is required for split zip archives. Please install it."
            return 1
        fi
    elif [[ "$output" == *.7z ]]; then
        if ! command -v 7z >/dev/null 2>&1; then
            echo "Error: '7z' is required for split 7z archives. Please install it."
            return 1
        fi
    else
        if ! command -v split >/dev/null 2>&1; then
            echo "Error: 'split' is required for split tar archives. Please install it."
            return 1
        fi
    fi

    # Convert split size to bytes for tar
    local size_bytes
    if [[ "$split_size" =~ ^[0-9]+[KMG]$ ]]; then
        local unit=${split_size: -1}
        local size=${split_size%?}
        case "$unit" in
            K) size_bytes=$((size * 1024)) ;;
            M) size_bytes=$((size * 1024 * 1024)) ;;
            G) size_bytes=$((size * 1024 * 1024 * 1024)) ;;
        esac
    else
        echo "Error: Invalid split size format. Use K, M, or G suffix (e.g., 100M, 1G)"
        return 1
    fi

    # Trap for cleanup on failure
    cleanup_split_parts() {
        echo "Cleaning up split parts..."
        rm -f "$output"* 2>/dev/null
    }
    trap cleanup_split_parts ERR

    local split_success=false pipe_status=0
    # The names go to zip, 7z and tar in a list file (see seven_zip_names and tar_names). A
    # split zip is always made by zip -s, and a split 7z by 7z. With -MM, zip fails when a
    # file it is given is gone; without it, it leaves the file out and exits 0.
    local names_list="$run_dir/names.lst" tar_list="$run_dir/tar.lst"
    if [[ "$output" == *.zip || "$output" == *.7z ]] \
        && ! seven_zip_names "${output##*.}" "$names_list" "${input_files[@]}"; then
        echo "Error: Could not write the list of files to archive."
    elif [[ "$output" == *.zip ]]; then
        show_command "Creating split ZIP archive" zip -MM -s "$split_size" -@ "$output" "${seven_zip_files[@]}" "<" "$names_list"
        if zip -MM -s "$split_size" -@ "$output" "${seven_zip_files[@]}" < "$names_list" \
            && zip_is_complete "$output"; then
            split_success=true
        fi
    elif [[ "$output" == *.7z ]] && have_password; then
        # As for an unsplit 7z: -p with no value reads the password, then its confirmation,
        # from stdin, and a 7z with no terminal reads stdin (see no_terminal)
        show_command "Creating split 7z archive (password on stdin)" "${no_terminal[@]}" $seven_zip_env 7z a -sae -t7z -spf2 -spd -scsUTF-8 -p -mhe=on -mx="$compression_level" -v"$split_size" "$output" "${seven_zip_files[@]}" "@$names_list"
        if feed_password 2 | run_untied $seven_zip_env 7z a -sae -t7z -spf2 -spd -scsUTF-8 -p -mhe=on -mx="$compression_level" -v"$split_size" "$output" "${seven_zip_files[@]}" "@$names_list"; then
            split_success=true
        fi
    elif [[ "$output" == *.7z ]]; then
        show_command "Creating split 7z archive" $seven_zip_env 7z a -sae -t7z -spf2 -spd -scsUTF-8 -mx="$compression_level" -v"$split_size" "$output" "${seven_zip_files[@]}" "@$names_list"
        if $seven_zip_env 7z a -sae -t7z -spf2 -spd -scsUTF-8 -mx="$compression_level" -v"$split_size" "$output" "${seven_zip_files[@]}" "@$names_list"; then
            split_success=true
        fi
    elif ! tar_names "$tar_list" "${input_files[@]}"; then
        echo "Error: Could not write the list of files to archive."
    else
        local compression_cmd=""
        if [[ "$output" == *.gz ]]; then
            compression_cmd="gzip -c"
        elif [[ "$output" == *.bz2 ]]; then
            compression_cmd="bzip2 -c"
        elif [[ "$output" == *.xz ]]; then
            compression_cmd="xz -c"
        fi
        # Encrypt the stream before it is split, so that every part is encrypted (encrypting
        # the first part afterwards would leave the rest readable). The password goes to gpg
        # or openssl on file descriptor 3, as stdin carries the archive.
        local encrypt_cmd=( ) compress_name="${compression_cmd%% *}"
        split_encrypt_command encrypt_cmd
        local shown_stages=( tar -cf - "${tar_create_opts[@]}" --null -T "$tar_list" )
        [ -n "$compression_cmd" ] && shown_stages+=( "|" $compression_cmd )
        [ ${#encrypt_cmd[@]} -gt 0 ] && shown_stages+=( "|" "${encrypt_cmd[@]}" )
        shown_stages+=( "|" split -b "$split_size" - "$output." )
        show_command "Creating split tar archive" "${shown_stages[@]}"
        ( tar -cf - "${tar_create_opts[@]}" --null -T "$tar_list" | split_compress "$compression_cmd" \
            | split_encrypt "${encrypt_cmd[@]}" | split -b "$split_size" - "$output."
          # (split_compress and split_encrypt run cat when there is nothing to do)
          pipeline_status "tar ${compress_name:-cat} ${encrypt_cmd[0]:-cat} split" \
            "${PIPESTATUS[@]}" ) && pipe_status=0 || pipe_status=$?
        case "$pipe_status" in
            0|3) split_success=true ;;
        esac
        # (Even an empty tar archive has a first part)
        if $split_success && ! { [ -s "${output}.aa" ] && mv "${output}.aa" "$output" \
            && [ -s "$output" ] && [ ! -e "${output}.aa" ]; }; then
            echo "Error: The first part of the archive is missing, empty or could not be renamed."
            split_success=false
        fi
    fi

    if ! $split_success; then
        echo "Error: Failed to create split archive."
        cleanup_split_parts
        trap - ERR
        return 1
    fi
    trap - ERR

    # List all split parts
    if [ "$pipe_status" -eq 3 ]; then
        echo "⚠️  Split archive created, but tar reported a problem with the files (see above). Parts:"
    else
        echo "✅ Split archive created successfully. Parts:"
    fi
    local parts=( )
    shopt -s nullglob
    # Add main file
    if [ -f "$output" ]; then
        parts+=("$output")
    fi
    # Add split parts based on archive type
    if [[ "$output" == *.7z ]]; then
        while IFS= read -r -d '' f; do
            parts+=("$f")
        done < <(numbered_parts "$output." 3)
    elif [[ "$output" == *.zip ]]; then
        # zip names the parts after the archive without .zip: name.z01, name.z02, ...
        while IFS= read -r -d '' f; do
            parts+=("$f")
        done < <(numbered_parts "${output%.zip}.z" 2)
    else
        while IFS= read -r -d '' f; do
            parts+=("$f")
        done < <(tar_split_parts "$output")
    fi
    shopt -u nullglob
    if [ ${#parts[@]} -eq 0 ]; then
        echo "Error: The split archive has no parts."
        return 4
    fi
    for f in "${parts[@]}"; do
        size=$(file_size "$f")
        if [ ! -s "$f" ]; then
            echo "   ⚠️  $(shown "$f") (empty!)"
        else
            echo "   $(shown "$f") ($(human_readable_size "$size"))"
        fi
    done
    # Write split parts file
    parts_file="${output}.parts.txt"
    if ! write_parts_list "$parts_file" "${parts[@]}"; then
        echo "❌ Could not write the split parts list $(shown "$parts_file")."
        return 4
    fi
    echo "ℹ️  Split parts list saved to: $(shown "$parts_file")"

    # If --hash is set, generate a SHA256 hash for each part
    if [ "$hash_output" = true ]; then
        parts_hash_file="${output}.parts.sha256"
        : > "$parts_hash_file"
        for f in "${parts[@]}"; do
            if ! sha256_line "$f" >> "$parts_hash_file"; then
                echo "❌ Could not hash $(shown "$f")."
                return 4
            fi
        done
        echo "⚠️  SHA256 hashes for split parts saved to: $(shown "$parts_hash_file")"
        if [[ "$output" == *.7z || "$output" == *.zip ]]; then
            echo "⚠️  These hashes are for individual parts. To check the whole set, run: $(split_open_command "$output" | sed 's/^7z x -spd /7z t -spd /')"
        else
            echo "⚠️  These hashes are for individual parts, not the reassembled archive. To verify the full archive, reassemble all parts and hash the combined file."
        fi
    fi

    # Warn if any part is missing or empty
    local missing=false
    for f in "${parts[@]}"; do
        if [ ! -s "$f" ]; then
            echo "   ⚠️  Warning: $(shown "$f") is empty!"
            missing=true
        fi
    done
    if [ "$missing" = true ]; then
        echo "⚠️  Warning: Some split parts are missing or empty. Archive may be incomplete."
    fi

    # Print reassembly instructions
    echo ""
    echo "To reassemble and verify your split archive:"
    echo "   $(split_open_command "$output" "$(join_target "$output")")"
    if [[ "$output" == *.7z ]]; then
        echo "   (Make sure all .7z.0* parts are present in the same directory)"
    elif [[ "$output" == *.zip ]]; then
        echo "   (Make sure all .z01, .z02, ... parts are present in the same directory;"
        echo "   unzip cannot read a split zip)"
        local old_note
        old_note=$(old_7z_note "$output") && echo "   ⚠️  $old_note"
        if ! command -v 7z >/dev/null 2>&1; then
            echo "   7z is not installed here: install 7-Zip (p7zip) wherever you extract it."
        fi
    elif [ -n "$(decrypt_command x y)" ]; then
        echo "   $(decrypt_command "$(join_target "$output")" "$(join_target "$output").decrypted")"
        echo "   $(tar_test_command "$output" "$(join_target "$output").decrypted")"
    else
        echo "   $(tar_test_command "$output" "$(join_target "$output")")"
    fi
    # p7zip opens every part at once, and a shell's limit can be as low as 256 (macOS)
    if [[ "$output" == *.7z || "$output" == *.zip ]] && [ ${#parts[@]} -gt 200 ]; then
        echo "   (If 7z cannot open this many parts, first run: ulimit -Sn $((${#parts[@]} + 100)))"
    fi
    echo ""

    # After split archive creation, if 7z and --verify, run 7z t on the first part:
    if [[ "$output" == *.7z ]] && [ "$verify" = true ]; then
        first_part="${output}.001"
        if [ -f "$first_part" ]; then
            echo "🔍 Verifying 7z split archive using: ${seven_zip_env:+$seven_zip_env }$(split_open_command "$output" | sed 's/^7z x -spd /7z t -spd /')"
            if have_password; then
                run_untied $seven_zip_env 7z t -spd "$first_part" < <(feed_password)
            else
                $seven_zip_env 7z t -spd "$first_part" </dev/null
            fi
            if [ $? -eq 0 ]; then
                echo "✅ 7z split archive verified successfully."
            else
                echo "❌ 7z split archive verification failed."
                return 4
            fi
        fi
    fi

    # 0, or 3 when tar warned, as pipeline_status describes (4: listing or checking the parts
    # failed)
    return "$pipe_status"
}

# Version and help flags (exit early)
if [[ "$1" == "--version" || "$1" == "-v" ]]; then
  echo "fancy-tar $VERSION"
  exit 0
fi
if [[ "$1" == "--help" || "$1" == "-h" ]]; then
  show_help
fi
# Self-test flag (exit early)
if [[ "$1" == "--self-test" && -z "$FANCY_TAR_SELFTEST" ]]; then
  export FANCY_TAR_SELFTEST=1
  echo "🧪 Running comprehensive self-test..."
  # Get absolute path to this script
  SCRIPT_PATH="$(realpath "$0")"

  # Create temporary test directory
  tmpdir=$(mktemp -d)

  # Ensure cleanup on script exit (including errors)
  cleanup() {
    rm -rf "$tmpdir"
  }
  trap cleanup EXIT

  cd "$tmpdir"

  # Create test files
  echo "Test content 1" > file1.txt
  echo "Test content 2" > file2.txt
  echo "Test content 3" > file3.txt

  # Store full paths
  TMPFILE1="$tmpdir/file1.txt"
  TMPFILE2="$tmpdir/file2.txt"
  TMPFILE3="$tmpdir/file3.txt"

  TESTS=0
  FAILS=0

  run_test() {
    desc="$1"
    shift
    out="$tmpdir/out$TESTS"
    echo "[Test $((++TESTS))] $desc"

    # stdin is never a terminal here, and every encryption case gives its password, so a
    # case never prompts and the self-test never waits for input
    local status=0
    "$SCRIPT_PATH" "$@" -o "$out" </dev/null || status=$?

    # The run succeeded and wrote its output (with whatever extension it adds)
    if [ "$status" -eq 0 ] && ls "$out"* 1> /dev/null 2>&1; then
      echo "   ✅ Passed"
    else
      echo "   ❌ Failed"
      FAILS=$((FAILS+1))
    fi
  }

  # Run tests
  run_test "Basic tar.gz" "$TMPFILE1"
  run_test "No compression tar" -n "$TMPFILE2"
  run_test "ZIP archive" --zip "$TMPFILE3"
  run_test "ZIP with password" --zip --password=self-test "$TMPFILE3"
  run_test "7z archive" --7z "$TMPFILE1"
  run_test "7z with password" "$TMPFILE2" --7z --password=self-test
  run_test "7z with password and manifest" "$TMPFILE2" --7z --password=self-test --manifest txt
  run_test "Hash generation" --hash "$TMPFILE2"
  run_test "OpenSSL encryption" --encrypt=openssl --password=self-test "$TMPFILE1"
  run_test "GPG symmetric encryption" --encrypt=gpg --password=self-test "$TMPFILE1"
  run_test "Tree view + no-recursion" --tree --no-recursion "$TMPFILE1" "$TMPFILE2"

  echo ""
  echo "🧪 Self-test summary: $((TESTS - FAILS)) passed, $FAILS failed"
  exit $FAILS
fi

# Function to get compression display string
get_compression_display() {
    local tool="$1"
    case "$tool" in
        pigz) echo "pigz (.tar.gz)" ;;
        gzip) echo "gzip (.tar.gz)" ;;
        bzip2) echo "bzip2 (.tar.bz2)" ;;
        pbzip2|lbzip2) echo "$tool (.tar.bz2)" ;;
        xz) echo "xz (.tar.xz)" ;;
        pxz) echo "pxz (.tar.xz)" ;;
        *) echo "$tool" ;;
    esac
}

# Default values
output=""
output_given=false
# GNU tar reads a backslash in a file name given to it as an escape (--unquote, its
# default), so d\\e.txt would be stored as d\e.txt; bsdtar takes names as they are
tar_create_opts=()
tar --version 2>/dev/null | grep -q 'GNU tar' && tar_create_opts=(--no-unquote)
input_files=()
use_zip=false
use_7z=false
no_recurse=false
show_tree=false
password=""
key_file=""
verify=false
split_size=""
compression_level="5"  # Default 7z compression level (0-9)
force_compression_tool=""  # User-specified compression tool
gzip=true             # Enable compression by default
encrypt_method=""
hash_output=false
open_after=false
compression_tool=""  # Will be set after argument parsing
force_overwrite=false
manifest_format=""

# Set no_prompt to true by default in non-interactive mode
if [ ! -t 0 ]; then
    no_prompt=true
else
    no_prompt=false
fi

# The terminal's settings from before a password prompt turned echo off, to put back if the run
# ends there (see restore_terminal)
stty_settings=""

# Write the manifest of archive $1 in format $2 to file $3 (in a job, see start_job)
write_manifest() {
    local archive="$1"
    local format="$2"
    local manifest_file="$3"
    local split_parts_file="${archive}.parts.txt"
    local tempdir built wrote=true unreadable=0 old_note
    # Work next to the archive (in the private staging directory, in a run), or in run_dir
    tempdir=$(mktemp -d "$(dirname -- "$archive")/.manifest.XXXXXX" 2>/dev/null) \
        || tempdir=$(mktemp -d "$run_dir/manifest.XXXXXX") || return 1
    # The manifest is built in tempdir and copied to $manifest_file in one write. A failed
    # write to either (a full disk, say) fails the function.
    built="$tempdir/manifest"

    # Read by the format that was built, which the name need not show (--zip -o name.tar is
    # a zip). A split set is read whole, by the format create_split_archive picked from its
    # name: 7z reads a 7z set from its first volume and a zip set (unzip cannot), and the
    # parts of a tar set are read in turn, through tar_read (nothing is joined on disk).
    local kind read="$archive" split_tar=false decompress=cat
    case "$(verify_kind)" in
        zip|7z) kind=$(verify_kind) ;;
        *) kind=tar ;;
    esac
    if [ -n "$split_size" ]; then
        case "$archive" in
            *.7z) kind=7z; read="$archive.001" ;;
            *.zip) kind=7z ;;
            *)
                kind=tar
                split_tar=true
                # create_split_archive compressed it by its name, as GNU tar cannot tell from a
                # pipe
                case "$archive" in
                    *.gz) decompress="gzip -dc" ;;
                    *.bz2) decompress="bzip2 -dc" ;;
                    *.xz) decompress="xz -dc" ;;
                esac
                ;;
        esac
    fi
    # Run tar in mode $1 (-t, -tv, -xO...) on the archive, with the options and names that
    # follow: the file, or a split set's parts in turn on stdin ("-f -"), decompressed. It
    # fails if tar does, if the parts cannot be found or read or if the decompressor fails: the
    # stream would just end early, which tar need not notice. (For an unsplit archive tar sees
    # to the decompressor itself.) A listing reads the stream to its end, so that no command before
    # tar stops for want of a reader. tar -xO may stop once it has its member (status 100
    # here): it needed nothing of the rest, so how the others then ended does not matter.
    tar_read() {
        local mode="$1" status=0 IFS=' '
        shift
        if [ "$split_tar" = true ]; then
            {
                local part
                set -o pipefail
                cat "$archive" && tar_split_parts "$archive" | while IFS= read -r -d '' part; do
                    cat "$part" || exit
                done
            } | $decompress | (
                # (a subshell, for exit: bash with lastpipe set runs a { } here in this shell)
                tar "$mode" -f - "$@" || status=1
                if [[ "$mode" == -t* ]]; then
                    cat >/dev/null
                elif [ "$status" -eq 0 ] && [ "$(head -c 1 | wc -c)" -eq 1 ]; then
                    status=100
                fi
                exit "$status"
            )
            case "${PIPESTATUS[*]}" in
                '0 0 0'|*' 100') return 0 ;;
                *) return 1 ;;
            esac
        fi
        tar "$mode" -f "$read" "$@"
    }

    # Set name to the name tar's listing shows as $1, as stored: the listing (bsdtar's, or GNU
    # tar's with --quoting-style=escape) writes a backslash as \\, a tab, newline and the like
    # as \t, \n..., and any other byte it cannot print as \ooo, always three digits. (Not
    # printf %b, which reads \0015 as one byte, 015, where tar means \001 then 5.)
    tar_name() {
        local shown="$1" c k octal='^(\\[0-7][0-7][0-7])+'
        name=""
        if [[ "$shown" != *'\'* ]]; then
            name=$shown
            return
        fi
        for ((k = 0; k < ${#shown}; k++)); do
            c=${shown:k:1}
            if [ "$c" = '\' ]; then
                if [[ "${shown:k}" =~ $octal ]]; then
                    # (several at once, as in the C locale a name in another script is made of
                    # them; bash cannot match it when tar shows part of a character as it is)
                    printf -v c "${BASH_REMATCH[0]}"
                    k=$((k + ${#BASH_REMATCH[0]} - 1))
                elif [[ "${shown:k+1:3}" =~ ^[0-7]{3}$ ]]; then
                    printf -v c "\\${shown:k+1:3}"
                    k=$((k + 3))
                elif [[ "${shown:k+1:1}" == [abfnrtv] ]]; then
                    printf -v c "\\${shown:k+1:1}"
                    k=$((k + 1))
                else
                    c=${shown:k+1:1}
                    k=$((k + 1))
                fi
            fi
            name+=$c
        done
    }

    # One listing of the archive gives every row: m_path, m_csize (compressed size),
    # m_usize, m_type, m_attr and m_stamp, one entry per member, in archive order, and
    # m_link, the member a tar hard link names, and m_holds, the type of that member (a link to
    # a link: of the first). m_mark says how far the name of a zip's member
    # can be trusted: = exact, ? not exact (it gets no hash), ~ perhaps not exact (no hash only
    # if no member is found by it). inexact counts the ? and ~ ones, for the notice every
    # format gets, and name_note is the reason csvhash gives. The listings are kept in memory,
    # not written out.
    local m_path=( ) m_csize=( ) m_usize=( ) m_type=( ) m_attr=( ) m_stamp=( ) m_link=( ) m_mark=( ) m_holds=( )
    local inexact=0 no_name=0 name_note="name not exactly readable" mark
    local gnu_tar=false bsd_tar=false
    tar --version 2>/dev/null | grep -q 'GNU tar' && gnu_tar=true
    tar --version 2>/dev/null | grep -q bsdtar && bsd_tar=true
    local listed=true listing long line name n i
    if [ "$kind" = 7z ]; then
        # The technical listing (-slt; -spd: the archive's name is not a wildcard) gives each
        # entry a block of "Key = value" lines after the line of dashes (the block before it
        # is the archive). A solid 7z gives most files no packed size. Fields are separated
        # by \037 (unit separator): a tab is whitespace to read, which would merge the empty
        # fields. The name is on a line of its own: as the last field it would lose a \037 at
        # its end.
        # A 7z with a password has encrypted headers (-mhe=on): 7z reads the password from
        # stdin, kept off the terminal
        if have_password; then
            # (into memory: a file-size limit would cut a file short while 7z still exits 0)
            listing=$(feed_password | run_untied $seven_zip_env 7z l -slt -spd "$read" 2>/dev/null) || listed=false
        else
            listing=$($seven_zip_env 7z l -slt -spd "$read" </dev/null 2>/dev/null) || listed=false
        fi
        if [ "$listed" = true ]; then
            local size packed modified attr folder
            while { IFS=$'\037' LC_ALL=C read -r size packed modified attr folder \
                && IFS= LC_ALL=C read -r name; } 2>/dev/null; do
                m_path+=("$name")
                m_usize+=("${size:-0}")
                m_csize+=("${packed:-N/A}")
                m_attr+=("${attr:-N/A}")
                m_stamp+=("$modified")
                m_link+=("")
                if [ "$folder" = + ]; then
                    m_type+=(directory)
                elif [[ " $attr" == *" l"* ]]; then
                    m_type+=(symlink)
                else
                    m_type+=(file)
                fi
            done < <(printf '%s\n' "$listing" | awk -v OFS=$'\037' '
                function flush() { if (have) { print size, packed, modified, attr, folder; print path }; have = 0 }
                /^----------$/ { p = 1; next }
                !p { next }
                sub(/^Path = /, "") { flush(); have = 1; path = $0; size = packed = modified = attr = folder = ""; next }
                sub(/^Size = /, "") { size = $0; next }
                sub(/^Packed Size =( |$)/, "") { packed = $0; next }
                sub(/^Modified = /, "") { modified = $0; next }
                sub(/^Attributes = /, "") { attr = $0; next }
                sub(/^Folder = /, "") { folder = $0; next }
                END { flush() }')
            # 7z can list a name in a split zip that is not ASCII otherwise than zip stored it
            # (p7zip 16.02 in a UTF-8 locale gives caf\xe9.txt as café.txt, and 17.05 on macOS
            # splits an é in two). zip -sf gives the names as stored, in the same order, but may
            # show a control character as ^ and a letter (a tab as ^I), so those compare alike.
            # Where it cannot read the set, no name that is not ASCII is sure. zip stores no name
            # twice, so names listed alike are not exact, and a lookup could read the other one.
            if [[ "$archive" == *.zip ]]; then
                while read -r mark; do
                    m_mark+=("$mark")
                    [ "$mark" = "=" ] || inexact=$((inexact + 1))
                done < <(LC_ALL=C awk '
                    function plain(s) { gsub(/\^[@-_]|[\001-\037]/, "^", s); return s }
                    FILENAME == ARGV[1] { if (sub(/^  /, "")) { sub(/\/$/, ""); stored[++n] = $0 }; next }
                    { name[++m] = $0; seen[$0]++ }
                    END {
                        for (k = 1; k <= m; k++) {
                            if (seen[name[k]] > 1) print "?"
                            else if ((name[k] stored[k]) ~ /[\200-\377]/ && plain(name[k]) != plain(stored[k])) print "~"
                            else print "="
                        }
                    }' <(zip -sf "$read" </dev/null 2>/dev/null) <(printf '%s\n' "${m_path[@]}"))
                [ "${#m_mark[@]}" -eq "${#m_path[@]}" ] || listed=false
            fi
        else
            listed=false
        fi
    elif [ "$kind" = zip ]; then
        # The names come from -Z1, whole; the long listing (-Zl, -T for sortable times) gives
        # the rest of each entry on a line of its own, in the same order, between two header
        # lines and a totals line. Each line must end with its name.
        if listing=$($seven_zip_env unzip -Z1 "$read" 2>/dev/null) && long=$($seven_zip_env unzip -Zl -T "$read" 2>/dev/null); then
            while { IFS= LC_ALL=C read -r name; } 2>/dev/null; do
                m_path+=("$name")
            done < <(printf '%s\n' "$listing")
            n=${#m_path[@]}
            i=0
            while { IFS= LC_ALL=C read -r line; } 2>/dev/null; do
                [ "$i" -lt "$n" ] || break
                [[ "$line" == *" ${m_path[$i]}" ]] || { listed=false; break; }
                # mode version os size type compressed method yyyymmdd.hhmmss name (split
                # into words with globbing off: a name may hold * or ?)
                set -f
                set -- $line
                set +f
                m_attr+=("$1")
                m_usize+=("$4")
                m_csize+=("$6")
                m_stamp+=("${8:0:4}-${8:4:2}-${8:6:2} ${8:9:2}:${8:11:2}:${8:13:2}")
                m_link+=("")
                case "$1" in
                    d*) m_type+=(directory) ;;
                    l*) m_type+=(symlink) ;;
                    *) [[ "${m_path[$i]}" == */ ]] && m_type+=(directory) || m_type+=(file) ;;
                esac
                i=$((i + 1))
            done < <(printf '%s\n' "$long" | tail -n $((n + 1)) | head -n "$n")
            [ "$i" -eq "$n" ] || listed=false
            # unzip shows a control character in a name as ^ and a letter (a tab as ^I, as it
            # shows a name holding "^I"), and DEL, or a byte it cannot print, as ?. In a UTF-8
            # locale Linux's unzip turns DEL into the bytes C1 BF, which Debian's and Ubuntu's
            # shows as they are and Fedora's as ??; in an ASCII one Debian's shows DEL itself.
            # 7z lists such a name as stored, but breaks the line at a newline in it: a name 7z
            # gives is taken where unzip shows it the same way, in the same place. Where it
            # does not, or without 7z, the name keeps the form unzip shows. It gets no hash if
            # it may hold a control character (^ and a letter), or if unzip shows another
            # member the same way, as a lookup by that form could read the other member. A name
            # that itself holds C1 BF (as in GBK) is found by them too, so where unzip shows
            # two names alike with those bytes, or as ?? when 7z does not give the other one as
            # ??, neither lookup is safe and they get no hash. In an ASCII locale unzip shows a
            # name marked as UTF-8 with #U and the character's code (é as #U00e9, or #L and six
            # digits).
            if [ "$listed" = true ] \
                && [[ "$listing" == *'^'* || "$listing" == *'?'* || "$listing" == *$'\xc1\xbf'* \
                    || "$listing" == *'#'[UL][0-9a-f][0-9a-f][0-9a-f][0-9a-f]* ]]; then
                local named=""
                if ! command -v 7z >/dev/null 2>&1; then
                    name_note="name not exactly readable without 7z"
                else
                    named=$($seven_zip_env 7z l -slt -spd "$read" </dev/null 2>/dev/null) || named=""
                fi
                m_path=( )
                while { IFS= LC_ALL=C read -r line; } 2>/dev/null; do
                    m_path+=("${line#?}")
                    m_mark+=("${line:0:1}")
                    [[ "$line" == =* ]] || inexact=$((inexact + 1))
                done < <(LC_ALL=C awk '
                    BEGIN { for (k = 1; k < 32; k++) ctl[sprintf("%c", k)] = "^" sprintf("%c", k + 64) }
                    function shown(s, del,   out, k, c) {
                        ctl["\177"] = del
                        out = ""
                        for (k = 1; k <= length(s); k++) {
                            c = substr(s, k, 1)
                            out = out ((c in ctl) ? ctl[c] : c)
                        }
                        return out
                    }
                    FILENAME == ARGV[1] {
                        if ($0 == "----------") p = 1
                        else if (p && sub(/^Path = /, "")) path[++n7] = $0
                        else if (p && $0 == "Folder = +") folder[n7] = 1
                        next
                    }
                    { unz[++n] = $0; seen[$0]++ }
                    END {
                        # (changed: the members 7z names otherwise than unzip shows them)
                        for (k = 1; k <= n; k++) if (path[k] != unz[k]) changed[unz[k]]++
                        for (k = 1; k <= n; k++) {
                            if (n7 == n) {
                                name = path[k] ((folder[k] && unz[k] ~ /\/$/) ? "/" : "")
                                if ((seen[unz[k]] == 1 || unz[k] !~ /\301\277/) \
                                    && (shown(name, "?") == unz[k] || shown(name, "\177") == unz[k] \
                                        || shown(name, "\301\277") == unz[k] \
                                        || (changed[unz[k]] == 1 && shown(name, "??") == unz[k]))) {
                                    print "=" name
                                    continue
                                }
                            }
                            if (unz[k] ~ /\^[@-_]/ || seen[unz[k]] > 1) mark = "?"
                            else mark = (unz[k] ~ /[?]|\301\277|#U[0-9a-f][0-9a-f][0-9a-f][0-9a-f]|#L[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]/) ? "~" : "="
                            print mark unz[k]
                        }
                    }' <(printf '%s\n' "$named") <(printf '%s\n' "$listing"))
                [ "${#m_path[@]}" -eq "$n" ] || listed=false
            fi
        else
            listed=false
        fi
    else
        # tar -tf gives the names whole and tar -tv the rest, a line per entry in the same
        # order, each holding its name. GNU tar lists "mode owner/group size date time name",
        # bsdtar "mode links owner group size month day time name". A hard link is listed
        # with size 0 and "name link to target": it takes its target's size and contents.
        # bsdtar always escapes a backslash (\\) and unprintable bytes (\ooo), in names and in
        # the targets of links. GNU tar is asked to do the same: unescaped, a target with a
        # line break would take more than one line. Both listings are made in the same locale, as
        # it decides what is escaped, and in English ("link to", month names). The owner and
        # group are listed as numbers, as a name may hold spaces (domain users), which would
        # move the columns after it; the manifest does not show them.
        local quoting=( ) numeric=( )
        [ "$gnu_tar" = true ] && quoting=(--quoting-style=escape)
        { [ "$gnu_tar" = true ] || [ "$bsd_tar" = true ]; } && numeric=(--numeric-owner)
        local ctype="${LC_ALL:-${LC_CTYPE:-${LANG:-C}}}"
        tar_list() {
            LC_ALL="" LC_CTYPE="$ctype" LC_MESSAGES=C LC_TIME=C tar_read "$@" "${quoting[@]}" 2>/dev/null
        }
        if listing=$(tar_list -t) && long=$(tar_list -tv "${numeric[@]}"); then
            while { IFS= LC_ALL=C read -r name; } 2>/dev/null; do
                m_path+=("$name")
            done < <(printf '%s\n' "$listing")
            n=${#m_path[@]}
            i=0
            local target j
            while { IFS= LC_ALL=C read -r line; } 2>/dev/null; do
                [ "$i" -lt "$n" ] || break
                [[ "$line" == *" ${m_path[$i]}"* ]] || { listed=false; break; }
                set -f
                set -- $line
                set +f
                m_attr+=("$1")
                m_csize+=(N/A)
                m_link+=("")
                if [[ "$2" == */* ]]; then
                    m_usize+=("$3")
                    m_stamp+=("$4 $5")
                else
                    m_usize+=("$5")
                    m_stamp+=("$6 $7 $8")
                fi
                case "$1" in
                    d*) m_type+=(directory) ;;
                    l*) m_type+=(symlink) ;;
                    h*)
                        m_type+=(hardlink)
                        target=${line#*" ${m_path[$i]} link to "}
                        m_link[$i]=$target
                        for ((j = 0; j < i; j++)); do
                            if [ "${m_path[$j]}" = "$target" ]; then
                                m_usize[$i]=${m_usize[$j]}
                                # (tar names the first member with these contents, but an
                                # archive may hold a link to a link: it is read through the first)
                                m_holds[$i]=${m_holds[$j]:-${m_type[$j]}}
                                [ -z "${m_link[$j]}" ] || m_link[$i]=${m_link[$j]}
                                break
                            fi
                        done
                        ;;
                    *) m_type+=(file) ;;
                esac
                i=$((i + 1))
            done < <(printf '%s\n' "$long")
            # (no names at all: the printf for them could not be started)
            [ "$n" -gt 0 ] && [ "$i" -eq "$n" ] || listed=false
            # The -tv lines are matched above by the escaped names; the manifest gives the
            # names as stored
            if [ "$listed" = true ] && { [ "$gnu_tar" = true ] || [ "$bsd_tar" = true ]; } && [[ "$listing$long" == *'\'* ]]; then
                local stored=( ) links=( )
                for name in "${m_path[@]}"; do
                    tar_name "$name"
                    stored+=("$name")
                done
                for name in "${m_link[@]}"; do
                    tar_name "$name"
                    links+=("$name")
                done
                m_path=("${stored[@]}")
                m_link=("${links[@]}")
            fi
        else
            listed=false
        fi
    fi
    # A failed listing would give a manifest that lists nothing
    if [ "$listed" = false ]; then
        echo "❌ Could not list $(shown "$archive") for the manifest."
        # Any 7z can fail here (too few open files, say): p7zip 16.02 says one of these two
        # when it cannot open such a set
        if [ "$kind" = 7z ] && [[ "$archive" == *.zip ]] && old_note=$(old_7z_note "$archive") \
            && { $seven_zip_env 7z l -spd "$read" </dev/null 2>&1 || true; } | LC_ALL=C grep -E \
                '^(Unexpected end of archive|Open ERROR: Can not open the file as \[zip\] archive)$' >/dev/null; then
            echo "   $old_note"
            echo "   Or leave out --manifest, or use --7z instead of --zip."
        fi
        rm -rf "$tempdir"
        return 1
    fi

    # Write member $1 of the archive to stdout, its name taken literally (never as a
    # pattern), and its first copy only (bsdtar takes ./a for a, and a file given
    # as both is archived twice): GNU tar with --no-wildcards, --no-unquote and --occurrence=1, bsdtar
    # with -q and *, ?, [, \, ^ and $ escaped (a pattern's first ^ and last $ anchor it); unzip
    # with *, ? and [ in brackets (it cannot take a \, which 7z reads from a zip); 7z from a
    # list file with -spd, which also takes a name starting with - or @
    member_stream() {
        local name="$1" quoted="" c k status
        if [ "$kind" = tar ]; then
            if [ "$gnu_tar" = true ]; then
                # (--no-unquote: it would read a backslash in the name as an escape)
                tar_read -xO --no-wildcards --no-unquote --occurrence=1 -- "$name"
            else
                for ((k = 0; k < ${#name}; k++)); do
                    c=${name:k:1}
                    case "$c" in
                        '*'|'?'|'['|'\'|'^'|'$') quoted+="\\$c" ;;
                        *) quoted+="$c" ;;
                    esac
                done
                tar_read -xOq -- "$quoted"
            fi
        elif [ "$kind" = zip ] && [[ "$name" != *'\'* ]]; then
            for ((k = 0; k < ${#name}; k++)); do
                c=${name:k:1}
                case "$c" in
                    '*'|'?'|'[') quoted+="[$c]" ;;
                    # unzip has no --: a name starting with - (-x, -d) would be its option
                    -) [ "$k" -eq 0 ] && quoted+="[-]" || quoted+="-" ;;
                    *) quoted+="$c" ;;
                esac
            done
            $seven_zip_env unzip -p "$read" "$quoted" && return
            # 11: no such member. In a UTF-8 locale Linux's unzip finds DEL only as C1 BF
            status=$?
            [ "$status" -eq 11 ] && [[ "$name" == *$'\177'* ]] || return "$status"
            $seven_zip_env unzip -p "$read" "${quoted//$'\177'/$'\xc1\xbf'}"
        elif [[ "$name" == -* ]] || [[ "$name" == @* && "$name" =~ [[:space:]]$ ]]; then
            # As -i!name, as 7z reads -name as a switch and @name as a list file. A list file
            # would trim a space at its end ("-a " read as "-a").
            $seven_zip_env 7z e -so -spd "$read" "-i!$name" </dev/null
        elif [[ "$name" == @* ]]; then
            # A list file, as 7z reads @name as one (p7zip takes no @name after --)
            printf '%s\n' "$name" > "$tempdir/member.lst" || return 1
            $seven_zip_env 7z e -so -spd -scsUTF-8 "$read" "@$tempdir/member.lst" </dev/null
        else
            $seven_zip_env 7z e -so -spd "$read" "$name" </dev/null
        fi
    }

    # A CSV field as RFC 4180 has it: one holding a comma, a double quote or a line break is
    # wrapped in double quotes, with each quote inside doubled. Others are left as they are.
    csv_field() {
        local v="$1"
        if [[ "$v" == *[,\"$'\n'$'\r']* ]]; then
            v="\"${v//\"/\"\"}\""
        fi
        printf '%s' "$v"
    }

    # The Path field: a name starting with =, +, -, @, a tab or a carriage return gets a ' in
    # front of it and is quoted, so that a spreadsheet opening the manifest reads it as text,
    # not as a formula (as OWASP advises for CSV files). The name was chosen by whoever made
    # the file. One starting with ' gets one too, so that dropping one leading ' from a Path
    # that starts with ' always gives the name back.
    csv_path() {
        local v="$1"
        case "$v" in
            [=+@-]*|\'*|$'\t'*|$'\r'*)
                v="'$v"
                printf '"%s"' "${v//\"/\"\"}"
                return
                ;;
        esac
        csv_field "$v"
    }

    # CSV and CSVHASH
    if [[ "$format" == "csv" || "$format" == "csvhash" ]]; then
        local header="Path,Compressed Size,Uncompressed Size,Compression Ratio,File Type,Depth,Attributes,Timestamp"
        [[ "$format" == "csvhash" ]] && header="$header,SHA256"
        echo "$header" > "$built" || wrote=false
        local f type depth attr usize csize ratio sha256 row source hash_tool no_tool=0 hash_status
        hash_tool=$(sha256_command)
        for ((i = 0; i < ${#m_path[@]}; i++)); do
            f=${m_path[$i]}
            type=${m_type[$i]}
            usize=${m_usize[$i]}
            csize=${m_csize[$i]}
            # The number of slashes (awk would count each line of a name with a newline)
            depth=${f//[!\/]/}
            depth=${#depth}
            ratio="N/A"
            # In a solid 7z the first file of a block has the block's packed size and the
            # others none, so its ratio would mean nothing
            if [ "$kind" = 7z ] && [ "${m_csize[$((i + 1))]:-}" = N/A ]; then
                :
            elif [[ "$usize" =~ ^[0-9]+$ && "$csize" =~ ^[0-9]+$ ]] && [ "$usize" -gt 0 ]; then
                # In the C locale, as a decimal comma (1,00) would split the field
                ratio=$(LC_ALL=C awk -v c="$csize" -v u="$usize" 'BEGIN { printf "%.2f", c / u }')
            fi
            # Commas in the attributes become semicolons
            attr=$(echo "${m_attr[$i]}" | tr ',' ';')
            # Every field is quoted where it needs it: a tar device's size is listed as
            # "major,minor"
            row="$(csv_path "$f"),$(csv_field "$csize"),$(csv_field "$usize"),$ratio,$type,$depth"
            row="$row,$(csv_field "$attr"),$(csv_field "${m_stamp[$i]}")"
            if [[ "$format" == "csvhash" ]]; then
                # The files of a password zip or 7z cannot be read without it (have_password
                # keeps it out of a --debug trace). A hard link is read through the member it
                # names. A file that cannot be read gets no hash, not the hash of nothing:
                # pipefail makes the read's failure the status.
                source=${m_link[$i]:-$f}
                if [ "$kind" != tar ] && have_password; then
                    sha256="N/A (encrypted)"
                elif [ "$type" = directory ] || [ "$type" = symlink ]; then
                    sha256="N/A ($type)"
                elif [ "${m_holds[$i]:-}" = symlink ]; then
                    # (a hard link to a symbolic link)
                    sha256="N/A (symlink)"
                elif [ "${m_mark[$i]:-}" = "?" ]; then
                    sha256="N/A ($name_note)"
                    no_name=$((no_name + 1))
                elif [ -z "$hash_tool" ]; then
                    sha256="N/A (no hash tool)"
                    no_tool=$((no_tool + 1))
                else
                    hash_status=0
                    sha256=$(set -o pipefail; member_stream "$source" 2>/dev/null | sha256_hex) || hash_status=$?
                    [ "$hash_status" -eq 0 ] || sha256=""
                    # A tool that matched no member may still exit 0, giving the hash of
                    # nothing: a file listed with a size cannot have it
                    if [ -z "$sha256" ] || { [ "$sha256" = e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 ] \
                        && [[ "$usize" =~ ^[0-9]+$ ]] && [ "$usize" -gt 0 ]; }; then
                        # Not found by a name that may be changed (unzip exits 11, 7z gives
                        # nothing with status 0, and 127 is no 7z, which a name with a \ needs):
                        # the name is the reason, not the file
                        if [ "${m_mark[$i]:-}" = "~" ] && [[ "$hash_status" =~ ^(0|11|127)$ ]]; then
                            sha256="N/A ($name_note)"
                            no_name=$((no_name + 1))
                        else
                            sha256="N/A (unreadable)"
                            unreadable=$((unreadable + 1))
                        fi
                    fi
                fi
                row="$row,$(csv_field "$sha256")"
            fi
            printf '%s\n' "$row" >> "$built" || wrote=false
        done
    elif [[ "$format" == "tree" ]]; then
        echo "Archive Tree View:" > "$built" || wrote=false
        local f
        for f in "${m_path[@]}"; do
            indent=$(printf '%s\n' "$f" | awk -F'/' '{print NF-1}')
            printf '%*s' $((indent*2)) '' >> "$built" || wrote=false
            echo "- $(basename -- "$f")" >> "$built" || wrote=false
        done
        echo >> "$built" || wrote=false
        echo "(Compressed/uncompressed sizes not shown in tree view)" >> "$built" || wrote=false
    else
        echo "Archive File List:" > "$built" || wrote=false
        for f in "${m_path[@]}"; do
            printf '%s\n' "$f" >> "$built" || wrote=false
        done
        echo >> "$built" || wrote=false
        echo "(Compressed/uncompressed sizes not shown in text view)" >> "$built" || wrote=false
    fi

    if [ -f "$split_parts_file" ]; then
        echo >> "$built" || wrote=false
        echo "Split archive parts:" >> "$built" || wrote=false
        cat "$split_parts_file" >> "$built" || wrote=false
        echo >> "$built" || wrote=false
        if [[ "$archive" == *.7z || "$archive" == *.zip ]]; then
            echo "To extract: $(split_open_command "$archive")" >> "$built" || wrote=false
            if [[ "$archive" == *.zip ]] && old_note=$(old_7z_note "$archive"); then
                echo "$old_note" >> "$built" || wrote=false
            fi
        else
            echo "To reassemble: $(split_open_command "$archive" "$(join_target "$archive")")" >> "$built" || wrote=false
            echo "Then extract $(join_target "$archive") as usual." >> "$built" || wrote=false
        fi
    fi
    local copied=true
    { [ "$wrote" = true ] && cat "$built" > "$manifest_file"; } || copied=false
    rm -rf "$tempdir" || copied=false
    if [ "$copied" = true ] && [ "$unreadable" -gt 0 ]; then
        echo "⚠️  $unreadable file(s) have no SHA256 in the manifest: they could not be read back from the archive."
    fi
    if [ "$copied" = true ] && [ "$inexact" -gt 0 ]; then
        if [ "$kind" = 7z ]; then
            echo "⚠️  $inexact name(s) in the manifest may not be exact: 7z can list a name in a split zip otherwise than zip stored it (one that is not ASCII, say)."
        else
            echo "⚠️  $inexact name(s) in the manifest may not be exact: unzip can show a name changed (a tab as ^I, DEL as ?), and no listing by 7z confirms them."
        fi
        if [ "$no_name" -gt 0 ]; then
            echo "   $no_name file(s) have no SHA256 for that reason."
        fi
    fi
    if [ "$copied" = true ] && [ "${no_tool:-0}" -gt 0 ]; then
        echo "⚠️  $no_tool file(s) have no SHA256 in the manifest: sha256sum, shasum or openssl is needed, and none is installed."
    fi
    [ "$copied" = true ]
}

# Add variable for print-filename flag
declare print_filename=false

# File selection variables
exclude_patterns=()
include_patterns=()
files_from=""

# Set variable $1 to the value of option $2, given as --name=value. (By byte, as bash on Linux
# can change one that is not valid in the locale: see name_matches.)
option_value() {
    local LC_ALL=C
    printf -v "$1" %s "${2#*=}"
}

# Parse command line arguments
recipients=()
while [[ $# -gt 0 ]]; do
  case "$1" in
        --compression=*)
            option_value compression_level "$1" 2>/dev/null
            if ! [[ "$compression_level" =~ ^[0-9]+$ ]] || [ "$compression_level" -gt 9 ]; then
                echo "Error: Invalid compression level. Must be a number between 0 and 9."
                exit 2
            fi
            shift
            ;;
        -o|--output)
            output_given=true
            # A value starting with - is most likely a forgotten name followed by an option
            if [[ -z "$2" || "$2" == -* ]]; then
                echo "Error: $1 requires a file name (write ./-name for one starting with -)"
                exit 2
            fi
            output="$2"
            shift 2
            ;;
        --no-recursion|--no-recurse)
            no_recurse=true
            shift
            ;;
        --no-prompt)
            no_prompt=true
            shift
            ;;
        -t|--tree)
            show_tree=true
            shift
            ;;
        --7z)
            use_7z=true
            shift
            ;;
        --zip)
            use_zip=true
            shift
            ;;
        --encrypt=*)
            option_value encrypt_method "$1" 2>/dev/null
            if [[ "$encrypt_method" != "gpg" && "$encrypt_method" != "openssl" ]]; then
                echo "Error: Invalid encryption method. Must be 'gpg' or 'openssl'."
                exit 2
            fi
            shift
            ;;
        --encrypt)
            encrypt_method="gpg"  # Default to GPG
            shift
            ;;
        --password=*)
            option_value password "$1" 2>/dev/null
            if [ -z "$password" ]; then
                echo "Error: --password requires a value"
                exit 2
            fi
            shift
            ;;
        --password)
            if [[ -z "$2" || "$2" == -* ]]; then
                echo "Error: --password requires a value"
                exit 2
            fi
            password="$2"
            shift 2
            ;;
        --key-file)
            if [[ -z "$2" || "$2" == -* ]]; then
                echo "Error: --key-file requires a file path"
                exit 2
            fi
            key_file="$2"
            shift 2
            ;;
        --key-file=*)
            option_value key_file "$1" 2>/dev/null
            if [ -z "$key_file" ]; then
                echo "Error: --key-file requires a file path"
                exit 2
            fi
            shift
            ;;
        --verify)
            verify=true
            shift
            ;;
        --hash)
            hash_output=true
            shift
            ;;
        -x|--open-after)
            open_after=true
            shift
            ;;
        --split-size=*)
            option_value split_size "$1" 2>/dev/null
            shift
            ;;
        -n)
            gzip=false
            shift
            ;;
        --recipient)
            if [[ -z "$2" || "$2" == -* ]]; then
                echo "Error: --recipient requires a value"
                exit 2
            fi
            recipients+=("$2")
            shift 2
            ;;
        --use=*)
            option_value force_compression_tool "$1" 2>/dev/null
            if [[ "$force_compression_tool" != "gzip" && "$force_compression_tool" != "pigz" && \
                  "$force_compression_tool" != "bzip2" && "$force_compression_tool" != "pbzip2" && \
                  "$force_compression_tool" != "lbzip2" && "$force_compression_tool" != "xz" && \
                  "$force_compression_tool" != "pxz" ]]; then
                echo "Error: Invalid compression tool. Must be one of: gzip, pigz, bzip2, pbzip2, lbzip2, xz, pxz"
                exit 2
            fi
            shift
            ;;
        --force|-f)
            force_overwrite=true
            shift
            ;;
        -h|--help)
            show_help
            ;;
        --debug)
            DEBUG=1
            shift
            ;;
        --manifest)
            manifest_format="$2"
            shift 2
            ;;
        --print-filename)
            print_filename=true
            shift
            ;;
        --verbose)
            verbose=true
            shift
            ;;
        --exclude)
            if [[ -z "$2" || "$2" == -* ]]; then
                echo "Error: --exclude requires a pattern"
                exit 2
            fi
            exclude_patterns+=("$2")
            shift 2
            ;;
        --exclude=*)
            option_value pattern "$1" 2>/dev/null
            exclude_patterns+=("$pattern")
            shift
            ;;
        --include)
            if [[ -z "$2" || "$2" == -* ]]; then
                echo "Error: --include requires a pattern"
                exit 2
            fi
            include_patterns+=("$2")
            shift 2
            ;;
        --include=*)
            option_value pattern "$1" 2>/dev/null
            include_patterns+=("$pattern")
            shift
            ;;
        --files-from)
            if [[ -z "$2" || "$2" == -* ]]; then
                echo "Error: --files-from requires a file path"
                exit 2
            fi
            files_from="$2"
            shift 2
            ;;
        --files-from=*)
            option_value files_from "$1" 2>/dev/null
            shift
            ;;
        -*)
            echo "Error: Unknown option $1"
            exit 2
            ;;
        *)
            # Always add to input files
            input_files+=("$1")
            shift
            ;;
  esac
done
# The pre-scan took --print-filename as the option, but it was another option's value: put
# stdout back
if [ "$print_filename" != true ] && [ "$names_fd_open" = true ]; then
    exec 1>&9 9>&-
fi

# --debug keeps its logs in a new private directory: a fixed name in a shared /tmp could
# already be another user's file, or a symlink to somewhere else
if [ -n "$DEBUG" ]; then
    debug_tmp="${TMPDIR:-/tmp}"
    if ! debug_dir=$(mktemp -d "${debug_tmp%/}/fancy-tar-debug.XXXXXX"); then
        echo "Error: Cannot create a directory for the debug logs."
        exit 2
    fi
    echo "Debug logs: $debug_dir"
fi

# Debug output for input files
if [ -n "$DEBUG" ]; then
    echo "Debug: Number of input files: ${#input_files[@]}"
    echo "Debug: Input files:"
    for file in "${input_files[@]}"; do
        echo "Debug:   - $file"
    done
fi

# After argument parsing, determine compression tool
if [ -n "$force_compression_tool" ]; then
    if ! command -v "$force_compression_tool" >/dev/null 2>&1; then
        echo "Error: Requested compression tool '$force_compression_tool' is not available."
        echo "       Please install it or use a different compression tool."
        exit 2
    fi
    compression_tool="$force_compression_tool"
elif [ "$gzip" = true ]; then
    # Only check for parallel tools if not explicitly set and compression is enabled
    if command -v pigz >/dev/null 2>&1 && [ -z "$force_compression_tool" ]; then
        compression_tool="pigz"
    elif command -v lbzip2 >/dev/null 2>&1; then
        compression_tool="lbzip2"
    elif command -v pbzip2 >/dev/null 2>&1; then
        compression_tool="pbzip2"
    elif command -v pxz >/dev/null 2>&1; then
        compression_tool="pxz"
    # Fall back to standard tools
    elif command -v gzip >/dev/null 2>&1; then
        compression_tool="gzip"
    elif command -v bzip2 >/dev/null 2>&1; then
        compression_tool="bzip2"
    elif command -v xz >/dev/null 2>&1; then
        compression_tool="xz"
    else
        compression_tool="gzip"  # Default fallback
    fi
fi

# Set default output name if not specified (must be after compression_tool is set)
if [ -z "$output" ]; then
    if [ ${#input_files[@]} -eq 1 ]; then
        input_name="${input_files[0]}"
        # Remove trailing slash for directories
        input_name="${input_name%/}"
        if [ -d "$input_name" ]; then
            # Directory: use full directory name (even if it contains dots)
            base_name="$(basename -- "$input_name")"
            # Handle special case where basename returns "." (current directory)
            if [ "$base_name" = "." ]; then
                base_name="$(basename -- "$(pwd)")"
            fi
        else
            # File or symlink
            file_base="$(basename -- "$input_name")"
            if [[ "$file_base" == .* && "$file_base" != *.* ]]; then
                # Hidden file with no extension: use full name
                base_name="$file_base"
            elif [[ "$file_base" == .* && "$file_base" == *.* ]]; then
                # Hidden file with extension: use full name
                base_name="$file_base"
            elif [[ "$file_base" == *.* ]]; then
                # Regular file with extension(s): strip only the last extension
                base_name="${file_base%.*}"
            else
                # Regular file with no extension
                base_name="$file_base"
            fi
        fi
        if [ "$use_7z" = true ]; then
            output="${base_name}.7z"
        elif [ "$use_zip" = true ]; then
            output="${base_name}.zip"
        else
            case "$compression_tool" in
                pigz|gzip) output="${base_name}.tar.gz" ;;
                bzip2|pbzip2|lbzip2) output="${base_name}.tar.bz2" ;;
                xz|pxz) output="${base_name}.tar.xz" ;;
                "") output="${base_name}.tar" ;;
                *) output="${base_name}.tar" ;;
            esac
        fi
        # A name taken from an input such as ./-in.txt would be read as an option by the
        # tools it reaches (mktemp, tar, mv and others); ./ keeps it a name
        if [[ "$output" == -* ]]; then
            output="./$output"
        fi
        echo "ℹ️  No output file specified, using '$output' as the archive name."
    else
        if [ "$use_7z" = true ]; then
            output="archive.7z"
        elif [ "$use_zip" = true ]; then
            output="archive.zip"
        else
            case "$compression_tool" in
                pigz|gzip) output="archive.tar.gz" ;;
                bzip2|pbzip2|lbzip2) output="archive.tar.bz2" ;;
                xz|pxz) output="archive.tar.xz" ;;
                "") output="archive.tar" ;;
                *) output="archive.tar" ;;
            esac
        fi
    fi
fi

# Debug output for compression tool
if [ -n "$DEBUG" ] && [ "$use_zip" != true ] && [ "$use_7z" != true ]; then
    echo "Debug: Selected compression tool: $compression_tool" >&2
fi

# 7z encrypts a --7z archive itself, whether --encrypt, --password or --key-file asks for it
if [ "$use_7z" = true ] && { [ -n "$encrypt_method" ] || [ -n "$password" ] || [ -n "$key_file" ]; }; then
    encrypt_method="7z"
fi

# --recipient is gpg public-key encryption. Anywhere else it would be dropped without a
# word, leaving an archive that is not encrypted for anyone, or encrypted with a password.
if [ ${#recipients[@]} -gt 0 ]; then
    if [ "$use_7z" = true ]; then
        echo "Error: --recipient cannot be used with --7z: 7z encrypts with a password, not a"
        echo "       gpg key. For public-key encryption, use --encrypt=gpg without --7z."
        exit 2
    elif [ "$encrypt_method" != gpg ]; then
        echo "Error: --recipient is used only with --encrypt=gpg (or --encrypt)."
        exit 2
    elif [ -n "$password" ] || [ -n "$key_file" ]; then
        # gpg encrypts for the keys, and the password would never be used
        echo "Error: --recipient encrypts for gpg keys, not a password: leave out --password and"
        echo "       --key-file, or --recipient."
        exit 2
    fi
fi

# Status messages go to stdout and pv's progress to stderr, so neither can carry the archive.
# Nor can stdin: each command that opens its name gets its own stdin, which is the pipe it
# reads from or /dev/null, not the one this run was given.
refuse_status_output() {
    # Other spellings, and symlinks, are compared with a new pipe as stdin, not this run's own:
    # that can be the same file as an output that is fine (/dev/null, or the pipe on fd 3)
    if [[ "$output" == /dev/stdin || "$output" == /dev/fd/0 || "$output" == /proc/self/fd/0 ]] \
        || : | [ "$output" -ef /dev/fd/0 ]; then
        echo "Error: Cannot write the archive to '$output': it is fancy-tar's standard input."
        exit 2
    fi
    case "$output" in
        /dev/stdout|/dev/stderr|/dev/fd/1|/dev/fd/2|/proc/self/fd/1|/proc/self/fd/2)
            echo "Error: Cannot write the archive to '$output': fancy-tar prints its status there."
            exit 2
            ;;
    esac
    # Catch other spellings of the same thing; /dev/null is fine even when stdout goes there too
    if { [ "$output" -ef /dev/stdout ] || [ "$output" -ef /dev/stderr ]; } && [ ! "$output" -ef /dev/null ]; then
        echo "Error: Cannot write the archive to '$output': fancy-tar prints its status there."
        exit 2
    fi
    # With --print-filename the real stdout is fd 9, which carries the names
    if [ "$print_filename" = true ] && [ "$output" -ef /dev/fd/9 ] && [ ! "$output" -ef /dev/null ]; then
        echo "Error: Cannot write the archive to '$output': --print-filename prints the archive's name there."
        exit 2
    fi
}

# True when symlink $1 is owned by root or the current user
link_owner_trusted() {
    local link="$1"
    # find would take a name starting with - for an option
    [[ "$link" == -* ]] && link="./$link"
    [ -n "$(find "$link" -maxdepth 0 \( -user 0 -o -user "$(id -u)" \) -print 2>/dev/null)" ]
}

# An existing device or FIFO output (e.g. /dev/null, a tape drive) is a stream target:
# write to it as-is, and never prompt, rename, move or delete it.
# Anyone can create a FIFO or symlink, so only trust a FIFO the current user owns, and a
# symlink only if root or the current user owns the link itself. Anything else keeps the
# existing-file handling below.
classify_output() {
    output_link_trusted=true
    if [ -L "$output" ] && ! link_owner_trusted "$output"; then
        output_link_trusted=false
    fi
    output_is_stream=false
    if [ "$output_link_trusted" = true ] \
        && { [ -c "$output" ] || [ -b "$output" ] || { [ -p "$output" ] && [ -O "$output" ]; }; }; then
        output_is_stream=true
    fi
}

# True when the output is a terminal
output_is_terminal() {
    local major minor
    [ -c "$output" ] || return 1
    case "$(uname)" in
        Linux)
            # By its device number, as opening it to ask can do harm: closing a tape drive can
            # rewind it, and the archive would then be written over what is at its start.
            # (4 and 5 are consoles, serial ports and /dev/tty, 136 to 143 are pseudo-terminals,
            # which sysfs does not have. It has the others, such as USB serial ports.)
            major=$(stat -L -c %t -- "$output" 2>/dev/null)
            minor=$(stat -L -c %T -- "$output" 2>/dev/null)
            major=$((16#${major:-0}))
            minor=$((16#${minor:-0}))
            case "$major" in
                4|5|13[6-9]|14[0-3]) return 0 ;;
            esac
            [ "/sys/dev/char/$major:$minor/subsystem" -ef /sys/class/tty ]
            ;;
        Darwin)
            # A serial port, where opening can wait until something is connected
            [[ "$output" != /dev/tty.* ]] || return 0
            # For reading if possible: macOS looks for volumes on a disk that was open for
            # writing. But it opens /dev/fd/N only the way descriptor N is open. (In a subshell,
            # so that the terminal cannot become this shell's controlling one.)
            (
                if true < "$output"; then
                    [ -t 0 ] < "$output"
                else
                    [ -t 1 ] >> "$output"
                fi
            ) 2>/dev/null
            ;;
        *) return 1 ;;
    esac
}

# --hash needs a tool to hash with: say so before any work
if [ "$hash_output" = true ] && [ -z "$(sha256_command)" ]; then
    echo "Error: --hash needs sha256sum, shasum or openssl, and none is installed."
    exit 2
fi
refuse_status_output
classify_output

# zip adds .zip to a name without an extension, so do the same for zip and 7z, and check and
# report the file really written (7z takes precedence when both are given; a stream target
# keeps its name). Every "7z a" gets -sae, so 7z writes exactly the name checked here: its
# own naming would drop a trailing dot (--7z and --zip refuse one below).
added_ext=""
if [ "$use_7z" = true ]; then
    added_ext=".7z"
elif [ "$use_zip" = true ]; then
    added_ext=".zip"
fi
# -o names the archive file, not a directory to put it in: a name ending in / (or in /. or
# /..) would get a hidden archive inside (somedir/.zip), and an existing directory one
# renamed beside it (somedir_1). Checked after the extension is added, so --zip -o somedir
# is somedir.zip. A default name (no -o) that is a directory is renamed as before.
refuse_directory_output() {
    local dir="$output" ext="$added_ext"
    while [[ "$dir" == */ ]]; do
        dir="${dir%/}"
    done
    if [ -z "$ext" ]; then
        case "$compression_tool" in
            pigz|gzip) ext=".tar.gz" ;;
            bzip2|pbzip2|lbzip2) ext=".tar.bz2" ;;
            xz|pxz) ext=".tar.xz" ;;
            *) ext=".tar" ;;
        esac
    fi
    echo "Error: The output must be a file name, not a directory: '$output'."
    echo "       Name the archive inside it, such as '$dir/archive$ext'."
    exit 2
}
if [ "$output_given" = true ] && [ "$output_is_stream" != true ]; then
    case "$output" in
        */|.|..|*/.|*/..) refuse_directory_output ;;
    esac
fi
if [ -n "$added_ext" ] && [ "$output_is_stream" != true ] && [[ "$(basename -- "$output")" != *.* ]]; then
    output="${output}${added_ext}"
    refuse_status_output
    classify_output
fi
if [ "$output_given" = true ] && [ "$output_is_stream" != true ] && [ -d "$output" ]; then
    refuse_directory_output
fi

if [ "$output_is_stream" = true ]; then
    # These options rename, move or read back the output, or write files beside it
    stream_conflicts=()
    [ "$use_zip" = true ] && stream_conflicts+=("--zip")
    [ "$use_7z" = true ] && stream_conflicts+=("--7z")
    [ -n "$split_size" ] && stream_conflicts+=("--split-size")
    if [ -n "$encrypt_method" ] || [ -n "$password" ] || [ -n "$key_file" ]; then
        stream_conflicts+=("encryption")
    fi
    [ "$hash_output" = true ] && stream_conflicts+=("--hash")
    [ -n "$manifest_format" ] && stream_conflicts+=("--manifest")
    [ "$verify" = true ] && stream_conflicts+=("--verify")
    if [ ${#stream_conflicts[@]} -gt 0 ]; then
        echo "Error: Output '$output' is a device or pipe, not a regular file."
        echo "       It cannot be used with: ${stream_conflicts[*]}"
        exit 2
    fi
fi

# --7z writes a 7z archive, so its name must say so: under another name (out.zip, out.tar)
# the file would not open with the tools its name points to. A name without an extension
# has had .7z added above. This is the test the split code, the part names and the printed
# commands go by (a lowercase .7z), so they all agree with --7z. With --encrypt=gpg (--zip;
# --7z encrypts with 7z) the name may end in .gpg, the file gpg writes from the archive.
archive_name="$output"
[ "$encrypt_method" = gpg ] && archive_name="${output%.gpg}"
if [ "$use_7z" = true ] && [[ "$archive_name" != *.7z ]]; then
    echo "Error: --7z writes a 7z archive, so the output name must end in .7z: '$output'"
    exit 2
fi
# The same for --zip (unless --7z, which takes precedence, is given too): a .zip name, as
# the split code, verify_kind and the part names go by the name too
if [ "$use_zip" = true ] && [ "$use_7z" != true ] && [[ "$archive_name" != *.zip ]]; then
    echo "Error: --zip writes a zip archive, so the output name must end in .zip: '$output'"
    exit 2
fi

# Whether the archive is a 7z: --7z, or a split set named .7z, which create_split_archive builds
# as one without --7z
makes_7z() {
    [ "$use_7z" = true ] || { [ -n "$split_size" ] && [[ "$output" == *.7z ]]; }
}

# A tar is encrypted only with --encrypt: a password alone would be dropped without a word.
# (A split set named .zip is not a tar either, and is refused below.)
if { [ -n "$password" ] || [ -n "$key_file" ]; } && [ -z "$encrypt_method" ] \
    && [ "$use_zip" != true ] && ! makes_7z \
    && ! { [ -n "$split_size" ] && [[ "$output" == *.zip ]]; }; then
    echo "Error: --password and --key-file encrypt a tar only together with --encrypt. Add"
    echo "       --encrypt=gpg or --encrypt=openssl (or --zip or --7z for an archive of that kind)."
    exit 2
fi

# Function to get next available filename
get_next_filename() {
    local base="$1" dir="" file main_name ext=""

    # A trailing slash names the same thing as the name without it (an existing directory, say),
    # so drop it: otherwise the file name would be empty and the new name would land inside
    while [[ "$base" == ?*/ ]]; do
        base="${base%/}"
    done

    # Split the file name, not the path: a dot in a directory name is not an extension
    if [[ "$base" == */* ]]; then
        dir="${base%/*}/"
    fi
    file="${base##*/}"

    # .tar.* counts as one extension, and so do .zip.gpg and .7z.gpg; a name with no dot after
    # its first character (backup, .backup) has none, except .zip with --zip, .7z with --7z,
    # and both for a split set, which take it as a name ending in their extension (it becomes
    # _1.zip, not .zip_1, which would not end in .zip: a split set would become a tar)
    if { [ "$file" = .zip ] && { [ "$use_zip" = true ] || [ -n "$split_size" ]; }; } \
        || { [ "$file" = .7z ] && { [ "$use_7z" = true ] || [ -n "$split_size" ]; }; }; then
        main_name=""
        ext="$file"
    elif [[ "$file" == ?*.zip.gpg || "$file" == ?*.7z.gpg ]]; then
        main_name="${file%.*.gpg}"
        ext=".${file#"$main_name".}"
    elif [[ "$file" == ?*.tar.* ]]; then
        main_name="${file%.tar.*}"
        ext=".tar.${file##*.tar.}"
    elif [[ "$file" == ?*.* ]]; then
        main_name="${file%.*}"
        ext=".${file##*.}"
    else
        main_name="$file"
    fi
    
    local counter=1
    local new_name="$base"
    
    # Skip a name if the archive or any file written beside it exists, even as a dangling
    # symlink, so every file of a renamed archive is new
    while [ -n "$(existing_names "$new_name")" ]; do
        new_name="${dir}${main_name}_${counter}${ext}"
        counter=$((counter + 1))
    done
    
    echo "$new_name"
}

# Function to convert bytes to human readable format: one decimal place like Finder, cut and
# not rounded, so that every size line shows the same bytes the same way (#74)
human_readable_size() {
    local bytes=$1
    local base=1000  # Use 1000 instead of 1024 to match Finder
    local units=("B" "KB" "MB" "GB" "TB" "PB")
    local unit=0
    local size
    local formatted

    # A size that could not be read is not a number: say so rather than feed it to bc
    case "$bytes" in
        ''|.|*[!0-9.]*|*.*.*) echo "n/a"; return ;;
    esac

    # A whole number of bytes is formatted in the shell (format_size), up to 18 digits (bash
    # arithmetic stops at 2^63)
    if [[ "$bytes" != *.* ]] && [ ${#bytes} -le 18 ]; then
        local size_text
        format_size "$bytes"
        echo "$size_text"
        return
    fi

    # Use bc for floating point arithmetic
    size=$bytes
    while [ $(echo "$size >= $base" | bc -l) -eq 1 ] && [ $unit -lt $((${#units[@]} - 1)) ]; do
        size=$(echo "scale=1; $size / $base" | bc -l)
        unit=$((unit + 1))
    done

    # Sanitize $size to ensure it's a valid float. awk runs in the C locale: BSD awk would
    # print a decimal comma in, say, de_DE, and read "1,2" back as 1.
    size=$(echo "$size" | LC_ALL=C awk '{printf "%f", $0}')

    # Format with exactly one decimal place for consistency with Finder
    if [ $unit -gt 0 ]; then
        # Force one decimal place for units larger than bytes
        formatted=$(LC_ALL=C awk -v val="$size" 'BEGIN {printf "%.1f", val}')
    else
        # For bytes, show as integer
        formatted=$(LC_ALL=C awk -v val="$size" 'BEGIN {printf "%d", val}')
    fi
    
    echo "${formatted}${units[$unit]}"
}

# Set size_text to the size $1, a whole number of bytes, as human_readable_size gives it,
# without starting a process (#65): units of 1000, and each division cut (not rounded) to
# one decimal place, as bc's scale=1 does there. A size that is not a number gives n/a.
format_size() {
    local bytes=$1 tenths unit=1 units=(B KB MB GB TB PB)
    case "$bytes" in
        ''|*[!0-9]*) size_text="n/a"; return ;;
    esac
    bytes=$((10#$bytes))
    if [ "$bytes" -lt 1000 ]; then
        size_text="${bytes}B"
        return
    fi
    tenths=$((bytes / 100))
    while [ "$tenths" -ge 10000 ] && [ "$unit" -lt 5 ]; do
        tenths=$((tenths / 1000))
        unit=$((unit + 1))
    done
    size_text="$((tenths / 10)).$((tenths % 10))${units[unit]}"
}

# Print the size in bytes of each file named, one line for each file stat can read, from one
# stat for them all rather than a process per file (#62, #65). GNU stat takes -c and BSD stat
# -f; without -L a symbolic link counts as the link, as tar stores it. A name starting with -
# is given as ./name, as GNU stat reads - as stdin even after --.
file_sizes() {
    local format=(-c %s)
    stat -c %s / >/dev/null 2>&1 || format=(-f %z)
    printf '%s\0' "${@/#-/./-}" | xargs -0 stat "${format[@]}" -- 2>/dev/null
}

# Print the total size in bytes of the files in FILTERED_FILES. A file stat cannot read
# counts as 0.
calculate_total_size() {
    local total
    total=$(file_sizes "${FILTERED_FILES[@]}" | awk '{ total += $1 } END { printf "%.0f\n", total }')
    
    # Debug output
    if [ -n "$DEBUG" ]; then
        echo "Debug: Raw size in bytes: $total" >&2
        echo "Debug: Size in MB: $(echo "scale=2; $total / 1048576" | bc -l)" >&2
    fi
    
    echo "$total"
}

# Function to safely subtract two numbers using bc, defaulting to 0 if invalid
safe_bc_subtract() {
    local a="$1"
    local b="$2"
    if [[ -z "$a" || -z "$b" ]]; then
        echo 0
    elif [[ "$a" =~ ^[0-9]+(\.[0-9]+)?$ && "$b" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        echo "scale=3; $a - $b" | bc
    else
        echo 0
    fi
}

# Function to safely divide two numbers using bc, defaulting to 0 if invalid
safe_bc_divide() {
    local a="$1"
    local b="$2"
    if [[ -z "$a" || -z "$b" || "$b" == "0" ]]; then
        echo 0
    elif [[ "$a" =~ ^[0-9]+(\.[0-9]+)?$ && "$b" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        echo "scale=3; $a / $b" | bc
    else
        echo 0
    fi
}

# Function to show enhanced progress with more accurate size display
show_enhanced_progress() {
    local total_size="$1"
    local current_size=0
    local start_time=""
    local last_update=0
    local file_count=0

    echo "📊 Progress Information:"
    echo "   • Total size: $(human_readable_size "$total_size")"

    while true; do
        if [ -f "$output" ]; then
            current_size=$(ls -l "$output" 2>/dev/null | awk '{print $5}')
            current_size="${current_size:-0}"
            if [ -z "$start_time" ] && [ "$current_size" -gt 0 ]; then
                start_time=$(date +%s.%N)
                last_update="$start_time"
            fi
            if [ -n "$start_time" ]; then
                local now=$(date +%s.%N)
                local elapsed=$(safe_bc_subtract "$now" "$start_time")
                [ "$elapsed" = "0" ] && elapsed=0.001
                local speed=$(safe_bc_divide "$current_size" "$elapsed")
                local percent=0
                if [[ "$total_size" != "0" ]]; then
                    percent=$((current_size * 100 / total_size))
                fi
                local remaining=$(safe_bc_divide "$((total_size - current_size))" "$speed")
                if [[ "$elapsed" > "$last_update" ]]; then
                    printf "\r   • Progress: %s/%s (%d%%)" \
                        "$(human_readable_size "$current_size")" \
                        "$(human_readable_size "$total_size")" \
                        "$percent"
                    printf " | Speed: %s/s" "$(human_readable_size "$speed")"
                    printf " | ETA: %dm %ds" "$((remaining / 60))" "$((remaining % 60))"
                    last_update="$elapsed"
                fi
            fi
        fi
        if ! ps -p "$archive_pid" > /dev/null 2>&1; then
            break
        fi
        sleep 0.1
    done
    echo
}

# Function to get file list
get_file_list() {
    local dir="$1"
    local no_recurse="$2"
    
    # Convert relative path to absolute path
    local abs_dir=$(cd "$dir" && pwd)
    
    if [ "$no_recurse" = true ]; then
        # Only list files in the current directory, using absolute paths
        find "$abs_dir" -maxdepth 1 -type f
    else
        # List all files recursively, using absolute paths
        find "$abs_dir" -type f
    fi
}

# Function to check if file is binary
is_binary() {
    local file="$1"
    if file "$file" | grep -q "binary"; then
        return 0
    else
        return 1
    fi
}

# Say that a list in run_dir could not be written or read, and fail. A name dropped there (a
# full disk) would be missing from the archive, or an exclude pattern ignored, with nothing
# else to show it, so every write in filter_files is checked.
list_failed() {
    echo "Error: Could not write the list of files to archive."
    return 1
}

# Say that name $1 is refused: the list in filter_files holds one name per line
refuse_line_break() {
    printf 'Error: A name with a line break in it cannot be archived: %q\n' "$1" >&2
}

# --exclude and --include match names and patterns that are not valid in the locale by byte
# (LC_ALL=C), as bash on Linux takes a character cut short before a backslash for a whole one: it
# gets such a name wrong, and ? and [...] then count it wrong (#110). Valid ones are matched in the
# caller's locale, where ? and [...] stand for a whole character. (2>/dev/null: see filter_files.)

# Set name to the last part of path $1
split_name() {
    local LC_ALL=C
    name=${1##*/}
}

# Set text to two bytes, an a, and $1 without the backslashes that mislead bash
text_to_check() {
    local LC_ALL=C
    text=$'\303\251a'${1//\\/a}
}

# Whether $1 is valid in the locale: bash matches a string that is not by byte, and then ? takes
# only the first of the two bytes put before it. (In a locale where those are not one
# character, such as C, all is matched as it is.)
valid_in_locale() {
    local text
    text_to_check "$1" 2>/dev/null
    [[ $text == ?a* || $'\303\251' != ? ]]
}

matches_by_byte() {
    local LC_ALL=C
    [[ $1 == $2 ]]
}

# Set patterns_valid: whether all the patterns given are valid in the locale
check_patterns() {
    local pattern
    patterns_valid=true
    for pattern in "$@"; do
        valid_in_locale "$pattern" || patterns_valid=false
    done
}

# Set name and name_valid for the file $1, for name_matches
check_name() {
    name_valid=true
    # Without a backslash, bash gets it right, also when it is not valid (and this is faster)
    if [[ $1 != *\\* ]]; then
        name=${1##*/}
        return
    fi
    split_name "$1" 2>/dev/null
    valid_in_locale "$name" || name_valid=false
}

# Whether the name check_name was given matches pattern $1
name_matches() {
    if [ "$name_valid" = true ] && { [ "$patterns_valid" = true ] || valid_in_locale "$1"; }; then
        [[ $name == $1 ]]
    else
        matches_by_byte "$name" "$1" 2>/dev/null
    fi
}

# Whether the name check_name was given matches one of the patterns given
matches_any() {
    local pattern
    for pattern in "$@"; do
        ! name_matches "$pattern" || return 0
    done
    return 1
}

# Set file to the name the listing has for the link $1, given as an input. $2: current_dir of
# filter_files. last_dir and resolved_dir keep the last directory resolved.
listed_name() {
    local LC_ALL=C dir=.
    [[ "$1" != */* ]] || dir=${1%/*}/
    if [ "$dir" != "$last_dir" ]; then
        last_dir=$dir
        resolved_dir=$({ CDPATH='' cd -P -- "$dir" && pwd -P && echo x; } 2>/dev/null)
        resolved_dir=${resolved_dir%$'\n'x}
    fi
    file="${resolved_dir%/}/${1##*/}"
    file=${file#"${2%$'\n'x}"/}
}

# Say on one line how many symbolic links, sockets and the like the listing found in the input
# directories, as they are not archived (#129). Those that --exclude or --include leaves out do
# not count, nor those given as inputs too: they are archived, or there is a message for them
# later on (from tar for a socket, from report_zip_skipped for a FIFO or device in a zip).
# $1: the NUL-separated list of them; $2: current_dir of filter_files
report_left_out() {
    [ -s "$1" ] || return 0
    local file kind last_dir="" resolved_dir=""
    # awk writes the line itself, and its failure does not count: when nobody can be told, the
    # archive is made all the same. (A printf here could be ended by SIGPIPE, and bash 3.2 would
    # add what it could not write to a later command substitution.)
    {
        for file in "${input_files[@]}"; do
            [ ! -f "$file" ] || [ -L "$file" ] || continue
            listed_name "$file" "$2" 2>/dev/null
            printf 'given %q\n' "$file"
        done
        check_patterns "${exclude_patterns[@]}" "${include_patterns[@]}"
        while { IFS= LC_ALL=C read -r -d '' file; } 2>/dev/null; do
            check_name "$file"
            ! matches_any "${exclude_patterns[@]}" || continue
            [ ${#include_patterns[@]} -eq 0 ] || matches_any "${include_patterns[@]}" || continue
            kind=other
            [ ! -L "$file" ] || kind=link
            printf '%s %q\n' "$kind" "$file"
        done < "$1"
    } | LC_ALL=C awk '
        {
            kind = $1
            name = substr($0, length(kind) + 2)
            # (overlapping inputs list a name twice)
            if (seen[name]++ || kind == "given") next
            count[kind]++
            if (++total <= 3) names = names (total > 1 ? ", " : "") name
        }
        END {
            if (!total) exit
            if (count["link"]) text = count["link"] " symbolic link" (count["link"] > 1 ? "s" : "")
            if (count["other"]) {
                text = text (text ? " and " : "") count["other"]
                text = text (count["other"] > 1 ? " sockets, FIFOs or devices" : " socket, FIFO or device")
            }
            if (total > 3) names = names " and " total - 3 " more"
            print "⚠️  Left out of the archive: " text " in the input directories (" names ")"
        }' >&2 || :
}

# Function to filter files based on --exclude, --include, and --files-from patterns
# Names are handled by byte (LC_ALL=C), here and in write_manifest, as bash gets some names
# wrong that are not valid in a UTF-8 locale: read in bash 5.0 to 5.2 one that ends in an
# incomplete character, and ${name#...} and ${name%...} in any version on Linux others. Only
# the patterns are matched in the caller's locale, as above. (bash warns at each read when it
# cannot set the caller's LC_ALL again, hence 2>/dev/null.) And "local names; names=(...)" in
# two steps: in one, bash 5.1 drops a \001 before a \177.
filter_files() {
    local input_files
    input_files=("$@")
    local filtered_files=()
    local name name_valid patterns_valid # (see name_matches)
    
    # Create a temporary file to store all candidate files
    local all_files_list="$run_dir/all_files.txt"
    : > "$all_files_list" || list_failed || return 1
    # And one for the links and the like in the input directories, for report_left_out (made
    # below, so that a --files-from pattern never finds it)
    local left_out_list="$run_dir/left_out.txt"
    
    # find gives physical paths (the sources are resolved with realpath), so they are made
    # relative to the physical working directory: from a directory reached through a
    # symlink, the logical one would match none of them and every path would stay absolute
    # (the x, taken off below, keeps a line break at the end of its name, which $(...) would
    # drop). Where it has no path to be found, the names stay absolute, as they do from /.
    local current_dir
    current_dir=$(pwd -P 2>/dev/null && echo x) || current_dir=/
    # What find runs for what is neither a file nor a directory, many names at a time
    local note_left_out='
        LC_ALL=C
        for file; do
            printf "%s\0" "${file#"$list_dir"/}" && continue
            # (not by the shell itself: bash 3.2 would add the name it could not write)
            env echo "The list of links could not be written." >&2
            exit 1
        done >&7'
    
    # Collect all files from input sources, unless --files-from replaces them (below). This
    # shell opens the list, once: a listing still running when a signal ends the run must not
    # open it by name, as run_dir is gone by then. It also goes from source to source, so that
    # a signal to it alone ends the walk with the source being listed.
    [ -n "$files_from" ] || for source in "${input_files[@]}"; do
        if [[ "$source" == *$'\n'* ]]; then
            refuse_line_break "$source"
            return 1
        fi
        # A file is archived by its name as given, so no process is started for it: one for
        # each took most of the run with thousands (#73)
        if [ ! -d "$source" ]; then
            printf '%s\n' "$source" >&8 || list_failed || return 1
            continue
        fi
        (
            LC_ALL=C
            current_dir=${current_dir%$'\n'x}
            # Resolve the directory, to walk it: with realpath, or with cd and pwd -P where that
            # fails or is not installed. cd needs -P, as realpath and the prefix are physical:
            # without it, link/.. is the directory the link is in (#109).
            resolved_source=$(realpath "$source" 2>/dev/null && echo x) \
                || resolved_source=$({ CDPATH='' cd -P -- "$source" && pwd -P && echo x; } 2>/dev/null)
            resolved_source=${resolved_source%$'\n'x}
            
            # (bash 3.2's pwd -P can print another path, also a relative one, when a directory above
            # cannot be read)
            if [[ "$resolved_source" == /* && "$resolved_source" -ef "$source" ]]; then
                find_args=("$resolved_source")
                # macOS's find can say nothing, and exit 0, when it can read a directory but not
                # search it (mode 444), and passes over what is in it. This fails when there is
                # anything. (One that cannot be read shows nothing here: find reports it itself.
                # With color forced on, macOS's ls prints no names in one that cannot be
                # searched.)
                check_dirs='
                    unset CLICOLOR CLICOLOR_FORCE
                    status=0
                    for dir; do
                        [ -x "$dir" ] || [ -z "$(ls -Aq "$dir" 2>/dev/null)" ] && continue
                        printf "%s: Permission denied\n" "$dir" >&2
                        status=1
                    done
                    exit $status'
                if [ "$no_recurse" = true ]; then
                    # Only files in current directory
                    sh -c "$check_dirs" sh "$resolved_source" || exit 4
                    find_args+=(-maxdepth 1 -type f -print0 -o ! -type d -exec sh -c "$note_left_out" sh {} +)
                else
                    find_args+=(-type f -print0 -o -type d -exec sh -c "$check_dirs" sh {} +
                        -o -exec sh -c "$note_left_out" sh {} +)
                fi
                list_dir=$current_dir find "${find_args[@]}" | while IFS= read -r -d '' file; do
                    # Not these lists themselves, when the temporary directory is in the source
                    [ "$file" -ef "$all_files_list" ] && continue
                    [[ "$file" == */left_out.txt && "$file" -ef "$left_out_list" ]] && continue
                    # (the whole path, so also the working directory's own name)
                    if [[ "$file" == *$'\n'* ]]; then
                        refuse_line_break "$file"
                        exit 3
                    fi
                    # Convert absolute path to relative path
                    printf '%s\n' "${file#"$current_dir"/}" || exit 1
                done
                # The loop's status first: find also fails when the loop ends before it does
                listing_status=("${PIPESTATUS[@]}")
                [ "${listing_status[1]}" -eq 0 ] || exit "${listing_status[1]}"
                [ "${listing_status[0]}" -eq 0 ] || exit 4
            else
                # Not the directory's own name instead: it would go into the archive whole,
                # without --exclude, or empty in a zip when it cannot be opened (#111)
                exit 5
            fi
        ) >&8 8>&-
        case $? in
            0) ;;
            3) return 1 ;; # a name was refused, and the message says so
            4)
                # find has named what it could not read: its files would be missing unseen (#96)
                printf "Error: The directory '%s' could not be listed completely.\n" "$source" >&2
                return 1
                ;;
            5)
                printf "Error: The full path of the directory '%s' could not be found. It may be too long, or you may not have permission to open the directory or one above it.\n" "$source" >&2
                return 1
                ;;
            *) list_failed || return 1 ;;
        esac
    done 8>> "$all_files_list" 7> "$left_out_list" || list_failed || return 1
    
    # If --files-from is specified, use that instead of input files
    if [ -n "$files_from" ]; then
        if [ ! -f "$files_from" ]; then
            echo "Error: File list '$files_from' does not exist"
            return 1
        fi
        if [ ! -r "$files_from" ]; then
            echo "Error: File list '$files_from' cannot be read"
            return 1
        fi
        
        # Inputs given as well are not archived: say so rather than drop them unseen
        if [ ${#input_files[@]} -gt 0 ]; then
            echo "⚠️  --files-from gives the files to archive; the input arguments are ignored: ${input_files[*]}" >&2
        fi
        # Without the carriage returns of a list saved with CRLF line ends
        local names_list="$run_dir/files_from.txt"
        LC_ALL=C sed $'s/\r$//' < "$files_from" > "$names_list" || list_failed || return 1
        local files_from_ifs file_matched
        # The last line counts even without a newline after it
        while { IFS= LC_ALL=C read -r line; } 2>/dev/null || [ -n "$line" ]; do
            # Skip blank lines and comments
            [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue

            # Expand glob patterns if any (a name that is itself a file, such as a[1].txt,
            # is taken as it is)
            if [ ! -f "$line" ] && [[ "$line" == *"*"* || "$line" == *"?"* || "$line" == *"["* ]]; then
                # The line is one pattern: with IFS empty it is expanded as a path, not
                # split at spaces first (input dir/*.txt is not "input" and "dir/*.txt")
                files_from_ifs=$IFS
                IFS=
                file_matched=false
                for file in $line; do
                    # The list is one name per line: a name holding a newline would be
                    # read back as two other names
                    if [[ "$file" == *$'\n'* ]]; then
                        IFS=$files_from_ifs
                        echo "Error: --files-from matched a name with a newline in it, which cannot be archived: $line"
                        return 1
                    fi
                    if [ -f "$file" ] && [ ! "$file" -ef "$all_files_list" ] \
                        && [ ! "$file" -ef "$names_list" ]; then
                        # Use the original file path as provided
                        printf '%s\n' "$file" >> "$all_files_list" \
                            || { IFS=$files_from_ifs; list_failed; return 1; }
                        file_matched=true
                    fi
                done
                IFS=$files_from_ifs
                if [ "$file_matched" != true ]; then
                    echo "⚠️  Skipped '$line' from --files-from: it matches no file (directories are not walked)" >&2
                fi
            else
                # Direct file path
                if [ -f "$line" ]; then
                    # Use the original file path as provided
                    printf '%s\n' "$line" >> "$all_files_list" || list_failed || return 1
                else
                    echo "⚠️  Skipped '$line' from --files-from: not a file (directories are not walked)" >&2
                fi
            fi
        done < "$names_list"
    fi
    
    # Apply --exclude patterns
    if [ ${#exclude_patterns[@]} -gt 0 ]; then
        check_patterns "${exclude_patterns[@]}"
        local exclude_list="$run_dir/exclude_list.txt"
        printf '%s\n' "${exclude_patterns[@]}" > "$exclude_list" || list_failed || return 1
        
        # Filter out excluded files
        local temp_list="$run_dir/temp_list.txt"
        : > "$temp_list" || list_failed || return 1
        
        while { IFS= LC_ALL=C read -r file; } 2>/dev/null; do
            local excluded=false
            check_name "$file"
            while { IFS= LC_ALL=C read -r pattern; } 2>/dev/null; do
                # Use glob matching for exclude
                if name_matches "$pattern"; then
                    excluded=true
                    break
                fi
            done < "$exclude_list" || list_failed || return 1
            if [ "$excluded" = false ]; then
                printf '%s\n' "$file" >> "$temp_list" || list_failed || return 1
            fi
        done < "$all_files_list" || list_failed || return 1
        
        mv "$temp_list" "$all_files_list" || list_failed || return 1
    fi
    
    # Apply --include patterns (if specified, only include matching files)
    if [ ${#include_patterns[@]} -gt 0 ]; then
        check_patterns "${include_patterns[@]}"
        local include_list="$run_dir/include_list.txt"
        printf '%s\n' "${include_patterns[@]}" > "$include_list" || list_failed || return 1
        
        # Filter to only included files
        local temp_list="$run_dir/temp_list.txt"
        : > "$temp_list" || list_failed || return 1
        
        while { IFS= LC_ALL=C read -r file; } 2>/dev/null; do
            local included=false
            check_name "$file"
            while { IFS= LC_ALL=C read -r pattern; } 2>/dev/null; do
                # Use glob matching for include
                if name_matches "$pattern"; then
                    included=true
                    break
                fi
            done < "$include_list" || list_failed || return 1
            if [ "$included" = true ]; then
                printf '%s\n' "$file" >> "$temp_list" || list_failed || return 1
            fi
        done < "$all_files_list" || list_failed || return 1
        
        mv "$temp_list" "$all_files_list" || list_failed || return 1
    fi
    
    # Each path once, where it comes first: overlapping inputs or --files-from patterns list a
    # file twice, which tar would store twice and 7z refuse (#131). Two spellings of a path (a
    # and ./a) stay two names.
    local once_list="$run_dir/once_list.txt"
    LC_ALL=C awk '!($0 in seen) { seen[$0]; print }' < "$all_files_list" > "$once_list" \
        || list_failed || return 1
    
    # Read filtered files into array
    while { IFS= LC_ALL=C read -r file; } 2>/dev/null; do
        if [ -n "$file" ]; then
            filtered_files+=("$file")
        fi
    done < "$once_list" || list_failed || return 1
    
    report_left_out "$left_out_list" "$current_dir"
    
    # Return filtered files via global variable
    FILTERED_FILES=("${filtered_files[@]}")
    
    if [ -n "$DEBUG" ]; then
        echo "Debug: Filtered files (${#filtered_files[@]}):"
        for file in "${filtered_files[@]}"; do
            echo "Debug:   - $file"
        done
    fi
}

# pv, with its progress in the file wait_job shows it from when stderr is a terminal
show_pv() {
    if [ -n "$job_errors" ]; then
        pv "${pv_args[@]}" 2> "$job_progress"
    else
        pv "${pv_args[@]}"
    fi
}

# The job that create_archive starts, which uses its variables
run_tar() {
    # (macOS's tar leaves a temporary file there when it is stopped)
    export TMPDIR="$run_dir"
    # A device may be a terminal: as a job is in the background of it, stty tostop would stop
    # the command that writes there, unless that ignores SIGTTOU. (pv handles that itself, so
    # cat writes for it.)
    local writer=( )
    [ "$output_is_stream" != true ] || writer=(/bin/sh -c 'trap "" TTOU; exec "$@"' sh)
    if [ "$have_pv" != true ]; then
        "${writer[@]}" tar -f "$output" "${tar_args[@]}"
        pipeline_status tar $?
    elif [ -n "$compression_tool" ]; then
        tar "${pipe_args[@]}" | show_pv | "${writer[@]}" "$compression_tool" > "$output"
        pipeline_status "tar pv $compression_tool" "${PIPESTATUS[@]}"
    elif [ ${#writer[@]} -gt 0 ]; then
        tar "${pipe_args[@]}" | show_pv | "${writer[@]}" cat > "$output"
        pipeline_status "tar pv cat" "${PIPESTATUS[@]}"
    else
        tar "${pipe_args[@]}" | show_pv > "$output"
        pipeline_status "tar pv" "${PIPESTATUS[@]}"
    fi
}

# Function to create archive
create_archive() {
    local output="$1"
    local compression="$2"
    local no_recurse="$3"
    shift 3  # Remove the first three arguments
    local filtered_files
    filtered_files=("$@")  # Remaining arguments are filtered files
    # Clear them: bash 3.2 copies the positional parameters on every function call made
    # from here, which made a call per file take time in proportion to the number of files
    set --

    if [ -n "$DEBUG" ]; then
        echo "Debug: create_archive received ${#filtered_files[@]} files:"
        for file in "${filtered_files[@]}"; do
            echo "Debug:   - $file"
        done
    fi
    
    local file_counter=0
    local total_files=${#filtered_files[@]}

    # With --verbose, list each file and its size. The sizes come from one stat for them all
    # and are formatted in the shell, so no process starts for each file (#65). They are read
    # in turn from a file, not looked up in an array: bash 3.2 walks an array from its start
    # for each lookup.
    if [ "$verbose" = true ]; then
        local sizes_file="$run_dir/verbose-sizes" size_lines size size_text in_turn=false
        { file_sizes "${filtered_files[@]}" > "$sizes_file"; } 2>/dev/null
        [ -r "$sizes_file" ] || sizes_file=/dev/null
        # A file stat cannot read has no line, so the sizes would not match the names: then
        # each size is read on its own
        size_lines=$(wc -l < "$sizes_file")
        size_lines=${size_lines//[!0-9]/}
        [ "${size_lines:-0}" -eq "$total_files" ] && in_turn=true
        for file in "${filtered_files[@]}"; do
            file_counter=$((file_counter + 1))
            if [ "$in_turn" = true ]; then
                IFS= read -r size <&3 || size=""
            else
                size=$(file_sizes "$file")
            fi
            format_size "$size"
            printf "[%03d/%03d] Processing: %s (%s)\n" "$file_counter" "$total_files" "${file##*/}" "$size_text"
        done 3< "$sizes_file"
        [ "$sizes_file" = /dev/null ] || rm -f "$sizes_file"
    fi
    
    # Check for pv availability
    have_pv=false
    if command -v pv >/dev/null 2>&1; then
        have_pv=true
    fi
    
    # The names go to tar in a list file (see tar_names)
    local tar_list="$run_dir/tar.lst"
    if ! tar_names "$tar_list" "${filtered_files[@]}"; then
        echo "Error: Could not write the list of files to archive."
        return 1
    fi

    # Start timing just before compression begins
    start_time=$(date +%s.%N)
    
    if [ "$have_pv" = true ]; then
        # Use pv for progress monitoring. tar writes to the pipe (-f -), not to $TAPE or
        # its built-in default device. A file named like an option (-v.txt) is archived, as
        # tar reads none from the list.
        local pipe_args=(-c -f - "${tar_create_opts[@]}" --null -T "$tar_list")
        local pv_args=(-s "$total_size") columns
        # In a job pv does not write to the terminal itself (see start_job), so it is told to
        # show its progress anyway, and how wide the terminal is
        if [ -t 2 ]; then
            pv_args+=(-f)
            columns=$(stty size <&2 2>/dev/null)
            columns=${columns##* }
            [[ "$columns" =~ ^[1-9][0-9]*$ ]] && pv_args+=(-w "$columns")
        fi
        if [ -n "$compression_tool" ]; then
            show_command "Creating tar archive with compression and progress" "tar" "${pipe_args[@]}" "|" pv "${pv_args[@]}" "|" "$compression_tool" ">" "$output"
            if [ -n "$DEBUG" ]; then
                echo "Debug: executing: tar ${pipe_args[*]} | pv ${pv_args[*]} | $compression_tool > $output" >&2
            fi
        else
            # No compression
            show_command "Creating tar archive with progress" "tar" "${pipe_args[@]}" "|" pv "${pv_args[@]}" ">" "$output"
            if [ -n "$DEBUG" ]; then
                echo "Debug: executing: tar ${pipe_args[*]} | pv ${pv_args[*]} > $output" >&2
            fi
        fi
    else
        # Fall back to regular tar with appropriate compression
        local tar_args=("-c")
        if [ -n "$compression_tool" ]; then
            case "$compression_tool" in
                bzip2|pbzip2|lbzip2)
                    tar_args+=("-j")
                    ;;
                xz|pxz)
                    tar_args+=("-J")
                    ;;
                pigz|gzip)
                    tar_args+=("-z")
                    ;;
            esac
        fi
        tar_args+=("${tar_create_opts[@]}" --null -T "$tar_list")
        
        show_command "Creating tar archive" "tar" -f "$output" "${tar_args[@]}"
        if [ -n "$DEBUG" ]; then
            echo "Debug: executing: tar -f $output ${tar_args[*]}" >&2
        fi
    fi
    
    start_job "" run_tar
    wait_job
    archive_status=$?
    
    # 3: tar warned, as pipeline_status describes
    if [ "${archive_status:-1}" -eq 0 ] || [ "$archive_status" -eq 3 ]; then
        return "$archive_status"
    else
        echo "Failed to create archive"
        return 1
    fi
}

# Check if input files exist (--files-from gives the list instead)
if [ ${#input_files[@]} -eq 0 ] && [ -z "$files_from" ]; then
    echo "Error: No input files specified."
    exit 2
fi

for file in "${input_files[@]}"; do
    if [ ! -e "$file" ]; then
        echo "Error: Input file or directory '$file' does not exist."
        exit 2
    fi
done

# Most compressors refuse to write to a terminal, but pigz exits 0 when it does, and tar's own
# compression (without pv) writes there
if [ "$output_is_stream" = true ] && [ -n "$compression_tool" ] && output_is_terminal; then
    echo "Error: Output '$output' is a terminal, and a compressed archive is not written to one."
    echo "       Name a file with -o, or use -n without --use for an archive that is not compressed."
    exit 2
fi

# Make a directory with mktemp -d and the arguments after $1, and set the variable named $1 to
# its path. A signal that comes meanwhile ends the run only then, so that the EXIT trap knows
# the directory. mktemp ignores it: Ctrl-C reaches mktemp too, and could end it with the
# directory made but its name not printed. INT, TERM, HUP and QUIT (Ctrl-\, which does not run
# the EXIT trap by itself) leave through exit from then on.
make_run_directory() {
    local var="$1" made="" signalled="" status=0
    shift
    trap 'signalled=130' INT
    trap 'signalled=143' TERM
    trap 'signalled=129' HUP
    trap 'signalled=131' QUIT
    made=$(trap '' INT TERM HUP QUIT; mktemp -d "$@") || status=1
    printf -v "$var" '%s' "$made"
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    trap 'exit 131' QUIT
    [ -z "$signalled" ] || exit "$signalled"
    return "$status"
}

# A private directory for the temporary files of this run (file lists, logs), removed however
# the run ends. The EXIT trap is extended for the staging directory, and cleanup_on_exit
# takes over below. Each ignores a second signal, which could end the cleanup early. (The INT
# trap stays: without it, bash 3.2 can skip the EXIT trap on Ctrl-C. The TERM and HUP traps go
# once run_dir is set: without them bash runs the EXIT trap at once, where with them it would
# wait for find to finish. The QUIT trap stays, as without it bash runs no EXIT trap; Ctrl-\
# ends find too.)
#
# Only this shell may do that. In bash 5.1, a background command that gets a signal right after
# it is started can still run the traps of the shell that started it. (bash 3.2 has no BASHPID:
# there the two are always the same, and its background commands were not seen to do this.)
main_shell="$BASHPID"
in_main_shell() {
    [ "$BASHPID" = "$main_shell" ]
}
run_dir=""
trap 'trap "" INT TERM HUP QUIT; ! in_main_shell || rm -rf -- "$run_dir"' EXIT
# The absolute path, which never starts with a dash, as one under a relative TMPDIR could
if ! make_run_directory run_dir || ! run_dir_absolute=$(CDPATH='' cd -- "$run_dir" && pwd -P); then
    echo "Error: Could not create a temporary directory."
    exit 2
fi
run_dir="$run_dir_absolute"
trap - TERM HUP

# Apply file filtering for all archive types
filter_files "${input_files[@]}"
if [ $? -ne 0 ]; then
    echo "Error: File filtering failed"
    exit 2
fi

# Use filtered files for all operations
if [ ${#FILTERED_FILES[@]} -eq 0 ]; then
    echo "Error: No files match the specified patterns."
    exit 2
fi

# Calculate total size and file count using filtered files
total_size=$(calculate_total_size)
file_count=0
if [ -n "$DEBUG" ]; then
    echo "Debug: Calculating file count..."
fi
for file in "${FILTERED_FILES[@]}"; do
    if [ -d "$file" ]; then
        if [ "$no_recurse" = true ]; then
            count=$(find "$file" -maxdepth 1 -type f | wc -l)
            if [ -n "$DEBUG" ]; then
                echo "Debug:   Directory $file (no-recurse): $count files"
            fi
        else
            count=$(find "$file" -type f | wc -l)
            if [ -n "$DEBUG" ]; then
                echo "Debug:   Directory $file (recursive): $count files"
            fi
        fi
    else
        count=1
        if [ -n "$DEBUG" ]; then
            echo "Debug:   File $file: 1 file"
        fi
    fi
    file_count=$((file_count + count))
done
if [ -n "$DEBUG" ]; then
    echo "Debug: Total file count: $file_count"
fi

if [ $file_count -eq 0 ]; then
    echo "Error: No files found in input directory."
    exit 2
fi

# Convert total size to human readable format for display
human_total_size=$(human_readable_size "$total_size")

# Display initial information
echo "📁 Total files: $file_count"
echo "📦 Total size: $human_total_size"
echo "📄 Output file: $output"
if [ "$use_7z" = true ]; then
    echo "🔧 Compression: 7z"
elif [ "$use_zip" = true ]; then
    echo "🔧 Compression: zip"
else
    echo "🔧 Compression: $(get_compression_display "$compression_tool")"
fi

# Turn echo on again when the run ends at a password prompt: bash 3.2 leaves it off when a signal
# ends read -s. Only in front of the terminal (+): after Ctrl-Z and kill, the shell there has its
# own settings. (Without a ps that says so, the terminal is left as it is. With SIGTTOU ignored,
# stty cannot be stopped if that changes just then.)
restore_terminal() {
    [ -n "$stty_settings" ] || return 0
    case "$(ps -o stat= -p "$$" 2>/dev/null)" in
        *+*) (trap '' TTOU; stty "$stty_settings" 2>/dev/null) ;;
    esac
}

# When prompting for a password interactively, always ask for confirmation
prompt_password() {
    # Keep the password out of --debug's shell trace
    { local trace_was_on=false; [[ $- == *x* ]] && trace_was_on=true; set +x; } 2>/dev/null
    local pass1 pass2 prompt_limited=false
    # A prompted password goes to 7z or openssl, or to gpg, which takes any length
    if [ "$encrypt_method" = "7z" ] || [ "$encrypt_method" = "openssl" ]; then
        prompt_limited=true
    fi
    if [ ! -t 0 ]; then
        # Reached before anything is written (see needs_password_prompt), and from every
        # later prompt, so that no path can encrypt with a password nobody chose
        echo "Error: --encrypt needs a password, and there is no terminal to ask for it on. Give it"
        echo "       with --password or --key-file."
        exit 2
    else
        stty_settings=$(stty -g 2>/dev/null)
        while true; do
            # End of input (Ctrl-D, or a closed terminal) stops the run, rather than asking
            # again for ever
            if ! read -s -p "Enter encryption password: " pass1 \
                || { echo; ! read -s -p "Confirm password: " pass2; }; then
                echo
                echo "Error: No password entered."
                exit 2
            fi
            echo
            if [ "$pass1" != "$pass2" ]; then
                echo "Passwords do not match. Please try again."
            elif [ -z "$pass1" ]; then
                echo "The password cannot be empty. Please try again."
            elif [ -n "$(password_problem "$pass1" "$prompt_limited")" ]; then
                password_problem "$pass1" "$prompt_limited"
            else
                password="$pass1"
                break
            fi
        done
        # (read has turned echo on again)
        stty_settings=""
    fi
    if [ "$trace_was_on" = true ]; then
        set -x
    fi
}

# True when the encryption asked for takes a password, which is prompted for when none was
# given: 7z, openssl, and gpg without --recipient
needs_password_prompt() {
    [ "$encrypt_method" = 7z ] || [ "$encrypt_method" = openssl ] \
        || { [ "$encrypt_method" = gpg ] && [ ${#recipients[@]} -eq 0 ]; }
}

# Whether $1 holds an LF or a CR. (By byte: in an EUC locale on macOS, a byte before one that
# is not a whole character takes it for its second half.)
has_line_break() {
    (LC_ALL=C; [[ "$1" == *$'\n'* || "$1" == *$'\r'* ]])
}

# Print why password $1 cannot be used, or nothing when it can. The tools read it from a
# pipe one line at a time, so a line break would cut it short. When $2 is true the password
# goes to 7z, zip (made by 7z) or openssl: p7zip on macOS keeps only its first 128 bytes, and
# openssl its first 1023, so one limit of 128 bytes covers them all. Call it only while shell
# tracing is off: the body hides itself from the trace, but the call would show its argument.
password_problem() {
    {
        if has_line_break "$1"; then
            echo "Error: Passwords containing a line break are not supported."
            return
        fi
        if [ "$2" = true ]; then
            if [ "$(LC_ALL=C; echo "${#1}")" -gt 128 ]; then
                echo "Error: Passwords longer than 128 bytes are not supported with --7z, --zip or --encrypt=openssl."
            fi
        fi
    } 2>/dev/null
}

# True when a password is set. The test is hidden from --debug's shell trace, which
# would otherwise print the password.
have_password() {
    { [ -n "$password" ]; } 2>/dev/null
}

# Write the password to stdout, once per line requested (default 1), for a tool that reads
# it from a pipe. Command-line arguments are visible to other local users (ps,
# /proc/<pid>/cmdline), so the password is never passed as one. Use it only at the start
# of a pipeline: it turns shell tracing off for good in the subshell it runs in.
feed_password() {
    { set +x; } 2>/dev/null
    local i
    for ((i = 0; i < ${1:-1}; i++)); do
        printf '%s\n' "$password"
    done
}

# Function to read password from key file
read_key_file() {
    local file="$1"
    if [ ! -f "$file" ]; then
        echo "Error: Key file '$file' does not exist"
        exit 2
    fi
    if [ ! -r "$file" ]; then
        echo "Error: Key file '$file' is not readable"
        exit 2
    fi
    # Read the first line and strip whitespace, by byte: macOS's tr stops at a byte that is not
    # valid in the locale. (With <, as head takes - for stdin.) A shell variable cannot hold a
    # NUL byte, so a key with one is refused: it is made a CR, of which none is left by then.
    if ! password=$(set -o pipefail; LC_ALL=C head -n 1 < "$file" | LC_ALL=C tr -d '\r\n\t ' | LC_ALL=C tr '\000' '\r'); then
        echo "Error: Could not read key file '$file'"
        exit 2
    fi
    if has_line_break "$password"; then
        echo "Error: The key in '$file' holds a NUL byte, which a password cannot: the file may be"
        echo "       binary or UTF-16 text. Use a key file in plain text (UTF-8)."
        exit 2
    fi
    if [ -z "$password" ]; then
        echo "Error: Key file '$file' is empty or contains only whitespace"
        exit 2
    fi
    echo "🔑 Using password from key file: $file"
}

# Handle key file if specified
if [ -n "$key_file" ]; then
    if [ -n "$password" ]; then
        echo "Warning: Both --password and --key-file specified, using key file"
    fi
    read_key_file "$key_file"
fi

password_limited=false
if makes_7z || [ "$use_zip" = true ] || [ "$encrypt_method" = "openssl" ]; then
    password_limited=true
fi
if [ -n "$(password_problem "$password" "$password_limited")" ]; then
    password_problem "$password" "$password_limited"
    exit 2
fi

# create_split_archive picks the format from the output name. A split zip is made by zip -s,
# which takes a password only on its command line (visible to other users), and gpg or
# openssl afterwards would encrypt only one part; a split 7z is encrypted by 7z itself, with
# a password. Refuse rather than write parts that are not protected. A split tar is
# encrypted whole.
if [ -n "$split_size" ] && [ "$use_7z" != true ] \
    && { [ "$use_zip" = true ] || [[ "$output" == *.zip ]]; } \
    && { have_password || [ -n "$encrypt_method" ]; }; then
    echo "Error: A split zip archive cannot be encrypted. Use --7z with --split-size for a"
    echo "       password-protected split archive."
    exit 2
fi
if [ -n "$split_size" ] && [[ "$output" == *.7z ]] \
    && { [ "$encrypt_method" = gpg ] || [ "$encrypt_method" = openssl ]; }; then
    echo "Error: A split 7z archive is encrypted by 7z, not --encrypt=$encrypt_method. Use --7z"
    echo "       with a password (--password, --key-file or --encrypt)."
    exit 2
fi
# The manifest is read from the archive, and an encrypted split tar is never written
# unencrypted
if [ -n "$split_size" ] && [ -n "$manifest_format" ] \
    && { [ "$encrypt_method" = gpg ] || [ "$encrypt_method" = openssl ]; }; then
    echo "Error: --manifest cannot be used with --split-size and --encrypt=$encrypt_method."
    exit 2
fi
# unzip cannot read a split zip, so the manifest lists it with 7z: check before building it
if [ -n "$split_size" ] && [ -n "$manifest_format" ] && [[ "$output" == *.zip ]] \
    && ! command -v 7z >/dev/null 2>&1; then
    echo "Error: --manifest with a split zip needs 7z to list it, and 7z is not installed."
    exit 2
fi

# Encryption with no password given asks for one, which needs a terminal: refuse now,
# before anything is written, rather than when the archive is about to be encrypted
if ! have_password && [ ! -t 0 ] && needs_password_prompt; then
    prompt_password
fi

# Whether 7z writes the archive, and is installed
seven_zip_writes() {
    { makes_7z \
        || { [ "$use_zip" = true ] && [ -z "$split_size" ] && have_password; }; } \
        && command -v 7z >/dev/null 2>&1
}

# Print the lines of stdin that are not only ASCII and well-formed UTF-8 sequences (iconv may be
# missing, and macOS's takes some that are not)
not_utf8() {
    LC_ALL=C awk '
        !/^([\001-\177]|[\302-\337][\200-\277]|\340[\240-\277][\200-\277]|[\341-\354\356\357][\200-\277][\200-\277]|\355[\200-\237][\200-\277]|\360[\220-\277][\200-\277][\200-\277]|[\361-\363][\200-\277][\200-\277][\200-\277]|\364[\200-\217][\200-\277][\200-\277])*$/'
}

# p7zip 16.02, in a locale whose character set is ASCII (C, POSIX), says Utf16=off, stores a
# name that is not ASCII garbled, whether given or found in a directory (café as cafÃ©), and
# reads a password that is not ASCII its own way, which other 7-Zips cannot open (#69). When
# 7z writes the archive (--7z, a split .7z, or an unsplit zip with a password) and a name it
# will store, or the password, is not ASCII, each 7z command runs under a UTF-8 locale in
# which 7z says Utf16=on, if one is installed, and so does unzip reading the archive back (in
# an ASCII locale it shows a name 7z marked as UTF-8 as caf#U00e9): seven_zip_env is
# "env LC_ALL=<locale>", or empty, and is expanded unquoted before the command. Not when such
# a name or password is not UTF-8, which 7z then refuses; that, or no UTF-8 locale, gets a
# warning instead, and 7z runs as before. A password for a 7z that is not valid UTF-8 gets a
# warning in any locale: p7zip takes its bytes as Latin-1, and 7-Zip otherwise.
seven_zip_env=""
# It reads the password: shell tracing (--debug) is off while it runs, as in prompt_password.
choose_seven_zip_locale() {
    { local trace_was_on=false; [[ $- == *x* ]] && trace_was_on=true; set +x; } 2>/dev/null
    choose_seven_zip_locale_untraced
    { [ "$trace_was_on" = true ] && set -x; } 2>/dev/null
    return 0
}
choose_seven_zip_locale_untraced() {
    seven_zip_env=""
    seven_zip_writes || return 0
    local odd_password=false
    if makes_7z && feed_password | not_utf8 | LC_ALL=C grep '' >/dev/null; then
        odd_password=true
        echo "⚠️  The password is not valid UTF-8, and 7z versions read such a password in different ways: the archive opens with it in this 7z, but may not in another (p7zip or 7-Zip). A password in UTF-8 avoids it."
    fi
    case "$(locale charmap 2>/dev/null)" in
        ANSI_X3.4-1968|US-ASCII|ASCII) ;;
        *) return 0 ;;
    esac
    7z </dev/null 2>/dev/null | grep -q 'Utf16=off' || return 0
    # (not "password": feed_password would read this function's empty copy)
    local high names secret file locale depth="" walk=( )
    high=$(printf '[\200-\377]')
    # The names 7z will store, those inside a directory too (unless --no-recurse), each as
    # ./name or /name, which find cannot read as an option. xargs splits a long list (ARG_MAX).
    for file in "${FILTERED_FILES[@]}"; do
        case "$file" in
            /*) walk+=("$file") ;;
            *) walk+=("./$file") ;;
        esac
    done
    [ "$no_recurse" = true ] && depth="-maxdepth 1"
    names=$(printf '%s\0' "${walk[@]}" | LC_ALL=C xargs -0 sh -c 'find "$@" '"$depth"' -print 2>/dev/null' find)
    secret=$(feed_password)
    # (grep reads all of it: grep -q would stop at the first match, and were pipefail
    # inherited through SHELLOPTS, the printf it cut off would fail the test)
    printf '%s' "$names" | LC_ALL=C grep "$high" >/dev/null || names=""
    printf '%s' "$secret" | LC_ALL=C grep "$high" >/dev/null || secret=""
    [ -n "$names$secret" ] || return 0
    if command -v iconv >/dev/null 2>&1 \
        && printf '%s\n%s' "$names" "$secret" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1; then
        for locale in C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8 \
            $(locale -a 2>/dev/null | grep -iE '\.utf-?8(@|$)'); do
            if env LC_ALL="$locale" 7z </dev/null 2>/dev/null | grep -q 'Utf16=on'; then
                seven_zip_env="env LC_ALL=$locale"
                return 0
            fi
        done
    fi
    if [ -n "$names" ]; then
        echo "⚠️  This 7z (p7zip 16.02 in an ASCII locale) stores a name that is not ASCII garbled, so it will not be extracted as given. Running fancy-tar under a UTF-8 locale, with names in UTF-8, avoids it."
    fi
    if [ -n "$secret" ] && [ "$odd_password" = false ]; then
        echo "⚠️  This 7z (p7zip 16.02 in an ASCII locale) reads a password that is not ASCII its own way, so other 7-Zip versions may not open the archive with it. Running fancy-tar under a UTF-8 locale, with a UTF-8 password, avoids it."
    fi
}
# When 7z makes a zip, leave out what zip does: 7z would wait for a writer to a FIFO, and read a
# device (#139). Before the checks of the names 7z gets.
if seven_zip_writes && ! makes_7z; then
    sort_zip_files
    if [ ${#zip_files[@]} -eq 0 ]; then
        report_zip_skipped
        echo "❌ There is nothing else to archive; nothing was written to $output."
        exit 2
    fi
    FILTERED_FILES=("${zip_files[@]}")
fi
# A password still to be typed is asked for just before the archive is made, and the locale
# is chosen then
if have_password || ! needs_password_prompt; then
    choose_seven_zip_locale
fi

# Whether a 7z that takes a name that is not valid UTF-8 for another (see refuse_misread_names)
# would take the path of output $1 for another. Returns 1 if not, and 2 if that cannot be told.
# 7z puts a relative path below the working directory (its real path) and takes out each NAME/..,
# but first reads the two, each as a whole: one bad byte changes every character in its part that
# is not ASCII. So those of a valid part are made _, and any other that is left is misread. (NAME
# can be empty: in c\xe9//../o.7z, p7zip 16.02 leaves c\xe9. A working directory that cannot be
# found is left out: 7z cannot find it either.)
misreads_output() {
    local part odd path=""
    [[ "$1" == /* ]] || set -- "$(pwd -P 2>/dev/null)" "$1"
    for part; do
        odd=$(printf '%s\n' "$part" | not_utf8) || return 2
        if [ -z "$odd" ]; then
            part=$(printf '%s' "$part" | LC_ALL=C tr '\200-\377' '_') || return 2
        fi
        path+="$part/"
    done
    path=$(set -o pipefail; printf '%s' "$path" | LC_ALL=C tr '\n' '_' | LC_ALL=C sed \
        -e ':a' -e 's|/\./|/|' -e 'ta' -e ':b' -e 's|/[^/]*/\.\./|/|' -e 'tb') || return 2
    printf '%s\n' "$path" | LC_ALL=C grep "$(printf '[\200-\377]')" >/dev/null
}

# p7zip (16.02 in a UTF-8 locale, 17.05 on macOS in any) reads a name that is not valid UTF-8 as
# if it were Latin-1: given caf\xe9.txt it archives café.txt, if there is one, and exits 0 (#102).
# In the C locale 16.02 finds the right file, but stores it as café.txt all the same. So when 7z
# is to get such a name, ask it for caf\xe9.txt where there is only café.txt: if it finds a file,
# the run is refused. (Not by its version: Debian 12's 7-Zip 26.02, which reads these names
# right, says p7zip 16.02 too.)
# The same goes for output path $1: given c\xe9/o.7z, p7zip writes in cé, and it makes directories
# there also when c\xe9 is the working directory and the path is relative (#137).
refuse_misread_names() {
    local odd_names="$run_dir/odd_names.txt" probe="$run_dir/name_probe" tool count f odd_output=false problem
    seven_zip_writes || return 0
    misreads_output "$1"
    case $? in
        0) odd_output=true ;;
        1) ;;
        *)
            echo "Error: Could not check the path of the output."
            return 1
            ;;
    esac
    if ! printf '%s\n' "${FILTERED_FILES[@]}" | not_utf8 > "$odd_names"; then
        echo "Error: Could not check the names of the files to archive."
        return 1
    fi
    [ -s "$odd_names" ] || [ "$odd_output" = true ] || return 0
    if ! mkdir -p "$probe" || ! echo x > "$probe/"$'caf\xc3\xa9.txt'; then
        echo "Error: Could not check how 7z reads names that are not valid UTF-8."
        return 1
    fi
    # (PATH may find 7z from this directory only. A shell function named 7z, which has no path,
    # cannot be checked: a run with a password does not use it, and one without does.)
    tool=$(command -v 7z)
    [[ "$tool" != [!/]*/* ]] || tool="$PWD/$tool"
    (cd "$probe" && [[ "$tool" == /* ]] || exit 2; $seven_zip_env "$tool" h -spd $'caf\xe9.txt') </dev/null >/dev/null 2>&1
    case $? in
        1) return 0 ;; # (not found)
        0) problem="This 7z reads a name that is not valid UTF-8 as another name" ;;
        *) problem="Could not find out how this 7z reads a name that is not valid UTF-8" ;;
    esac
    # (%q, as a terminal does not show the bytes that are not UTF-8)
    if [ "$odd_output" = true ]; then
        echo "Error: $problem, so it could write the archive to another place than the output path:"
        # (in the C locale, as bash 3.2 quotes such a byte only there)
        [[ "$1" == /* ]] || set -- "$(pwd -P 2>/dev/null)/$1"
        (LC_ALL=C; printf '   %q\n' "$1")
        echo "   Choose an output whose full path is valid UTF-8, or use tar or a current 7-Zip (not p7zip)."
    fi
    [ -s "$odd_names" ] || return 1
    echo "Error: $problem, so it could archive the wrong file:"
    count=0
    while { IFS= LC_ALL=C read -r f; } 2>/dev/null; do
        count=$((count + 1))
        [ "$count" -gt 20 ] || printf '   %q\n' "$f"
    done < "$odd_names"
    [ "$count" -le 20 ] || echo "   and $((count - 20)) more"
    echo "   Rename the files or directories concerned, or use tar or a current 7-Zip (not p7zip)."
    echo "   --exclude leaves out a file by its own name, not by its directory's."
    return 1
}
# The directory the working directory is made in, beside the output (see the staging below).
# 7z takes each NAME/.. out of a path as text, where the system follows NAME when it is a
# symbolic link, so where the output path has a .. 7z gets the full path of that directory
# (#166): with realpath, or with cd and pwd -P where that fails or is not installed, as in
# filter_files. (bash 3.2's pwd -P can print another path, also a relative one, when a directory
# above cannot be read. In C, as an EUC locale can take the last byte of a name and the line
# break after it for one character.)
resolve_stage_parent() {
    local LC_ALL=C
    resolved_parent=$(realpath -- "$stage_parent" 2>/dev/null && echo x)
    resolved_parent=${resolved_parent%$'\n'x}
    [[ "$resolved_parent" == /* && "$resolved_parent" -ef "$stage_parent" ]] && return 0
    resolved_parent=$(CDPATH='' cd -P -- "$stage_parent" && { pwd -P && echo x; } 2>/dev/null)
    resolved_parent=${resolved_parent%$'\n'x}
    [[ "$resolved_parent" == /* && "$resolved_parent" -ef "$stage_parent" ]]
}
stage_parent=$(dirname -- "$output")
# The directory as the output path gives it, when stage_parent is its full path
given_parent=""
if seven_zip_writes && [[ "/$stage_parent/" == */../* ]]; then
    # (cd says why it fails, such as a directory that does not exist)
    if ! resolve_stage_parent; then
        echo "Error: Cannot find the full path of '$stage_parent', which 7z gets for an output path with '..'."
        exit 2
    fi
    given_parent=$stage_parent
    stage_parent=$resolved_parent
fi
refuse_misread_names "$stage_parent/$(basename -- "$output")" || exit 2

# p7zip reads a password from the terminal whenever there is one, ignoring the pipe, and
# only reads stdin when there is none. Prefix a 7z command with "${no_terminal[@]}" to run it
# in a new session with no controlling terminal. Ctrl-C then no longer reaches it, so it runs
# in a job, through run_untied, and stop_job stops it.
if command -v setsid >/dev/null 2>&1; then
    no_terminal=(setsid)
elif command -v perl >/dev/null 2>&1; then
    no_terminal=(perl -MPOSIX -e 'POSIX::setsid() >= 0 or die "setsid: $!\n"; exec @ARGV or die "$ARGV[0]: $!\n"')
else
    no_terminal=()
fi
# Without either, p7zip would ask on the terminal for a password nobody sees: refuse
# (a password for --7z may still be prompted for below)
if [ ${#no_terminal[@]} -eq 0 ] && { have_password || [ "$encrypt_method" = "7z" ]; } \
    && { makes_7z || [ "$use_zip" = true ]; } \
    && command -v 7z >/dev/null 2>&1 && { : </dev/tty; } 2>/dev/null; then
    echo "Error: Passing a password to 7z needs setsid or perl, and neither was found."
    exit 2
fi
password_via_7z=false
zip_tool=""

# In a job: whether a file in zip $1 is not empty. Returns 3 if all are, and 2 if 7z cannot
# list it. (The listing is read whole into memory: grep -q could stop 7z early under pipefail, and
# a listing cut short in a file would look like one of empty files.)
zip_has_contents() {
    local listing
    listing=$($seven_zip_env 7z l -slt -spd "$1" 2>/dev/null) || return 2
    case "$listing" in
        *$'\n'"Size = "[1-9]*) return 0 ;;
        *) return 3 ;;
    esac
}

# 7z writes an archive with an empty password, and exits 0, when the pipe gives it none.
# Fail if the archive opens with an empty password. An archive whose files are all empty
# has nothing encrypted to test, so it is not checked.
refuse_if_empty_password() {
    if [ ! -f "$1" ]; then
        echo "Error: 7z did not write '$(shown "$1")', so it cannot be checked."
        return 1
    fi
    # A bare -p gives 7z an empty password (stdin is empty), off the terminal.
    local errors status
    # A 7z: --7z (which wins over --zip), or a split set named .7z, which
    # create_split_archive builds as 7z without --7z (a password zip is always named .zip)
    if [ "$use_7z" = true ] || [[ "$1" == *.7z.001 ]]; then
        # A 7z's headers are encrypted with the password (-mhe=on). If they open with an empty
        # one, 7z did not get it (it encrypted them with the empty password, or not at all),
        # whatever the archive holds, even only empty files. Only 7z's refusal to open it (status
        # 2: "Wrong password", or for a split set p7zip's "Can not open the file as [7z]
        # archive"), then a listing with the password, shows they are protected; another
        # failure (a usage error, status 7) proves nothing. 7z prints its reason on stdout or
        # stderr, so the ERROR lines of both are kept.
        # Both listings are jobs, which a signal stops, and go into a file beside the archive
        # (in the private staging directory, removed on any exit)
        local error_file
        error_file=$(mktemp "$(dirname -- "$1")/.check.XXXXXX") || return 1
        start_job "$error_file" seven_zip_fed 0 l -slt -spd -p "$1"
        wait_job
        status=$?
        errors=$(cat "$error_file")
        if [ "$status" -eq 0 ]; then
            rm -f "$error_file"
            echo "Error: 7z did not receive the password, so '$(shown "$1")' is not protected by it."
            return 1
        fi
        if [ "$status" -ne 2 ]; then
            rm -f "$error_file"
            echo "Error: 7z could not list '$(shown "$1")', so it cannot be checked."
            printf '%s\n' "$errors" | grep -m 1 -i 'error' | sed 's/^ *//; s/^/       /'
            return 1
        fi
        start_job "$error_file" seven_zip_fed 1 l -slt -spd "$1"
        wait_job
        status=$?
        errors=$(cat "$error_file")
        remove_working_file "$error_file" || return 1
        if [ "$status" -ne 0 ]; then
            echo "Error: 7z could not list '$(shown "$1")' with the password, so it cannot be checked."
            printf '%s\n' "$errors" | grep -m 1 -i 'error' | sed 's/^ *//; s/^/       /'
            return 1
        fi
        return 0
    fi
    # A zip's names are never encrypted (ZipCrypto): fail if its files open with an empty
    # password. A zip whose files are all empty has nothing encrypted to test, so it is not
    # checked.
    start_job /dev/null zip_has_contents "$1"
    wait_job
    status=$?
    [ "$status" -ne 3 ] || return 0
    if [ "$status" -ne 0 ]; then
        echo "Error: 7z could not list '$(shown "$1")', so it cannot be checked."
        # p7zip 17.05 exits 0 when the disk has no room for the end of the zip, which it writes
        # in blocks of up to 4 MB: less than that is then still free. (-P: the free space is
        # the last of three numbers before a percentage; the device before them may have spaces)
        LC_ALL=C df -Pk -- "$(dirname -- "$1")" 2>/dev/null | LC_ALL=C awk '
            NR == 2 && match($0, / [0-9]+ +[0-9]+ +-?[0-9]+ +[0-9]+% /) {
                split(substr($0, RSTART, RLENGTH), size)
                if (size[3] + 0 < 4096)
                    print "       The disk may be full: it has " (size[3] > 0 ? "only " size[3] " KB" : "no space") " left."
            }'
        return 1
    fi
    # Only 7z's refusal to open its files (status 2, which other errors have too, and "Wrong
    # password", before the name of a file) shows they are protected
    start_job "$run_dir/check.out" seven_zip_fed 0 t -spd -p "$1"
    wait_job
    status=$?
    if [ "$status" -eq 0 ]; then
        echo "Error: 7z did not receive the password, so '$(shown "$1")' is not protected by it."
        return 1
    elif [ "$status" -ne 2 ] || ! LC_ALL=C grep -q '^ERROR: [^:/]*Wrong password[?]* : ' "$run_dir/check.out"; then
        echo "Error: 7z could not test '$(shown "$1")', so it cannot be checked."
        return 1
    fi
}

# Replace all interactive password prompts with prompt_password
# For GPG/OpenSSL/7z interactive password entry, use prompt_password
# In the summary, display the correct encryption method
if makes_7z && { have_password || [ "$encrypt_method" = "7z" ]; }; then
    encryption_display="7z AES-256"
elif [ "$use_zip" = true ] && [ -n "$password" ]; then
    encryption_display="zip password"
elif [ "$encrypt_method" = "gpg" ]; then
    encryption_display="gpg"
elif [ "$encrypt_method" = "openssl" ]; then
    encryption_display="openssl"
else
    encryption_display="none"
fi

echo "🔒 Encryption: $encryption_display"
echo "📂 Recursion: $([ "$no_recurse" = true ] && echo "disabled" || echo "enabled")"
echo

# The extension of the --manifest file
manifest_extension() {
    case "$manifest_format" in
        csv|csvhash) echo "csv" ;;
        *) echo "txt" ;;
    esac
}

# Print every name a run writes for archive name $1: the archive, the .gpg that replaces
# it, the .sha256, the manifest and the split part lists. The .sha256 and part lists are
# listed even when this run does not write them, so stale ones are not left beside a new
# archive.
planned_names() {
    local name="$1"
    echo "$name"
    echo "$name.sha256"
    if [ "$encrypt_method" = "gpg" ] && [[ "$name" != *.gpg ]]; then
        echo "$name.gpg"
        echo "$name.gpg.sha256"
    fi
    if [ -n "$manifest_format" ]; then
        echo "$name.$(manifest_extension)"
    fi
    echo "$name.parts.txt"
    echo "$name.parts.sha256"
}

# Print the names for archive name $1 that already exist: those from planned_names, and
# split parts. A symlink counts even when it dangles, except the user's own symlink at the
# output path itself (see classify_output), which the archive is written through.
existing_names() {
    local name="$1" f LC_ALL=C
    while IFS= read -r f; do
        if [ -e "$f" ]; then
            echo "$f"
        elif [ -L "$f" ] && { [ "$f" != "$output" ] || [ "$output_link_trusted" != true ]; }; then
            # A dangling symlink, unless it is the user's own at the output path
            echo "$f"
        fi
    done < <(planned_names "$name")
    # Only a split run writes parts (or replaces those of an earlier one, which left a parts
    # list); the tar part pattern would also match name.gz or name.xz
    [ -n "$split_size" ] || [ -e "$name.parts.txt" ] || return 0
    shopt -s nullglob
    for f in "$name".[a-z][a-z]; do
        echo "$f"
    done
    # 7z and zip parts, as numbered_parts finds them: a wider number only when every narrower
    # width has some, so a file such as name.7z.20241210 is not taken for a part
    local stem="" width found="" line dir=""
    case "$name" in
        *.7z) stem="$name." width=3 ;;
        *.zip) stem="${name%.zip}.z" width=2 ;;
    esac
    if [ -n "$stem" ]; then
        while IFS= read -r -d '' f; do
            echo "$f"
            found="$found$f"$'\n'
        done < <(numbered_parts "$stem" "$width")
        # And the parts an earlier set's list names, which numbered_parts misses once the
        # narrower ones are gone: only names numbered as this archive's parts, in its directory
        if [ -f "$name.parts.txt" ]; then
            [[ "$stem" == */* ]] && dir="${stem%/*}/"
            while IFS= read -r line; do
                f="${line% *}"
                f="$dir${f##*/}"
                [[ "$f" == "$stem"* && "${f#"$stem"}" =~ ^[0-9]{$width,}$ ]] || continue
                case $'\n'"$found" in *$'\n'"$f"$'\n'*) continue ;; esac
                { [ -e "$f" ] || [ -L "$f" ]; } || continue
                echo "$f"
                found="$found$f"$'\n'
            done < "$name.parts.txt"
        fi
    fi
    # Wider tar parts, of any width: those left by earlier runs need not follow one another
    # (see tar_part_globs)
    for f in "$name".z*; do
        is_wide_tar_suffix "${f#"$name".}" && echo "$f"
    done
    shopt -u nullglob
}

# Check whether the output, or any file written beside it, already exists, and handle the
# conflict (a stream target is written as-is). A symlink someone else owns counts as
# existing even when it dangles, so nothing is ever written through it.
found_parts=( )
if [ "$output_is_stream" != true ]; then
    while IFS= read -r f; do
        found_parts+=("$f")
    done < <(existing_names "$output")
fi
# Set when the user chose to overwrite: publishing then replaces the names found here, and
# only those, once the new files are ready (a failed run leaves the old ones in place)
replace_existing=false
if [ ${#found_parts[@]} -gt 0 ]; then
    if [ "$force_overwrite" = true ]; then
        echo "--force specified: Overwriting existing file(s): ${found_parts[*]}"
        replace_existing=true
    elif [ "$no_prompt" = true ]; then
        # In non-interactive mode, automatically rename
        output=$(get_next_filename "$output")
        echo "⚠️  Output file exists, using: $output"
    else
        echo "⚠️  Output file '$output' or files that go with it already exist."
        if [ ${#found_parts[@]} -gt 1 ] || [ "${found_parts[0]}" != "$output" ]; then
            echo "    The following files will be affected:"
            for f in "${found_parts[@]}"; do
                echo "    $f"
            done
        fi
        echo "    Choose an action:"
        echo "    [O]verwrite all"
        echo "    [R]ename automatically (default)"
        echo "    [C]ancel"
        read -r -t 30 choice || choice="r"  # Default to rename after 30 seconds
        choice=$(echo "$choice" | tr '[:upper:]' '[:lower:]')
        case "$choice" in
            o|overwrite)
                echo "Overwriting existing file(s)..."
                replace_existing=true
                ;;
            r|rename|"")
                output=$(get_next_filename "$output")
                echo "Using new filename: $output"
                ;;
            c|cancel)
                echo "Operation cancelled."
                exit 2
                ;;
            *)
                output=$(get_next_filename "$output")
                echo "Invalid choice. Using new filename: $output"
                ;;
        esac
    fi
fi

# Overwriting replaces each name found with a file; a directory there (out.tar.gpg/, say)
# would take the new file inside it instead. A symlink, even to a directory, is itself
# moved aside when publishing, so it is replaced as any file is.
if [ "$replace_existing" = true ]; then
    for f in "${found_parts[@]}"; do
        if [ -d "$f" ] && [ ! -L "$f" ]; then
            echo "Error: Cannot overwrite '$f': it is a directory."
            exit 2
        fi
    done
fi

# Build the archive, and every file written beside it, in a new private directory next to
# the target, then move each one to its final name at the end (publish_staged). A name
# someone swaps for a symlink meanwhile is never written through, and a run that fails
# leaves nothing at the final names. (Where others may rename entries in the target
# directory, i.e. it is writable by them and not sticky, the private directory itself is
# exposed, as the target names always were.) A stream target is written directly.
final_output="$output"
# The user's own dangling symlink at the output path, which the archive is written through
own_output_link=""
if [ -L "$output" ] && [ ! -e "$output" ] && [ "$output_link_trusted" = true ]; then
    own_output_link="$output"
fi
stage=""
keep_stage=false
publishing=false
# The archive that gpg or openssl is to encrypt, until it has been encrypted and removed
to_encrypt=""
# Where run_untied records the PID of a 7z that left its job's process group
untied_file="$run_dir/pid"
# Set below; cleared here so that the exit trap never acts on values from the environment
archive_pid=""
job_running=false
starting=""
if [ "$output_is_stream" != true ]; then
    # Replaced by cleanup_on_exit below; removes both directories if the run stops before then
    trap 'trap "" INT TERM HUP QUIT; if in_main_shell; then rm -rf "$run_dir"; [ "$keep_stage" = true ] || rm -rf "$stage"; fi' EXIT
    if ! make_run_directory stage "$stage_parent/.fancy-tar.XXXXXX"; then
        echo "Error: Cannot create a working directory in '$stage_parent'."
        exit 2
    fi
    output="$stage/$(basename -- "$output")"
    if [ -z "$split_size" ] && { [ "$encrypt_method" = gpg ] || [ "$encrypt_method" = openssl ]; }; then
        to_encrypt="$output"
    fi
fi

# The name staged file $1 gets once published, for messages and file contents
shown() {
    if [ -n "$stage" ] && [[ "$1" == "$stage/"* ]]; then
        local dir=""
        [[ "$final_output" == */* ]] && dir="${final_output%/*}/"
        printf '%s\n' "$dir${1#"$stage/"}"
    else
        printf '%s\n' "$1"
    fi
}

# Print a shasum-style line for file $1, naming it as it will be published
sha256_line() {
    local sum
    sum=$(sha256_hex < "$1") || return 1
    printf '%s  %s\n' "$sum" "$(shown "$1")"
}

# True when the staging directory is a directory of this user's, not a symlink
own_stage() {
    [ -d "$stage" ] && [ ! -L "$stage" ] && [ -O "$stage" ]
}

# Remove file $1 from the staging directory. One that cannot be removed is emptied, and fails.
remove_working_file() {
    own_stage && rm -f "$1" && [ ! -e "$1" ] && return 0
    [ -L "$1" ] || { own_stage && : > "$1"; } 2>/dev/null
    echo "Error: Could not remove the working file '$1'."
    return 1
}

# True when $1 is one of the remaining arguments
in_list() {
    local name="$1" f
    shift
    for f in "$@"; do
        [ "$f" = "$name" ] && return 0
    done
    return 1
}

# True when final name $1 may be replaced: the user chose to overwrite and it was found
# before the run (a name that appears during the run is never replaced)
may_replace() {
    [ "$replace_existing" = true ] && in_list "$1" "${found_parts[@]}"
}

# What publish_staged has done so far, recorded before each step so that a failure or an
# interrupt can undo it: final names linked to a staged file, names created as a copy of
# one, and existing files moved aside (to $backup, inside the staging directory)
linked=()
copied=()
replaced=()
backup=""

# On a volume that cannot hold extended attributes (exFAT, say), macOS keeps those of NAME in
# a second file, ._NAME, which it makes, moves and removes along with NAME. Set when the
# staging directory holds such files.
sidecars=false

# On such a volume, fail if ._NAME exists beside new name $1: macOS would write over it when
# NAME is created, and it may be a file of the user's
check_sidecar() {
    local side="${1%"${1##*/}"}._${1##*/}"
    if [ "$sidecars" = true ] && { [ -e "$side" ] || [ -L "$side" ]; }; then
        echo "Error: '$side' exists, and macOS would replace it along with '$1'; move it away first."
        return 1
    fi
}

# Create $2 as a copy of $1, never writing to an existing name of any kind: perl creates it
# exclusively (O_EXCL), which neither follows a symlink nor opens anything already there.
# Without perl, the shell's noclobber does the same for a new name, and the descriptor is
# checked to be a regular file (noclobber still opens an existing FIFO or device).
# Returns 2 when $2 could not be created, 1 when writing it failed.
copy_new() {
    local src="$1" dest="$2" opened=false status=0
    copied+=("$dest")
    if command -v perl >/dev/null 2>&1; then
        perl -MFcntl -e '
            sysopen(my $out, $ARGV[1], O_WRONLY | O_CREAT | O_EXCL) or exit 2;
            open(my $in, "<", $ARGV[0]) or exit 1;
            while (1) {
                my $n = sysread($in, my $buf, 65536);
                defined $n or exit 1;
                last if $n == 0;
                (syswrite($out, $buf) // -1) == $n or exit 1;
            }
            close($out) or exit 1;' "$src" "$dest" 2>/dev/null
        status=$?
        [ $status -eq 2 ] || opened=true
    else
        set -C
        {
            if [ -f /dev/fd/3 ]; then
                opened=true
                cat "$src" >&3 || status=1
            fi
        } 2>/dev/null 3>"$dest"
        set +C
    fi
    if [ "$opened" != true ]; then
        copied=("${copied[@]:0:${#copied[@]}-1}")
        return 2
    fi
    [ $status -eq 0 ] || return 1
}

# Rename $1 to exactly $2. rename(2) never puts it inside a directory found at $2, as mv
# does with a directory or a symlink to one; mv is the fallback without perl.
rename_exact() {
    if command -v perl >/dev/null 2>&1; then
        perl -e 'rename($ARGV[0], $ARGV[1]) or exit 1' "$1" "$2"
    else
        mv "$1" "$2"
    fi
}

# Move existing name $1 aside, to be put back if publishing does not complete
move_aside() {
    local dest="$1" side
    if [ -d "$dest" ] && [ ! -L "$dest" ]; then
        echo "Error: '$dest' is a directory."
        return 1
    fi
    replaced+=("$dest")
    if ! rename_exact "$dest" "$backup/${dest##*/}" 2>/dev/null || [ -e "$dest" ] || [ -L "$dest" ]; then
        echo "Error: Could not move '$dest' out of the way; not writing over it."
        return 1
    fi
    # macOS may have taken ._NAME along (see sidecars). It is macOS's own if it starts as
    # those files do (AppleDouble); any other is the user's, and goes back with NAME.
    side="$backup/._${dest##*/}"
    if [ -f "$side" ] && [ "$(od -An -N4 -tx1 2>/dev/null < "$side" | tr -d ' \n')" != 00051607 ]; then
        echo "Error: '${dest%"${dest##*/}"}._${dest##*/}' exists, and macOS would replace it along with '$dest'; move it away first."
        return 1
    fi
}

# Make staged file $1 available at $2 without writing through whatever is at $2. ln makes
# the new name with link(), which never follows or replaces an existing entry, so a name
# created during the run makes it fail; where hard links are not supported the file is
# copied with copy_new instead. The staged file stays until every file is in place. An
# existing name is replaced only when the user chose to overwrite it.
publish_file() {
    local src="$1" dest="$2"
    if [ -d "$dest" ] && [ ! -L "$dest" ]; then
        echo "Error: '$dest' is a directory."
        return 1
    fi
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        if ! may_replace "$dest"; then
            echo "Error: '$dest' was created while the archive was being written; not replacing it."
            return 1
        fi
        move_aside "$dest" || return 1
    else
        check_sidecar "$dest" || return 1
    fi
    linked+=("$dest")
    if ln -n "$src" "$dest" 2>/dev/null; then
        if [ -L "$dest" ] || [ ! "$src" -ef "$dest" ]; then
            echo "Error: '$dest' changed while it was being written."
            return 1
        fi
    elif [ -e "$dest" ] || [ -L "$dest" ]; then
        echo "Error: '$dest' was created while the archive was being written; not replacing it."
        return 1
    else
        copy_new "$src" "$dest"
        case $? in
            0) ;;
            2) echo "Error: '$dest' was created while the archive was being written; not replacing it."
               return 1 ;;
            *) echo "Error: Could not write '$dest'."
               return 1 ;;
        esac
    fi
}

# Take back what an unfinished publish_staged did: remove the names linked to a staged
# file (and so still the same file, also where ln put the link inside a directory created
# at the name meanwhile) and the copies this run created, then put back the files moved
# aside. Signals are ignored meanwhile, and each record is cleared once handled, so it
# never runs twice over the same names.
unpublish() {
    local d old
    trap '' INT TERM HUP QUIT
    for d in "${linked[@]}"; do
        if [ -d "$d" ] && [ ! -L "$d" ]; then
            if [ "$d/${d##*/}" -ef "$stage/${d##*/}" ]; then
                rm -f "$d/${d##*/}"
            fi
        elif [ ! -L "$d" ] && [ "$d" -ef "$stage/${d##*/}" ]; then
            rm -f "$d"
        fi
    done
    linked=()
    for d in "${copied[@]}"; do
        if [ -f "$d" ] && [ ! -L "$d" ] && [ -O "$d" ]; then
            rm -f "$d"
        fi
    done
    copied=()
    for d in "${replaced[@]}"; do
        old="$backup/${d##*/}"
        if { [ -e "$old" ] || [ -L "$old" ]; } && [ ! -e "$d" ] && [ ! -L "$d" ]; then
            rename_exact "$old" "$d" || echo "Warning: Could not put back '$d'; it is in '$old'."
        fi
    done
    replaced=()
}

# Write the archive through the user's own dangling symlink $1 at the output path (see
# classify_output). Only that link is followed: its target is created with copy_new, so
# neither a link nor a file put there meanwhile is opened.
publish_through_link() {
    local link="$1" target
    # Kept whole: command substitution would drop a trailing newline from the name
    target=$(readlink -n "$link" && echo x) || return 1
    target="${target%x}"
    [[ "$target" == /* ]] || target="$(dirname -- "$link")/$target"
    check_sidecar "$target" || return 1
    copy_new "$output" "$target"
    case $? in
        0) ;;
        2) echo "Error: '$target' was created while the archive was being written; not replacing it."
           return 1 ;;
        *) echo "Error: Could not write the archive to '$target'."
           return 1 ;;
    esac
}

# Publish every staged file under its final name, all or nothing: the archive goes last,
# so whoever waits for it finds its .sha256 and manifest already there. Files found before
# the run that this one does not replace (with --force or Overwrite, such as split parts
# beyond the new last one) are moved aside as well. If any step fails, the names already
# published are taken back, the files moved aside put back, and the staged files kept.
# A ._NAME that macOS made beside a staged NAME is left out: macOS makes it again beside the
# published one. (The archive itself may be named ._NAME.)
publish_staged() {
    local f dest base
    local -a files=( )
    # Someone able to rename entries in the target directory could have swapped it
    if ! own_stage; then
        echo "Error: The working directory '$stage' was replaced during the run."
        return 1
    fi
    # The output path must still lead to the directory it was made in (by its full path, for 7z)
    if [ -n "$given_parent" ] && ! [ "$given_parent" -ef "$stage_parent" ]; then
        echo "Error: '$given_parent' no longer leads to the directory the archive was made in."
        return 1
    fi
    if [ -z "$split_size" ] && [ ! -s "$output" ]; then
        echo "Error: The archive '$output' is missing or empty."
        return 1
    fi
    shopt -s nullglob
    local staged=("$stage"/* "$stage"/.[!.]* "$stage"/..?*)
    shopt -u nullglob
    backup=$(mktemp -d "$stage/.replaced.XXXXXX") || return 1
    for f in "${staged[@]}"; do
        base="${f##*/}"
        if [ "$f" = "$output" ]; then
            continue
        elif [[ "$base" == ._* ]] && in_list "$stage/${base#._}" "${staged[@]}"; then
            sidecars=true
        else
            files+=("$f")
        fi
    done
    for f in "${files[@]}"; do
        publish_file "$f" "$(shown "$f")" || { unpublish; return 1; }
    done
    if [ -e "$output" ]; then
        dest=$(shown "$output")
        if [ "$dest" = "$own_output_link" ] && [ -L "$dest" ] && [ ! -e "$dest" ] \
            && link_owner_trusted "$dest"; then
            publish_through_link "$dest" || { unpublish; return 1; }
        else
            publish_file "$output" "$dest" || { unpublish; return 1; }
        fi
    fi
    if [ "$replace_existing" = true ]; then
        for f in "${found_parts[@]}"; do
            in_list "$f" "${linked[@]}" "${copied[@]}" && continue
            if [ -e "$f" ] || [ -L "$f" ]; then
                move_aside "$f" || { unpublish; return 1; }
            fi
        done
    fi
    # Everything is in place: from here on, an interrupt or a failure keeps it
    publishing=false
    keep_stage=false
    rm -rf "$stage" || echo "⚠️  Could not remove the staging directory '$stage'."
    return 0
}

# Show tree view if requested: each directory once, with what is in it below it, in the order
# the files are archived (FILTERED_FILES holds files only). Control characters in a name are
# shown as ?, as in archiver_errors.
if [ "$show_tree" = true ]; then
    echo "📂 File structure:"
    printf '%s\n' "${FILTERED_FILES[@]}" | LC_ALL=C awk '
        function shown(name) {
            gsub(/[\001-\037\177]|\302[\200-\237]/, "?", name)
            return name
        }
        {
            gsub(/\/\/+/, "/")
            depth = split($0, part, "/")
            indent = "  "
            # A directory the file before is in too has been printed
            shared = 1
            for (i = 1; i < depth; i++) {
                if (!shared || i >= last_depth || part[i] "" != last[i] "") {
                    shared = 0
                    print indent shown(part[i]) "/"
                    last[i] = part[i]
                }
                indent = indent "  "
            }
            print indent shown(part[depth])
            last_depth = depth
        }'
    echo
fi

# Create archive
echo "Archiving files"
echo "🗜️  Compressing archive..."

# A command started in the background gets its output file as descriptor 8, which this shell
# opens ({ command >&8 8>&- & pid=$!; } 8> file): one started as a signal ends the run must not
# open the file by name, as run_dir may be gone by then. Opening it for the group alone leaves a
# file descriptor 8 of the caller's as it was. When it cannot be opened the command is not
# started: for the progress display and the jobs, that stops the run.
log_failed() {
    echo "Error: Could not write to '$1'."
    exit 2
}

# The logs of the progress display, 7z and zip, which --debug keeps
log_dir="$run_dir"
[ -n "$DEBUG" ] && log_dir="$debug_dir"
progress_file="$log_dir/progress.log"
sevenz_log="$log_dir/7z.log"
zip_log="$log_dir/zip.log"

# Say why zip or 7z ($1) failed with status $2: the last 20 lines of its log $3, which is
# removed at the end of the run. Its progress and banner lines are left out, as zip reports an
# unreadable file among them, far from the end; a line not known to be one of those is kept.
# 7z gives a file name on a line of its own after a warning, or in a list that ends in dashes,
# so there every line is kept: a name may look like a progress line. Neither tool prints the
# password, only 7z's prompt for it. Control characters, which a file name may hold, are shown
# as ?: ASCII's, and the ones UTF-8 writes as \302 and \200 to \237 (bytes it uses in other
# characters too, so they are kept elsewhere). With --debug the log is kept, so only name it.
archiver_errors() {
    if [ -n "$DEBUG" ]; then
        echo "Error: $1 exited with status $2; its output is in $3"
        return
    fi
    echo "Error: $1 exited with status $2."
    LC_ALL=C tr '\000-\010\013-\037\177' '?' < "$3" | LC_ALL=C awk -v tool="$1" -v max=20 '
        function keep() { line[++n % max] = $0 }
        { gsub(/\302[\200-\237]/, "?") }
        tool == "7z" && !in_list && !in_message {
            sub(/^Enter password \(will not be echoed\) ?:/, "")
            sub(/^Verify password \(will not be echoed\) ?:/, "")
        }
        /^[ \t]*$/ { in_message = 0; next }
        tool == "zip" && /^  adding: / { next }
        tool == "zip" { keep(); next }
        /^-+$/ { in_list = 0; next }
        in_list || in_message { keep(); next }
        /^(Scan )?WARNINGS for files/ { in_list = 1 }
        /^(WARNING|ERROR|System ERROR):/ { in_message = 1 }
        /^7-Zip .* : Copyright / || /^p7zip Version / || /^ (32|64)-bit .*locale=/ { next }
        /^Scanning the drive:$/ || /^[0-9]+ (file|folder)s?, .*bytes( \([0-9]+ [KMGT]iB\))?$/ { next }
        /^Creating archive: / || /^Add new data to archive: / || /^Items to compress: [0-9]+$/ { next }
        /^Files read from disk: [0-9]+$/ || /^Archive size: [0-9]+ bytes/ { next }
        { keep() }
        END {
            skipped = n > max ? n - max : 0
            if (skipped)
                print "   (" skipped " earlier lines not shown; --debug keeps the whole log)"
            for (i = skipped + 1; i <= n; i++)
                print "   " line[i % max]
            if (!n)
                print "   (" tool " gave no reason)"
        }'
}

# Start progress monitoring in background
{ show_enhanced_progress "$total_size" >&8 8>&- & progress_pid=$!; } 8> "$progress_file" \
    || log_failed "$progress_file"

# Function to cleanup progress monitoring
cleanup_progress() {
    if [ -n "$progress_pid" ]; then
        kill $progress_pid 2>/dev/null
    fi
}
# Whether every process of group $1 is dead, though not reaped yet (where the first process of
# a container reaps none, they stay). False when ps cannot tell.
only_zombies() {
    ps -A -o pgid= -o stat= 2>/dev/null \
        | awk -v g="$1" '$1 == g && $2 !~ /^Z/ { live = 1 } END { exit live || NR == 0 }'
}
# Stop process group $1 and wait until it is gone: SIGTERM, then SIGKILL when some of it is
# there 2 to 3 seconds later. Stop waiting as long after that: what is left then is dead but
# not reaped, or stuck in the kernel and dies before it runs again.
stop_group() {
    local signal again=0 start i
    for signal in TERM KILL; do
        kill -s "$signal" -- -"$1" 2>/dev/null || return 0
        # (a group that Ctrl-Z paused acts on SIGTERM only once it is continued)
        [ "$signal" = TERM ] && kill -s CONT -- -"$1" 2>/dev/null
        # (SIGKILL again and again, for a process that had just started)
        [ "$signal" = KILL ] && again=KILL
        start=$SECONDS
        for ((i = 1; SECONDS - start < 3; i++)); do
            sleep 0.1
            kill -s "$again" -- -"$1" 2>/dev/null || return 0
            if [ $((i % 5)) -eq 0 ] && only_zombies "$1"; then
                # (in case ps missed such a process)
                kill -s KILL -- -"$1" 2>/dev/null
                return 0
            fi
        done
    done
}
# The commands that make, encrypt, list, test and hash an archive run as a job, one at a time,
# so that a signal can stop them (stop_job) before the directories they use are removed:
#     start_job FILE COMMAND...; wait_job || ...
# COMMAND, a function or a program, runs in the background with an empty stdin, and its stdout
# goes to FILE, or stays this run's own when that is "".
#
# Job control (set -m) gives the job its own process group, in the background of the terminal.
# There a write to the terminal can stop it for good (stty tostop), and pv shows nothing. So
# what it writes to a stderr that is a terminal goes to a file, and pv's progress to another,
# which wait_job shows.
# (SIGKILL to this shell leaves the job running.)
start_job() {
    local out="$1"
    shift
    job_errors=""
    job_progress=""
    if [ -t 2 ]; then
        job_errors="$run_dir/job.err"
        job_progress="$run_dir/job.progress"
        { : > "$job_errors"; } 2>/dev/null && { : > "$job_progress"; } 2>/dev/null || log_failed "$job_errors"
    fi
    # The caller may have closed stderr, which 0>&2 below needs
    : 0>&2 || exec 2>/dev/null
    # $! until the job has started (see stop_job)
    job_before=$!
    archive_pid=""
    job_paused=false
    trap 'job_paused=true' TSTP
    job_running=true
    # The job's stderr is /dev/null until run_job has opened the right one, as bash 3.2 at times
    # reports a harmless "child setpgid" error. Its stdin holds the right one until then: another
    # descriptor could be the one that -o /dev/fd/N names.
    starting="before:$!"
    set -m
    if [ -n "$out" ]; then
        { run_job "$@" >&8 8>&- & archive_pid=$!; } 8> "$out" 0>&2 2>/dev/null || log_failed "$out"
    else
        { run_job "$@" & archive_pid=$!; } 0>&2 2>/dev/null
    fi
    set +m
    starting=""
}
run_job() {
    if [ -n "$job_errors" ]; then
        exec 2> "$job_errors" || exit 125
    else
        exec 2>&0
    fi
    exec </dev/null
    "$@"
}
# Stop the job and every command it started. Its process group goes first: after that nothing
# can start, and untied_file names the 7z that left the group, if any.
stop_job() {
    # $! until archive_pid is set, for a signal right after the launch
    local job=${archive_pid:-$!} untied
    set +m
    [ "$job_running" = true ] || return 0
    # (an earlier process's PID when the job did not start)
    if [ "$job" != "$job_before" ]; then
        stop_group "$job"
        untied=$(cat "$untied_file" 2>/dev/null)
        if [ -n "$untied" ]; then
            stop_group "$untied"
            rm -f "$untied_file"
        fi
    fi
    # (only now: a signal meanwhile makes the exit trap call this again)
    job_running=false
}
# Ctrl-Z does not reach the job's process group, nor the 7z that left it: pause and continue
# them with the run. (Not in the trap itself, where bash 3.2 holds back the signal that stops
# this shell.)
pause_job() {
    local untied=""
    kill -s STOP -- -"$archive_pid" 2>/dev/null
    # (read, not cat: a second Ctrl-Z would stop cat, and this shell would wait for it)
    { read -r untied < "$untied_file"; } 2>/dev/null
    [ -z "$untied" ] || kill -s STOP -- -"$untied" 2>/dev/null
    trap - TSTP
    kill -s TSTP "$$"
    # Continued, in front of the terminal (fg) or not (bg)
    job_in_front=""
    job_paused=false
    trap 'job_paused=true' TSTP
    [ -z "$untied" ] || kill -s CONT -- -"$untied" 2>/dev/null
    kill -s CONT -- -"$archive_pid" 2>/dev/null
}
# Run a short command with its output in file $1, in a process group of its own, as one that
# Ctrl-Z stops would hold up this shell
run_apart() {
    local out="$1"
    shift
    starting="before:$!"
    set -m
    local started=true
    { "$@" >&8 8>&- & } 8> "$out" 2>/dev/null || started=false
    set +m
    starting=""
    # (when $out cannot be opened, $! is another command)
    [ "$started" = false ] || wait $!
    # (a trap that ends this wait early can leave bash 3.2 with its own handler for Ctrl-C,
    # which then does nothing)
    trap 'exit 130' INT
}
# Set the variable named $1 to the first line that a short command prints (see run_apart)
read_apart() {
    local var="$1"
    shift
    run_apart "$run_dir/$var" "$@"
    { read -r "$var" < "$run_dir/$var"; } 2>/dev/null
}
# Show what is new on descriptor $1, the job's errors or progress. (With SIGTTOU ignored, so that
# stty tostop cannot stop the run here when it is in the background after all.)
show_new() {
    local text
    trap '' TTOU
    while { IFS= LC_ALL=C read -r -d '' -n 4096 text <&"$1"; } 2>/dev/null || [ -n "$text" ]; do
        printf '%s' "$text" >&2
    done
    trap - TTOU
}
# Set job_in_front to whether this run is in front of its terminal, has none, or cannot tell
look_in_front() {
    local state="" fields
    job_in_front=true
    { : < /dev/tty; } 2>/dev/null || return
    if { IFS= read -r state < "/proc/$$/stat"; } 2>/dev/null; then
        # (Linux; after the command's name: state ppid pgrp session tty tpgid)
        read -r -a fields <<< "${state##*) }"
        [ "${fields[2]}" = "${fields[5]}" ] || job_in_front=false
        return
    fi
    read_apart state ps -o stat= -p "$$"
    case "$state" in
        ""|*+*) ;;
        *) job_in_front=false ;;
    esac
}
# Set job_time to the time since $1 (from date +%s.%N), as 0m 00.0s. (A date without %N gives
# "N" or nothing after the dot: whole seconds then.)
job_clock() {
    local now="" tenths
    read_apart now date +%s.%N
    [[ "$now" =~ ^[0-9]+\.[0-9]+$ ]] || now="${now%%.*}.0"
    set -- "$1" "${1%%.*}"
    [[ "$1" =~ ^[0-9]+\.[0-9]+$ ]] || set -- "$2.0" "$2"
    [[ "$now" =~ ^[0-9]+\.[0-9]+$ && "$1" =~ ^[0-9]+\.[0-9]+$ ]] || return
    local now_part=${now#*.} start_part=${1#*.}
    tenths=$(( (${now%.*} - $2) * 10 + ${now_part:0:1} - ${start_part:0:1} ))
    [ "$tenths" -ge 0 ] || tenths=0
    printf -v job_time '%dm %02d.%ds' $((tenths / 600)) $((tenths / 10 % 60)) $((tenths % 10))
}
# Say so when no more can be written to $1, a file of messages in run_dir: some may be missing.
# (In a subshell with that file as its stdout, as bash 3.2 writes what failed here once more.)
warn_if_full() {
    (exec >> "$1" && printf '%8192s' "") 2>/dev/null \
        || echo "⚠️  Could not write to '$run_dir' (is it full?), so messages may be missing here."
}
# Wait for the job and return its status (125 when it could not be run). With $1, show that and
# the time meanwhile.
wait_job() {
    local label="$1" begun="" status=125 i nap=0.02 looked=0 spin_chars='|/-\'
    # (Not traced)
    { set +x; } 2>/dev/null
    [ -z "$DEBUG" ] || label=""
    job_in_front=""
    job_time="0m 00.0s"
    [ -z "$label" ] || read_apart begun date +%s.%N
    {
        # Look at the job every 0.1 s (more often at first) rather than wait for it: bash can
        # miss a signal that comes as wait starts, and would then act on it only once the job
        # ends
        for ((i = 0; ; i++)); do
            kill -0 "$archive_pid" 2>/dev/null || break
            [ "$job_paused" = true ] && pause_job
            if [ -n "$job_errors" ]; then
                # While the run is in the background of the terminal, what the job writes is held
                # back. Nothing says when fg or bg changes that, so look each second, and also
                # after the run was stopped. (No trap for SIGCONT: timeout sends it right after
                # SIGTERM, and bash could then lose the SIGTERM.)
                if [ -z "$job_in_front" ] || [ "$SECONDS" -ne "$looked" ]; then
                    looked=$SECONDS
                    look_in_front
                fi
                if [ "$job_in_front" = true ]; then
                    show_new 6
                    show_new 5
                fi
            fi
            if [ -n "$label" ] && [ $((i % 2)) -eq 0 ]; then
                job_clock "$begun"
                printf '\r%s %s ⏳ %s' "$label" "${spin_chars:i / 2 % 4:1}" "$job_time"
            fi
            [ "$i" -lt 5 ] || nap=0.1
            run_apart /dev/null sleep "$nap"
        done
        # From here on Ctrl-Z stops this shell at once, also one that came since the last look
        trap - TSTP
        if [ "$job_paused" = true ]; then
            job_paused=false
            kill -s TSTP "$$"
        fi
        wait "$archive_pid"
        status=$?
        # Also stop what the job left running, as when its shell alone was killed
        stop_job
        archive_pid=""
        if [ -n "$job_errors" ]; then
            # (pv shows no progress in the background, where stty tostop would stop this shell;
            # why it failed is shown)
            look_in_front
            if [ "$job_in_front" = true ]; then
                show_new 5
            elif [ "$status" -ne 0 ]; then
                tr '\r' '\n' < "$job_progress" | grep '^pv:' >&2
            fi
            show_new 6
            warn_if_full "$job_errors"
        fi
    } 6< "${job_errors:-/dev/null}" 5< "${job_progress:-/dev/null}"
    if [ -n "$label" ]; then
        job_clock "$begun"
        printf '\r%s   ⏳ %s\n' "$label" "$job_time"
    fi
    [ -z "$DEBUG" ] || set -x
    return $status
}
# Run a command as a job, then show its output. Returns its status.
show_job() {
    local status=0
    start_job "$run_dir/job.out" "$@"
    wait_job || status=$?
    cat "$run_dir/job.out"
    warn_if_full "$run_dir/job.out"
    return $status
}
# On exit, also remove the staging directory and anything left in it, and take back what an
# interrupted publish put in place
cleanup_on_exit() {
    local status=$?
    in_main_shell || return 0
    # bash ends the run when it cannot start a process. Its status for that differs by version and
    # can be that of Ctrl-C, but $! has not changed. (2: the job's output could not be opened.)
    if [ "$status" -ne 2 ] && [ "$starting" = "before:$!" ]; then
        echo "Error: Could not start a process: too many are running."
    fi
    # A second signal must not end the cleanup early, nor Ctrl-Z hold it up
    trap '' INT TERM HUP QUIT TSTP
    # (a signal may have come in show_new, and what runs below would get its setting)
    trap - TTOU
    restore_terminal
    stop_job
    cleanup_progress
    rm -rf "$run_dir"
    if [ "$publishing" = true ]; then
        unpublish
        # Interrupted: the staged files go too, unless a replaced file could not be put back
        if [ -z "$backup" ] || rmdir "$backup" 2>/dev/null; then
            keep_stage=false
        fi
    fi
    if [ -n "$stage" ] && [ "$keep_stage" != true ] && { ! rm -rf "$stage" || [ -e "$stage" ]; }; then
        if [ -n "$to_encrypt" ] && own_stage; then
            # (an archive named .gpg is renamed to .tmp to encrypt it, and a signal may come in between)
            [ -e "$to_encrypt" ] || to_encrypt="${to_encrypt%.gpg}.tmp"
            [ ! -e "$to_encrypt" ] || remove_working_file "$to_encrypt"
            [ ! -s "$to_encrypt" ] || echo "       It still has its contents: remove it yourself."
        fi
        echo "⚠️  Could not remove the staging directory '$stage'."
    fi
}
trap cleanup_on_exit EXIT

# In a job: run a command that reads the password from its stdin
encrypt_with_password() {
    feed_password | "$@"
}

# Whether gpg encrypts for every --recipient without asking; it prints gpg's reason if not
gpg_never_asks() {
    local check=(gpg --batch --encrypt --output /dev/null) r
    for r in "${recipients[@]}"; do
        check+=(--recipient "$r")
    done
    printf 'x' | "${check[@]}" 2>&1
}

# Stop before anything is published: the staging directory is removed on exit,
# so nothing is written to the output names
fail_before_publish() {
    echo "❌ $1; nothing was written to $(shown "$output")."
    exit 2
}

# Name the files to archive that cannot be found any more, or read, and fail if there are any:
# zip -MM stops at the first, 7z can leave one out without a word, and p7zip never returns from
# making a zip with one (else 7z and tar name each one). Each file is opened, as one can look
# readable and not open: on a network volume, or a socket (not a FIFO, which would block).
report_unusable_files() {
    local f max=20 unusable=( )
    for f in "${FILTERED_FILES[@]}"; do
        if [ -f "$f" ] || [ -S "$f" ]; then
            { true < "$f"; } 2>/dev/null
        else
            [ -r "$f" ]
        fi || unusable+=("$f")
    done
    [ ${#unusable[@]} -gt 0 ] || return 0
    echo "Error: Some files to archive cannot be found (deleted since this run listed them?) or read:"
    for f in "${unusable[@]:0:$max}"; do
        printf '   %s\n' "$(paste_quote "$f")"
    done
    [ ${#unusable[@]} -le "$max" ] || echo "   and $((${#unusable[@]} - max)) more"
    return 1
}

# Enable shell tracing if debug is set
if [ -n "$DEBUG" ]; then
    set -x
fi

if [ -n "$split_size" ]; then
    # The parts are encrypted as they are written, by a command run in the background, so
    # the password is asked for first
    if ! have_password && needs_password_prompt; then
        prompt_password
        choose_seven_zip_locale
        # (7z may read the output path differently in that locale)
        refuse_misread_names "$stage_parent/$(basename -- "$final_output")" || exit 2
    fi
    # gpg encrypts the parts in batch mode, with no terminal to ask whether to use a key that
    # is not trusted: try the recipients first, so that the run stops with gpg's reason
    if [ "$encrypt_method" = gpg ] && [ ${#recipients[@]} -gt 0 ]; then
        start_job "$run_dir/gpg.out" gpg_never_asks
        if ! wait_job; then
            cat "$run_dir/gpg.out"
            echo "Error: gpg cannot encrypt for every --recipient without asking. A split archive is"
            echo "       encrypted with no prompt, so each key must be valid (signed or trusted:"
            echo "       gpg --edit-key <key>, then trust)."
            exit 2
        fi
    fi
    # p7zip holds every part open while it writes or reads a set (the manifest lists a split
    # zip with it), so the soft limit on open files (256 in a macOS terminal, 1024 on most
    # Linux) would cap the number of parts: raise it to the hard limit. Where that fails, or
    # is too low, making or listing the set fails.
    case "$output" in
        *.7z|*.zip) ulimit -Sn hard 2>/dev/null || debug_log "Could not raise the limit on open files" ;;
    esac
    split_output_file="$run_dir/split.out"
    start_job "$split_output_file" create_split_archive "$output" "$split_size" "${FILTERED_FILES[@]}"
    wait_job
    archive_status=$?
    cat "$split_output_file"
elif [ "$use_7z" = true ]; then
    if [ "$encrypt_method" = "7z" ] && ! have_password; then
        prompt_password
        choose_seven_zip_locale
        # (7z may read the output path differently in that locale)
        refuse_misread_names "$stage_parent/$(basename -- "$final_output")" || exit 2
    fi
    start_time=$(date +%s.%N)
    debug_log "Launching 7z with parent PID: $$"
    # -spf2 stores an absolute path as tar does, without the leading /, rather than as a bare
    # name that another file's could collide with (a relative ../ path is still stored bare)
    names_list="$run_dir/names.lst"
    if ! seven_zip_names 7z "$names_list" "${FILTERED_FILES[@]}"; then
        echo "Error: Could not write the list of files to archive."
        exit 2
    fi
    if have_password; then
        # -p with no value makes 7z read the password, then its confirmation, from stdin;
        # -mhe=on encrypts the headers too, so the names cannot be listed without it
        args_7z=(a -sae -t7z -spf2 -spd -scsUTF-8 -p -mhe=on -mx="$compression_level" "$output" "${seven_zip_files[@]}" "@$names_list")
        show_command "Creating 7z archive (password on stdin)" "${no_terminal[@]}" $seven_zip_env 7z "${args_7z[@]}"
        start_job "$sevenz_log" seven_zip_fed 2 "${args_7z[@]}"
        password_via_7z=true
    else
        cmd_7z=($seven_zip_env 7z a -sae -t7z -spf2 -spd -scsUTF-8 -mx="$compression_level" "$output" "${seven_zip_files[@]}" "@$names_list")
        show_command "Creating 7z archive" "${cmd_7z[@]}"
        make_7z() { "${cmd_7z[@]}" 2>&1; }
        start_job "$sevenz_log" make_7z
    fi
    debug_log "7z started with archive_pid: $archive_pid"
    wait_job "Compressing with 7z..."
    archive_status=$?
    [ "$archive_status" -eq 0 ] || archiver_errors 7z "$archive_status" "$sevenz_log"
    end_time=$(date +%s.%N)
elif [ "$use_zip" = true ]; then
    start_time=$(date +%s.%N)
    debug_log "Launching zip with parent PID: $$"
    # A password zip is made by 7z when it is installed (see below). zip gets -MM, as for a
    # split zip (see create_split_archive).
    zip_tool=zip
    have_password && command -v 7z >/dev/null 2>&1 && zip_tool=7z
    names_list="$run_dir/names.lst"
    if ! seven_zip_names "$zip_tool" "$names_list" "${FILTERED_FILES[@]}"; then
        echo "Error: Could not write the list of files to archive."
        exit 2
    fi
    if [ "$zip_tool" = 7z ]; then
        # p7zip would hang (#99)
        report_unusable_files || fail_before_publish "Archive creation failed"
        # zip only takes a password on its command line. 7z writes the same ZipCrypto
        # format and reads the password, then its confirmation, from stdin. -spf2 stores
        # paths as zip does (absolute ones without the leading /), and seven_zip_names keeps
        # a name starting with @ or - from being read as a list file or a switch.
        args_7z=(a -sae -tzip -mem=ZipCrypto -spf2 -spd -scsUTF-8 -p "$output" "${seven_zip_files[@]}" "@$names_list")
        show_command "Creating ZIP archive with 7z (password on stdin)" "${no_terminal[@]}" $seven_zip_env 7z "${args_7z[@]}"
        start_job "$zip_log" seven_zip_fed 2 "${args_7z[@]}"
        password_via_7z=true
    elif have_password; then
        echo "⚠️  7z is not installed, so zip gets the password on its command line, where other"
        echo "   local users can see it while zip runs. Install 7z, or use --7z or --encrypt, to avoid this."
        show_command "Creating ZIP archive" zip -MM -e -P "********" -@ "$output" "${seven_zip_files[@]}" "<" "$names_list"
        make_zip() {
            # Untraced, so --debug does not print the password
            { set +x; } 2>/dev/null
            zip -MM -e -P "$password" -@ "$output" "${seven_zip_files[@]}" < "$names_list" 2>&1
        }
        start_job "$zip_log" make_zip
    else
        cmd_zip=(zip -MM -@ "$output" "${seven_zip_files[@]}")
        show_command "Creating ZIP archive" "${cmd_zip[@]}" "<" "$names_list"
        make_zip() { "${cmd_zip[@]}" < "$names_list" 2>&1; }
        start_job "$zip_log" make_zip
    fi
    debug_log "zip started with archive_pid: $archive_pid"
    wait_job "Compressing with zip..."
    archive_status=$?
    [ "$archive_status" -eq 0 ] || archiver_errors "$zip_tool" "$archive_status" "$zip_log"
    if [ "$archive_status" -ne 0 ] && [ "$zip_tool" = 7z ] \
        && feed_password | LC_ALL=C grep "$(printf '[\200-\377]')" >/dev/null; then
        echo "   7z makes no zip with a password that is not ASCII. Use another password, or --7z."
    fi
    end_time=$(date +%s.%N)
else
    create_archive "$output" "$compression_tool" "$no_recurse" "${FILTERED_FILES[@]}"
    archive_status=$?
fi

# (zip_tool is empty for a split zip, which create_split_archive has checked)
if [ "$zip_tool" = zip ] && [ "${archive_status:-1}" -eq 0 ]; then
    show_job zip_is_complete "$output" || archive_status=1
fi
seven_zip_output=""
seven_zip_incomplete=false
if [ -n "$split_size" ]; then
    [[ "$output" != *.7z ]] || seven_zip_output=$split_output_file
elif [ "$use_7z" = true ]; then
    seven_zip_output=$sevenz_log
elif [ "$zip_tool" = 7z ]; then
    seven_zip_output=$zip_log
fi
if [ -n "$seven_zip_output" ] && [ "${archive_status:-1}" -eq 0 ] \
    && ! seven_zip_is_complete "$seven_zip_output" "$run_dir/names.lst.count"; then
    seven_zip_incomplete=true
    archive_status=1
fi
# (a zip made by zip has had this warning from zip_is_complete)
if [ "$zip_tool" = 7z ] && [ "${archive_status:-1}" -eq 0 ]; then
    report_zip_skipped
fi
# A tar archive (split or not) is kept when tar only warned, but the run exits 1 at the end.
# zip and 7z have their own exit codes, so this is for archives tar built: a split archive
# is built by tar unless its name ends in .zip or .7z.
if [ -n "$split_size" ]; then
    case "$output" in *.zip|*.7z) tar_built=false ;; *) tar_built=true ;; esac
elif [ "$use_7z" = true ] || [ "$use_zip" = true ]; then
    tar_built=false
else
    tar_built=true
fi
tar_warned=false
if [ "$tar_built" = true ] && [ "${archive_status:-1}" -eq 3 ]; then
    tar_warned=true
    archive_status=0
fi
if [ -n "$split_size" ] && [[ "$output" == *.7z ]] && have_password && [ "${archive_status:-1}" -eq 0 ] \
    && ! refuse_if_empty_password "$output.001"; then
    archive_status=1
fi
if [ "$password_via_7z" = true ] && [ "${archive_status:-1}" -eq 0 ] \
    && ! refuse_if_empty_password "$output"; then
    archive_status=1
fi

# Clean up progress monitoring
cleanup_progress

# Put encrypted file $1 in the place of the archive it was made from, under the name $2
finish_encryption() {
    [ -s "$1" ] || fail_before_publish "The encrypted archive is missing or empty"
    remove_working_file "$to_encrypt" || fail_before_publish "Could not finish the encryption"
    to_encrypt=""
    if [ "$1" != "$2" ]; then
        mv -f "$1" "$2" && [ -s "$2" ] || fail_before_publish "Could not finish the encryption"
    fi
    output="$2"
}

# In a job: write the .sha256 of the staged archive
hash_archive() {
    sha256_line "$output" > "$output.sha256"
}

# Test the staged archive with 7z, which gets the password on its stdin
test_with_password() {
    show_job seven_zip_fed 1 t "$output" || fail_before_publish "Archive verification failed"
}

# Verify the staged archive with the test for what was built. A zip with a password is tested
# by 7z, which takes the password on stdin (unzip only takes it on its command line).
verify_with_kind() {
    local kind
    kind=$(verify_kind)
    if [ "$kind" = zip ] && have_password; then
        if ! command -v 7z >/dev/null 2>&1; then
            echo "⚠️  Verification skipped: a zip with a password is tested with 7z, which is not installed."
            return 0
        fi
        show_command "Verifying zip archive (password on stdin)" "${no_terminal[@]}" $seven_zip_env 7z t "$output"
        test_with_password
    elif [ -z "$kind" ]; then
        echo "⚠️  Verification skipped: no test for archives compressed with $compression_tool."
    else
        show_command "Verifying archive" verify_archive "$output" "$kind"
        verify_archive "$output" "$kind" || fail_before_publish "Archive verification failed"
    fi
}

# After a failed 7z: p7zip looks for a directory named with * or ? again beside each file given
# with ./ or ../ in its path, and fails (E_FAIL; 7-Zip 26, errno=22, when a file there has that
# very name). Two such paths can also be stored under one name. $1 is the output of 7z.
seven_zip_path_hint() {
    LC_ALL=C grep -E 'E_FAIL|errno=22|^Duplicate filename' "$1" >/dev/null 2>&1 || return 0
    printf '%s\n' "${FILTERED_FILES[@]}" | LC_ALL=C grep '[*?].*/' >/dev/null || return 0
    printf '%s\n' "${FILTERED_FILES[@]}" | LC_ALL=C grep -E '(^|/)\.\.?/' >/dev/null || return 0
    echo "   A directory to archive has * or ? in its name, and a file is given with ./ or ../ in its"
    echo "   path, which some 7z versions cannot always combine. Give the path without ./ or ../"
    echo "   (q/file or /full/path/file, not ./q/file), or rename the directory."
}

# Move manifest generation to after archive creation but before encryption
if [ "${archive_status:-1}" -eq 0 ]; then
    # Get final archive size using ls for more accurate size (a device has no size to report)
    if [ "$output_is_stream" = true ]; then
        archive_size_human="n/a (not a regular file)"
    elif [ -n "$split_size" ] && [ -f "${output}.parts.txt" ]; then
        read -r archive_size parts_count < <(parts_total "${output}.parts.txt")
        archive_size_human="$(human_readable_size "$archive_size") in ${parts_count:-?} part"
        [ "$parts_count" = 1 ] || archive_size_human="${archive_size_human}s"
    else
        archive_size=$(ls -l "$output" 2>/dev/null | awk '{print $5}')
        archive_size_human=$(human_readable_size $archive_size)
    fi

    # Generate manifest if requested (before encryption)
    if [ -n "$manifest_format" ]; then
        manifest_file="${output}.$(manifest_extension)"
        # (as one job with all the tools it runs, one or more for each file with csvhash)
        if ! show_job write_manifest "$output" "$manifest_format" "$manifest_file"; then
            fail_before_publish "Could not write the manifest $(shown "$manifest_file")"
        fi
        echo "Manifest written to $(shown "$manifest_file")"
    fi

    # Verify archive if requested (before encryption, except for 7z)
    if [ "$verify" = true ] && [ "$use_7z" != true ]; then
        if [ -n "$split_size" ] && [[ "$output" == *.7z ]]; then
            # A split 7z set is tested by create_split_archive
            :
        elif [ -n "$split_size" ]; then
            echo "⚠️  Verification skipped: Archive was split into multiple parts."
            if [[ "$output" == *.zip ]]; then
                echo "   To verify integrity, run: $(split_open_command "$output" | sed 's/^7z x -spd /7z t -spd /')"
            else
                echo "   To verify integrity, first reassemble all parts:"
                echo "   $(split_open_command "$output" "$(join_target "$output")")"
                if [ -n "$(decrypt_command x y)" ]; then
                    echo "   then decrypt them: $(decrypt_command "$(join_target "$output")" "$(join_target "$output").decrypted")"
                    echo "   and then run: $(tar_test_command "$output" "$(join_target "$output").decrypted")"
                else
                    echo "   and then run: $(tar_test_command "$output" "$(join_target "$output")")"
                fi
            fi
        else
            verify_with_kind
        fi
    fi

    # Handle encryption if requested. A split archive's parts were encrypted as they were
    # written (create_split_archive).
    if [ -n "$encrypt_method" ] && [ -n "$split_size" ]; then
        echo "🔒 Every part is encrypted ($encryption_display)"
    elif [ -n "$encrypt_method" ]; then
        echo "🔒 Encrypting archive..."
        if [ "$encrypt_method" = "gpg" ]; then
            # gpg writes NAME.gpg; an archive already named so is renamed first
            if [[ "$output" == *.gpg ]]; then
                gpg_output="$output"
                mv -f "$output" "${output%.gpg}.tmp" \
                    || fail_before_publish "Could not rename the archive to encrypt it"
                to_encrypt="${output%.gpg}.tmp"
            else
                gpg_output="${output}.gpg"
            fi

            if [ ${#recipients[@]} -gt 0 ]; then
                # Public key encryption (multiple recipients supported)
                gpg_args=(--encrypt)
                for r in "${recipients[@]}"; do
                    gpg_args+=(--recipient "$r")
                done
                gpg_args+=(--output "$gpg_output" "$to_encrypt")
                show_command "Encrypting with GPG public key(s)" gpg "${gpg_args[@]}"
                # gpg asks on the terminal whether to use a key that is not trusted, which a job
                # cannot: then it runs in the foreground, and a signal waits for it to end
                start_job /dev/null gpg_never_asks
                if wait_job; then
                    start_job "" gpg --batch "${gpg_args[@]}"
                    wait_job
                else
                    gpg "${gpg_args[@]}"
                fi
                if [ $? -ne 0 ]; then
                    echo "Error: Failed to encrypt with GPG public key(s)"
                    exit 2
                fi
            else
                # Symmetric encryption
                if ! have_password; then
                    prompt_password
                fi
                gpg_sym_args=(--symmetric --cipher-algo AES256 --batch --passphrase-fd 0)
                # gpg 2.1+ needs loopback to take the passphrase from --passphrase-fd; older
                # versions reject the option
                if gpg --dump-options 2>/dev/null | grep -qx -- '--pinentry-mode'; then
                    gpg_sym_args+=(--pinentry-mode loopback)
                fi
                gpg_sym_args+=(--output "$gpg_output" "$to_encrypt")
                show_command "Encrypting with GPG symmetric (passphrase on stdin)" gpg "${gpg_sym_args[@]}"
                start_job "" encrypt_with_password gpg "${gpg_sym_args[@]}"
                if ! wait_job; then
                    echo "Error: Failed to encrypt with GPG"
                    exit 2
                fi
            fi
            finish_encryption "$gpg_output" "$gpg_output"
        elif [ "$encrypt_method" = "openssl" ]; then
            if ! have_password; then
                prompt_password
            fi
            openssl_args=(enc -aes-256-cbc -salt -pbkdf2 -in "$output" -out "${output}.enc" -pass stdin)
            show_command "Encrypting with OpenSSL (password on stdin)" openssl "${openssl_args[@]}"
            start_job "" encrypt_with_password openssl "${openssl_args[@]}"
            if ! wait_job; then
                echo "Error: Failed to encrypt with OpenSSL"
                exit 2
            fi
            finish_encryption "${output}.enc" "$output"
        fi
        echo "✅ Encryption complete"
    fi

    # For 7z, verify after creation (with password if set); a split set was tested by
    # create_split_archive, through its first part
    if [ "$verify" = true ] && [ "$use_7z" = true ] && [ -z "$split_size" ]; then
        if have_password; then
            # 7z asks for the password when it opens the archive (its headers are encrypted), and
            # reads it from stdin
            show_command "Verifying 7z archive (password on stdin)" "${no_terminal[@]}" $seven_zip_env 7z t "$output"
            test_with_password
        else
            verify_with_kind
        fi
    fi

    # Generate hash if requested. A split 7z set has no file at the output name (its parts
    # are .001, .002, ...); create_split_archive hashed each part.
    if [ "$hash_output" = true ] && [ -n "$split_size" ] && [[ "$output" == *.7z ]]; then
        :
    elif [ "$hash_output" = true ]; then
        show_command "Generating SHA256 hash" "$(sha256_command || true)" "$(shown "$output")" ">" "$(shown "$output").sha256"
        start_job /dev/null hash_archive
        wait_job || fail_before_publish "Could not hash the archive"
        echo "🔒 SHA256 hash saved to: $(shown "$output").sha256"
    fi

    # Move the archive and its files from the staging directory to their final names. The
    # staged files are kept until then, even if the run is interrupted meanwhile.
    if [ -n "$stage" ]; then
        keep_stage=true
        publishing=true
        if ! publish_staged; then
            publishing=false
            echo "❌ Nothing was moved into place; the files are in '$stage'."
            exit 2
        fi
        output=$(shown "$output")
        stage=""
    fi

    # Calculate elapsed time with decimal precision
    if [ -z "$start_time" ]; then
        start_time=$end_time
    fi
    if [ -z "$end_time" ]; then
        end_time=$(date +%s.%N)
    fi
    elapsed=$(safe_bc_subtract "$end_time" "$start_time")
    # Ensure minutes is integer and seconds is float with one decimal
    minutes=$(echo "$elapsed/60" | bc)
    seconds=$(echo "$elapsed-($minutes*60)" | bc -l)
    seconds_fmt=$(printf "%.1f" "$seconds")

    # Debug output for timing
    if [ -n "$DEBUG" ]; then
        echo "Debug: Start time: $start_time" >&2
        echo "Debug: End time: $end_time" >&2
        echo "Debug: Raw elapsed: $elapsed" >&2
    fi

    if [ "$tar_warned" = true ]; then
        echo "⚠️  Archive created, but tar reported a problem with the files (see above): $output"
        echo "   Files that changed while tar read them may be incomplete in it (a file that shrank"
        echo "   is padded with zeros). Run again once they are stable."
    else
        echo "✅ Archive created successfully: $output"
    fi
    echo "📏 Archive size: $archive_size_human"
    printf "⏱️  Total time elapsed: %dm %.1fs\n" "$minutes" "$seconds_fmt"

    # Show desktop notification
    notice="Archive created: $output"
    [ "$tar_warned" = true ] && notice="Archive created, but tar reported a problem: $output"
    if command -v notify-send >/dev/null 2>&1; then
        # (fd 9, the names' stdout with --print-filename, is closed for programs that may
        # outlive the run: a reader of the names would wait for them)
        notify-send "📦 fancy-tar" "$notice" 9>&-
    elif command -v osascript >/dev/null 2>&1; then
        # The text is an argument, never part of the AppleScript source
        osascript -e 'on run argv' -e 'display notification (item 1 of argv) with title "📦 fancy-tar"' \
            -e 'end run' "$notice" 9>&-
    fi

    # Open the output folder if requested (a stream target has no folder worth opening)
    if [ "$open_after" = true ] && [ "$output_is_stream" != true ]; then
        output_dir="$(dirname -- "$output")"
        if command -v open >/dev/null 2>&1; then
            open "$output_dir" 9>&-
        elif command -v xdg-open >/dev/null 2>&1; then
            xdg-open "$output_dir" 9>&-
        fi
    fi

    # After archive creation and all processing, before exit 0:
    if [ "$print_filename" = true ]; then
        if [ -n "$split_size" ]; then
            # Output all split part filenames, one per line
            parts_file="${output}.parts.txt"
            if [ -f "$parts_file" ]; then
                # Each line is a name, a space and its size; the name may contain spaces
                sed 's/ [^ ]*$//' "$parts_file" >&9
            else
                # Fallback: try to glob
                for f in "$output"*; do
                    [ -f "$f" ] && echo "$f" >&9
                done
            fi
        else
            echo "$output" >&9
        fi
    fi

    # Exit 1: tar warned, though the archive is kept (exit 2 is a failure, with nothing kept)
    [ "$tar_warned" = true ] && exit 1
    exit 0
else
    if [ "$zip_tool" = zip ] || [ "$seven_zip_incomplete" = true ] \
        || [[ -n "$split_size" && "$output" == *.zip ]]; then
        report_unusable_files
    elif [ -n "$seven_zip_output" ]; then
        seven_zip_path_hint "$seven_zip_output"
    fi
    if [ "$output_is_stream" = true ]; then
        echo "❌ Archive creation failed."
    elif [ -n "$split_size" ] && [ "$archive_status" -eq 4 ]; then
        # create_split_archive checked or listed the parts and failed (see its message above)
        echo "❌ The split archive could not be completed; nothing was written to $(shown "$output")."
    else
        echo "❌ Archive creation failed; nothing was written to $(shown "$output")."
        rm -f "$output"
    fi
    exit 2
fi

