#!/bin/sh
# Stands in for the whole of Antigravity's program, as a computer has it. It says its
# version and whose sign-in it has, in the words of the file `signed-in` of its home where
# there is one, says what is left of the plan in those of the file `usage` there, and speaks
# the protocol by the part that the file `next` there names (`fake_agy.sh`). It is one file
# for every test: a Mac takes a second to look over a program that is new to it.
set -eu

case "$*" in
  --version) echo "agy 9.9.9" ;;
  "login --status")
    [ ! -f "$HOME/no-answer" ] || exit 3
    [ ! -f "$HOME/signed-out" ] || { echo "Error: not signed in" >&2; exit 1; }
    [ ! -f "$HOME/signed-in" ] || { cat "$HOME/signed-in"; exit 0; }
    echo "Signed in as gardener@example.test (Google OAuth)."
    ;;
  "usage --json") cat "$HOME/usage" ;;
  acp)
    read -r player part heard <"$HOME/next"
    exec /bin/sh "$player" "$part" "$heard"
    ;;
  *) echo "nobody starts it with $*" >&2; exit 64 ;;
esac
