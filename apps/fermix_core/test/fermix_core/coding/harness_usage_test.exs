defmodule FermixCore.Coding.HarnessUsageTest do
  @moduledoc """
  What each harness says is left of the plan, read into the one form (`FermixCore.Coding.Usage`).
  The fixtures have the form that the real programs answered on 31 December 2026, and every
  value in them is invented. The Claude Code and Codex of that day had no limit used up, so
  those answers are the same form with other values in the fields they have for it.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.AntigravityAccount
  alias FermixCore.Coding.Executor.AntigravityUsage
  alias FermixCore.Coding.Executor.ClaudeUsage
  alias FermixCore.Coding.Executor.CodexUsage
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Usage
  alias FermixTestSupport.SafeRm

  @week 10_080
  @thursday 1_804_150_800
  @saturday 1_804_325_728

  @claude "claude_2_1_358_get_usage.json"
  @codex "codex_0_180_0_rate_limits.json"
  @antigravity "antigravity_1_6_7_usage.json"
  @readers [
    {@claude, &ClaudeUsage.limits/1},
    {@codex, &CodexUsage.limits/1},
    {@antigravity, &AntigravityUsage.limits/1}
  ]

  defp recorded(name) do
    "../../fixtures/harness/#{name}"
    |> Path.expand(__DIR__)
    |> File.read!()
    |> Jason.decode!()
  end

  defp marks({:ok, limits}), do: Enum.map(limits, &{&1.used, &1.mark})

  describe "Claude Code's answer" do
    defp claude(rows), do: put_in(recorded(@claude), ["rate_limits", "limits"], rows)

    defp row(more) do
      [_session, week, _scoped] = recorded(@claude)["rate_limits"]["limits"]
      Map.merge(week, more)
    end

    defp scoped(scope) do
      [_session, _week, scoped] = recorded(@claude)["rate_limits"]["limits"]
      %{scoped | "scope" => scope}
    end

    defp paid(answer, more),
      do: update_in(answer, ["rate_limits", "extra_usage"], &Map.merge(&1, more))

    test "is each limit of it, with the model of one that is for a model alone" do
      assert ClaudeUsage.limits(recorded(@claude)) ==
               {:ok,
                [
                  %{minutes: 300, model: nil, used: 12, opens_at: 1_803_913_200, mark: :ok},
                  %{minutes: @week, model: nil, used: 41, opens_at: @thursday, mark: :ok},
                  %{
                    minutes: @week,
                    model: %{label: "Meadow", names: []},
                    used: 78,
                    opens_at: @thursday,
                    mark: :close
                  }
                ]}
    end

    # Its own word for a meter's colour, which moves at another share than Fermix's.
    test "is close where it marks the limit, and from three quarters where it does not" do
      read = fn severity, share ->
        [row(%{"severity" => severity, "percent" => share, "percent_precise" => share})]
        |> claude()
        |> ClaudeUsage.limits()
        |> marks()
      end

      assert read.("warning", 60) == [{60, :close}]
      assert read.("critical", 91) == [{91, :close}]
      assert read.("normal", 80) == [{80, :ok}]

      for none <- [nil, "a word of its own"] do
        assert read.(none, 74) == [{74, :ok}]
        assert read.(none, 75) == [{75, :close}]
      end
    end

    test "is used up at a full limit, unless extra usage carries on past it" do
      full =
        claude([row(%{"percent" => 100, "percent_precise" => 100, "severity" => "critical"})])

      used_up = [{100, :used_up}]
      assert full |> ClaudeUsage.limits() |> marks() == used_up

      on = paid(full, %{"is_enabled" => true})
      assert on |> ClaudeUsage.limits() |> marks() == [{100, :close}]
      spent = paid(on, %{"spend_limit_reached" => true})
      assert spent |> ClaudeUsage.limits() |> marks() == used_up

      none = put_in(full, ["rate_limits", "extra_usage"], nil)
      assert none |> ClaudeUsage.limits() |> marks() == used_up
    end

    # It rounds a share up, so the last of a limit reads 100 while it is still let through.
    test "is not used up before the last of it is" do
      nearly = %{"percent" => 100, "percent_precise" => 99.2, "severity" => "critical"}
      assert claude([row(nearly)]) |> ClaudeUsage.limits() |> marks() == [{100, :close}]
      unsaid = Map.delete(row(%{"percent" => 100}), "percent_precise")
      assert claude([unsaid]) |> ClaudeUsage.limits() |> marks() == [{100, :used_up}]
    end

    # A name that looks alike proves nothing: an ID does.
    test "says which model a limit counts for only by an ID of it" do
      said = %{"model" => %{"id" => "meadow-5-2", "display_name" => "Meadow"}, "surface" => nil}
      assert {:ok, [limit]} = [scoped(said)] |> claude() |> ClaudeUsage.limits()
      assert limit.model == %{label: "Meadow", names: ["meadow-5-2"]}
    end

    # It is a limit for another thing than a model, and the form has no place for it.
    test "leaves out a limit that is for no model" do
      surface = scoped(%{"model" => nil, "surface" => %{"display_name" => "Potting Bench"}})
      assert [row(%{}), surface] |> claude() |> ClaudeUsage.limits() |> marks() == [{41, :ok}]
    end

    test "is not read where a limit has a form that is not known" do
      wrong = [
        row(%{"kind" => "moonly_all"}),
        row(%{"group" => "moonly"}),
        row(%{"percent" => "41"}),
        row(%{"percent" => nil}),
        row(%{"resets_at" => "on Thursday"}),
        row(%{"scope" => %{"model" => nil, "surface" => nil}}),
        scoped(nil),
        scoped(%{"model" => %{"id" => nil, "display_name" => nil}, "surface" => nil}),
        scoped(%{"model" => %{"id" => 7, "display_name" => "Meadow"}, "surface" => nil}),
        Map.delete(row(%{}), "group"),
        "a limit"
      ]

      for one <- wrong,
          do:
            assert(
              ClaudeUsage.limits(claude([row(%{}), one])) == {:error, :unknown_form},
              inspect(one)
            )
    end

    test "is not read where it gives none" do
      whole = recorded(@claude)

      for none <- [
            %{whole | "rate_limits" => nil},
            put_in(whole, ["rate_limits", "limits"], nil),
            Map.delete(whole, "rate_limits"),
            %{},
            nil
          ],
          do: assert(ClaudeUsage.limits(none) == {:error, :unknown_form})

      assert ClaudeUsage.limits(claude([])) == {:ok, []}
    end
  end

  describe "Codex's answer" do
    defp codex(more, meter) do
      recorded(@codex)
      |> Map.merge(more)
      |> update_in(["rateLimitsByLimitId", "codex"], &Map.merge(&1, meter))
    end

    defp window(more),
      do: Map.merge(%{"usedPercent" => 18, "windowDurationMins" => 10_080}, more)

    @full %{"primary" => %{"usedPercent" => 100, "windowDurationMins" => 10_080}}
    @credits %{"credits" => %{"hasCredits" => true, "unlimited" => false, "balance" => "7.50"}}

    test "is each window of its plan, by the length it gives" do
      assert CodexUsage.limits(recorded(@codex)) ==
               {:ok, [%{minutes: @week, model: nil, used: 18, opens_at: @thursday, mark: :ok}]}

      two = %{
        "primary" => window(%{"windowDurationMins" => 300, "usedPercent" => 76}),
        "secondary" => window(%{"resetsAt" => @thursday})
      }

      assert CodexUsage.limits(codex(%{}, two)) ==
               {:ok,
                [
                  %{minutes: 300, model: nil, used: 76, opens_at: nil, mark: :close},
                  %{minutes: @week, model: nil, used: 18, opens_at: @thursday, mark: :ok}
                ]}
    end

    # Its own word goes before every number.
    test "is used up where Codex says that it will not go on" do
      read = fn more, meter ->
        codex(more, Map.merge(@full, meter)) |> CodexUsage.limits() |> marks()
      end

      stopped = %{"ordinaryUsageAllowed" => false}
      reached = %{"rateLimitReachedType" => "rate_limit_reached"}

      assert read.(stopped, reached) == [{100, :used_up}]
      assert read.(stopped, %{}) == [{100, :used_up}]
      assert read.(%{}, reached) == [{100, :used_up}]
      # It lets the owner go on, whatever the share says.
      assert read.(%{}, %{}) == [{100, :close}]
    end

    test "is close at a full limit that credits carry on past" do
      read = fn allowed, meter ->
        codex(%{"ordinaryUsageAllowed" => allowed}, Map.merge(@full, meter))
        |> CodexUsage.limits()
        |> marks()
      end

      for allowed <- [true, false, nil],
          do: assert(read.(allowed, @credits) == [{100, :close}])

      unlimited = %{"credits" => %{"hasCredits" => false, "unlimited" => true, "balance" => nil}}
      assert read.(false, unlimited) == [{100, :close}]
      # A limit on what may be spent ends that too.
      capped = Map.put(@credits, "spendControlReached", true)
      assert read.(false, capped) == [{100, :used_up}]
      assert read.(nil, %{"credits" => nil}) == [{100, :used_up}]
    end

    # Only the window that is full is used up: the other one's time would be the wrong one.
    test "names the window that is full and not the one beside it" do
      two = %{
        "primary" => window(%{"windowDurationMins" => 300, "usedPercent" => 100}),
        "secondary" => window(%{}),
        "rateLimitReachedType" => "rate_limit_reached"
      }

      assert codex(%{"ordinaryUsageAllowed" => false}, two) |> CodexUsage.limits() |> marks() ==
               [{100, :used_up}, {18, :ok}]
    end

    # That the plan's ordinary use is let through says nothing of a meter beside it.
    test "has the meter of one model beside the plan's, by the name Codex shows" do
      meter = fn more ->
        base = %{"limitId" => "codex_reed", "normalModelSlug" => "reed-3", "secondary" => nil}
        Map.merge(Map.merge(base, @full), more)
      end

      read = fn more ->
        recorded(@codex)
        |> put_in(["rateLimitsByLimitId", "codex_reed"], meter.(more))
        |> CodexUsage.limits()
      end

      assert {:ok, [%{model: nil, used: 18}, reed]} = read.(%{"limitName" => "Reed 3"})
      # The slug says whose name and efforts describe the meter, not which model it counts.
      assert reed == %{
               minutes: @week,
               model: %{label: "Reed 3", names: []},
               used: 100,
               opens_at: nil,
               mark: :used_up
             }

      # One that it gives no name is for something it does not say, and has no line.
      assert {:ok, [%{model: nil, used: 18}]} = read.(%{"limitName" => nil})
    end

    test "is not read where it has a form that is not known" do
      whole = recorded(@codex)

      for wrong <- [
            %{},
            nil,
            %{whole | "rateLimitsByLimitId" => nil},
            %{whole | "rateLimitsByLimitId" => []},
            put_in(whole, ["rateLimitsByLimitId", "codex"], nil),
            put_in(whole, ["rateLimitsByLimitId", "codex"], %{"windows" => []}),
            codex(%{}, %{"primary" => window(%{"windowDurationMins" => nil})}),
            codex(%{}, %{"primary" => window(%{"windowDurationMins" => 0})}),
            codex(%{}, %{"primary" => window(%{"usedPercent" => nil})}),
            codex(%{}, %{"primary" => window(%{"resetsAt" => "Thursday"})}),
            codex(%{}, %{"secondary" => "none"})
          ],
          do: assert(CodexUsage.limits(wrong) == {:error, :unknown_form}, inspect(wrong))
    end

    test "has no limit where the plan has no window" do
      assert CodexUsage.limits(codex(%{}, %{"primary" => nil})) == {:ok, []}
    end
  end

  describe "Antigravity's answer" do
    defp bucket(more) do
      path = ["command", "data", "groups", Access.at(1), "buckets", Access.at(0)]
      update_in(recorded(@antigravity), path, &Map.merge(&1, more))
    end

    # It gives what is left, for a family of models and not for one.
    test "is the share used of each family, and used up where nothing is left" do
      assert AntigravityUsage.limits(recorded(@antigravity)) ==
               {:ok,
                [
                  %{
                    minutes: @week,
                    model: %{label: "Marble Models", names: []},
                    used: 100,
                    opens_at: @saturday,
                    mark: :used_up
                  },
                  %{
                    minutes: @week,
                    model: %{label: "Pebble Models", names: []},
                    used: 10,
                    opens_at: @saturday,
                    mark: :ok
                  }
                ]}
    end

    test "is close from three quarters used, and never used up while some is left" do
      shares = [{0.26, 74, :ok}, {0.25, 75, :close}, {0.07, 93, :close}, {0.004, 99, :close}]

      for {left, used, mark} <- shares do
        assert {:ok, [_, limit]} =
                 AntigravityUsage.limits(bucket(%{"remaining_fraction" => left}))

        assert {limit.used, limit.mark} == {used, mark}
      end
    end

    test "is not read where it has a form that is not known" do
      whole = recorded(@antigravity)
      groups = &put_in(whole, ["command", "data", "groups"], &1)

      for wrong <- [
            %{},
            nil,
            %{whole | "status" => "ERROR"},
            put_in(whole, ["command", "name"], "help"),
            groups.(nil),
            groups.(["Marble Models"]),
            groups.([%{"name" => "Marble Models"}]),
            bucket(%{"window" => "moonly"}),
            bucket(%{"remaining_fraction" => nil}),
            bucket(%{"remaining_fraction" => 1.2}),
            bucket(%{"remaining_fraction" => -0.1}),
            bucket(%{"reset_time" => "Saturday"})
          ],
          do: assert(AntigravityUsage.limits(wrong) == {:error, :unknown_form}, inspect(wrong))
    end
  end

  # An account, a plan's name, money, an ID of a limit and where the plan was used stand in
  # every fixture, beside what is read.
  describe "what is kept of an answer" do
    @private ["example.test", "account-invented", "invented-tier", "4321", "54321", "1234"] ++
               ["3.57", "9876", "XTS", "opaque-scope", "Potting", "Seed Shelf"]

    test "is the form, and nothing else the harness said" do
      for {fixture, read} <- @readers do
        whole = Jason.encode!(recorded(fixture))
        assert Enum.count(@private, &(whole =~ &1)) >= 4, fixture
        assert {:ok, [_ | _] = limits} = read.(recorded(fixture))
        told = limits |> Usage.read(@thursday) |> Usage.told(& &1)

        for kept <- [inspect(limits), Jason.encode!(told)],
            word <- @private,
            do: refute(kept =~ word, "#{fixture}: #{word}")

        assert Map.keys(told) -- [:state, :read_at, :limits] == []

        for line <- told.limits,
            do:
              assert(
                Map.keys(line) -- [:length, :model, :model_ids, :used, :opens_at, :mark] == []
              )
      end
    end
  end

  describe "the question" do
    setup do
      home = SafeRm.make_tmp_dir!("harness-usage")
      on_exit(fn -> SafeRm.rm_rf!(home) end)

      opts = [
        worker: start_supervised!({WorkerManager, name: nil}),
        home: home,
        user: "fixture",
        path: "/bin:/usr/bin",
        find_executable: fn name ->
          file = Path.join(home, name)
          if File.exists?(file), do: file
        end,
        codex_home: Path.join(home, "codex-state"),
        claude_config_dir: Path.join(home, "claude-state")
      ]

      %{home: home, opts: opts}
    end

    # A program that answers as the real one does, and writes down what it was started with
    # and what it heard.
    defp program(ctx, name, script) do
      file = Path.join(ctx.home, name)
      heard = ~S(#!/bin/sh) <> "\nset -eu\necho \"$*\" > \"$HOME/started\"\n"
      File.write!(file, heard <> script)
      File.chmod!(file, 0o700)
    end

    defp answers(ctx, fixture),
      do: File.write!(Path.join(ctx.home, "answer"), Jason.encode!(recorded(fixture)))

    defp said(ctx, file), do: File.read!(Path.join(ctx.home, file))

    # The environment a program wrote down, by name.
    defp environment(ctx) do
      for line <- ctx |> said("environment") |> String.split("\n", trim: true),
          [name, value] <- [String.split(line, "=", parts: 2)],
          into: %{},
          do: {name, value}
    end

    test "is Claude Code's own request, with no message and none of the owner's hooks", ctx do
      answers(ctx, @claude)

      program(ctx, "claude", ~S"""
      while IFS= read -r line; do
        printf '%s\n' "$line" >> "$HOME/heard"
        id=$(printf '%s' "$line" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
        case "$line" in
          *'"subtype":"initialize"'*) body='{"models":[]}' ;;
          *'"subtype":"get_usage"'*) body=$(cat "$HOME/answer") ;;
        esac
        printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":%s}}\n' "$id" "$body"
      done
      """)

      assert Host.usage("claude", ctx.opts) == ClaudeUsage.limits(recorded(@claude))
      asked = ctx |> said("heard") |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
      assert Enum.map(asked, & &1["type"]) == ["control_request", "control_request"]
      assert Enum.map(asked, & &1["request"]["subtype"]) == ["initialize", "get_usage"]
      started = said(ctx, "started")
      assert started =~ "--no-session-persistence" and started =~ "--strict-mcp-config"
      assert started =~ ~s("disableAllHooks":true)
    end

    test "is Codex's own request", ctx do
      answers(ctx, @codex)

      program(ctx, "codex", ~S"""
      while IFS= read -r line; do
        printf '%s\n' "$line" >> "$HOME/heard"
        id=$(printf '%s\n' "$line" | sed -n 's/^.*"id":\([0-9][0-9]*\).*$/\1/p')
        case "$line" in
          *'"method":"initialized"'*) continue ;;
          *'"method":"initialize"'*) body='{}' ;;
          *'"method":"account/rateLimits/read"'*) body=$(tr -d '\n' < "$HOME/answer") ;;
        esac
        printf '{"id":%s,"result":%s}\n' "$id" "$body"
      done
      """)

      assert Host.usage("codex", ctx.opts) == CodexUsage.limits(recorded(@codex))
      assert said(ctx, "started") =~ "app-server"
      asked = ctx |> said("heard") |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

      assert Enum.map(asked, & &1["method"]) ==
               ["initialize", "initialized", "account/rateLimits/read"]
    end

    test "is Antigravity's own command", ctx do
      answers(ctx, @antigravity)
      program(ctx, "agy", ~S(cat "$HOME/answer"))

      assert Host.usage("antigravity", ctx.opts) ==
               AntigravityUsage.limits(recorded(@antigravity))

      assert said(ctx, "started") == "usage --json\n"
    end

    # Asked each minute, it would otherwise put a new Antigravity in place of the owner's.
    test "tells Antigravity not to update itself", ctx do
      answers(ctx, @antigravity)
      program(ctx, "agy", ~S(env > "$HOME/environment"; cat "$HOME/answer"))
      assert {:ok, [_ | _]} = Host.usage("antigravity", ctx.opts)

      env = environment(ctx)
      assert env["AGY_CLI_DISABLE_AUTO_UPDATE"] == "true"
      assert {env["HOME"], env["PATH"], env["USER"]} == {ctx.home, "/bin:/usr/bin", "fixture"}
    end

    test "is alone in that: the check of its sign-in says nothing of updates", ctx do
      program(ctx, "agy", ~S"""
      env > "$HOME/environment"
      echo 'Signed in as gardener@example.test (Google OAuth).'
      """)

      assert {:ok, %{email: "gardener@example.test"}} =
               AntigravityAccount.ask(Path.join(ctx.home, "agy"), ctx.opts)

      assert said(ctx, "started") == "login --status\n"
      env = environment(ctx)
      assert env["HOME"] == ctx.home
      refute Map.has_key?(env, "AGY_CLI_DISABLE_AUTO_UPDATE")
    end

    test "has no answer where the program refuses it, and says at which step", ctx do
      program(ctx, "agy", "echo 'not signed in as gardener@example.test' >&2; exit 1")
      assert Host.usage("antigravity", ctx.opts) == {:error, {"usage", :unreadable_answer}}

      program(ctx, "agy", "echo 'Here is your usage.'")
      assert Host.usage("antigravity", ctx.opts) == {:error, {"usage", :unreadable_answer}}

      program(ctx, "codex", ~S"""
      while IFS= read -r line; do
        id=$(printf '%s\n' "$line" | sed -n 's/^.*"id":\([0-9][0-9]*\).*$/\1/p')
        case "$line" in
          *'"method":"initialized"'*) continue ;;
          *'"method":"initialize"'*) printf '{"id":%s,"result":{}}\n' "$id" ;;
          *) printf '{"id":%s,"error":{"code":-32600,"message":"no plan of gardener"}}\n' "$id" ;;
        esac
      done
      """)

      assert Host.usage("codex", ctx.opts) ==
               {:error, {"account/rateLimits/read", :rpc_rejected}}

      program(ctx, "claude", "exit 1")
      assert Host.usage("claude", ctx.opts) == {:error, {"initialize", :cli_exited}}
    end

    test "is not asked with no program, or where the owner runs nothing", ctx do
      for vendor <- ~w(claude codex antigravity) do
        assert Host.usage(vendor, ctx.opts) == {:error, {"program", :cli_unavailable}}

        managed = Keyword.put(ctx.opts, :deployment, :managed)
        assert Host.usage(vendor, managed) == {:error, {"program", :not_permitted}}
      end
    end
  end
end
