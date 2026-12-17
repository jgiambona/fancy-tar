# 🎯 fancy-tar

**fancy-tar** is a smarter, friendlier tar tool with progress bars, tree views, encryption, ZIP support, and more. It's a simple bash script wrapper around existing tools, making it easy to audit and trust - no need to rely on unknown authors or complex binaries. It saves you time by providing a user-friendly interface to common operations that people want but often can't be bothered looking up or remembering the complicated commands for.

<div align="center">

[![Version](https://img.shields.io/badge/version-1.9.0-blue.svg)](https://github.com/jgiambona/fancy-tar/releases)
[![License](https://img.shields.io/badge/license-MIT-green.svg)](LICENSE)
[![Shell](https://img.shields.io/badge/shell-bash-89E051.svg)](https://www.gnu.org/software/bash/)
[![Linux](https://img.shields.io/badge/platform-linux-lightgrey.svg)](https://www.kernel.org/)
[![macOS](https://img.shields.io/badge/platform-macOS-lightgrey.svg)](https://www.apple.com/macos/)

</div>

## 📑 Table of Contents

- [Installation](#-installation)
- [Quickstart](#quickstart)
- [Usage](#-usage)
- [Option Compatibility by Compression Method](#option-compatibility-by-compression-method)
- [Compression Methods](#compression-methods)
- [Security Features](#-security-features)
- [Examples](#-examples)
- [Advanced Features](#-advanced-features)
- [Platform-specific Features](#platform-specific-features)
- [Development & Testing](#development--testing)
- [License](#-license)
- [Acknowledgments](#-acknowledgments)

## ✨ Features

- 🎯 Create `.tar`, `.tar.gz`, `.zip`, or `.7z` archives
- 🔐 GPG, OpenSSL, or 7z encryption (symmetric or public key)
  - GPG encrypted files have `.gpg` extension
  - OpenSSL encrypted files have `.enc` extension
  - 7z archives use built-in AES-256 encryption, for the file names too: they cannot be listed without the password
- 🔑 Secure password handling with masking and validation
- 🧠 Tree-style file preview with `--tree`
- 📂 Optional recursion control
- 🔍 SHA256 checksum generation (`--hash`)
- ✅ Self-testing (`--self-test`), which never waits for input
- 🔄 Desktop notifications and folder opening
- 🧹 Automatic cleanup of temporary files
- 📑 **Split archive support:** Prints a summary of all split parts, checks for missing/empty parts, provides reassembly instructions, and handles errors and user prompts for existing parts.
- `--verbose`              Show each file being processed with file count display [001/234]
- `--debug`                 Enable debug output and show all commands being executed

## Why Use fancy-tar?
- No need to remember complex tar/zip/7z commands
- Automatic progress bars and file counts
- Safer, friendlier encryption and password handling
- Smart defaults and parallel compression for speed
- Unified interface for multiple archive formats

## 🚀 Installation

> 📖 **For detailed installation instructions and troubleshooting, see [INSTALL.md](INSTALL.md)**

### 🎯 Quick Install (Recommended for beginners)

**One-liner installation (works on most systems):**
```bash
curl -fsSL https://raw.githubusercontent.com/jgiambona/fancy-tar/main/install-curl.sh | bash
```

**For macOS users (multiple options, no Xcode required):**
```bash
# Download and run the macOS installer
curl -fsSL https://raw.githubusercontent.com/jgiambona/fancy-tar/main/install-macos.sh | bash
```

### 📦 Package Managers

#### Via Homebrew (macOS)
```bash
brew install jgiambona/fancy-tar/fancy-tar
```

#### Via Debian Package (Debian/Ubuntu)
```bash
# Download the Debian package from the latest release
curl -LO https://github.com/jgiambona/fancy-tar/releases/download/v1.9.0/fancy-tar_1.9.0-1_all.deb

# Install using dpkg
sudo dpkg -i fancy-tar_1.9.0-1_all.deb

# Install dependencies if needed
sudo apt-get install -f
```

#### Via RPM (Fedora/RHEL)
```bash
# Download the RPM package from the latest release
curl -LO https://github.com/jgiambona/fancy-tar/releases/download/v1.9.0/fancy-tar-1.9.0-1.noarch.rpm

# Verify package signature (optional but recommended)
curl -LO https://github.com/jgiambona/fancy-tar/releases/download/v1.9.0/fancy-tar-1.9.0-1.noarch.rpm.asc
gpg --verify fancy-tar-1.9.0-1.noarch.rpm.asc fancy-tar-1.9.0-1.noarch.rpm

# Install using rpm (Fedora/RHEL)
sudo rpm -i fancy-tar-1.9.0-1.noarch.rpm

# Or using dnf (Fedora)
sudo dnf install ./fancy-tar-1.9.0-1.noarch.rpm

# Or using yum (RHEL)
sudo yum install ./fancy-tar-1.9.0-1.noarch.rpm
```

### 🔧 Manual Installation

#### Option 1: Interactive Installer
```bash
# Clone the repository
git clone https://github.com/jgiambona/fancy-tar.git
cd fancy-tar

# Run the interactive installer
./install.sh
```

#### Option 2: Quick Installer (minimal interaction)
```bash
# Clone the repository
git clone https://github.com/jgiambona/fancy-tar.git
cd fancy-tar

# Run the quick installer
./quick-install.sh
```

#### Option 3: Manual Installation
1. Clone the repository:
   ```bash
   git clone https://github.com/jgiambona/fancy-tar.git
   cd fancy-tar
   ```

2. Make the script executable:
   ```bash
   chmod +x scripts/fancy_tar_progress.sh
   ```

3. Install to make it globally accessible:
   ```bash
   # Option 1: Using the install script
   ./install.sh

   # Option 2: Manual installation
   sudo cp scripts/fancy_tar_progress.sh /usr/local/bin/fancy-tar
   sudo ln -s /usr/local/bin/fancy-tar /usr/local/bin/fancytar
   sudo ln -s /usr/local/bin/fancy-tar /usr/local/bin/ftar
   sudo chmod +x /usr/local/bin/fancy-tar
   ```

4. Add shell completions (optional but recommended):
   ```bash
   # For bash
   sudo cp completions/fancy-tar.bash /etc/bash_completion.d/fancy-tar

   # For zsh
   sudo cp completions/fancy-tar.zsh /usr/local/share/zsh/site-functions/_fancy-tar

   # For fish
   sudo cp completions/fancy-tar.fish /usr/local/share/fish/vendor_completions.d/fancy-tar.fish
   ```

5. Install man page:
   ```bash
   sudo cp docs/fancy-tar.1 /usr/local/share/man/man1/
   sudo gzip /usr/local/share/man/man1/fancy-tar.1
   ```

### 📋 Installation Options Summary

| Method | Ease | Requirements | Best For | Updates |
|--------|------|--------------|----------|---------|
| **One-liner** | ⭐⭐⭐⭐⭐ | curl | Beginners | Manual |
| **macOS installer** | ⭐⭐⭐⭐⭐ | macOS only | macOS users | Manual |
| **Homebrew** | ⭐⭐⭐⭐ | Homebrew | macOS users with Homebrew | `brew upgrade` |
| **Package managers** | ⭐⭐⭐⭐ | Package manager | Linux users | Package manager |
| **Interactive installer** | ⭐⭐⭐ | git, basic dependencies | Users who want control | Manual |
| **Manual** | ⭐⭐ | git, manual steps | Advanced users | Manual |

**Note:** The one-liner and macOS installer work without requiring Xcode, Homebrew, or other development tools.

### 🔍 Dependencies

- **Required:**
  - `bash`
  - `pv` (for progress bars)
  - `gnu-tar`
  - `coreutils`

- **Optional:**
  - `gpg` (for GPG encryption)
  - `openssl` (for OpenSSL encryption)
  - `p7zip` (for ZIP and 7z support)
  - `pigz` (for parallel gzip compression)
  - `pbzip2` (for parallel bzip2 compression)
  - `pxz` (for parallel xz compression)

**Note:** The quick installers will automatically install essential dependencies for you.

## 📚 Usage

```bash
fancy-tar [options] <files/directories>
# or
fancytar [options] <files/directories>
# or
ftar [options] <files/directories>
```

### Common Options

- `-o, --output <file>`    Specify output file name (a file, not a directory)
- `-n`                     Create uncompressed tar archive
- `-s`                     Use slower but better compression
- `-x`, `--open-after`         Open the output folder when done (now supported on macOS and Linux)
- `-t, --tree`            Show hierarchical file structure before archiving
- `--no-recurse`          Do not include directory contents (shallow archive)
- `--hash`                Output SHA256 hash file alongside the archive
- `--encrypt[=method]`    Encrypt archive with gpg (default) or openssl
- `--recipient <id>`      Recipient ID for GPG public key encryption (can be specified multiple times; needs `--encrypt=gpg`; refused with `--7z`, `--password` or `--key-file`)
- `--password <pass>`     Password to use for encryption (if supported)
- `--key-file <file>`     Read encryption password from file (if supported)
- `--verify`              Verify the archive after creation (skipped for split archives; see below)
- `--split-size=<size>`   Split the archive into smaller parts (e.g., 100M, 1G). Prints a summary of all parts and reassembly instructions.
- `--zip`                 Create a .zip archive (with optional password). The output name must end in `.zip`; a name without an extension gets `.zip` added. The default options zip reads from `ZIPOPT` and `ZIP` do not apply
- `--7z`                  Create a .7z archive (with optional password). The output name must end in `.7z`; a name without an extension gets `.7z` added
- `--compression=<0-9>`   Set compression level for 7z archives (0=store, 9=ultra)
- `--use=<tool>`          Force specific compression tool (gzip, pigz, bzip2, pbzip2, lbzip2, xz, pxz)
- `--print-filename`      Output only the final archive filename on stdout (for scripting). For split archives, outputs all split part filenames, one per line. For non-split archives, outputs the single filename. Status messages, warnings and errors go to stderr, so stdout carries nothing but the names. This makes scripting with split archives easier and more robust.
- `-f`, `--force`    Automatically overwrite any existing output file, split parts or other files written beside the archive (`.sha256`, manifest, `.gpg`) without prompting (useful for scripting or automation)
- `--manifest <format>`  Generate a manifest file listing the contents of the archive. Formats: tree (tree view), text (flat list), csv (detailed CSV), csvhash (CSV with SHA256 hash per file)
- `--exclude <pattern>`      Exclude files matching the given pattern (can be used multiple times)
- `--include <pattern>`      Include only files matching the given pattern (can be used multiple times)
- `--files-from <file>`      Read list of files to include from a file (one per line; supports glob patterns; directories are skipped, not walked; replaces any input arguments)
- `--verbose`                Show each file being processed with file count display [001/234]

While it runs, fancy-tar builds the archive and every file it writes beside it (`.sha256`, manifest, split parts and their lists, `.gpg`) in a hidden `.fancy-tar.XXXXXX` directory next to the output, then moves them into place together: if any of them cannot be put in place, none is, and with `--force` the old files are kept. An existing file at any of those names counts as a conflict (rename, prompt or `--force`, as for the archive), and nothing is ever written through a symlink at one of them.

fancy-tar exits 0 on success and 2 on any failure; after a failure nothing is written to the output names, and with `--force` the old files are kept. A file that is deleted after fancy-tar lists it and before it is archived is a failure in every format, and so is a directory that cannot be listed completely. (A device or FIFO output is written as the archive is made, so it may have received part of it.) When zip or 7z fails on an unsplit archive, its exit status and the last 20 lines of its warnings and errors are printed; `--debug` keeps its whole log instead. (A failed split run prints all of its output.) An interrupted run (Ctrl-C, `SIGTERM`, `SIGHUP`) exits 128 plus the signal number. It exits 1 when the archive was written but tar reported a problem with the files: a file changed or shrank while tar read it (GNU tar's own exit 1). That archive, with its `.sha256` and manifest, is kept, but the files concerned may be incomplete in it (a file that shrank is padded with zeros).

**Tip:** If you do not specify <kbd>--zip</kbd> or <kbd>--7z</kbd>, the default output is a tar archive (with gzip compression if available).

fancy-tar ignores the default options tar reads from the environment: `TAR_OPTIONS` (GNU tar), `TAR_WRITER_OPTIONS` and `TAR_READER_OPTIONS` (bsdtar).

### Option Compatibility by Compression Method

**Note:** If neither <kbd>--zip</kbd> nor <kbd>--7z</kbd> is specified, the default is tar/tar.gz (with parallel tools if available).

Some options are only available with certain compression methods. The table below summarizes which options can be used with each method:

| Option                        | tar/tar.gz | zip  | 7z   |
|-------------------------------|:----------:|:----:|:----:|
| <a name="opt-output"></a><kbd>-o</kbd>, <kbd>--output</kbd>                |    ✅      | ✅   | ✅   |
| <a name="opt-n"></a><kbd>-n</kbd> (no compression)         |    ✅      | ❌   | ❌   |
| <a name="opt-s"></a><kbd>-s</kbd> (slower/better compression) | ✅      | ❌   | ❌   |
| <a name="opt-x"></a><kbd>-x</kbd>, <kbd>--open-after</kbd> (open after)             |    ✅      | ✅   | ✅   |
| <a name="opt-tree"></a><kbd>-t</kbd>, <kbd>--tree</kbd>                  |    ✅      | ✅   | ✅   |
| <a name="opt-no-recurse"></a><kbd>--no-recurse</kbd>                |    ✅      | ✅   | ✅   |
| <a name="opt-hash"></a><kbd>--hash</kbd>                      |    ✅      | ✅   | ✅   |
| <a name="opt-encrypt"></a><kbd>--encrypt[=gpg\|openssl]</kbd>     |    ✅      | ❌   | ❌   |
| <a name="opt-encrypt7z"></a><kbd>--encrypt</kbd> (7z/zip password) |    ❌      | ✅   | ✅   |
| <a name="opt-recipient"></a><kbd>--recipient</kbd>                 |    ✅ (multiple)      | ✅   | ❌   |
| <a name="opt-password"></a><kbd>--password</kbd>¹                  |    ✅      | ✅   | ✅   |
| <a name="opt-key-file"></a><kbd>--key-file</kbd>²                  |    ✅      | ✅   | ✅   |
| <a name="opt-verify"></a><kbd>--verify</kbd>                    |    ✅      | ✅   | ✅   |
| <a name="opt-split-size"></a><kbd>--split-size</kbd>                |    ✅      | ✅   | ✅   |
| <a name="opt-zip"></a><kbd>--zip</kbd>                       |    ❌      | ✅   | ❌   |
| <a name="opt-7z"></a><kbd>--7z</kbd>                        |    ❌      | ❌   | ✅   |
| <a name="opt-compression"></a><kbd>--compression=&lt;0-9&gt;</kbd>         |    ❌      | ❌   | ✅   |
| <a name="opt-use"></a><kbd>--use=&lt;tool&gt;</kbd>                |    ✅²      | ❌   | ❌   |
| <a name="opt-print-filename"></a><kbd>--print-filename</kbd>            |    ✅      | ✅   | ✅   |
| <a name="opt-verbose"></a><kbd>--verbose</kbd>                    |    ✅      | ✅   | ✅   |

✅ = Supported  ❌ = Not Supported

¹ <kbd>--password</kbd> for tar/tar.gz needs <kbd>--encrypt=gpg</kbd> or <kbd>--encrypt=openssl</kbd>: without it, the run stops with exit 2.

² <kbd>--key-file</kbd> reads the first line of the specified file as the encryption password, without any spaces and tabs in it. For tar/tar.gz it needs <kbd>--encrypt</kbd> too.

³ <kbd>--encrypt</kbd> behavior varies by format:
   • For tar/tar.gz: Uses GPG or OpenSSL as specified
   • For 7z: Uses 7z's built-in AES-256 encryption (same as <kbd>--password</kbd>)
   • For zip: Creates unencrypted zip, then encrypts with GPG (output becomes .zip.gpg)
   
   <kbd>--password</kbd> behavior:
   • For tar/tar.gz: Needs <kbd>--encrypt=gpg</kbd> or <kbd>--encrypt=openssl</kbd>
   • For 7z: Uses 7z's built-in AES-256 encryption
   • For zip: Uses zip's native password protection (built into the zip file)

See the [Examples](#💡-examples) section below for usage patterns with each compression method.

## 🚀 Quickstart

| Task                                 | Example Command |
|--------------------------------------|-----------------|
| Create tar.gz                        | [`fancy-tar folder/ -o archive.tar.gz`](#quickstart) |
| Create zip                           | [`fancy-tar --zip folder/ -o archive.zip`](#quickstart) |
| Create 7z                            | [`fancy-tar --7z folder/ -o archive.7z`](#quickstart) |
| Encrypt with GPG                     | [`fancy-tar --encrypt=gpg folder/ -o secret.tar.gz`](#quickstart) |
| Encrypt with OpenSSL (asks for a password) | [`fancy-tar --encrypt=openssl folder/ -o secret.tar.gz`](#quickstart) |
| Encrypt ZIP with password from a file | [`fancy-tar --zip --key-file pass.txt folder/ -o secure.zip`](#quickstart) |
| Encrypt 7z (asks for a password)     | [`fancy-tar --7z --encrypt folder/ -o secure.7z`](#quickstart) |
| Split tar.gz archive                 | [`fancy-tar --split-size=100M folder/ -o split.tar.gz`](#quickstart) |
| Split zip archive                    | [`fancy-tar --zip --split-size=500M folder/ -o split.zip`](#quickstart) |
| Split 7z archive                     | [`fancy-tar --7z --split-size=1G folder/ -o split.7z`](#quickstart) |
| Show file tree before archiving      | [`fancy-tar --tree folder/ -o archive.tar.gz`](#quickstart) |
| Verify archive after creation        | [`fancy-tar --verify folder/ -o archive.tar.gz`](#quickstart) |
| **Open output folder after creation**| [`fancy-tar -x folder/ -o archive.tar.gz`](#quickstart) |
| **Open output folder after creation (long option)**| [`fancy-tar --open-after folder/ -o archive.tar.gz`](#quickstart) |

## 💡 Examples

### Basic Usage
```bash
# Create a basic tar.gz archive
fancy-tar myfiles/ -o backup.tar.gz

# Create a plain tar archive (no compression)
fancy-tar myfiles/ -n -o backup.tar

# Create archive with timestamp in filename
fancy-tar database.sql -o "database-$(date +%Y%m%d-%H%M).tar.gz"

# Get just the filename for use in scripts or pipes
fancy-tar myfiles/ -o "backup-$(date +%Y%m%d).tar.gz" --print-filename | xargs some_other_command

# Show file tree before archiving
fancy-tar project/ --tree -o project.tar.gz

# Create archive with hash verification
fancy-tar data/ --hash -o data.tar.gz

# Capture output filename for use in other scripts
output_file=$(fancy-tar myfiles/ -o backup.tar.gz)
echo "Created archive: $output_file"
# Use the filename in another command
some_other_command "$output_file"
```

### 7z Archives
```bash
# Create a 7z archive with encryption and maximum compression (asks for the password)
fancy-tar sensitive/ --7z --encrypt --compression=9 -o secure.7z

# Create a 7z archive with fast compression
fancy-tar largefiles/ --7z --compression=1 -o fast.7z

# Create a split 7z archive
fancy-tar hugefiles/ --7z --split-size=100M -o split.7z

# Create and verify a 7z archive
fancy-tar important/ --7z --verify -o verified.7z
```

### Encryption
```bash
# Create GPG-encrypted archive with public key
fancy-tar secret/ --encrypt=gpg --recipient user1@example.com --recipient user2@example.com -o secret.tar.gz
# (Both user1 and user2 can decrypt)

# Create OpenSSL-encrypted archive with password (asks for it on the terminal)
fancy-tar private/ --encrypt=openssl -o private.tar.gz

# Create encrypted archive using password from file
fancy-tar secret/ --encrypt=openssl --key-file /path/to/password.txt -o secret.tar.gz

# Create a ZIP archive with native password protection (zip does not ask: give a key file
# or --password VALUE)
fancy-tar sensitive/ --zip --key-file /path/to/password.txt -o secure.zip

# Create a ZIP archive, then encrypt with GPG (creates secure.zip.gpg)
fancy-tar sensitive/ --zip --encrypt -o secure.zip

# Create a 7z archive with built-in AES-256 encryption, password from a file
fancy-tar sensitive/ --7z --key-file /path/to/password.txt -o secure.7z

# Create a 7z archive with built-in AES-256 encryption (asks for the password)
fancy-tar sensitive/ --7z --encrypt -o secure.7z
```

### Encryption Methods Explained

**For ZIP Archives:**
- `--password`: Uses zip's native password protection (built into the zip file)
  - Faster and more compatible with standard zip tools
  - Less secure than modern encryption methods
  - Created with 7z when it is installed, because `zip` only accepts a password on its command line; without 7z, fancy-tar warns and uses `zip -P`
  - Output: `archive.zip`
- `--encrypt`: Creates unencrypted zip, then encrypts with GPG
  - More secure (GPG AES-256 encryption)
  - Requires GPG to decrypt
  - Output: `archive.zip.gpg`

**For 7z Archives:**
- `--password` and `--encrypt` both use 7z's built-in AES-256 encryption
  - The encryption is the same: `--encrypt` asks for the password, and `--password VALUE` or `--key-file` gives it
  - Very secure encryption
  - Output: `archive.7z`

**For tar/tar.gz Archives:**
- `--encrypt=gpg`: Uses GPG encryption (symmetric or public key)
- `--encrypt=openssl`: Uses OpenSSL AES-256 encryption
- `--password` or `--key-file`: the password for symmetric encryption with either method; without either, fancy-tar asks for it

**Password Prompting:**
- If no password is provided when encryption is requested, the script will prompt interactively
- Without a terminal to prompt on (scripts, cron, CI), encryption needs `--password` or `--key-file`: the run stops with an error before writing anything (older versions used the fixed password `test`)
- The prompt does not accept an empty password
- Use <kbd>--key-file</kbd> to read passwords from files (useful for automation)
- fancy-tar passes the password to gpg, openssl and 7z through a pipe, never as a command-line argument
- Passwords cannot contain line breaks, and are limited to 128 bytes with `--7z`, `--zip` and `--encrypt=openssl` (the longest that p7zip on macOS accepts from a pipe; openssl's own limit is 1023, and one limit keeps the rule simple)
- A password or key that is not valid UTF-8 is used by byte; one with a NUL byte (as in many binary and UTF-16 files) is refused. Two limits come from 7z: it makes no zip with a password that is not ASCII (the run stops with exit 2), and p7zip and 7-Zip read a password that is not valid UTF-8 in different ways, so a 7z made with one may not open in the other (the run says so)
- A password given with <kbd>--password</kbd> is itself on fancy-tar's command line, where other local users can see it (for example with `ps`) while it runs; prefer the prompt or <kbd>--key-file</kbd>

### Split Archives
```bash
# Create a split tar.gz archive
fancy-tar huge_folder/ --split-size=100M -o split.tar.gz

# Create a split zip archive
fancy-tar huge_folder/ --zip --split-size=500M -o split.zip

# Create a split 7z archive
fancy-tar huge_folder/ --7z --split-size=1G -o split.7z

# Use --print-filename with split archives
output_files=$(fancy-tar huge_folder/ --split-size=100M -o split.tar.gz --print-filename)
while IFS= read -r part; do
    echo "Processing: $part"
done <<< "$output_files"
```

### File Selection
```bash
# Exclude all .log and .tmp files
fancy-tar project/ --exclude="*.log" --exclude="*.tmp" -o project.tar.gz

# Include only .txt and .md files
fancy-tar docs/ --include="*.txt" --include="*.md" -o docs.tar.gz

# Use a file list (one file or pattern per line)
echo -e "src/*.c\nsrc/*.h\nREADME.md" > filelist.txt
fancy-tar --files-from filelist.txt -o sources.tar.gz

# File selection works with all archive types
fancy-tar project/ --exclude="*.log" --exclude="*.tmp" --zip -o project.zip
fancy-tar docs/ --include="*.txt" --include="*.md" --7z -o docs.7z
fancy-tar --files-from filelist.txt --7z -o sources.7z
```

### Debug and Learning
```bash
# See all commands being executed (useful for learning and debugging)
fancy-tar project/ --debug -o debug.tar.gz

# Show each file being processed with file count
fancy-tar project/ --verbose -o verbose.tar.gz

# Debug with different archive types
fancy-tar project/ --debug --zip -o debug.zip
fancy-tar project/ --debug --7z -o debug.7z

# Debug with file selection
fancy-tar project/ --debug --exclude="*.log" -o debug_filtered.tar.gz
```

**File names with a line break:** fancy-tar does not archive a file with a line break in its name or path, whether it is in a directory, matched by a `--files-from` pattern or given as an argument. It stops with exit 2 and shows the name. `--exclude` and `--include` do not skip such a file: rename or move it first.

**File names that are not valid UTF-8** (such as one with a Latin-1 `é`): p7zip can take such a name for that of another file, so when it makes the archive (`--7z`, split or not, or `--zip` with a password) fancy-tar stops with exit 2, shows the names and writes nothing. Rename the files or directories concerned, leave out files whose own name is the problem with `--exclude`, or use tar or a current 7-Zip, which stores them. The one exception is p7zip 16.02 in the C or POSIX locale: it finds the right file, and a warning says that the name is stored garbled. The path of the archive counts too: p7zip could write it in another directory, so an output whose full path is not valid UTF-8 is refused in the same way, also a relative one in such a working directory. Write the archive elsewhere and move it.

**Directories that cannot be read:** when a directory cannot be listed completely (it has a subdirectory that you may not read, or that is removed during the listing), fancy-tar stops with exit 2 and writes nothing, rather than leave files out. The message before the error names what could not be read. It also stops when the full path of a directory cannot be found: the path is too long for the system, or you may not open the directory or one above it. `--exclude` does not help, as it matches the names of files, not of directories. With `--no-recurse`, subdirectories are not listed, so they do not matter. To archive the rest, give the other files and directories in it as inputs:

```sh
fancy-tar project/src project/docs project/README.md -o project.tar.gz
```

**Files given twice:** a file that you give more than once, such as by a directory and again by its own path, or by two `--files-from` patterns, is archived once (in a tar, where it comes first). This goes by the path, as text: `a.txt` and `./a.txt` are two paths. The files of a directory are listed by their path from the current directory (`in/c.txt`, also when you give `./in`), or by their full path when they are outside it or the current directory is `/`. A tar stores a file given by two paths twice; `--zip` and `--7z` usually refuse it with exit 2.

**Symbolic links in directories:** fancy-tar archives the regular files in the directories you give. Symbolic links in them are not archived, in any format, and neither are sockets, FIFOs, devices and empty directories. When there are links, sockets, FIFOs or devices, a line on stderr says how many were left out and names up to three; the exit status stays 0. Those that `--exclude` or `--include` leaves out are not counted.

To archive a link to a file, give the link as an input as well. A tar stores it as a link, `--zip` stores the file it points to, and 7z (`--7z`, or `--zip` with a password) does one or the other, depending on its version:

```sh
fancy-tar project project/current.log -o project.tar.gz
```

For a link to a directory given as an input, the files of that directory are archived, not the link, and a link that points to nothing is refused. To keep every link of a directory as a link, use tar itself: `tar -czf project.tar.gz project`.

`--zip`, with or without a password, leaves out a FIFO or a device given as an input, or a link to one, and names it in a warning. When nothing else is given, the run stops with exit 2.

**Format for --files-from:**
- Each line should contain a file path or glob pattern (e.g., `src/*.c`)
- Blank lines and lines starting with `#` are ignored
- A file that several lines give is archived once (see "Files given twice" above)
- Example:
  ```
  src/*.c
  src/*.h
  README.md
  # This is a comment
  docs/*.md
  ```

## 🔧 Advanced Features

### Split Archives

fancy-tar supports splitting large archives into multiple parts using the `--split-size` option. This is useful for distributing large files, uploading to services with file size limits, or storing on media with limited capacity.

#### How to Use

Add the `--split-size=<size>` option to your command. For example:

```bash
fancy-tar huge_folder/ --split-size=100M -o split.tar.gz
```

- The archive will be split into parts of the specified size (e.g., 100M, 1G).
- Supported for tar, zip, and 7z formats.
- You can specify the output file name with `-o` or `--output`.
- Use the `--force` flag to automatically overwrite any existing output file or split parts without prompting.

#### Output and Naming

- The script prints a summary of all split parts created, including their sizes.
- A `<output>.parts.txt` file is created listing all split parts and their sizes (in bytes).
- If split parts matching the output name already exist, you will be prompted to overwrite, rename, or cancel.
- You can specify a custom prefix for split parts by choosing the output file name.
- Naming conventions:
  - For tar: `split.tar.gz`, `split.tar.gz.ab`, `split.tar.gz.ac`, ...
  - For 7z: `split.7z.001`, `split.7z.002`, ...
  - For zip: `split.zip`, `split.z01`, `split.z02`, ...

#### How to Reassemble and Extract

After splitting, the script prints clear instructions for reassembling and extracting your archive:

- **For tar-based archives:**
  ```bash
  cat split.tar.gz split.tar.gz.[a-z][a-z] > combined.tar.gz
  gzip -t combined.tar.gz   # or   tar -tf combined.tar.gz
  # Then extract as usual:
  tar -xzf combined.tar.gz
  ```
- **For an encrypted tar archive** (`--encrypt=gpg` or `--encrypt=openssl`): every part is encrypted, so decrypt the joined parts first, as the printed commands show:
  ```bash
  cat split.tar.gz split.tar.gz.[a-z][a-z] > combined.tar.gz
  gpg --decrypt --output combined.tar.gz.decrypted combined.tar.gz
  # or: openssl enc -d -aes-256-cbc -pbkdf2 -in combined.tar.gz -out combined.tar.gz.decrypted
  tar -xzf combined.tar.gz.decrypted
  ```
- **For 7z archives** (with `--password`, every part is encrypted and 7z asks for it):
  ```bash
  7z x split.7z.001
  # (Make sure all .7z.0* parts are present in the same directory)
  ```
- **For zip archives:**
  ```bash
  7z x split.zip
  # (Make sure all .z01, .z02, ... parts are present in the same directory)
  ```
  unzip cannot read a split zip, and joining one with `zip -s 0` or `zip -F` can produce a damaged archive, so use 7z. p7zip 16.02 (Ubuntu 22.04) cannot open a set whose list of files starts before the last part, as it can with many files, small parts or a short last part: use p7zip 17.05 or a current 7-Zip. fancy-tar says so when it makes such a set. `--manifest` needs to read the set too, so it fails there with p7zip 16.02. Rarely, when the last part holds only the end of the zip's own records, zip writes a set that no 7z opens: fancy-tar then exits 2 and writes nothing, and another `--split-size` helps.

#### Verification

- For 7z split archives, if you use the `--verify` flag, fancy-tar will automatically run `7z t` on the first part after creation to verify the whole set.
- For tar split archives, you should reassemble all parts and then verify the combined archive as shown above. For zip split archives, run `7z t split.zip`.

#### Limitations and Caveats

- Verification (`--verify`) of a split tar or zip archive is not run automatically: the commands to do it are printed (reassemble a tar split first; check a zip set with `7z t`). A split 7z set is tested automatically.
- If any required tool is missing (`split`, `7z`, or `zip`), the script will print an actionable error message.
- If the split operation fails, all split parts are cleaned up to avoid confusion.
- If any part is missing or empty, a warning is printed.
- For 7z, verification can be performed on the first part (`7z t split.7z.001`).
- A split archive is encrypted as a whole before it is split, so every part is encrypted: a tar with `--encrypt=gpg` or `--encrypt=openssl`, and a 7z with a password. A split zip cannot be encrypted (zip takes a password only on its command line, where other users can see it): use `--7z` instead. `--manifest` cannot be used with an encrypted split tar.
- Every time an archive is split, a `<output>.parts.txt` file is created listing all split parts and their sizes (in bytes). This helps with verification and reassembly.
- The commands printed and written to the manifest quote the archive name, so they can be pasted as they are into bash or zsh.
- A tar split of more than 676 parts (GNU split) goes on from `.yz` to `.zaaa`; the printed command includes those parts. macOS split goes up to `.zz` and stops at 676 parts.
- If --hash is used with split archives, a `<output>.parts.sha256` file is created with SHA256 hashes for each part. A warning is printed that these are for individual parts. To verify a full tar archive, reassemble all parts and hash the combined file; for zip and 7z, check the set with `7z t`.

### Manifest Generation

You can generate a manifest file after archiving using the --manifest option:

```
fancy-tar myfolder/ -o archive.tar.gz --manifest tree
fancy-tar myfolder/ -o archive.tar.gz --manifest text
fancy-tar myfolder/ -o archive.tar.gz --manifest csv
fancy-tar myfolder/ -o archive.tar.gz --manifest csvhash
```

#### Manifest Types
- **tree**: Hierarchical tree view of files in the archive.
- **text**: Flat list of all files in the archive.
- **csv**: CSV with columns: Path, Compressed Size, Uncompressed Size, Compression Ratio, File Type, Depth, Attributes, Timestamp.
- **csvhash**: Like csv, but also includes a SHA256 hash per file (computed by extracting each file to a temp dir and hashing it).

In csv and csvhash, a Path starting with `=`, `+`, `-`, `@`, `'`, a tab or a carriage return is written with a `'` in front of it, and quoted (`"'=1+1.txt"`), so that a spreadsheet opening the manifest reads it as text rather than as a formula. A script reading the manifest back gets the name by dropping one leading `'` from a Path that starts with one.

A name holding a tab, a carriage return or another control character is written as stored. For a zip, fancy-tar reads such names with 7z; without 7z, unzip shows them changed (a tab as `^I`, DEL as `?`), so the Path keeps unzip's form, and csvhash writes `N/A (name not exactly readable without 7z)` for the hash of a name shown with `^` and a letter, shown the same as another member's, or that may be changed in another way (it holds a `?`, say) and by which no file is found. With 7z installed it writes `N/A (name not exactly readable)` where the listing by 7z does not confirm the name either. 7z lists a split zip, and p7zip can list names there that are not ASCII otherwise than zip stored them.

In every format, if names in the manifest of a zip may not be exact, the run prints a warning that says how many. Some of them can be exact: without 7z, a name that really holds a `?` looks the same as a changed one. The names in the archive itself are not affected.

#### Sample Output
**CSV:**
```
Path,Compressed Size,Uncompressed Size,Compression Ratio,File Type,Depth,Attributes,Timestamp
file1.txt,N/A,1024,N/A,file,0,-rw-r--r--,2024-06-10 12:34
subdir/file2.txt,N/A,2048,N/A,file,1,-rw-r--r--,2024-06-10 12:34
```
**CSVHASH:**
```
Path,Compressed Size,Uncompressed Size,Compression Ratio,File Type,Depth,Attributes,Timestamp,SHA256
file1.txt,N/A,1024,N/A,file,0,-rw-r--r--,2024-06-10 12:34,abcdef123456...
subdir/file2.txt,N/A,2048,N/A,file,1,-rw-r--r--,2024-06-10 12:34,123456abcdef...
```

### Hashing and Integrity Verification

When using the `--hash` option, fancy-tar generates a SHA256 hash file (e.g., `archive.7z.sha256`) **after all other steps, including encryption**. This means the hash is for the final archive file, which may be encrypted if you used `--encrypt`.

**Why is this the default and recommended behavior?**
- The hash allows anyone to verify the integrity of the file they received or downloaded, regardless of whether it is encrypted or not.
- This is the standard practice for public distribution: users can check the hash to ensure the file (encrypted or not) has not been tampered with or corrupted.
- If you need to verify the contents of the archive after decryption, you can generate and keep a hash of the unencrypted file for your own internal use, but this is not typically distributed.

**Summary:**
- The `.sha256` file always matches the final output file (post-encryption, if used).
- This ensures users can verify the file they actually have, which is the most secure and expected workflow for distribution.

### Archive Naming Logic

- If you archive a single file or directory and do not specify `-o`/`--output`, the archive will be named after that file or directory (e.g., `database.sql` → `database.tar.gz`, `myfolder/` → `myfolder.tar.gz`).
- For files, the extension is stripped (e.g., `my.data.db` → `my.data.tar.gz`).
- For hidden files (e.g., `.env`), the full name is used (e.g., `.env.tar.gz`).
- For directories, the directory name is used as-is (even if it contains dots).
- If you archive multiple files or directories, or specify `-o`, the archive will be named as specified or default to `archive.tar.gz` (or the appropriate extension for the chosen format).
- An info message is printed when the archive name is auto-generated this way.

### Progress Display Improvements

- The progress display for archive creation now robustly handles and formats file sizes, preventing errors related to invalid numbers.

### Platform Support for Folder Opening

- The `-x`/`--open-after` option opens the folder containing the output archive after creation.
- On **macOS**: uses the `open` command.
- On **Linux**: uses the `xdg-open` command.
- On other platforms, this feature may not be available.

## 🍎 Platform-specific Features

### macOS Drag-and-Drop Quick Action (Automator)

**Quick Actions** are small workflows you can add to Finder on macOS, allowing you to perform custom tasks (like archiving, renaming, or running scripts) directly from the right-click menu or via drag-and-drop. They make it easy to extend Finder with your own tools, without needing to open a terminal.

You can use a pre-made Automator Quick Action to archive files or folders with FancyTar directly from Finder.

#### Installation
1. Download the `Archive with FancyTar.workflow` file from this repository (or create it using the instructions below).
2. Double-click the file to install, or move it to `~/Library/Services/`.
3. Make sure `fancytar` is installed and available at `/usr/local/bin/fancytar` (or edit the workflow to match your install location).

#### Usage
- In Finder, select files or folders.
- Right-click and choose `Quick Actions > Archive with FancyTar`.
- An archive named `Archive-YYYYMMDD-HHMMSS.tar.gz` will be created in the same folder as the first selected file.

#### Customization
- You can edit the workflow in Automator to change the archive name, format, or options.

#### Shell Script Used in the Workflow
```bash
#!/bin/bash
DIR="$(dirname "$1")"
ARCHIVE_NAME="Archive-$(date +%Y%m%d-%H%M%S).tar.gz"
/usr/local/bin/fancytar create "$DIR/$ARCHIVE_NAME" "$@"
```

### Creating Your Own Custom Finder Quick Actions (Automator)

If you want to create your own custom archiving actions (or run any script) from Finder, you can do so using Automator. Here's how:

#### Step-by-Step: Create a Custom Quick Action

1. **Open Automator**
   - Find Automator in `/Applications` and launch it.

2. **Create a New Quick Action**
   - Select "New Document."
   - Choose "Quick Action" (or "Service" on older macOS versions).

3. **Configure Workflow Settings**
   - At the top, set:
     - "Workflow receives current" to `files or folders`
     - "in" to `Finder`

4. **Add a "Run Shell Script" Action**
   - In the left pane, search for "Run Shell Script" and drag it to the workflow area.
   - Set "Pass input" to `as arguments`.

5. **Write Your Custom Script**
   - Enter any shell script you want. For example, to create a zip archive:
     ```bash
     #!/bin/bash
     DIR="$(dirname "$1")"
     ARCHIVE_NAME="MyCustomArchive-$(date +%Y%m%d-%H%M%S).zip"
     /usr/bin/zip -r "$DIR/$ARCHIVE_NAME" "$@"
     ```
   - Or, to use a different tool or options, modify the script as needed.

6. **Save the Quick Action**
   - Save with a descriptive name, e.g., "Custom Archive Action".

7. **Use Your Action**
   - In Finder, select files/folders, right-click, and choose your action from the "Quick Actions" or "Services" menu.

#### Tips
- You can create multiple Quick Actions for different formats or tools.
- Edit the workflow in Automator at any time to change the script or options.
- You can also assign keyboard shortcuts to your Quick Actions in System Preferences > Keyboard > Shortcuts > Services.

This approach lets you tailor archiving or any file-processing workflow to your exact needs, all accessible from Finder!

## 🧪 Development & Testing

### Test Scripts

The project includes several test scripts to ensure functionality and reliability:

- `tests/test_compression.sh`: Basic compression tests
  - Tests basic archive creation with different formats (tar.gz, tar.bz2, tar.xz)
  - Verifies archive integrity
  - Checks compression level handling
  - Tests basic encryption functionality

- `tests/test_advanced.sh`: Comprehensive feature tests
  - Tests parallel compression tools (pigz, pbzip2, pxz)
  - Tests multiple encryption methods (GPG, OpenSSL, 7z)
  - Tests error handling and edge cases
  - Tests special cases (special characters, symlinks, hard links, permissions)
  - Tests performance with large files and many small files

- `tests/test_man.sh`: Documentation tests
  - Verifies man page formatting
  - Checks for documentation completeness
  - Ensures all options are properly documented

To run all tests locally:
```bash
# Make test scripts executable
chmod +x tests/*.sh

# Run basic compression tests
./tests/test_compression.sh

# Run advanced feature tests
./tests/test_advanced.sh

# Run man page tests
./tests/test_man.sh
```

### Contributing

Contributions are welcome! Please feel free to submit a Pull Request or let me know what you'd like me to implement.

## 📝 License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.

## 🙏 Acknowledgments

- Inspired by the need for better progress reporting in tar operations
- Built with modern shell scripting best practices
- Thanks to all contributors and users!

