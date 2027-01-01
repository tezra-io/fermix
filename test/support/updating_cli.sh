#!/bin/sh
# Stands in for the program of a harness that can update itself. It says the version in the
# file `version` of its home and the account in the file `who`, and anything else it is asked
# is written to `asked` before the file `update` there plays it. It is one file for every
# test: a Mac takes a second to look over a program that is new to it.
set -eu

case "$*" in
  --version) cat "$HOME/version" ;;
  who) cat "$HOME/who" ;;
  *)
    echo "$*" >"$HOME/asked"
    exec /bin/sh "$HOME/update"
    ;;
esac
