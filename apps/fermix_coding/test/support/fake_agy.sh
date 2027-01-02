# Plays the part written in the file $1 and writes each line it hears to $2. It keeps
# nothing else. A step of the part is a word, a tab and the rest of its line:
#   hear   the next line has this text in it, or the program ends with 64
#   say    this line, where @ID@ is the ID of the request it heard last, @SESSION@ the
#          session that was last named to it, @FILE@ the path of the first file that a message
#          it heard has attached, and @REAL@ that path with every link on the way to the file
#          followed
#   exit   it ends, with this status
# After its last step it goes on hearing until its input closes.
tab=$(printf '\t')
id=null
session=
file=
real=

# Whether the text $1 has $2 in it. A cut (`${1#*"$2"}`) would say so too, but a shell tries
# each place for it, which in a list of 260 sessions takes most of a second.
names() {
  case $1 in
    *"$2"*) return 0 ;;
  esac

  return 1
}

while IFS="$tab" read -r step rest <&3; do
  case $step in
    hear)
      IFS= read -r line || exit 0
      printf '%s\n' "$line" >>"$2"

      case $line in
        *"$rest"*) ;;
        *) echo "heard $line and not $rest" >&2; exit 64 ;;
      esac

      # Fermix writes the keys of a request in their order, so its own ID stands first.
      case $line in
        '{"id":'*'"method":'*) id=${line#'{"id":'}; id=${id%%,*} ;;
      esac

      # No text of a message has this in it: JSON writes a quote there with a stroke before it.
      case $line in
        *'"sessionId":"'*) session=${line##*'"sessionId":"'}; session=${session%%'"'*} ;;
      esac

      # A line of its own for each, in a text of which JSON writes a new line as two characters.
      case $line in
        *'Attached files:\n- '*)
          file=${line#*'Attached files:\n- '}
          file=${file#*: }
          file=${file%%'"'*}
          file=${file%%'\n'*}
          real=$(cd "${file%/*}" && pwd -P)/${file##*/}
          ;;
      esac
      ;;
    say)
      case $rest in
        *@ID@*) rest=${rest%%@ID@*}$id${rest#*@ID@} ;;
      esac

      case $rest in
        *@SESSION@*) rest=${rest%%@SESSION@*}$session${rest#*@SESSION@} ;;
      esac

      while names "$rest" @FILE@; do
        rest=${rest%%@FILE@*}$file${rest#*@FILE@}
      done

      while names "$rest" @REAL@; do
        rest=${rest%%@REAL@*}$real${rest#*@REAL@}
      done

      printf '%s\n' "$rest"
      ;;
    exit) exit "$rest" ;;
  esac
done 3<"$1"

while IFS= read -r line; do printf '%s\n' "$line" >>"$2"; done
