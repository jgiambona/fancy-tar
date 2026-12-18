#!/bin/bash
# Bash completion for fancy-tar. Works with bash 3.2 and later, with or without the
# bash-completion package.

# Complete file names for the word $cur
_fancy_tar_files() {
  if declare -F _filedir >/dev/null; then
    _filedir
  else
    # Quote the names and mark directories (bash 3.2 has no compopt: there compgen -f in
    # the function itself does it)
    compopt -o filenames 2>/dev/null || compgen -f /non-existing-dir/ >/dev/null
    # The word as typed: without an opening quote, and without backslashes outside one
    # (by character in the shell's own locale, where a byte of one can be a backslash)
    local word="" name i=0 c
    case "$cur" in
      \'*|\"*) word="${cur:1}" ;;
      *)
        while [ "$i" -lt "${#cur}" ]; do
          c="${cur:i:1}"
          if [ "$c" = "\\" ]; then
            i=$((i + 1))
            c="${cur:i:1}"
          fi
          word="$word$c"
          i=$((i + 1))
        done
        ;;
    esac
    # (one name a line, as read: no word splitting or globbing of the names)
    while IFS= read -r name; do
      COMPREPLY+=("$name")
    done < <(compgen -f -- "$word")
  fi
}

# Print the values of option $1, given as --name=VALUE
_fancy_tar_values() {
  case "$1" in
    --compression=) echo "0 1 2 3 4 5 6 7 8 9" ;;
    --use=) echo "gzip pigz bzip2 pbzip2 lbzip2 xz pxz" ;;
    --split-size=) echo "100M 500M 1G 2G 5G" ;;
    --encrypt=) echo "gpg openssl" ;;
  esac
}

_fancy_tar() {
  local cur prev opt
  COMPREPLY=()
  cur="${COMP_WORDS[COMP_CWORD]}"
  prev=""
  [ "$COMP_CWORD" -gt 0 ] && prev="${COMP_WORDS[COMP_CWORD-1]}"

  # An option given as --name=VALUE. Bash 3.2 keeps it as one word; later versions split it
  # at the = into "--name" "=" "VALUE". Either way only VALUE is replaced.
  opt=""
  if [[ "$cur" == --*=* ]]; then
    opt="${cur%%=*}="
    cur="${cur#*=}"
  elif [ "$cur" = "=" ] && [[ "$prev" == --* ]]; then
    opt="$prev="
    cur=""
  elif [ "$prev" = "=" ] && [ "$COMP_CWORD" -gt 1 ] && [[ "${COMP_WORDS[COMP_CWORD-2]}" == --* ]]; then
    opt="${COMP_WORDS[COMP_CWORD-2]}="
  fi
  case "$opt" in
    "")
      ;;
    --compression=|--use=|--split-size=|--encrypt=)
      COMPREPLY=( $(compgen -W "$(_fancy_tar_values "$opt")" -- "$cur") )
      return 0
      ;;
    --password=|--exclude=|--include=)
      # (a pattern: a path completed here would not be matched as given)
      return 0
      ;;
    --key-file=|--files-from=)
      _fancy_tar_files
      return 0
      ;;
    *)
      # Not an option that takes --name=VALUE
      return 0
      ;;
  esac

  # An option that takes its value as the next word
  case "$prev" in
    -o|--output|--key-file|--files-from)
      _fancy_tar_files
      return 0
      ;;
    --password|--exclude|--include)
      return 0
      ;;
    --recipient)
      COMPREPLY=( $(compgen -W "$(gpg --list-keys --with-colons 2>/dev/null | awk -F: '/^pub:/ {print $5}')" -- "$cur") )
      return 0
      ;;
    --manifest)
      COMPREPLY=( $(compgen -W "tree text csv csvhash" -- "$cur") )
      return 0
      ;;
  esac

  case "$cur" in
    -*)
      COMPREPLY=( $(compgen -W "-o --output -n -x --open-after -t --tree --no-recursion --no-recurse --no-prompt --hash --verify --encrypt --encrypt= --recipient --password --key-file --zip --7z --compression= --use= --split-size= --manifest --exclude --include --files-from --print-filename --verbose -f --force -h --help $([ "$COMP_CWORD" -eq 1 ] && echo "-v --version --self-test")" -- "$cur") )
      # A lone --name= is offered with each of its values, so that the line gets --name=
      # with no space after it (bash 3.2 has no compopt -o nospace)
      if [ "${#COMPREPLY[@]}" -eq 1 ] && [[ "${COMPREPLY[0]}" == *= ]]; then
        opt="${COMPREPLY[0]}"
        COMPREPLY=( $(compgen -P "$opt" -W "$(_fancy_tar_values "$opt")") )
      fi
      ;;
    *)
      _fancy_tar_files
      ;;
  esac
  return 0
}
complete -F _fancy_tar fancy-tar fancytar ftar
