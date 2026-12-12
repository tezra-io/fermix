defmodule FermixTestSupport.FakeSipHelper do
  @moduledoc """
  A stand-in `fermix-sip` helper for tests of the real `PhoneCalls.PhoneLeg`
  under a bridge: a small Perl script, written for each test, that speaks
  the helper protocol (`fermix_core/priv/sip_helper/PROTOCOL.md`) as the
  test tells it to. Nothing reaches a carrier.

  It says `hello`, then logs every op it reads to the test's `ops.log`. A
  `dial` is answered with `on_dial` (default `trying` with `call_id`), a
  `key` with its `key_sent`, and a `hangup` with `on_hangup` (default an
  `ended` the carrier acknowledged, lasting `duration_ms`) and an exit 0;
  `on_hangup: {:keep_reading, lines}` says `lines` and goes on reading, a
  carrier that never acts on the hang-up. End of its stdin, the protocol's
  hang-up, is recorded in `eof` and ends it.

  Everything else it says is the test's: `say!/2` hands it lines (its
  `ringing`, `answered`, the call's `audio` ticks, a `failed`, a
  `no_media`), which it writes as they come, exiting 0 after a `failed` or
  an `ended` as the helper does. They travel by numbered files
  the fake polls for, each written whole before it is renamed into place,
  so the fake never reads half of one. The fake gives up on its own after
  two minutes.
  """

  alias FermixCore.PhoneCalls.PhoneLeg.Protocol

  @type t :: %{dir: Path.t(), path: Path.t(), next: :atomics.atomics_ref()}

  @heard Base.encode64(:binary.copy(<<0xFF>>, 160))

  @doc "Writes the fake into `dir` and answers it; `opts` are the module doc's."
  @spec write!(Path.t(), keyword()) :: t()
  def write!(dir, opts \\ []) when is_binary(dir) do
    call_id = Keyword.get(opts, :call_id, "invented-call-id-1")
    trying = ~s({"event":"trying","call_id":"#{call_id}"})
    duration = Keyword.get(opts, :duration_ms, 61_000)
    ended = ~s({"event":"ended","by":"local","acknowledged":true,"duration_ms":#{duration}})

    script =
      script(dir, Keyword.get(opts, :on_dial, [trying]), Keyword.get(opts, :on_hangup, [ended]))

    path = Path.join(dir, "fermix-sip")
    File.write!(path, script)
    File.chmod!(path, 0o755)
    %{dir: dir, path: path, next: :atomics.new(1, [])}
  end

  @doc "Has the fake say `lines`, in order, once it next looks."
  @spec say!(t(), [String.t()]) :: :ok
  def say!(%{dir: dir, next: next}, lines) when is_list(lines) do
    n = :atomics.add_get(next, 1, 1)
    staged = Path.join(dir, "staged_#{n}")
    File.write!(staged, Enum.map(lines, &[&1, ?\n]))
    File.rename!(staged, Path.join(dir, "cmd_#{n}"))
  end

  @doc "`count` ticks of the call's clock: frames of what the called party's side sent."
  @spec ticks(non_neg_integer()) :: [String.t()]
  def ticks(count), do: List.duplicate(~s({"event":"audio","pcmu":"#{@heard}"}), count)

  @doc "The ops the fake read, in order, decoded."
  @spec ops(t()) :: [map()]
  def ops(%{dir: dir}) do
    case File.read(Path.join(dir, "ops.log")) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
      {:error, :enoent} -> []
    end
  end

  @doc "Where the fake records the end of its stdin."
  @spec eof_path(t()) :: Path.t()
  def eof_path(%{dir: dir}), do: Path.join(dir, "eof")

  defp script(dir, on_dial, on_hangup) do
    hello =
      ~s({"event":"hello","protocol_version":#{Protocol.protocol_version()},"helper_version":"0.0.0-fake"})

    """
    #!/usr/bin/perl
    use strict; use warnings; use IO::Select;
    $| = 1;
    alarm 120;
    my $dir = q{#{dir}};
    open(my $log, '>>', "$dir/ops.log") or die;
    $log->autoflush(1);
    #{say([hello])}
    my $sel = IO::Select->new(\\*STDIN);
    my ($buf, $n) = ('', 1);
    while (1) {
      if ($sel->can_read(0.01)) {
        my $got = sysread(STDIN, my $chunk, 65536);
        last if !$got;
        $buf .= $chunk;
        while ($buf =~ s/^([^\\n]*)\\n//) {
          my $line = $1;
          print $log "$line\\n";
          if ($line =~ /^\\{"op":"dial"/) {
            #{say(on_dial)}
          } elsif ($line =~ /^\\{"op":"key","id":"([^"]*)"/) {
            print '{"event":"key_sent","id":"' . $1 . '"}' . "\\n";
          } elsif ($line =~ /^\\{"op":"hangup"/) {
            #{on_hangup(on_hangup)}
          }
        }
      }
      my $cmd = "$dir/cmd_$n";
      if (-e $cmd) {
        open(my $fh, '<', $cmd) or die;
        my $last = 0;
        while (my $said = <$fh>) {
          print $said;
          $last = 1 if $said =~ /^\{"event":"(failed|ended)"/;
        }
        close($fh);
        exit 0 if $last;
        $n++;
      }
    }
    open(my $eof, '>', "$dir/eof") or die;
    close($eof);
    exit 0;
    """
  end

  defp on_hangup({:keep_reading, lines}), do: say(lines)
  defp on_hangup(lines), do: say(lines) <> "\nexit 0;"

  # Each line as hex, so no text needs Perl quoting.
  defp say(lines) do
    Enum.map_join(lines, "\n", fn line ->
      ~s|print pack("H*", "#{Base.encode16(line)}") . "\\n";|
    end)
  end
end
