# Changelog

## [Unreleased]

## [1.10.0] - 2026-12-18

### Changed
- **CSV manifests** (`--manifest csv`/`csvhash`) write a Path starting with `=`, `+`, `-`, `@`, `'`, a tab or a carriage return with a `'` in front of it, and quoted, so a spreadsheet opening the manifest reads it as text rather than as a formula. A script reading the manifest back gets the name by dropping one leading `'` from a Path that starts with one. ([#61](https://github.com/jgiambona/fancy-tar/issues/61))
- **A failed `--zip` or `--7z` run** says why: the exit status of zip or 7z and its warnings and errors (the last 20 lines of them), such as the names of unreadable files. It used to say only that the archive could not be created. With `--debug` it names the log, which is kept. ([#82](https://github.com/jgiambona/fancy-tar/issues/82))
- **Zip runs** ignore the default options zip reads from the `ZIPOPT` and `ZIP` environment variables: `-x` there left files out of the archive, and `-m` deleted the files archived. Use `--exclude` instead. ([#81](https://github.com/jgiambona/fancy-tar/issues/81))
- **Tar runs** ignore the default options tar reads from the environment: `TAR_OPTIONS` (GNU tar), and `TAR_WRITER_OPTIONS` and `TAR_READER_OPTIONS` (bsdtar, as on macOS). In `TAR_OPTIONS`, `--exclude` left files out of the archive and `--remove-files` deleted the files archived, and the run reported success. Use `--exclude` instead. A compression level set in `TAR_WRITER_OPTIONS` no longer applies either. ([#134](https://github.com/jgiambona/fancy-tar/issues/134))
- **Files with a line break** in their name or path are refused with exit 2, in a directory or given as an argument, as `--files-from` patterns already did. `--exclude` and `--include` do not skip them. ([#86](https://github.com/jgiambona/fancy-tar/pull/86))
- **`--password` or `--key-file` for a tar without `--encrypt`** stops the run with exit 2 and nothing written, and says to add `--encrypt=gpg` or `--encrypt=openssl`. The option was ignored and the archive was not encrypted, so scripts that do this now stop. `--zip` and `--7z` need no `--encrypt`, as before. ([#161](https://github.com/jgiambona/fancy-tar/issues/161))

### Fixed
- **A run on bash 5.1** (as on Ubuntu 22.04) no longer fails, very rarely, with "Nothing was moved into place" because its own staging directory is gone. A background process of the run could remove it when the run stopped that process just after starting it. ([#115](https://github.com/jgiambona/fancy-tar/issues/115))
- **Names that are not valid UTF-8** (such as one ending in a Latin-1 `é`) are archived by tar and zip under their own names, and listed in the manifest, in a UTF-8 locale on Linux too. ([#86](https://github.com/jgiambona/fancy-tar/pull/86))
- **Large directories** no longer fail with "Argument list too long": tar, zip and 7z get the file names in a list file, and the size total takes one pass, so 40,000 files take about 35 s instead of failing after ten minutes. ([#62](https://github.com/jgiambona/fancy-tar/issues/62))
- **Many files given as arguments** (`fancy-tar dir/* -o out.tar.gz`) take about as long as their directory does: `realpath` was run once for every file. With 5,000 files on macOS that was about 80% of the run's CPU time. ([#73](https://github.com/jgiambona/fancy-tar/issues/73))
- **7z archives with p7zip 16.02** (Ubuntu 22.04's `p7zip-full`) made in the C or POSIX locale store names that are not ASCII as given, and take such a password as other 7-Zips do: 7z runs under a UTF-8 locale (`C.UTF-8`, `en_US.UTF-8` or another installed one) when one is installed. `café.txt`, given or found in a directory, was stored as `cafÃ©.txt`. Without a UTF-8 locale, or with a name that is not UTF-8, 7z runs as before and a warning says such names will not be extracted as given. ([#69](https://github.com/jgiambona/fancy-tar/issues/69))
- **Manifests** of a tar made by bsdtar (macOS) or of a zip give a name holding a tab, a carriage return or another control character as stored, not as the listing escapes it (`\t`, `^I`), and csvhash hashes the member by that name. A zip's names come from 7z where it is installed. Without 7z, a name unzip shows changed keeps that form and gets `N/A (name not exactly readable without 7z)` with a warning: a tab file used to get the hash of a file named `^It`. bsdtar members named with a leading `^` or a trailing `$` get their hash too. ([#67](https://github.com/jgiambona/fancy-tar/issues/67))
- **The header's `Total size`** is cut to one decimal place like every other size line. It was rounded, so 1,999 bytes showed as `2.0KB` there and `1.9KB` in the `--verbose` listing. ([#74](https://github.com/jgiambona/fancy-tar/issues/74))
- **Temporary files** are all removed when a run ends, also when it fails or is interrupted. Every run left two log files in the system temporary directory. `--debug` still keeps its logs, now including `progress.log`. ([#78](https://github.com/jgiambona/fancy-tar/issues/78))
- **A full temporary directory** stops the run with an error and exit 2 when the list of files to archive, or of `--exclude`/`--include` patterns, cannot be written in full. The run went on with the names already written: it could report success with files missing from the archive, or with excluded files in it. ([#83](https://github.com/jgiambona/fancy-tar/issues/83))
- **`--manifest` with a password 7z** no longer fails at times with `Interrupted system call`, or never ends, on a busy Mac (macOS's bash 3.2). ([#77](https://github.com/jgiambona/fancy-tar/issues/77))
- **A split 7z with many parts** no longer fails with "Too many open files". p7zip opens every part at once, so a set could not have more parts than the shell's limit on open files (256 in a macOS terminal, 1024 on most Linux), and neither could a split zip with a manifest. fancy-tar raises the limit for its own run, and for a set of more than 200 parts prints the `ulimit` command that 7z may need to open it. ([#88](https://github.com/jgiambona/fancy-tar/issues/88))
- **Zip manifests on Linux** in a UTF-8 locale give a name holding DEL as stored, with its hash, where 7z is installed. unzip shows DEL there as two other characters, which the manifest kept, and on Fedora the file had no hash. Where unzip cannot tell two such names apart, neither gets a hash. ([#88](https://github.com/jgiambona/fancy-tar/issues/88))
- **Zip archives** are no longer reported as created when a file was deleted before zip read it. zip left it out with a warning nobody saw, and the run exited 0. It now exits 2 and writes nothing, as with tar and 7z, and names the files that cannot be found or read. A warning names any FIFO or device given as an input, which zip leaves out. ([#81](https://github.com/jgiambona/fancy-tar/issues/81))
- **Interrupted split runs** stop the commands that write the parts, and wait for them, before they remove their temporary directories. A run ended by SIGTERM could leave a `.fancy-tar.*` directory beside the output. ([#84](https://github.com/jgiambona/fancy-tar/issues/84))
- **Names holding `*` or `?`**, of files or directories, are archived by 7z (`--7z`, split or not, and `--zip` with a password) as names. 7z read them as patterns, so other files that matched went into the archive too, also ones left out with `--exclude`. ([#108](https://github.com/jgiambona/fancy-tar/issues/108))
- **Files 7z does not find** beside a name holding `*` or `?` fail the run with exit 2. 7z left them out without a word and the run reported success: a file deleted before 7z read it or, with p7zip, one given through a symlink to a directory. On macOS, names with decomposed accents there are now archived. ([#108](https://github.com/jgiambona/fancy-tar/issues/108))
- **Names 7z gets on its command line** (such as one ending in a space) keep their directory in the archive when its name starts with `@` or `-`. ([#108](https://github.com/jgiambona/fancy-tar/issues/108))
- **A directory that cannot be listed completely** stops the run with exit 2 and nothing written, in every format. The files of a subdirectory that could not be read were left out, and the run reported success. `--exclude` does not skip such a directory; to archive the rest, give the other files and directories as inputs. ([#96](https://github.com/jgiambona/fancy-tar/issues/96))
- **Interrupted runs that do not split** stop tar, zip, 7z, gpg or openssl, and wait for them, before they remove their temporary directories, as split runs do. zip and 7z went on in the background for an archive nobody got. An interrupted run usually takes 0.1 to 0.2 s longer to exit, and a run ended while it encrypts no longer finishes encrypting first. Ctrl-Z also pauses a 7z with a password. ([#112](https://github.com/jgiambona/fancy-tar/issues/112))
- **Ctrl-C after Ctrl-Z and `fg`** no longer does nothing at times in a split run on macOS (bash 3.2). ([#112](https://github.com/jgiambona/fancy-tar/issues/112))
- **A failed `mv` or `rm`** while gpg or openssl encryption is finished, or a 7z with a password is checked, stops the run with exit 2 and nothing written. The error was printed, but the run went on and exited 0. ([#122](https://github.com/jgiambona/fancy-tar/issues/122))
- **A run that ends without an archive**, such as a split run whose `split` wrote nothing, exits 2 instead of 0. ([#122](https://github.com/jgiambona/fancy-tar/issues/122))
- **Split tar runs without compression or without encryption** stop with exit 2 and nothing written when the `cat` that passes the archive on fails. The run reported success, and the archive could be cut short. ([#124](https://github.com/jgiambona/fancy-tar/issues/124))
- **A failed split tar run** names the last command in the pipeline that failed. When `split` failed, it could name the compressor, which had only stopped because of that. ([#124](https://github.com/jgiambona/fancy-tar/issues/124))
- **An input directory `realpath` fails on** is now resolved the way it is where `realpath` is not installed. It went into the archive whole, so `--exclude` left nothing out of it. When its full path cannot be found at all (you may not open it or a directory above it, or the path is too long for the system), the run stops with exit 2 and nothing written; `--zip` stored a directory that could not be opened as an empty one, and reported success. ([#111](https://github.com/jgiambona/fancy-tar/issues/111))
- **An input such as `link/..`**, where `link` is a symlink to a directory, gives the parent of the link's target where `realpath` is not installed too. The directory the link is in was archived there. ([#109](https://github.com/jgiambona/fancy-tar/issues/109))
- **Input directories given by absolute path** are archived when the path of the working directory cannot be found (it was removed or, on macOS, is below a directory that you may not read). They were looked for inside the working directory, so the run failed, or archived files of the same path there. ([#111](https://github.com/jgiambona/fancy-tar/issues/111))
- **`--exclude` and `--include`** match names that are not valid UTF-8 by byte, and all names by a pattern that is not valid UTF-8. In a UTF-8 locale on Linux, such a name with a backslash in it could be missed, so that `--exclude` left the file in the archive. In valid names `?` and `[...]` still match a whole character. ([#110](https://github.com/jgiambona/fancy-tar/issues/110))
- **Exit 1** is no longer described, in the message at the end of such a run, `--help`, the README and the man page, as covering files that went away or are missing from the archive. A file that is gone when tar comes to it fails the run with exit 2, as before. ([#106](https://github.com/jgiambona/fancy-tar/issues/106))
- **Interrupting a run as it starts** (Ctrl-C, SIGTERM or SIGHUP) could leave an empty `.fancy-tar.*` directory beside the output or, with Ctrl-C, an empty directory in the system temporary directory. Both are now removed. ([#107](https://github.com/jgiambona/fancy-tar/issues/107))
- **`--zip` with a password** no longer hangs with p7zip (16.02, 17.05) when a file cannot be read. The files are checked before 7z starts, and the run stops with exit 2 and nothing written, naming those that cannot be read. ([#99](https://github.com/jgiambona/fancy-tar/issues/99))
- **p7zip and names that are not valid UTF-8** (such as `caf\xe9.txt`, with a Latin-1 `é`): when 7z makes the archive (`--7z`, split or not, or `--zip` with a password) and reads such a name as another, the run stops with exit 2 and nothing written, and names the files. p7zip 16.02 in a UTF-8 locale, and 17.05 on macOS, archived `café.txt` in its place when there was one, and the run reported success. 7-Zip versions that read such names as they are still archive them. ([#102](https://github.com/jgiambona/fancy-tar/issues/102))
- **`--zip` with a password on a full disk** says that the disk may be full, and how much space it has left, when 7z cannot list the zip it made and less than 4 MB is free. p7zip 17.05 can report success there, so the run said only that 7z could not list the archive. ([#100](https://github.com/jgiambona/fancy-tar/issues/100))
- **Split zips that p7zip 16.02 cannot open** (Ubuntu 22.04): a set whose list of files starts before its last part, as with many files or small parts, now comes with a line saying that p7zip 17.05 or a current 7-Zip is needed, also in its manifest. The printed `7z` command failed there with "Unexpected end of archive" and no explanation. When `--manifest` fails for that reason, the error says so. ([#103](https://github.com/jgiambona/fancy-tar/issues/103))
- **Split zips that no 7z can open** are no longer reported as created. When only the end record of the zip falls in the last part, zip writes a wrong part number in it. The run now exits 2 with nothing written, and says to try another `--split-size`. ([#142](https://github.com/jgiambona/fancy-tar/issues/142))
- **Manifests of a zip** warn in every format, also for a zip with a password, when names in them may not be exact, and say how many. Only csvhash did, and not for every such name; the warning now speaks of names, and of hashes only where one is missing for that reason. It also covers split zips, where p7zip can list a name that is not ASCII otherwise than zip stored it. csvhash writes `N/A (name not exactly readable)`, or `... without 7z)` where 7z is not installed, instead of `N/A (unreadable)` for a file whose name may be changed and that could not be found by it. ([#104](https://github.com/jgiambona/fancy-tar/issues/104))
- **SIGTERM and SIGHUP** stop a run at once also while it writes the manifest, verifies an archive, hashes it or checks what zip or 7z made. The run went on until the tool it was running had finished, or with `--manifest csvhash` the file being hashed. Ctrl-Z also pauses the 7z that lists a 7z with a password for the manifest, and Ctrl-\ stops the tools as Ctrl-C does, and removes the temporary directories, from the time the archive is made. ([#119](https://github.com/jgiambona/fancy-tar/issues/119))
- **`-o /dev/stdin`**, `/dev/fd/0` or another name for standard input is refused with exit 2. On Linux the run never ended or, without pv, reported success, and the archive was written nowhere. Other descriptors, such as `-o /dev/fd/3`, work as before. ([#120](https://github.com/jgiambona/fancy-tar/issues/120))
- **A compressed archive to a terminal** (`-o /dev/tty`) is refused with exit 2 before any work, whichever tool compresses it. pigz writes nothing there but exits 0, so the run reported success. Without pv, tar did write the compressed data to the terminal; that is refused too. With `-n` (and no `--use`) the archive is written as before. ([#121](https://github.com/jgiambona/fancy-tar/issues/121))
- **On an exFAT volume on macOS**, and others that cannot hold extended attributes, runs with `--hash`, `--manifest` or `--split-size`, and any run with `--force` over an earlier archive, no longer fail with "was created while the archive was being written". macOS keeps the attributes of `NAME` in `._NAME` there, and fancy-tar took its own such files for someone else's. A `._NAME` beside the output that is not macOS's own still stops the run with exit 2, as macOS would replace it. ([#125](https://github.com/jgiambona/fancy-tar/issues/125))
- **`--manifest` with a split tar** stops the run with exit 2 and nothing written when a command that finds or decompresses the parts fails as they are read back for the list of files. The manifest could lack files, and the run reported success. With `csvhash`, files also get their hash where SIGPIPE is ignored: a large archive gave `N/A (unreadable)` there. ([#127](https://github.com/jgiambona/fancy-tar/issues/127))
- **Symbolic links in an input directory** are no longer left out without a word. As before, they are not archived, and neither are sockets, FIFOs and devices; now one line on stderr says how many there are and names up to three, and the README and man page say what to do instead. The exit status does not change. ([#129](https://github.com/jgiambona/fancy-tar/issues/129))
- **`--manifest` with a tar made by GNU tar** lists every entry with its own size, date and attributes when the target of a symbolic link holds a line break. The run normally stopped with exit 2 and nothing written. ([#154](https://github.com/jgiambona/fancy-tar/issues/154))
- **Options given as `--name=VALUE`** take the value as given. In a UTF-8 locale on Linux, a value that is not valid UTF-8 and has a backslash after a character cut short was changed, so fancy-tar used another value than the one given: `--files-from=NAME`, for one, said that the file does not exist. `--name VALUE` was right. ([#132](https://github.com/jgiambona/fancy-tar/issues/132))
- **A file given twice**, by `--files-from` patterns that overlap or as a file and its directory, is archived once (in a tar, where it comes first), when its path is the same each time (`a.txt` and `./a.txt` are two). A tar stored it twice, `--7z` failed with "Duplicate filename on disk", and the file count and total size counted it twice in every format. ([#131](https://github.com/jgiambona/fancy-tar/issues/131))
- **`--key-file` with a key that is not valid UTF-8** reads the whole first line on macOS too. In a UTF-8 locale there, the password ended at the first such byte, so the archive did not open with the key; when the key began with one, the run said that the key file is empty. An archive made so opens with the part of the key before that byte. With `--7z`, a warning now says that another 7z may read such a password in a different way, and with `--zip`, 7z refuses it, so the run stops with exit 2 and says why. ([#160](https://github.com/jgiambona/fancy-tar/issues/160))
- **A key file with a NUL byte in its first line** (as in many binary and UTF-16 files) is refused with exit 2. The password was the line without its NUL bytes, so the archive did not open with the key; one made so opens with that. A key file named `-` or `-n` is now read as a file. A line break in `--password` is refused in every locale; in an EUC one on macOS, it was missed after a byte that is not a whole character. ([#160](https://github.com/jgiambona/fancy-tar/issues/160))
- **A split archive named just `.7z` or `.zip`** is renamed to `_1.7z` or `_1.zip` when there is one already. It became `.7z_1` or `.zip_1` without `--7z` or `--zip`, and was then made as a tar. ([#161](https://github.com/jgiambona/fancy-tar/issues/161))
- **The limit of 128 bytes for a password** with 7z also applies to a split archive named `.7z` without `--7z`: the run stops with exit 2. On macOS, p7zip used only the first 128 bytes of a longer one there, so the archive opens with those. ([#160](https://github.com/jgiambona/fancy-tar/issues/160))
- **`Encryption:`** in the output says `7z AES-256` for `--7z --key-file`, and for a split archive named `.7z` with a password but without `--7z`. It said `none`, though the archive was encrypted. ([#161](https://github.com/jgiambona/fancy-tar/issues/161))
- **p7zip and an output path that is not valid UTF-8**: when 7z makes the archive (`--7z`, split or not, or `--zip` with a password) and reads the output's full path as another, the run stops with exit 2 and nothing written, and shows the path. It failed without giving the reason, and left the archive or an empty `.fancy-tar.*` directory in the other directory (`cé` for `c\xe9`). A relative output in a working directory of such a name is refused too; with `--7z` that worked, but left the empty directory. 7-Zip versions that read such paths as they are still write there. ([#137](https://github.com/jgiambona/fancy-tar/issues/137))
- **An output path with `..` after a symbolic link** (`-o link/../o.7z`) works when 7z makes the archive (`--7z`, split or not, or `--zip` with a password). 7z took `link/..` out of the path as text, while the system follows the link: the run left an empty `.fancy-tar.*` directory in the working directory or, with a password, failed. 7z now gets the full path of the directory such an output is in; the archive and the files beside it are written at the path given, and messages show it. p7zip 16.02 did the same with `a//../o.7z`. When that full path cannot be found, the run stops with exit 2. ([#166](https://github.com/jgiambona/fancy-tar/issues/166))
- **`--zip` with a password** no longer hangs when a FIFO is given as an input and nothing writes to it. FIFOs and devices given as inputs, and links to them, are left out with a warning that names them, as without a password; a device was stored as a file before. When nothing else is given, the run stops with exit 2. ([#139](https://github.com/jgiambona/fancy-tar/issues/139))
- **Manifests of a 7z or a split zip** keep the control character `0x1f` at the end of a name. It was dropped, and csvhash could give such a file the hash of another one, whose name is the same without it. ([#146](https://github.com/jgiambona/fancy-tar/issues/146))
- **Interrupting a run at its password prompt** (Ctrl-C, Ctrl-\, SIGTERM or SIGHUP) no longer leaves the terminal's echo off on macOS (bash 3.2), where what was typed next was not shown. ([#148](https://github.com/jgiambona/fancy-tar/issues/148))
- **Ctrl-\ early in a run**, such as while the files are being listed, no longer leaves an empty directory in the system temporary directory, or beside the output. ([#148](https://github.com/jgiambona/fancy-tar/issues/148))
- **CSV manifests of a tar** give the right size and date when a file's owner or group name holds a space (`domain users`), with GNU tar and bsdtar. They gave the next column instead, and the run exited 0. ([#156](https://github.com/jgiambona/fancy-tar/issues/156))
- **csvhash manifests of a tar** give a hard link to a symbolic link `N/A (symlink)`, as the link it names gets. It got the SHA256 of empty input. A hard link that names another hard link has the contents of the first member, with its size and hash. ([#157](https://github.com/jgiambona/fancy-tar/issues/157))
- **README examples of encryption** run as written. Seven of them gave `--password` with no value after it, so they stopped with an error or took the folder name as the password. They now leave the password out where fancy-tar asks for it (`--encrypt=openssl`, `--7z --encrypt`) and use `--key-file` for a zip, for which it does not ask. ([#159](https://github.com/jgiambona/fancy-tar/issues/159))
- **Bash completion** completes the value after an option that takes one: file names after `-o`, `--key-file` and `--files-from`, formats after `--manifest`, GnuPG keys after `--recipient`, and nothing after `--password`, `--exclude` and `--include`. It offered fancy-tar's option names there. `--compression=`, `--use=`, `--split-size=` and `--encrypt=` complete their values with bash 4 and later too, with no space after the `=`, and input files are completed. Options fancy-tar does not accept where they are typed (`-s`, `--manifest=`, and `--version` or `--self-test` after the first word) are no longer offered. ([#172](https://github.com/jgiambona/fancy-tar/issues/172))
- **`-t`** works again as the short form of `--tree`. It was documented, but refused as an unknown option since 1.7.2. ([#175](https://github.com/jgiambona/fancy-tar/issues/175))
- **`-s`** ("slower but better compression") is no longer listed in `--help`, the README, the man page and the zsh and fish completions. It has been refused as an unknown option since 1.7.2, and before that it only added pauses to the run and did not compress better. `-h` and `-v` are now listed everywhere, and zsh no longer joins short options (`-nf`), which fancy-tar does not take. ([#175](https://github.com/jgiambona/fancy-tar/issues/175))
- **Bash completion** of a value or file name with a `:` or `=` in it works, with and without the bash-completion package: nothing is offered within a password (`--password ab:c`), and the rest of the name is completed after the `:` or `=` (`--key-file d/a:`). Bash 4 and later offered names for the part after it, and bash 3.2 inserted the whole path again. Without the package, a name with a quote or backslash is completed as typed; another file's name could be put in its place. ([#176](https://github.com/jgiambona/fancy-tar/issues/176))
- **`--tree`** shows the directories: each one once, with its files indented below it. It printed only the names of the files, all with the same indent, so files of the same name in different directories could not be told apart. Control characters in a name are shown as `?`. ([#178](https://github.com/jgiambona/fancy-tar/issues/178))

## [1.9.0] - 2026-12-14

This release changes some behaviour scripts may rely on: several option combinations that used to do the wrong thing quietly are now refused with exit 2, `--print-filename` keeps status output off stdout, and CSV manifests quote fields that need it. See **Changed** below.

### Changed
- **`--print-filename`** now sends every status line, warning and error to stderr, so stdout carries only the archive name, or a split run's part names, one per line, as the README describes. ([#51](https://github.com/jgiambona/fancy-tar/issues/51))
- **CSV manifests** (`--manifest csv`/`csvhash`) quote a field holding a comma, a double quote or a line break, as RFC 4180 has it, and write the compression ratio with a decimal point in every locale. A name with a comma or a quote shifted every later column. Fields that need no quoting are unchanged. ([#54](https://github.com/jgiambona/fancy-tar/issues/54))
- **New refusals (exit 2, before anything is written):**
  - `--7z` with an output name not ending in `.7z`, and `--zip` with one not ending in `.zip`. 7z picked the format from the name, so `--7z -o out.zip` wrote a ZipCrypto zip while reporting 7z AES-256. A name without an extension still gets `.7z`/`.zip` added. ([#23](https://github.com/jgiambona/fancy-tar/issues/23), [#32](https://github.com/jgiambona/fancy-tar/issues/32))
  - Encryption with no password when there is no terminal to ask on. It used to fall back to the fixed password `test`. The prompt also refuses an empty password. ([#19](https://github.com/jgiambona/fancy-tar/issues/19))
  - `--recipient` without `--encrypt=gpg`. It was silently dropped, so the archive was written unencrypted or under a password. ([#36](https://github.com/jgiambona/fancy-tar/issues/36))
  - A password-protected split zip (`--zip --split-size` with a password); use `--7z` instead. ([#22](https://github.com/jgiambona/fancy-tar/issues/22))
  - `-o` naming a directory, or a value starting with `-` (write `./-name`). ([#42](https://github.com/jgiambona/fancy-tar/issues/42), [#46](https://github.com/jgiambona/fancy-tar/issues/46))

### Security
- **Split archives with `--encrypt`** encrypted only the first part, leaving the other parts in plaintext while reporting "Encryption complete". Split tar is now encrypted before it is split, so every part is ciphertext; split 7z gets its password like an unsplit one. ([#22](https://github.com/jgiambona/fancy-tar/issues/22))
- **Passwords** are passed to 7z, gpg and openssl through a pipe instead of on the command line, where other users could read them in the process list. ([#8](https://github.com/jgiambona/fancy-tar/issues/8))
- **`--7z` with a password** now encrypts the archive's headers too (`-mhe=on`), as `--help` promised, so file names are not stored in the clear. ([#33](https://github.com/jgiambona/fancy-tar/issues/33))
- **Outputs are built in a private directory** and moved into place at the end, all or nothing, so a symlink or a file that appears at an output name during the run is never followed or overwritten. ([#7](https://github.com/jgiambona/fancy-tar/issues/7))

### Fixed
- **tar failures** in archive pipelines were reported as success. A tar that warns (a file changed while read) keeps the archive and exits 1; any other failure exits 2 with nothing written. ([#11](https://github.com/jgiambona/fancy-tar/issues/11))
- **`--hash`** works where Perl's `shasum` is not installed (a minimal Fedora), using `sha256sum`, `shasum` or `openssl`; with none of them it is refused up front, and csvhash marks its files `N/A (no hash tool)` instead of writing `NO_HASH_TOOL_FOUND` as a hash. ([#57](https://github.com/jgiambona/fancy-tar/issues/57))
- **Manifests** list what is actually in the archive, read by the format built rather than the output's name, and list a split set whole; csvhash gives each member its own hash for names with wildcards, control characters, leading `-` or `@`, and hard links. A manifest or parts list that cannot be written stops the run. ([#14](https://github.com/jgiambona/fancy-tar/issues/14), [#28](https://github.com/jgiambona/fancy-tar/issues/28), [#41](https://github.com/jgiambona/fancy-tar/issues/41))
- **Split archives:** the summary reports the total size of all parts; zip's `.z01`… parts are listed and hashed; the printed reassembly commands work as pasted for any name. ([#10](https://github.com/jgiambona/fancy-tar/issues/10), [#13](https://github.com/jgiambona/fancy-tar/issues/13))
- **File names:** GNU tar no longer reads a backslash in a name as an escape (a file could be lost); `--files-from` reads each line as one pattern and works without other inputs; names `echo` would alter are kept; output names starting with `-` no longer reach tools as options; gpg gets `--recipient` arguments as given. ([#38](https://github.com/jgiambona/fancy-tar/issues/38), [#45](https://github.com/jgiambona/fancy-tar/issues/45), [#46](https://github.com/jgiambona/fancy-tar/issues/46))
- **7z without an extension:** the `.7z` 7z adds is checked and reported. ([#9](https://github.com/jgiambona/fancy-tar/issues/9))
- **Renames** of an existing output are built from the file name only (`-o my.dir/backup` became `my_1.dir/backup`). ([#16](https://github.com/jgiambona/fancy-tar/issues/16))
- **`--self-test`** no longer waits for input when stdin is not a terminal. ([#12](https://github.com/jgiambona/fancy-tar/issues/12))
- **bsdtar without pv** (macOS) builds tar archives correctly; `update_version.sh` works with BSD sed. ([#15](https://github.com/jgiambona/fancy-tar/issues/15), [#17](https://github.com/jgiambona/fancy-tar/issues/17))

## [1.8.6] - 2026-12-09

### Fixed
- **Device outputs** (e.g. `-o /dev/null`, a tape drive or a FIFO): fancy-tar now writes to them as-is. It no longer offers to overwrite, rename or delete them (as root, choosing Overwrite replaced `/dev/null` with a regular file), and the final summary no longer prints `(standard_in) 1: syntax error` and `[: -eq: unary operator expected`. Options that need a regular file (`--zip`, `--7z`, `--split-size`, encryption, `--hash`, `--manifest`, `--verify`) are refused with a clear error for such outputs. A FIFO is only written to this way when it belongs to you, and a symlink only when the link belongs to you or root; anything else is still treated as an existing file. An output that is the same file as fancy-tar's stdout or stderr (e.g. `-o /dev/stdout`) is refused, because fancy-tar prints its status there; `/dev/null` is always allowed. ([#1](https://github.com/jgiambona/fancy-tar/issues/1))
- **Dangling symlinks at the output path**: a symlink owned by another user is now treated as an existing file even when its target does not exist, so it goes through the usual rename/prompt/`--force` handling instead of being followed; if such a link cannot be removed, fancy-tar stops rather than writing through it. Automatic renames also skip names taken by symlinks, and output names containing spaces or glob characters are matched literally. With `--zip`, an output name without an extension is now reported (and checked) as the `.zip` file zip actually writes.
- **Packaging dependencies**: the Debian package depended on `gnu-tar`, which does not exist in Debian, so `apt install` of the .deb failed; it now depends on `tar`. Both the .deb and the RPM now declare `bc` (used for the size and time display) and `gzip` (the RPM also `gawk`, `findutils` and `coreutils`), and recommend rather than require `zip`, 7-Zip, GPG and OpenSSL.

## [1.8.5] - 2025-07-23

### Fixed
- Robustly parse tar -tvf output for manifest CSV generation, ensuring correct extraction of file size, date, and filenames (including those with spaces). This resolves issues where manifest columns were misaligned or contained incorrect user/group data.

## [1.8.4] - 2025-07-14

### Added
- Support for multiple --recipient arguments for GPG encryption. You can now specify --recipient multiple times to encrypt for multiple public keys.
- Support for --key-file option to read encryption passwords from files. Useful for automation and avoiding password prompts.

## [1.8.3] - 2025-07-01

### Added
- **--verbose option**: New option to show each file being processed with file count display [001/234]. When not used, only the progress bar is shown (default behavior).
- **File count display**: Shows current file number and total files when --verbose is enabled, making it easier to track progress for large archives.

### Fixed
- **Tar command construction**: Fixed "Cannot stat" errors by replacing string-based command construction with proper array-based arguments. This prevents issues with file paths containing spaces and special characters.
- **File path handling**: Improved file path resolution to use `realpath` when available, with a robust fallback for systems without it. This prevents malformed absolute paths that could cause tar to fail.
- **Command execution**: Replaced `eval` usage with direct command execution using arrays, improving security and reliability when handling complex file paths.
- **Path handling in archives**: Fixed issue where archiving directories would include the full absolute path structure (e.g., `/Users/me/Downloads/somedirectory/sub1`) instead of just the relative path from the current directory. Now uses tar's `-C` option to ensure only relative paths are preserved in the archive.

## [1.8.2] - 2025-06-29

### Fixed
- **Default filename generation**: Fixed issue where archiving the current directory (`.`) would result in an invalid filename like `..tar.gz`. Now properly uses the current directory name as the base filename.
- **Tar command construction**: Fixed "Cannot stat" errors when processing files with spaces and special characters in their names. Simplified tar command construction to use tar's native file handling instead of complex `-C` directory changes.
- **File path handling**: Improved handling of file paths with spaces, parentheses, and other special characters to prevent tar command failures.

## [1.8.1] - 2025-06-28

### Added
- **Multiple easy installation options for less tech-savvy users:**
  - One-liner curl installer: `curl -fsSL https://raw.githubusercontent.com/jgiambona/fancy-tar/main/install-curl.sh | bash`
  - macOS-specific installer with multiple options (Homebrew, user directory, Applications folder, standalone bundle)
  - Interactive installer with dependency detection and automatic installation
  - Quick installer for minimal user interaction
  - All installers preserve existing installation methods and don't break current functionality
  - **macOS installers work without requiring Xcode or Homebrew installation** - they use system tools or provide clear alternatives
- File selection options for all archive types (tar, zip, 7z) with unified pattern syntax:
  - `--exclude <pattern>`: Exclude files matching the given pattern (can be used multiple times)
  - `--include <pattern>`: Include only files matching the given pattern (can be used multiple times)
  - `--files-from <file>`: Read list of files to include from a file (one per line; supports glob patterns; blank lines and lines starting with # are ignored)
- All file selection is now handled by the script using consistent shell glob patterns, ensuring the same syntax works across all archive formats.
- Enhanced `--debug` option: now shows all commands being executed (compression, encryption, splitting, verification, etc.) for educational and debugging purposes.

### Changed
- Updated FUTURE.md to eliminate many considered features that are low value to users and add unnecessary complexity.
- **Documentation improvements**: Clarified the different behaviors between `--password` and `--encrypt` options for different archive types:
  - ZIP: `--password` uses native zip password protection, `--encrypt` creates zip then encrypts with GPG
  - 7z: Both `--password` and `--encrypt` use 7z's built-in AES-256 encryption
  - tar/tar.gz: `--encrypt` specifies GPG or OpenSSL method, `--password` provides the password
- Added comprehensive examples and explanations for all encryption scenarios in README and man page.
- **Installation documentation**: Reorganized installation section with clear options for different user skill levels, added installation options summary table, and highlighted the easiest methods for beginners.

### Fixed
- **Shell syntax error**: Fixed eval command failure when processing filenames containing special characters like parentheses `()`. The tar command construction now properly quotes file paths to handle any filename safely.

## [1.8.0] - 2024-06-11

### Added
- `--force` flag for split archives: Automatically overwrite all existing split parts without prompting when using `--split-size`. Useful for scripting or automation.
- For 7z split archives, if `--verify` is set, fancy-tar now automatically runs `7z t` on the first part after creation to verify the whole set.
- Every time an archive is split, a <output>.parts.txt file is created listing all split parts and their sizes (in bytes).
- When --hash is used with split archives, a <output>.parts.sha256 file is created with SHA256 hashes for each part, and a warning is printed that these are for individual parts, not the reassembled archive. To verify the full archive, reassemble all parts and hash the combined file.
- Manifest improvements: Add `--manifest csvhash`, add file type and depth to CSV, use streaming hash with sha256sum/shasum/openssl, update docs and completions for all manifest formats, optimize for portability and security.
- Added and documented macOS Quick Actions (Automator workflows) for drag-and-drop archiving and custom user actions.
- Debian changelog version matches v1.8.0 tag.

### Fixed
- Progress display: Fixed 'invalid number' errors in archive size formatting during progress display. The size formatting is now robust for all file and directory inputs.

### Changed
- Changed `--print-filename` behavior: for split archives, it now outputs all split part filenames (one per line) to stdout, making scripting easier and more robust. For non-split archives, it still outputs the single filename.

## [1.7.3] - 2024-04-30

### Added
- Added `--print-filename` flag to output only the final archive filename
  - Useful for scripting and piping to other commands
  - Suppresses all other output except the filename
  - Can be combined with other options
- Added `fancytar` and `ftar` command aliases
  - Alternative command names for easier typing
  - Full shell completion support for all aliases
  - Automatically created during installation

## [1.7.2] - 2024-04-29

### Fixed
- Fixed GPG encrypted output files to properly maintain .gpg extension
- Fixed OpenSSL encrypted output files to properly maintain .enc extension

## [1.7.1] - 2024-04-29

### Added
- Added `--use` option to force specific compression tools
- Added proper split archive support for all formats (tar, zip, 7z)
- Added support for compression tool selection in split archives

### Changed
- Updated documentation to clarify compression level behavior
- Removed password strength validation (not implemented)
- Clarified 7z encryption behavior in documentation
- Improved error handling for split archives
- Fixed compression tool selection logic

### Fixed
- Fixed `--recipient`