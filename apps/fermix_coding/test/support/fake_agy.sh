# Plays the part written in the file $1 and writes each line it hears to $2. It keeps
# nothing else. A step of the part is a word, a tab and the rest of its line:
#   hear   the next line has this text in it, or the program ends with 64
#   say    this line, where @ID@ is the ID of the request it heard last
#   exit   it ends, with this status
# After its last step it goes on hearing until its input closes.
tab=$(printf '\t')
id=null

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
      ;;
    say)
      case $rest in
        *@ID@*) rest=${rest%%@ID@*}$id${rest#*@ID@} ;;
      esac

      printf '%s\n' "$rest"
      ;;
    exit) exit "$rest" ;;
  esac
done 3<"$1"

while IFS= read -r line; do printf '%s\n' "$line" >>"$2"; done
