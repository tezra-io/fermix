defmodule FermixCore.Coding.ClaudeTerminalPluginTest do
  @moduledoc """
  The plugin through which a Claude Code session in a terminal asks Fermix for
  an approval: its files, its script run as Claude Code runs it, and the
  commands that install and remove it, given to a stand-in `claude`.
  """
  use ExUnit.Case, async: true

  import Bitwise

  alias FermixCore.Coding.Executor.ClaudeTerminalPlugin
  alias FermixCore.Coding.Executor.TerminalDoor
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.CommandRunner
  alias FermixCore.SocketPath
  alias FermixTestSupport.ClaudePluginCli
  alias FermixTestSupport.LaunchRecord
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.TerminalSource
  alias FermixTestSupport.WatchedProcess

  # A stand-in for the door, which hands the test what it is sent and answers
  # what the test says.
  defmodule StandIn do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, {test, {status, headers, answer}}) do
      {:ok, body, conn} = read_body(conn)
      type = get_req_header(conn, "content-type")
      send(test, {:asked, {conn.method, conn.request_path, type, body}})
      conn |> merge_resp_headers(headers) |> send_resp(status, answer)
    end
  end

  # The one the script calls.
  @curl "/usr/bin/curl"
  # Of this run alone: a script that is answered ends every other that asks the same,
  # in any run of these tests on this computer.
  @run Base.encode16(:crypto.strong_rand_bytes(8))
  @asks ~s({"hook_event_name":"PermissionRequest","prompt_id":"#{@run}","tool_input":{"command":"echo 'pears' \\"$HOME\\""}})

  @curl_words """
  curl 0.0.0 (an orchard) libcurl/0.0.0
  Protocols: file http https
  Features: AsynchDNS IPv6 UnixSockets zstd
  """

  # One worker for the file, as an engine has one.
  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  # A Fermix home whose name a shell would read as more than a name, and as short
  # as it can be: the door's whole path has 103 bytes.
  setup %{worker: worker} do
    root = SafeRm.make_tmp_dir!("claude-terminal-plugin")
    number = System.unique_integer([:positive, :monotonic])
    fermix = Path.join(System.tmp_dir!(), "p$(id) \"#{number}\"")
    SafeRm.mark!(fermix)
    on_exit(fn -> Enum.each([root, fermix], &SafeRm.rm_rf!/1) end)
    user = Path.join(root, "user")
    File.mkdir_p!(user)
    claude = ClaudePluginCli.install!(user)
    LaunchRecord.install!(claude, Path.join(root, "launches"))
    find = fn "claude" -> claude end

    opts = [
      fermix_home: fermix,
      profile: "general",
      find_executable: find,
      curl: curl!(user, @curl_words),
      worker: worker,
      home: user,
      user: "owner",
      path: "/bin:/usr/bin",
      claude_config_dir: Path.join(user, "claude-state")
    ]

    %{fermix: fermix, user: user, launches: Path.join(root, "launches"), opts: opts}
  end

  defp script!(path, contents) do
    File.write!(path, contents)
    File.chmod!(path, 0o700)
    path
  end

  # A stand-in `curl` that only says what it is.
  defp curl!(dir, words, exit \\ 0) do
    only = ~s([ "$*" = "--disable --version" ] || exit 9)

    script!(
      Path.join(dir, "curl"),
      "#!/bin/sh\n#{only}\ncat <<'END'\n#{words}END\nexit #{exit}\n"
    )
  end

  defp every(dir),
    do: dir |> Path.join("**") |> Path.wildcard(match_dot: true) |> Enum.filter(&File.regular?/1)

  defp decoded(root, path), do: root |> Path.join(path) |> File.read!() |> Jason.decode!()
  defp mode(path), do: File.stat!(path).mode &&& 0o777

  describe "the files" do
    test "a marketplace of one plugin with one hook, whose script is the owner's to run", ctx do
      assert {:ok, root} = ClaudeTerminalPlugin.write(ctx.opts)
      assert root == Path.join([ctx.fermix, "device", "claude_terminal_plugin"])
      says = "Ask Fermix for an approval too, beside the question in the terminal."

      assert decoded(root, ".claude-plugin/marketplace.json") == %{
               "name" => "fermix-approvals",
               "owner" => %{"name" => "Fermix"},
               "description" => says,
               "plugins" => [
                 %{"name" => "fermix-approvals", "source" => "./plugin", "description" => says}
               ]
             }

      version = ClaudeTerminalPlugin.version(ctx.opts)

      # Word for word: the version is made from them.
      assert File.read!(Path.join(root, "plugin/.claude-plugin/plugin.json")) == """
             {
               "name": "fermix-approvals",
               "description": "#{says}",
               "author": {
                 "name": "Fermix"
               },
               "version": "#{version}"
             }
             """

      assert File.read!(Path.join(root, "plugin/hooks/hooks.json")) == """
             {
               "hooks": {
                 "PermissionRequest": [
                   {
                     "matcher": "*",
                     "hooks": [
                       {
                         "type": "command",
                         "command": #{Jason.encode!("'#{root}/ask'")},
                         "timeout": 43200
                       }
                     ]
                   }
                 ]
               }
             }
             """

      door = TerminalDoor.socket_path(ctx.fermix)

      assert File.read!(Path.join(root, "ask")) == """
             #!/bin/sh
             # Written by Fermix. Asks it for the approval Claude Code is asking for here.
             # No output leaves the question to this terminal.
             [ -z "${FERMIX_STARTED_CLI:-}" ] || exit 0
             # A shell may say of a call that was ended that it was.
             exec 2>/dev/null
             request=$(cat)
             mark="Fermix-Request: $(printf '%s' "$request" | /usr/bin/cksum)" || exit 0
             answer=$(printf '%s' "$request" | '#{ctx.opts[:curl]}' --disable --header "$mark" \\
               --unix-socket '#{door}' --fail --silent --max-time 43200 \\
               --header 'Content-Type: application/json' --write-out '%{http_code}' --data-binary @- \\
               http://localhost/permission-request) || exit 0
             case "$answer" in
               '{}200') printf '{}' ;;
               *200)
                 printf '%s' "${answer%200}"
                 # Ends the other Fermix scripts that ask this: Claude Code may wait for them all.
                 /usr/bin/pkill -f "$mark"
                 ;;
             esac
             exit 0
             """

      modes = for path <- every(root), into: %{}, do: {Path.relative_to(path, root), mode(path)}

      assert modes == %{
               ".claude-plugin/marketplace.json" => 0o600,
               "plugin/.claude-plugin/plugin.json" => 0o600,
               "plugin/hooks/hooks.json" => 0o600,
               "ask" => 0o700
             }

      for path <- every(root), do: assert(mode(Path.dirname(path)) == 0o700, path)
    end

    test "writing again leaves the same files, whatever became of the first", ctx do
      {:ok, root} = ClaudeTerminalPlugin.write(ctx.opts)
      first = Map.new(every(root), &{&1, File.read!(&1)})
      ask = Path.join(root, "ask")
      File.write!(ask, "#!/bin/sh\necho no\n")
      File.chmod!(ask, 0o644)
      SafeRm.rm!(Path.join(root, "plugin/hooks/hooks.json"))

      assert {:ok, ^root} = ClaudeTerminalPlugin.write(ctx.opts)
      assert Map.new(every(root), &{&1, File.read!(&1)}) == first
      assert mode(ask) == 0o700
    end

    test "a write that was killed leaves one file, beside the plugin, for the next to replace",
         ctx do
      {:ok, root} = ClaudeTerminalPlugin.write(ctx.opts)
      whole = every(root)
      part = Path.join(root, "part")
      File.write!(part, "half a file")
      assert {:ok, ^root} = ClaudeTerminalPlugin.write(ctx.opts)
      assert every(root) == whole

      # No file is half written anywhere else: with this place taken, none is.
      SafeRm.rm!(Path.join(root, "ask"))
      File.mkdir!(part)
      assert {:error, {:file, path, :eisdir}} = ClaudeTerminalPlugin.write(ctx.opts)
      assert path == Path.join(root, "ask")
      assert every(root) == List.delete(whole, path)
    end

    # The engine's folder and the one Claude Code is started in are not the same.
    test "a home named from the engine's folder is one folder for all", ctx do
      near = Keyword.put(ctx.opts, :fermix_home, "pears")
      far = Keyword.put(ctx.opts, :fermix_home, Path.expand("pears"))
      dir = ClaudeTerminalPlugin.dir(near)
      assert dir == Path.join([File.cwd!(), "pears", "device", "claude_terminal_plugin"])
      assert dir == ClaudeTerminalPlugin.dir(far)
      assert ClaudeTerminalPlugin.version(near) == ClaudeTerminalPlugin.version(far)
    end

    # What an install records, so what tells an old record from this one.
    test "the version is another one when the manifest or the hook is", ctx do
      version = &ClaudeTerminalPlugin.version(Keyword.merge(ctx.opts, &1))
      first = version.([])
      assert first =~ ~r/\A1\.0\.0-c[0-9a-f]{12}\z/
      assert version.([]) == first
      # The hook names the script by the home it is in, and the manifest the plugin.
      assert version.(fermix_home: ctx.user) != first
      assert version.(profile: "orchard") != first
      # The script is not part of the plugin.
      assert version.(curl: "/pears/curl") == first
    end

    test "each profile of an account has a plugin of its own name", ctx do
      name = fn profile -> ClaudeTerminalPlugin.name(profile: profile) end
      assert name.("general") == "fermix-approvals"
      assert name.("orchard-2") == "fermix-orchard-2-approvals"
      # Claude Code takes lowercase words only; two spellings stay two names.
      odd = for profile <- ["Orchard 2", "orchard_2", "ORCHARD-2", "ø"], do: name.(profile)
      assert length(Enum.uniq(odd)) == 4
      for name <- odd, do: assert(name =~ ~r/\Afermix-(orchard-2-)?[0-9a-f]{8}-approvals\z/)

      opts = Keyword.put(ctx.opts, :profile, "orchard-2")
      {:ok, root} = ClaudeTerminalPlugin.write(opts)
      market = decoded(root, ".claude-plugin/marketplace.json")
      assert %{"name" => "fermix-orchard-2-approvals", "plugins" => [plugin]} = market
      assert plugin["name"] == "fermix-orchard-2-approvals"
      assert decoded(root, "plugin/.claude-plugin/plugin.json")["name"] == plugin["name"]
    end

    test "a home the hook or the script cannot name safely is refused", ctx do
      for name <- ["the owner's", "a\nb", "a\tb", "a${HOME}b", <<"a", 0xFF>>] do
        home = Path.join(ctx.user, name)
        opts = Keyword.put(ctx.opts, :fermix_home, home)
        assert {:error, {:unquotable_path, path}} = ClaudeTerminalPlugin.write(opts)
        assert path == TerminalDoor.socket_path(home)
        refute File.exists?(home)
      end

      curl = Path.join(ctx.user, "the owner's curl")
      opts = Keyword.put(ctx.opts, :curl, curl)
      assert {:error, {:unquotable_path, ^curl}} = ClaudeTerminalPlugin.write(opts)
      refute File.exists?(Path.join(ctx.fermix, "device"))
    end

    test "a home whose door could never listen is refused", ctx do
      home = Path.join(ctx.user, String.duplicate("a", SocketPath.max_bytes()))
      opts = Keyword.put(ctx.opts, :fermix_home, home)
      bytes = byte_size(TerminalDoor.socket_path(home))
      limit = SocketPath.max_bytes()
      assert {:error, {:path_too_long, ^bytes, ^limit}} = ClaudeTerminalPlugin.write(opts)
      refute File.exists?(home)
    end

    test "a curl that is not there, fails or cannot call a socket file is refused", ctx do
      curl = ctx.opts[:curl]

      for features <- ["AsynchDNS IPv6", "NoUnixSockets", "UnixSocketsToo", ""] do
        curl!(ctx.user, "curl 0.0.0 UnixSockets\nFeatures: #{features}\n")

        assert {:error, {:curl_without_unix_sockets, ^curl}} =
                 ClaudeTerminalPlugin.write(ctx.opts)
      end

      curl!(ctx.user, @curl_words, 2)
      assert {:error, {:curl_failed, ^curl, {:exit, 2}}} = ClaudeTerminalPlugin.write(ctx.opts)
      SafeRm.rm!(curl)
      assert {:error, {:curl_unavailable, ^curl}} = ClaudeTerminalPlugin.write(ctx.opts)
      refute File.exists?(Path.join(ctx.fermix, "device"))
    end

    test "a file that cannot be written is named", ctx do
      File.write!(Path.join(ctx.fermix, "device"), "")
      assert {:error, {:file, path, reason}} = ClaudeTerminalPlugin.write(ctx.opts)
      assert path == Path.join(ClaudeTerminalPlugin.dir(ctx.opts), "ask")
      assert reason in [:eexist, :enotdir]
    end
  end

  describe "the script" do
    # By a link of the test's own, so that one test can take it away.
    setup ctx do
      File.regular?(@curl) || flunk("#{@curl} is required on this host: the script calls it")
      link = Path.join(ctx.user, "linked-curl")
      File.ln_s!(@curl, link)
      {:ok, root} = ClaudeTerminalPlugin.write(Keyword.put(ctx.opts, :curl, link))
      %{hooks: Path.join(root, "plugin/hooks/hooks.json"), curl: link}
    end

    # As Claude Code runs a hook: its command in a shell, with what it asks on
    # standard input. What the script says on either output comes back, and any
    # exit but 0 fails.
    defp hook(ctx, env \\ %{}, input \\ @asks) do
      hooks = ctx.hooks |> File.read!() |> Jason.decode!()
      %{"PermissionRequest" => [%{"hooks" => [%{"command" => command}]}]} = hooks["hooks"]
      asks = Path.join(ctx.user, "asks-#{System.unique_integer([:positive])}")
      File.write!(asks, input)
      own = %{"HOME" => ctx.user, "PATH" => "/bin:/usr/bin", "ASKS" => asks}

      assert {:ok, %{exit: 0, stdout: said}} =
               CommandRunner.run("/bin/sh", ["-c", command <> ~s( < "$ASKS")],
                 env_mode: :replace,
                 env: Map.to_list(Map.merge(own, env)),
                 supervised: false,
                 timeout_ms: 30_000
               )

      said
    end

    defp door(ctx, opts \\ []) do
      {says, opts} = Keyword.pop(opts, :says)
      door = [name: nil, fermix_home: ctx.fermix, source: TerminalSource.new(says)]
      start_supervised!({TerminalDoor, door}, opts)
    end

    # Another Fermix home of the same account, whose script asks at its own door.
    defp second_home(ctx) do
      fermix = ctx.fermix <> "b"
      SafeRm.mark!(fermix)
      on_exit(fn -> SafeRm.rm_rf!(fermix) end)
      opts = Keyword.merge(ctx.opts, fermix_home: fermix, curl: ctx.curl)
      {:ok, root} = ClaudeTerminalPlugin.write(opts)
      %{ctx | fermix: fermix, hooks: Path.join(root, "plugin/hooks/hooks.json")}
    end

    # A script that waits at its door, and who answers it there.
    defp waiting(home, input) do
      script = Task.async(fn -> hook(home, %{}, input) end)
      assert_receive {:asked, at_door, _request}, 30_000
      {script, at_door}
    end

    defp says(at_door, words), do: send(at_door, {:say, {:reply, words, fn _how -> :ok end}})
    defp said(script), do: Task.await(script, 40_000)

    # A request of one test's own: a script ends every other that asks the same.
    defp request(command) do
      mark = Base.encode16(:crypto.strong_rand_bytes(8))
      Jason.encode!(%{tool_input: %{command: command}, prompt_id: mark})
    end

    defp stand_in(ctx, answer) do
      plug = {StandIn, {self(), answer}}
      at = [ip: {:local, TerminalDoor.socket_path(ctx.fermix)}, port: 0]
      bandit = {Bandit, [plug: plug, startup_log: false] ++ at}
      start_supervised!(Supervisor.child_spec(bandit, id: StandIn))
    end

    defp close_stand_in(ctx) do
      :ok = stop_supervised(StandIn)
      SafeRm.rm!(TerminalDoor.socket_path(ctx.fermix))
    end

    test "sends the door what Claude Code says and prints its answer", ctx do
      door(ctx)
      assert hook(ctx) == "{}"
      # A request that writes a large file is sent whole, too, up to the door's limit.
      writes = fn bytes -> Jason.encode!(%{content: String.duplicate("a", bytes)}) end
      assert hook(ctx, %{}, writes.(4_000_000)) == "{}"
      assert hook(ctx, %{}, writes.(4_194_304)) == ""
    end

    # Whatever `curl` comes first on the engine's PATH.
    test "calls the system's own curl when nobody names another", ctx do
      {:ok, root} = ClaudeTerminalPlugin.write(Keyword.delete(ctx.opts, :curl))
      assert File.read!(Path.join(root, "ask")) =~ "| '/usr/bin/curl' --disable "
      door(ctx)
      assert hook(ctx) == "{}"
    end

    test "sends it word for word and prints the answer word for word", ctx do
      answer = ~s({"decision":{"behavior":"allow"},"words":"100% \\n 'pears'"}\n200\n)
      stand_in(ctx, {200, [], answer})
      assert hook(ctx) == answer
      assert_receive {:asked, asked}
      assert asked == {"POST", "/permission-request", ["application/json"], @asks}
    end

    # Claude Code may take an answer only once every hook it started has ended, and each
    # Fermix home of the account has one.
    test "an answer ends the scripts of other homes that ask the same, and no other", ctx do
      other = second_home(ctx)
      door(ctx, says: :when_told)
      door(other, says: :when_told, id: :other_door)
      {asked, another} = {request("echo pears"), request("echo pears")}
      {there, there_door} = waiting(other, asked)
      {aside, aside_door} = waiting(other, another)
      {here, here_door} = waiting(ctx, asked)

      says(here_door, %{"decision" => "allow"})
      assert said(here) == ~s({"decision":"allow"})
      # Quietly, as where nobody could be asked.
      assert said(there) == ""
      send(there_door, {:say, :drop})

      says(aside_door, %{"decision" => "deny"})
      assert said(aside) == ~s({"decision":"deny"})
    end

    # As of a folder that is allowed in one home alone.
    test "a home with nothing to say ends no other's script", ctx do
      other = second_home(ctx)
      door(ctx, says: :when_told)
      door(other, says: :when_told, id: :other_door)
      asked = request("echo pears")
      {there, there_door} = waiting(other, asked)
      {here, here_door} = waiting(ctx, asked)

      says(here_door, %{})
      assert said(here) == "{}"

      says(there_door, %{"decision" => "allow"})
      assert said(there) == ~s({"decision":"allow"})
    end

    test "says nothing in a session Fermix started, and asks nothing", ctx do
      stand_in(ctx, {200, [], "an answer"})
      assert hook(ctx, %{"FERMIX_STARTED_CLI" => "1"}) == ""
      # The one that asked is the only one that did.
      second = "the second of #{@run}"
      assert hook(ctx, %{}, second) == "an answer"
      assert_receive {:asked, {_, _, _, ^second}}
      refute_received {:asked, _}
    end

    test "says nothing while the door is shut, or was never open", ctx do
      assert hook(ctx) == ""
      door(ctx)
      assert hook(ctx) == "{}"
      :ok = stop_supervised(TerminalDoor)
      assert hook(ctx) == ""
    end

    test "says nothing at the file of a door that was killed", ctx do
      door = door(ctx, restart: :temporary)
      listener = WatchedProcess.monitor!(:sys.get_state(door).listener)
      Process.exit(door, :kill)
      assert_receive {:DOWN, ^listener, :process, _, _}
      assert File.exists?(TerminalDoor.socket_path(ctx.fermix))
      assert hook(ctx) == ""
    end

    test "says nothing when the door does not take what it is sent for a request", ctx do
      door(ctx)
      for not_one <- ["", "pears", "[#{@asks}]"], do: assert(hook(ctx, %{}, not_one) == "")
      assert hook(ctx) == "{}"
    end

    test "says nothing when the door has no answer", ctx do
      door(ctx, says: :drop)
      assert hook(ctx) == ""
      assert_received {:asked, _conn, %{}}
    end

    test "says nothing of any answer but the door's own", ctx do
      elsewhere = [{"location", "http://localhost/permission-request"}]
      allows = ~s({"decision":{"behavior":"allow"}})

      for {status, headers} <- [{201, []}, {302, elsewhere}, {400, []}, {403, []}, {500, []}] do
        stand_in(ctx, {status, headers, allows})
        assert hook(ctx) == "", "#{status}"
        assert_receive {:asked, _}
        refute_received {:asked, _}
        close_stand_in(ctx)
      end
    end

    test "says nothing of an answer that is cut short", ctx do
      at = [:binary, active: false, ip: {:local, TerminalDoor.socket_path(ctx.fermix)}]
      {:ok, listen} = :gen_tcp.listen(0, at)

      start_supervised!({Task,
       fn ->
         {:ok, socket} = :gen_tcp.accept(listen)
         {:ok, _request} = :gen_tcp.recv(socket, 0)
         cut = "HTTP/1.1 200 OK\r\ncontent-length: 99\r\n\r\n{}"
         :ok = :gen_tcp.send(socket, cut)
         :ok = :gen_tcp.shutdown(socket, :write)
         # Held until the script has done with it.
         _ = :gen_tcp.recv(socket, 0)
       end})

      assert hook(ctx) == ""
    end

    test "says nothing once the curl it was written for is gone", ctx do
      door(ctx)
      assert hook(ctx) == "{}"
      File.rename!(ctx.curl, ctx.curl <> "-gone")
      assert hook(ctx) == ""
    end

    test "neither the owner's curl settings nor a proxy has a say in it", ctx do
      door(ctx)
      File.write!(Path.join(ctx.user, ".curlrc"), "include\n")

      for proxy <- ["http://127.0.0.1:1", "socks5h://127.0.0.1:1"],
          do: assert(hook(ctx, %{"http_proxy" => proxy, "ALL_PROXY" => proxy}) == "{}")
    end
  end

  describe "Claude Code's own commands" do
    @version ClaudePluginCli.version()

    defp calls(ctx), do: ClaudePluginCli.calls(ctx.user)

    defp answers(ctx, verb, exit, answer),
      do: ClaudePluginCli.answers(ctx.user, verb, exit, answer)

    test "an install writes the files, then has Claude Code take the plugin from them", ctx do
      assert {:ok, :installed} = ClaudeTerminalPlugin.install(ctx.opts)
      dir = ClaudeTerminalPlugin.dir(ctx.opts)

      assert calls(ctx) == [
               "plugin marketplace add #{dir} --json",
               "plugin install fermix-approvals@fermix-approvals --scope user --json",
               "plugin update fermix-approvals@fermix-approvals --scope user --json"
             ]

      assert length(every(dir)) == 4
      # Claude Code's own files are its own to write.
      refute File.exists?(ctx.opts[:claude_config_dir])
    end

    test "each command is started as the engine starts every other claude", ctx do
      assert {:ok, :installed} = ClaudeTerminalPlugin.install(ctx.opts)
      assert {:ok, :removed} = ClaudeTerminalPlugin.remove(ctx.opts)
      answers(ctx, "list", 0, [])
      assert {:ok, %{standing: :absent}} = ClaudeTerminalPlugin.status(ctx.opts)

      launches = LaunchRecord.launches(ctx.launches)
      assert length(launches) == 5

      for %{env: env} <- launches do
        assert env["FERMIX_STARTED_CLI"] == "1"
        assert env["CLAUDE_CONFIG_DIR"] == ctx.opts[:claude_config_dir]
        assert {env["HOME"], env["USER"]} == {ctx.user, "owner"}
      end
    end

    test "an install that Claude Code refuses stops there, with Claude Code's own words", ctx do
      refused = %{outcome: "failed", failureCode: "manifest_invalid", message: "No\n plugins."}
      answers(ctx, "marketplace-add", 1, refused)

      assert {:error, {:command_failed, failure}} = ClaudeTerminalPlugin.install(ctx.opts)

      assert failure == %{
               command: "claude plugin marketplace add",
               code: "manifest_invalid",
               words: "No plugins."
             }

      assert [_add] = calls(ctx)

      # One that knows no `--json` says why on its standard error alone.
      answers(ctx, "marketplace-add", 0, "")
      answers(ctx, "install", 1, "")
      assert {:error, {:command_failed, failure}} = ClaudeTerminalPlugin.install(ctx.opts)
      assert failure == %{command: "claude plugin install", code: nil, words: nil}

      # An old version that stays is no install either.
      answers(ctx, "install", 0, "")
      answers(ctx, "update", 1, %{failureCode: "source_missing"})
      assert {:error, {:command_failed, failure}} = ClaudeTerminalPlugin.install(ctx.opts)
      assert failure == %{command: "claude plugin update", code: "source_missing", words: nil}
    end

    test "a removal has Claude Code forget the marketplace and leaves the files", ctx do
      {:ok, root} = ClaudeTerminalPlugin.write(ctx.opts)
      assert {:ok, :removed} = ClaudeTerminalPlugin.remove(ctx.opts)
      assert calls(ctx) == ["plugin marketplace remove fermix-approvals --json"]
      assert length(every(root)) == 4

      unknown = %{outcome: "failed", failureCode: "not_configured", message: "Not found"}
      answers(ctx, "marketplace-remove", 1, unknown)
      assert {:ok, :absent} = ClaudeTerminalPlugin.remove(ctx.opts)

      answers(ctx, "marketplace-remove", 1, %{unknown | failureCode: "settings_unwritable"})
      assert {:error, {:command_failed, failure}} = ClaudeTerminalPlugin.remove(ctx.opts)
      assert %{code: "settings_unwritable", words: "Not found"} = failure
    end

    test "the status is that of this plugin for every session of the account", ctx do
      {:ok, root} = ClaudeTerminalPlugin.write(ctx.opts)
      own = Path.join(root, "plugin")
      ours = ClaudePluginCli.row(%{readFromFolder: own})

      for {rows, standing} <- [
            {[ClaudePluginCli.row(%{id: "pears@orchard"}), ours], :enabled},
            {[%{ours | enabled: false}], :disabled}
          ] do
        answers(ctx, "list", 0, rows)
        assert {:ok, status} = ClaudeTerminalPlugin.status(ctx.opts)
        assert status == %{standing: standing, version: @version, folder: own, words: nil}
      end

      assert hd(calls(ctx)) == "plugin list --json"

      for row <- [%{ours | scope: "project"}, %{ours | id: "fermix-approvals@orchard"}] do
        answers(ctx, "list", 0, [row])
        assert {:ok, status} = ClaudeTerminalPlugin.status(ctx.opts)
        assert status == %{standing: :absent, version: nil, folder: nil, words: nil}
      end

      for unreadable <- ["Installed plugins:", ~s({"plugins":[]})] do
        answers(ctx, "list", 0, unreadable)
        assert {:error, {:unreadable_answer, _}} = ClaudeTerminalPlugin.status(ctx.opts)
      end
    end

    test "a plugin of this name that another home wrote is told apart", ctx do
      {:ok, root} = ClaudeTerminalPlugin.write(ctx.opts)
      other = Path.join(ctx.user, "device/claude_terminal_plugin/plugin")

      for enabled <- [true, false] do
        answers(ctx, "list", 0, [ClaudePluginCli.row(%{readFromFolder: other, enabled: enabled})])
        assert {:ok, status} = ClaudeTerminalPlugin.status(ctx.opts)
        assert status == %{standing: :elsewhere, version: @version, folder: other, words: nil}
      end

      # Whose it is comes before whether it loads.
      broken =
        ClaudePluginCli.row(%{readFromFolder: other, errors: ["Plugin directory not found."]})

      answers(ctx, "list", 0, [broken])
      assert {:ok, status} = ClaudeTerminalPlugin.status(ctx.opts)
      assert %{standing: :elsewhere, words: "Plugin directory not found."} = status

      # The same folder through a link is this home's.
      link = Path.join(ctx.user, "link")
      File.ln_s!(root, link)
      answers(ctx, "list", 0, [ClaudePluginCli.row(%{readFromFolder: Path.join(link, "plugin")})])
      assert {:ok, %{standing: :enabled}} = ClaudeTerminalPlugin.status(ctx.opts)
    end

    # Each row as Claude Code gives it once what it names is gone, still `enabled`.
    test "a plugin Claude Code cannot load is not on, and its words say why", ctx do
      {:ok, root} = ClaudeTerminalPlugin.write(ctx.opts)
      own = Path.join(root, "plugin")
      market = "Marketplace fermix-approvals failed to load: cache-miss"
      plugin = "Plugin directory not found at path: #{own}."
      hook = "Hook load failed:\n JSON Parse error: Expected '}'"

      for {row, folder, words} <- [
            {%{errors: [market]}, nil, market},
            {%{readFromFolder: own, errors: [plugin]}, own, plugin},
            {%{readFromFolder: own, errors: [hook, market]}, own,
             "Hook load failed: JSON Parse error: Expected '}'; " <> market},
            {%{readFromFolder: own, errors: [%{type: "pears"}]}, own, nil}
          ] do
        answers(ctx, "list", 0, [ClaudePluginCli.row(row)])
        assert {:ok, status} = ClaudeTerminalPlugin.status(ctx.opts)
        assert status == %{standing: :unloadable, version: @version, folder: folder, words: words}
      end

      # One that is off is not loaded, so nothing is said of a folder that is gone.
      answers(ctx, "list", 0, [ClaudePluginCli.row(%{enabled: false})])
      assert {:ok, status} = ClaudeTerminalPlugin.status(ctx.opts)
      assert status == %{standing: :disabled, version: @version, folder: nil, words: nil}
    end

    test "a computer without claude or curl is told apart, and nothing is begun", ctx do
      none = Keyword.put(ctx.opts, :find_executable, fn "claude" -> nil end)
      assert {:error, :cli_unavailable} = ClaudeTerminalPlugin.install(none)
      assert {:error, :cli_unavailable} = ClaudeTerminalPlugin.remove(none)
      assert {:error, :cli_unavailable} = ClaudeTerminalPlugin.status(none)
      gone = Path.join(ctx.user, "gone")
      opts = Keyword.put(ctx.opts, :curl, gone)
      assert {:error, {:curl_unavailable, ^gone}} = ClaudeTerminalPlugin.install(opts)
      assert calls(ctx) == []
      refute File.exists?(Path.join(ctx.fermix, "device"))
    end

    test "a command that never ends is ended, and says that it was", ctx do
      ClaudePluginCli.hang(ctx.user)
      opts = Keyword.put(ctx.opts, :timeout_ms, 200)
      assert {:error, {:timed_out, "claude plugin list"}} = ClaudeTerminalPlugin.status(opts)
    end
  end
end
