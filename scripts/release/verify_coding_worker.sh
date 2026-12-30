#!/bin/sh
# The launcher uses only files in the extracted engine. The probe boots
# no daemon, opens no database and needs no vendor profile or network.
set -eu

fail() { printf 'coding worker verification failed: %s\n' "$1" >&2; exit 1; }
[ "$#" -eq 2 ] || fail "expected a payload directory and product version"
root=$1
version=$2
boot="$root/releases/$version/coding"
core="$root/lib/fermix_core-$version/ebin"
[ -f "$boot.boot" ] && [ ! -L "$boot.boot" ] || fail "missing coding.boot"
[ -d "$core" ] || fail "missing engine modules for this version"
set -- "$root"/erts-*/bin/erlexec
[ "$#" -eq 1 ] && [ -x "$1" ] && [ -f "$1" ] || fail "expected exactly one packaged erlexec"
launcher=$1
bindir=$(dirname "$launcher")

# Start the packaged session directory listener first: without it, or with the
# one of another system under its name, the Code list sees no change by itself.
# Then load the engine's actual worker manager in an isolated process. Its own
# production WorkerBoot.open/0 must start a second VM from this release,
# validate its identity and applications, and receive a real group exit.
check=$(cat <<'ERLANG'
[Expected] = init:get_plain_arguments(),
Product = unicode:characters_to_binary(Expected),
#{product_version := Product} = 'Elixir.FermixCore.BuildInfo':identity(),
Root = code:priv_dir(fermix_nif),
Watch = filename:join(Root, "fermix_watch"),
Port = try open_port({spawn_executable,Watch},
                     [binary,use_stdio,exit_status,{line,8192},{args,[Root]}])
       catch error:Why -> error({fermix_watch_cannot_start,Why})
       end,
receive
  {Port,{data,{eol,<<"!ready">>}}} -> true = port_close(Port);
  {Port,{exit_status,Status}} -> error({fermix_watch_ended,Status})
after 10000 -> error(fermix_watch_never_started)
end,
Spec = #{id => <<"release">>, vendor => <<"codex">>, mode => <<"probe">>,
         source => <<"setup">>, program => <<"/bin/echo">>, argv => [<<"ready">>],
         env => #{}, cwd => <<"/">>, timeout_ms => 10000, max_output_bytes => 64},
{ok,#{exit := 0, stdout := <<"ready\n">>}} =
    'Elixir.FermixCore.Coding.Executor.Native':run(Spec,[{supervised,false}]),
io:format("fermix-coding-ok~n"), halt(0).
ERLANG
)

receipt=$(env -i ROOTDIR="$root" BINDIR="$bindir" EMU=beam PROGNAME=erl \
  LANG=en_US.UTF-8 ERL_CRASH_DUMP=/dev/null \
  "$launcher" +S 2:2 +A 2 +SDio 1 +SDcpu 1 +fnu -noshell -noinput -no_dot_erlang \
  -kernel logger_level none -boot "$boot" -boot_var RELEASE_LIB "$root/lib" \
  -mode interactive -pa "$core" -eval "$check" -extra "$version" </dev/null) ||
  fail "the packaged engine and worker did not complete the probe"
[ "$receipt" = "fermix-coding-ok" ] || fail "unexpected worker receipt"
printf 'coding worker %s verified\n' "$version"
