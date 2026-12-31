#!/usr/bin/env perl
# Test-only stand-in for the fermix-stt sidecar. Speaks protocol 2 as
# apps/fermix_core/priv/stt/PROTOCOL.md defines it, replaying the protocol's
# own fixtures (priv/stt/fixtures) wherever a fixture fits, so Local.Sidecar
# and Local.StreamSession are driven against a real OS process with no model.
#
# Started as the daemon starts the sidecar: `fake_stt_sidecar.pl --pack <dir>`,
# with an empty environment. Everything a test chooses is a file in <dir>:
#
#   mode      ok | echo | error | hang | hang_hello | die | long | deaf | quiet |
#             stuck | gone | late
#   proto     the protocol_version its hello declares (default: the fixture's)
#   segments  NDJSON lines sent, in order, when the stream ends
#
# Modes:
#   ok          a recording replies the result fixture; a stream replies
#               stream_started, then the segments file, then stream_done
#   echo        a recording's result, and the one segment a stream ends with,
#               say what arrived: language, sizes, the environment and args
#   error       a recording and stream_start reply the error fixture
#   hang        a recording never replies (the batch deadline)
#   hang_hello  no hello at all (the hello deadline)
#   die         exits 3 on the first recording frame or audio frame
#   long        a recording replies a transcript far longer than the port's
#               line window, so {:noeol, _} reassembly is exercised end to end
#   deaf        closes stdin before its hello, then sleeps 60s: every later
#               write meets a closed pipe while no exit status can arrive
#   quiet       answers no ping (a stream that waits fails as unanswered)
#   stuck       starts the stream, then reads nothing more and sleeps 60s: its
#               input pipe fills and stays full
#   gone        closes stdin, then starts the stream and sleeps 60s: the next
#               write meets a closed pipe while no exit status can arrive
#   late        starts the stream, reads nothing for a second, then acts as
#               echo
#
# Every other mode exits on stdin EOF: the read loop is the only blocking
# point outside the deliberate sleeps.
use strict;
use warnings;
use Cwd qw(abs_path);
use File::Basename qw(dirname);
use MIME::Base64 qw(decode_base64);

$| = 1;

# Resolved, so a test may link the stand-in in where a sidecar is installed.
my $fixtures = dirname(abs_path(__FILE__)) . "/../../../priv/stt/fixtures";
my @args = @ARGV;

die "usage: fake_stt_sidecar.pl --pack <dir>\n"
  unless @ARGV == 2 && $ARGV[0] eq '--pack' && $ARGV[1] =~ m{^/};
my $pack = $ARGV[1];

sub slurp {
    my ($path) = @_;
    open(my $fh, '<', $path) or return undef;
    local $/;
    my $content = <$fh>;
    close($fh);
    return $content;
}

sub fixture {
    my ($name) = @_;
    my $line = slurp("$fixtures/$name.json") // die "no fixture $name\n";
    $line =~ s/\s+\z//;
    return $line;
}

sub setting {
    my ($name, $default) = @_;
    my $value = slurp("$pack/$name");
    return $default unless defined $value;
    $value =~ s/\s+\z//;
    return $value;
}

my $mode = setting('mode', 'ok');

if ($mode eq 'hang_hello') {
    sleep 10;
    exit 0;
}

close(STDIN) if $mode eq 'deaf';

my $hello = fixture('hello');
my $proto = setting('proto', undef);
$hello =~ s/"protocol_version":\d+/"protocol_version":$proto/ if defined $proto;
print "$hello\n";

if ($mode eq 'deaf') {
    sleep 60;
    exit 0;
}

my %recording;    # id, language, bytes, received
my %stream;       # id, language, live, pcm

sub field {
    my ($json, $name) = @_;
    return $json =~ /"$name"\s*:\s*"([^"]*)"/ ? $1 : undef;
}

sub number {
    my ($json, $name) = @_;
    return $json =~ /"$name"\s*:\s*(\d+)/ ? $1 : undef;
}

sub with_id {
    my ($line, $id) = @_;
    $line =~ s/"id":"[^"]*"/"id":"$id"/;
    return $line;
}

sub environment {
    my $count = scalar(keys %ENV);
    return "env=$count args=" . join(' ', @args);
}

sub handle_transcribe {
    my ($line) = @_;
    %recording = (
        id       => field($line, 'id') // '',
        language => field($line, 'language') // '',
        bytes    => number($line, 'bytes') // 0,
        received => 0,
        frames   => 0,
    );
    return print(with_id(fixture('error'), $recording{id}) . "\n") if $mode eq 'error';
}

sub handle_recording {
    my ($line) = @_;
    exit 3 if $mode eq 'die';
    $recording{received} += length(decode_base64(field($line, 'data') // ''));
    $recording{frames} += 1;
    reply_recording() if $recording{received} >= $recording{bytes};
}

sub reply_recording {
    my $id = $recording{id};

    if ($mode eq 'hang') {
        sleep 10;
    }
    elsif ($mode eq 'long') {
        my $text = "fake " x 30000;
        print qq({"event":"result","id":"$id","text":"$text","duration_ms":12}\n);
    }
    elsif ($mode eq 'echo') {
        my $text = sprintf("language=%s bytes=%d received=%d frames=%d %s",
            $recording{language}, $recording{bytes}, $recording{received},
            $recording{frames}, environment());
        print qq({"event":"result","id":"$id","text":"$text","duration_ms":12}\n);
    }
    else {
        print with_id(fixture('result'), $id) . "\n";
    }
}

sub handle_stream_start {
    my ($line) = @_;
    my $id = field($line, 'id') // '';
    %stream = (
        id       => $id,
        language => field($line, 'language') // '',
        live     => ($line =~ /"live"\s*:\s*true/ ? 'true' : 'false'),
        pcm      => 0,
    );
    return print(with_id(fixture('error'), $id) . "\n") if $mode eq 'error';
    close(STDIN) if $mode eq 'gone';
    print with_id(fixture('stream_started'), $id) . "\n";

    if ($mode eq 'stuck' || $mode eq 'gone') {
        sleep 60;
        exit 0;
    }

    sleep 1 if $mode eq 'late';
}

sub handle_audio {
    my ($line) = @_;
    exit 3 if $mode eq 'die';
    $stream{pcm} += length(decode_base64(field($line, 'pcm') // ''));
}

sub handle_stream_end {
    my $id = $stream{id};
    my @segments = grep { /\S/ } split(/\n/, setting('segments', ''));

    if ($mode eq 'echo' || $mode eq 'late') {
        my $text = sprintf("language=%s live=%s pcm=%d %s",
            $stream{language}, $stream{live}, $stream{pcm}, environment());
        @segments = (qq({"event":"segment","id":"$id","text":"$text","t0_ms":0,"t1_ms":1,"final":true,"join":false}));
    }

    print "$_\n" for @segments;
    my $count = scalar(@segments);
    print qq({"event":"stream_done","id":"$id","segments":$count}\n);
}

sub handle_ping {
    my ($line) = @_;
    return if $mode eq 'quiet';
    print with_id(fixture('pong'), field($line, 'id') // '') . "\n";
}

while (my $line = <STDIN>) {
    my $op = field($line, 'op') // '';

    if    ($op eq 'transcribe')   { handle_transcribe($line); }
    elsif ($op eq 'recording')    { handle_recording($line); }
    elsif ($op eq 'stream_start') { handle_stream_start($line); }
    elsif ($op eq 'audio')        { handle_audio($line); }
    elsif ($op eq 'stream_end')   { handle_stream_end(); }
    elsif ($op eq 'ping')         { handle_ping($line); }
    elsif ($op eq 'shutdown')     { exit 0; }
    else {
        my $id = field($line, 'id') // '';
        print qq({"event":"error","id":"$id","code":"bad_request","message":"unknown op"}\n);
    }
}

exit 0;
