#!/bin/bash
# Bash completion for fancy-tar. Works with bash 3.2 and later, with or without the
# bash-completion package.

# Set $word to $1 as bash reads it: without quotes, and without the backslashes that escape
# (by character in the shell's own locale, where a byte of one can be a backslash)
_fancy_tar_unquote() {
  local i=0 c quote=""
  word=""
  while [ "$i" -lt "${#1}" ]; do
    c="${1:i:1}"
    if [ "$c" = "$quote" ]; then
      quote=""
    elif [ -z "$quote" ] && [[ "$c" == [\'\"] ]]; then
      quote="$c"
    elif [ "$c" = "\\" ] && { [ -z "$quote" ] || { [ "$quote" = '"' ] && [[ "${1:i+1:1}" == [\"\\\$\`] ]]; }; }; then
      i=$((i + 1))
      word="$word${1:i:1}"
    else
      word="$word$c"
    fi
    i=$((i + 1))
  done
}

# Complete file names for the word $cur, of which readline replaces only the end $1
_fancy_tar_files() {
  local word plain start name i
  if declare -F _filedir >/dev/null; then
    _filedir
  else
    # Quote the names and mark directories (bash 3.2 has no compopt: there compgen -f in
    # the function itself does it)
    compopt -o filenames 2>/dev/null || compgen -f /non-existing-dir/ >/dev/null
    _fancy_tar_unquote "$cur"
    # compgen can take a quote or backslash out of the word it is given, and then finds other
    # names or none: in that case it gets the part before the first one
    plain="${word%%[\'\"\\]*}"
    for start in "$word" "$plain"; do
      # (one name a line, as read: no word splitting or globbing of the names)
      while IFS= read -r name; do
        if [ "$plain" = "$word" ] || [[ "$name" == "$word"* ]]; then
          COMPREPLY+=("$name")
        fi
      done < <(compgen -f -- "$start")
      [ "${#COMPREPLY[@]}" -eq 0 ] || break
    done
  fi
  # Readline takes the word to start after an unquoted : or =, so leave out what is before it
  if [[ "$cur" == *"$1" ]]; then
    _fancy_tar_unquote "${cur%"$1"}"
    for ((i = 0; i < ${#COMPREPLY[@]}; i++)); do
      name="${COMPREPLY[i]}"
      COMPREPLY[i]="${name#"$word"}"
    done
    # Nothing is left of a name typed in full, and readline puts a / after that: right only
    # for a directory
    if [ "${#COMPREPLY[@]}" -eq 1 ] && [ -z "${COMPREPLY[0]}" ] && [ ! -d "$name" ]; then
      COMPREPLY=()
    fi
  fi
}

# Set cur (up to the cursor), prev and cword with the words that bash 4 and later split at :
# and = joined again
_fancy_tar_words() {
  if declare -F _get_comp_words_by_ref >/dev/null; then
    _get_comp_words_by_ref -n =: cur prev cword
    return
  fi
  local i w rest joined line="${COMP_LINE:0:COMP_POINT}"
  cword=-1
  for ((i = 0; i <= COMP_CWORD; i++)); do
    w="${COMP_WORDS[i]}"
    rest="${line#"${line%%[![:space:]]*}"}"
    # Joined: no space before it, and it or the word before starts with the : or = (a quote
    # right after one is in the same word)
    if [ "$i" -gt 0 ] && [ "$rest" = "$line" ] &&
       { [[ "$w" == [:=]* ]] || [[ "${COMP_WORDS[i-1]}" == [:=]* ]]; }; then
      joined="$cur"
    else
      joined=""
      prev="$cur"
      cword=$((cword + 1))
    fi
    # The word at the cursor can go on after it
    [[ "$w" != "$rest"* ]] || w="$rest"
    cur="$joined$w"
    line="${rest#"$w"}"
  done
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
  local cur="" prev="" cword opt
  COMPREPLY=()
  _fancy_tar_words

  # An option given as --name=VALUE: only VALUE is replaced
  opt=""
  if [[ "$cur" == --*=* ]]; then
    opt="${cur%%=*}="
    cur="${cur#*=}"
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
      _fancy_tar_files "$2"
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
      _fancy_tar_files "$2"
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
      COMPREPLY=( $(compgen -W "-o --output -n -x --open-after -t --tree --no-recursion --no-recurse --no-prompt --hash --verify --encrypt --encrypt= --recipient --password --key-file --zip --7z --compression= --use= --split-size= --manifest --exclude --include --files-from --print-filename --verbose -f --force -h --help $([ "$cword" -eq 1 ] && echo "-v --version --self-test")" -- "$cur") )
      # A lone --name= is offered with each of its values, so that the line gets --name=
      # with no space after it (bash 3.2 has no compopt -o nospace)
      if [ "${#COMPREPLY[@]}" -eq 1 ] && [[ "${COMPREPLY[0]}" == *= ]]; then
        opt="${COMPREPLY[0]}"
        COMPREPLY=( $(compgen -P "$opt" -W "$(_fancy_tar_values "$opt")") )
      fi
      ;;
    *)
      _fancy_tar_files "$2"
      ;;
  esac
  return 0
}
complete -F _fancy_tar fancy-tar fancytar ftar
