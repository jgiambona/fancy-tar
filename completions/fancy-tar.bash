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
    local IFS=$'\n'
    COMPREPLY=( $(compgen -f -- "$cur") )
  fi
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
    --compression=)
      COMPREPLY=( $(compgen -W "0 1 2 3 4 5 6 7 8 9" -- "$cur") )
      return 0
      ;;
    --use=)
      COMPREPLY=( $(compgen -W "gzip pigz bzip2 pbzip2 lbzip2 xz pxz" -- "$cur") )
      return 0
      ;;
    --split-size=)
      COMPREPLY=( $(compgen -W "100M 500M 1G 2G 5G" -- "$cur") )
      return 0
      ;;
    --encrypt=)
      COMPREPLY=( $(compgen -W "gpg openssl" -- "$cur") )
      return 0
      ;;
    --password=)
      return 0
      ;;
    --key-file=|--files-from=|--exclude=|--include=)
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
    -o|--output|--key-file|--files-from|--exclude|--include)
      _fancy_tar_files
      return 0
      ;;
    --password)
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
      COMPREPLY=( $(compgen -W "-o --output -n -x --open-after --tree --no-recursion --no-recurse --no-prompt --hash --verify --encrypt --encrypt= --recipient --password --key-file --zip --7z --compression= --use= --split-size= --manifest --exclude --include --files-from --print-filename --verbose -f --force -h --help -v --version --self-test" -- "$cur") )
      # No space after --name=, where the value follows (bash 4 and later)
      if [ "${#COMPREPLY[@]}" -eq 1 ] && [[ "${COMPREPLY[0]}" == *= ]]; then
        compopt -o nospace 2>/dev/null
      fi
      ;;
    *)
      _fancy_tar_files
      ;;
  esac
  return 0
}
complete -F _fancy_tar fancy-tar fancytar ftar
