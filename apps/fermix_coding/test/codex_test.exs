defmodule FermixCoding.CodexTest do
  use ExUnit.Case, async: true
  alias FermixCoding.Codex

  @policy %{"sandbox" => "workspace-write", "reviewer" => "user", "approval" => "on-request"}
  @specimen %{
    "cwd" => "/checkout",
    "permissions" => @policy,
    "effort" => "medium",
    "model" => "chosen",
    "extra_folders" => []
  }
  @opened %{
    "thread" => %{"id" => "thread-A", "status" => %{"type" => "idle"}},
    "model" => "chosen",
    "cwd" => "/checkout",
    "approvalPolicy" => "on-request",
    "approvalsReviewer" => "user",
    "modelProvider" => "openai",
    "sandbox" => %{"type" => "workspaceWrite", "networkAccess" => false, "writableRoots" => []}
  }

  defp init(id \\ nil, spec \\ @specimen) do
    s = Codex.new(spec)

    assert {:ok, s, [{:write, %{"id" => 1, "method" => "initialize"} = init}]} =
             Codex.control(s, %{"type" => "open", "native_id" => id})

    assert get_in(init, ["params", "capabilities", "experimentalApi"])

    assert {:ok, s, [{:write, %{"method" => "initialized"}}, {:write, open}]} =
             Codex.native(s, %{"id" => 1, "result" => %{"userAgent" => "fermix/0.177.4"}})

    {s, open}
  end

  defp ready(spec \\ @specimen) do
    {s, request} = init(nil, spec)
    assert request["method"] == "thread/start"
    assert request["params"]["sandbox"] == "workspace-write"

    assert {:ok, s, [{:event, %{"type" => "bound", "native_id" => "thread-A"}}]} =
             Codex.native(s, %{"id" => 2, "result" => @opened})

    assert {:ok, s, [{:write, %{"id" => 3, "method" => "turn/start", "params" => args}}]} =
             Codex.control(s, %{"type" => "send", "text" => "brief"})

    assert args["text"] == nil
    assert args["threadId"] == "thread-A"
    assert [%{"type" => "text", "text" => "brief"}] = args["input"]
    assert args["effort"] == "medium"

    assert {:ok, s, [{:event, %{"type" => "started", "native_turn" => "turn-1"}}]} =
             Codex.native(s, %{"id" => 3, "result" => %{"turn" => %{"id" => "turn-1"}}})

    s
  end

  defp message(method, params) do
    %{
      "method" => method,
      "params" => Map.merge(%{"threadId" => "thread-A", "turnId" => "turn-1"}, params)
    }
  end

  test "a turn names the model Codex opened the thread with, and the one it reroutes to" do
    s = Codex.new(Map.delete(@specimen, "model"))
    assert {:ok, s, [_init]} = Codex.control(s, %{"type" => "open", "native_id" => nil})

    assert {:ok, s, [_, _open]} =
             Codex.native(s, %{"id" => 1, "result" => %{"userAgent" => "fermix/0.180.0"}})

    assert {:ok, s, [{:event, %{"type" => "bound"}}]} =
             Codex.native(s, %{"id" => 2, "result" => @opened})

    assert {:ok, s, [_turn]} = Codex.control(s, %{"type" => "send", "text" => "brief"})

    assert {:ok, s, [{:event, %{"type" => "started", "model" => "chosen"}}]} =
             Codex.native(s, %{"id" => 3, "result" => %{"turn" => %{"id" => "turn-1"}}})

    rerouted =
      message("model/rerouted", %{
        "fromModel" => "chosen",
        "toModel" => "safer",
        "reason" => "highRiskCyberActivity"
      })

    assert {:ok, s,
            [{:event, %{"type" => "started", "native_turn" => "turn-1", "model" => "safer"}}]} =
             Codex.native(s, rerouted)

    other = put_in(rerouted, ["params", "turnId"], "turn-0")
    assert {:ok, ^s, []} = Codex.native(s, other)
  end

  # Codex keeps the speed a thread was last given, so it is said where the thread is opened,
  # however it is, and with each turn. Left out, the owner's own settings say.
  test "a thread and each of its turns say how fast the model runs, and nothing where it cannot" do
    for {fast, tier} <- [{true, "priority"}, {false, "default"}] do
      spec = Map.put(@specimen, "fast", fast)

      assert {_s, %{"method" => "thread/start", "params" => %{"serviceTier" => ^tier}}} =
               init(nil, spec)

      assert {_s, %{"method" => "thread/resume", "params" => %{"serviceTier" => ^tier}}} =
               init("thread-A", spec)

      assert {:ok, s, [_init]} =
               Codex.control(Codex.new(spec), %{
                 "type" => "open",
                 "native_id" => nil,
                 "fork_of" => "thread-S"
               })

      assert {:ok, _,
              [_, {:write, %{"method" => "thread/fork", "params" => %{"serviceTier" => ^tier}}}]} =
               Codex.native(s, %{"id" => 1, "result" => %{"userAgent" => "fermix/0.180.0"}})

      assert {:ok, idle, _} = completed(ready(spec))

      assert {:ok, _,
              [{:write, %{"method" => "turn/start", "params" => %{"serviceTier" => ^tier}}}]} =
               Codex.control(idle, %{"type" => "send", "text" => "again"})
    end

    for spec <- [@specimen, Map.put(@specimen, "fast", nil)] do
      {_s, %{"params" => params}} = init(nil, spec)
      assert {:ok, idle, _} = completed(ready(spec))

      assert {:ok, _, [{:write, %{"params" => turn}}]} =
               Codex.control(idle, %{"type" => "send", "text" => "again"})

      for said <- [params, turn], do: refute(is_map_key(said, "serviceTier"))
    end
  end

  # Codex puts the list that opens a thread in place of the one it kept with it, and a thread's
  # own folder is one of the list: left out of it, the folder is lost.
  test "a thread opens with the folders it may write in, its own first" do
    for {folders, roots} <- [
          {["/shelves", "/labels"], ["/checkout", "/shelves", "/labels"]},
          {[], ["/checkout"]}
        ] do
      spec = Map.put(@specimen, "extra_folders", folders)

      for id <- [nil, "thread-A"] do
        {s, %{"params" => opened}} = init(id, spec)
        assert opened["runtimeWorkspaceRoots"] == roots

        # Codex answers the list in effect.
        answer = Map.put(@opened, "runtimeWorkspaceRoots", roots)
        bound = %{"id" => 2, "result" => answer}
        assert {:ok, _, [{:event, %{"type" => "bound"}}]} = Codex.native(s, bound)

        for other <- [["/checkout", "/orchard/barn" | folders], ["/orchard/barn"], []] do
          differs = %{"id" => 2, "result" => %{answer | "runtimeWorkspaceRoots" => other}}
          assert {:error, :folders_unconfirmed} = Codex.native(s, differs)
        end
      end
    end
  end

  # One from before threads had such a list answers none and keeps to the thread's own folder.
  test "a Codex that knows of no such list opens a thread that has its own folder alone" do
    {s, _} = init("thread-A", Map.put(@specimen, "extra_folders", []))
    assert {:ok, %{stage: :bound}, _} = Codex.native(s, %{"id" => 2, "result" => @opened})
    {s, _} = init("thread-A", Map.put(@specimen, "extra_folders", ["/shelves"]))

    assert {:error, :folders_unconfirmed} =
             Codex.native(s, %{"id" => 2, "result" => @opened})
  end

  test "a fork opens a new thread from the source's history and binds only that thread" do
    s = Codex.new(Map.put(@specimen, "extra_folders", ["/shelves"]))

    assert {:ok, s, [_init]} =
             Codex.control(s, %{"type" => "open", "native_id" => nil, "fork_of" => "thread-S"})

    assert {:ok, s, [_, {:write, %{"id" => 2, "method" => "thread/fork", "params" => params}}]} =
             Codex.native(s, %{"id" => 1, "result" => %{"userAgent" => "fermix/0.178.0"}})

    assert %{"threadId" => "thread-S", "cwd" => "/checkout", "sandbox" => "workspace-write"} =
             params

    # The copy has the folders it is given, whatever its source had.
    assert params["runtimeWorkspaceRoots"] == ["/checkout", "/shelves"]
    assert params["excludeTurns"] == true
    forked = put_in(@opened, ["thread", "forkedFromId"], "thread-S")
    forked = Map.put(forked, "runtimeWorkspaceRoots", params["runtimeWorkspaceRoots"])

    assert {:ok, _, [{:event, %{"type" => "bound", "native_id" => "thread-A"}}]} =
             Codex.native(s, %{"id" => 2, "result" => forked})

    for other <- [@opened, put_in(@opened, ["thread", "forkedFromId"], "thread-X")] do
      assert {:error, {:binding_mismatch, "fork source differs"}} =
               Codex.native(s, %{"id" => 2, "result" => other})
    end

    assert {:error, :invalid_control} =
             Codex.control(Codex.new(@specimen), %{
               "type" => "open",
               "native_id" => "thread-S",
               "fork_of" => "thread-S"
             })
  end

  test "a native handshake accepts any Codex release and rejects another client" do
    assert {:ok, state, _} =
             Codex.control(Codex.new(@specimen), %{"type" => "open", "native_id" => nil})

    for v <- ["0.177.4", "0.178.0", "0.179.0", "1.2.3"] do
      assert {:ok, _, [_, {:write, %{"method" => "thread/start"}}]} =
               Codex.native(state, %{
                 "id" => 1,
                 "result" => %{"userAgent" => "fermix/#{v} (Mac OS)"}
               })
    end

    for agent <- ["other/0.178.0", "codex-cli/0.179.0"] do
      assert {:error, {:unexpected_turn, "user agent names another client"}} =
               Codex.native(state, %{"id" => 1, "result" => %{"userAgent" => agent}})
    end
  end

  test "a thread Codex opens unlike the one asked for names what differs" do
    {s, _} = init("thread-A")

    for {result, word, detail} <- [
          {put_in(@opened, ["thread", "id"], "thread-B"), :binding_mismatch, "thread id differs"},
          {%{@opened | "cwd" => "/elsewhere"}, :binding_mismatch, "folder differs"},
          {put_in(@opened, ["thread", "status", "type"], "active"), :unexpected_turn,
           "thread status active"},
          {put_in(@opened, ["thread", "status", "type"], "systemError"), :unexpected_turn,
           "thread status systemError"},
          {%{@opened | "model" => "other"}, :incompatible, "model chosen asked, other reported"},
          {Map.delete(@opened, "model"), :incompatible, "model chosen asked, none reported"},
          {%{@opened | "approvalPolicy" => "never"}, :incompatible, "permissions differ"}
        ] do
      assert {:error, {^word, ^detail}} =
               Codex.native(s, %{"id" => 2, "result" => result})
    end

    start = Codex.new(Map.put(@specimen, "model_provider", "openai"))
    {:ok, s, _} = Codex.control(start, %{"type" => "open", "native_id" => nil})
    agent = %{"userAgent" => "fermix/0.177.4"}
    {:ok, s, _} = Codex.native(s, %{"id" => 1, "result" => agent})

    assert {:error, {:incompatible, "model provider openai asked, azure reported"}} =
             Codex.native(s, %{"id" => 2, "result" => %{@opened | "modelProvider" => "azure"}})
  end

  # The owner's own settings open folders of theirs to every thread, beside the list it has.
  # They change no answer Code asked for.
  test "a thread that writes in folders beside its own opens with the access asked for" do
    roots = ["/checkout", "/orchard/press", "/orchard/barn"]
    wide = put_in(@opened, ["sandbox", "writableRoots"], roots)
    wide = Map.put(wide, "runtimeWorkspaceRoots", ["/checkout"])

    for id <- [nil, "thread-A"] do
      {s, _} = init(id)

      assert {:ok, %{stage: :bound}, [{:event, %{"type" => "bound", "effective" => access}}]} =
               Codex.native(s, %{"id" => 2, "result" => wide})

      assert access == Map.put(@policy, "network", false)
    end

    {s, _} = init("thread-A")
    read = %{wide | "sandbox" => %{"type" => "readOnly", "networkAccess" => false}}

    for differs <- [read, %{wide | "approvalsReviewer" => "auto_review"}] do
      assert {:error, {:incompatible, "permissions differ"}} =
               Codex.native(s, %{"id" => 2, "result" => differs})
    end
  end

  test "only a terminal Codex error classifies a login, a policy block or a usage failure" do
    s = ready()

    codes = [
      {"unauthorized", "signed_out"},
      {%{"httpConnectionFailed" => %{"httpStatusCode" => 401}}, "signed_out"},
      {%{"httpConnectionFailed" => %{"httpStatusCode" => 403}}, "forbidden"},
      {%{"responseTooManyFailedAttempts" => %{"httpStatusCode" => 429}}, "rate_limited"},
      {"usageLimitExceeded", "quota"},
      {"sessionBudgetExceeded", "quota"},
      {"gatewaySpendLimitExceeded", "quota"},
      {"rateLimitExceeded", "rate_limited"},
      {"contextWindowExceeded", "context_full"},
      {"sandboxError", "sandbox_unavailable"},
      {"other", "native_error"}
    ]

    words = "Your access token could not be refreshed.\nPlease log out and sign in again."
    said = "Your access token could not be refreshed. Please log out and sign in again."

    for {info, code} <- codes do
      error = %{"codexErrorInfo" => info, "message" => words}
      frame = message("error", %{"willRetry" => false, "error" => error})
      ended = %{"type" => "error", "code" => code, "vendor_message" => said}
      assert {:ok, %{stage: :done}, [{:event, ^ended}]} = Codex.native(s, frame)
      result = %{"id" => "turn-1", "status" => "failed", "error" => error}

      assert {:ok, %{stage: :done}, [{:event, ^ended}]} =
               Codex.native(s, message("turn/completed", %{"turn" => result}))
    end

    untyped = message("error", %{"willRetry" => false, "error" => %{"message" => words}})
    ended = %{"type" => "error", "code" => "native_error", "vendor_message" => said}
    assert {:ok, %{stage: :done}, [{:event, ^ended}]} = Codex.native(s, untyped)

    retry =
      message("error", %{"willRetry" => true, "error" => %{"codexErrorInfo" => "unauthorized"}})

    assert {:ok, ^s, [{:event, %{"phase" => "retry"}}]} = Codex.native(s, retry)

    for phase <- ~w(Started Completed) do
      native =
        message("modelProvider/authRecovery" <> phase, %{
          "message" => "private provider explanation"
        })

      assert {:ok, ^s, [{:event, %{"kind" => "progress"} = info}]} = Codex.native(s, native)
      refute inspect(info) =~ "private"
    end
  end

  # Codex 0.179.0's app-server signed out three ways, as recorded
  # (fixtures/README.md): each turn ends signed_out in Codex's own words, at
  # its last error, never at one Codex says it will retry.
  test "a recorded signed-out Codex ends the turn signed_out, in its words, at its last error" do
    for name <- ~w(not_signed_in refresh_failed refused) do
      lines = recording(name)
      opened = Enum.find_value(lines, &(&1["id"] == 2 and &1["result"]))
      errors = Enum.filter(lines, &(&1["method"] == "error"))
      last = List.last(errors)
      assert last["params"]["willRetry"] == false
      retried = Enum.count(errors, & &1["params"]["willRetry"])
      policy = %{"sandbox" => "read-only", "approval" => "on-request", "reviewer" => "user"}
      s = Codex.new(%{"cwd" => opened["cwd"], "permissions" => policy, "extra_folders" => []})

      assert {:ok, s, [{:write, %{"id" => 1}}]} =
               Codex.control(s, %{"type" => "open", "native_id" => nil})

      {s, said} = Enum.reduce(lines, {s, []}, &replay/2)
      assert s.stage == :done
      said = Enum.reverse(said)
      assert [{^last, ended}] = for({line, %{"type" => "error"} = e} <- said, do: {line, e})
      words = last["params"]["error"]["message"]
      assert ended == %{"type" => "error", "code" => "signed_out", "vendor_message" => words}
      retries = for {_, %{"kind" => "progress", "phase" => "retry"}} <- said, do: :retry
      assert length(retries) == retried, name
    end

    assert Enum.count(recording("not_signed_in"), &(&1["params"]["willRetry"] == true)) == 9
  end

  defp recording(name) do
    __DIR__
    |> Path.join("fixtures/codex_0_179_0_app_server_#{name}.jsonl")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  # One recorded line through the driver as the worker feeds it, each event
  # kept with its line; the send goes once the thread is bound, as the
  # engine's does.
  defp replay(line, {s, said}) do
    assert {:ok, s, actions} = Codex.native(s, line)
    said = Enum.reverse(for({:event, e} <- actions, do: {line, e})) ++ said

    if Enum.any?(actions, &match?({:event, %{"type" => "bound"}}, &1)) do
      assert {:ok, s, [{:write, %{"id" => 3, "method" => "turn/start"}}]} =
               Codex.control(s, %{"type" => "send", "text" => "Reply with the word ready."})

      {s, said}
    else
      {s, said}
    end
  end

  test "only the matching native contention reply marks the session watch-only" do
    {s, _} = init("thread-A")

    frame = %{
      "id" => 2,
      "error" => %{"code" => -32_600, "message" => "thread thread-A already has an active writer"}
    }

    assert {:ok, %{stage: :done}, [{:event, %{"code" => "held_elsewhere"}}]} =
             Codex.native(s, frame)

    changed = put_in(frame, ["error", "message"], "thread thread-B already has an active writer")
    assert {:ok, _, [{:event, %{"code" => "resume_unconfirmed"}}]} = Codex.native(s, changed)
    missing = put_in(frame, ["error", "message"], "no rollout found for thread id thread-A")
    assert {:ok, _, [{:event, %{"code" => "resume_unconfirmed"}}]} = Codex.native(s, missing)
    wrong_code = put_in(frame, ["error", "code"], -1)
    assert {:ok, _, [{:event, %{"code" => "native_error"}}]} = Codex.native(s, wrong_code)
  end

  # Codex goes on with a goal as the thread opens, which no message has named an effort for yet.
  test "a thread that is resumed opens with the effort that its message names" do
    {_s, r} = init("thread-A", Map.put(@specimen, "effort", "low"))
    assert r["params"]["config"] == %{"model_reasoning_effort" => "low"}
    {_s, r} = init("thread-A", Map.put(@specimen, "effort", nil))
    refute Map.has_key?(r["params"], "config")
    {_s, r} = init(nil, Map.put(@specimen, "effort", "low"))
    refute Map.has_key?(r["params"], "config")
  end

  test "exact native resume and effective policy are verified before any paid input" do
    {s, r} = init("thread-A")
    assert r["method"] == "thread/resume"
    assert r["params"]["threadId"] == "thread-A"

    for wrong <- [
          %{"cwd" => "/other"},
          %{"thread" => %{"id" => "other"}},
          %{"approvalPolicy" => "never"},
          %{"model" => "different"},
          %{"approvalsReviewer" => "auto_review"},
          %{"sandbox" => %{"type" => "dangerFullAccess"}},
          %{"thread" => %{"id" => "thread-A", "status" => %{"type" => "active"}}}
        ] do
      assert {:error, _} = Codex.native(s, %{"id" => 2, "result" => Map.merge(@opened, wrong)})
    end

    assert {:ok, _, [{:event, %{"type" => "bound"}}]} =
             Codex.native(s, %{"id" => 2, "result" => @opened})
  end

  test "native token snapshots preserve their scope and exclude private reasoning text" do
    s = ready()

    usage = %{
      "total" => %{
        "totalTokens" => 150,
        "inputTokens" => 100,
        "outputTokens" => 50,
        "reasoningOutputTokens" => 30,
        "cachedInputTokens" => 25
      },
      "last" => %{"outputTokens" => 12}
    }

    assert {:ok, _, [{:event, event}]} =
             Codex.native(s, message("thread/tokenUsage/updated", %{"tokenUsage" => usage}))

    assert %{
             "kind" => "usage",
             "scope" => "thread",
             "output" => 50,
             "reasoning" => 30,
             "total" => 150
           } = event

    assert {:ok, _, [{:event, %{"phase" => "thinking"} = phase}]} =
             Codex.native(
               s,
               message("item/started", %{
                 "item" => %{"id" => "think", "type" => "reasoning", "content" => ["secret"]}
               })
             )

    refute inspect(phase) =~ "secret"
  end

  test "network amendments distinguish deny from allow, never accept an arbitrary policy" do
    s = ready()

    proposal = %{
      "applyNetworkPolicyAmendment" => %{
        "network_policy_amendment" => %{"action" => "deny", "host" => "fixture.example"}
      }
    }

    unsafe =
      put_in(proposal, ["applyNetworkPolicyAmendment", "network_policy_amendment", "host"], "*")

    broad = %{"acceptWithExecpolicyAmendment" => %{"execpolicy_amendment" => []}}

    req =
      message("item/commandExecution/requestApproval", %{
        "command" => "make test",
        "itemId" => "n",
        "availableDecisions" => [unsafe, broad, proposal, "cancel"]
      })
      |> Map.put("id", 18)

    assert {:ok, _, [{:event, %{"choices" => [rule, cancel]}}]} = Codex.native(s, req)
    assert rule["kind"] == "save_rule" and cancel["kind"] == "cancel"
    assert rule["rule"]["match"] == "deny fixture.example"
    assert rule["rule"]["destination"] == "Your Codex profile's network rules, for every project"
    assert rule["label"] == "Deny this, and always deny fixture.example in all your projects"

    allow =
      put_in(
        proposal,
        ["applyNetworkPolicyAmendment", "network_policy_amendment", "action"],
        "allow"
      )

    assert {:ok, _, [{:event, %{"choices" => [rule]}}]} =
             Codex.native(ready(), put_in(req, ["params", "availableDecisions"], [allow]))

    assert rule["label"] == "Allow this, and always allow fixture.example in all your projects"
  end

  # The label says the rule it saves and that it allows this command too. A
  # prefix is one line of it at most, and the confirmation shows it whole.
  test "a command rule's label names its prefix, cut when it is long" do
    label = fn prefix ->
      req =
        message("item/commandExecution/requestApproval", %{
          "command" => "make test",
          "itemId" => "n",
          "availableDecisions" => [
            %{"acceptWithExecpolicyAmendment" => %{"execpolicy_amendment" => prefix}}
          ]
        })
        |> Map.put("id", 19)

      assert {:ok, _, [{:event, %{"choices" => [rule]}}]} = Codex.native(ready(), req)
      assert rule["rule"]["match"] == Jason.encode!(prefix)
      rule["label"]
    end

    assert label.(["gh", "api"]) == "Allow this, and always allow gh api * in all your projects"

    assert label.(["sh", "-c", "set -e\n  make " <> String.duplicate("é", 200)]) ==
             "Allow this, and always allow sh -c set -e make #{String.duplicate("é", 61)}… in all your projects"
  end

  test "commands offer only native choices and relay an exact policy amendment without minting a denial" do
    s = ready()

    amendment = %{
      "acceptWithExecpolicyAmendment" => %{"execpolicy_amendment" => ["make", "test"]}
    }

    msg =
      message("item/commandExecution/requestApproval", %{
        "itemId" => "i",
        "cwd" => "/checkout",
        "command" => "make test",
        "availableDecisions" => ["accept", amendment, "cancel"]
      })
      |> Map.put("id", 16)

    assert {:ok, s, [{:event, card}]} = Codex.native(s, msg)
    assert card["detail"] =~ "make test"
    assert card["item_id"] == "i"
    assert Enum.map(card["choices"], & &1["kind"]) == ~w(allow_once save_rule cancel)
    assert List.last(card["choices"])["label"] == "Deny and stop"

    assert %{
             "match" => ~s(["make","test"]),
             "destination" => "Your Codex profile's command rules, for every project",
             "impact" => impact,
             "revoke" => how
           } =
             Enum.at(card["choices"], 1)["rule"]

    assert impact =~ "future" and how =~ "rules"
    chosen = Enum.at(card["choices"], 1)["id"]
    reply = %{"type" => "answer", "ref" => card["ref"], "choice" => chosen, "answers" => %{}}

    assert {:ok, s, [{:write, %{"id" => 16, "result" => %{"decision" => ^amendment}}}]} =
             Codex.control(s, reply)

    assert {:ok, _, [{:event, %{"type" => "rejected", "reason" => "already_resolved"}}]} =
             Codex.control(s, reply)

    resolved = message("serverRequest/resolved", %{"requestId" => 16})
    assert {:ok, _, [{:event, %{"type" => "resolved"}}]} = Codex.native(s, resolved)
  end

  test "structured questions return answers by native question id and no hidden content escapes" do
    s = ready()

    q = %{
      "id" => "q",
      "header" => "Choice",
      "question" => "Which one?",
      "options" => [%{"label" => "Safari", "description" => "Browser"}]
    }

    req =
      message("item/tool/requestUserInput", %{"questions" => [q]}) |> Map.put("id", "native-q")

    assert {:ok, s, [{:event, card}]} = Codex.native(s, req)
    assert [%{"id" => "q"}] = card["fields"]
    # A request that names no item gates no step an app shows.
    assert Map.fetch(card, "item_id") == {:ok, nil}

    args = %{
      "type" => "answer",
      "ref" => card["ref"],
      "choice" => hd(card["choices"])["id"],
      "answers" => %{"q" => "Safari"}
    }

    assert {:ok, _,
            [
              {:write,
               %{
                 "id" => "native-q",
                 "result" => %{"answers" => %{"q" => %{"answers" => ["Safari"]}}}
               }}
            ]} = Codex.control(s, args)

    for method <- ["item/reasoning/textDelta", "item/commandExecution/outputDelta"] do
      assert {:ok, _, []} = Codex.native(s, message(method, %{"delta" => "hidden"}))
    end

    assert {:ok, _, [{:event, %{"kind" => "summary", "text" => "progress"}}]} =
             Codex.native(s, message("item/reasoning/summaryTextDelta", %{"delta" => "progress"}))
  end

  test "pictures go to Codex as the paths of their copies, before the text" do
    {s, _} = init()
    assert {:ok, s, _} = Codex.native(s, %{"id" => 2, "result" => @opened})
    picture = %{"path" => "/copies/shot.png", "media_type" => "image/png", "bytes" => 10}

    assert {:ok, _, [{:write, %{"method" => "turn/start", "params" => %{"input" => input}}}]} =
             Codex.control(s, %{"type" => "send", "text" => "brief", "images" => [picture]})

    assert input == [
             %{"type" => "localImage", "path" => "/copies/shot.png"},
             %{"type" => "text", "text" => "brief", "text_elements" => []}
           ]

    for bad <- [[%{"path" => "shot.png"}], [%{}], List.duplicate(picture, 9), "shot"] do
      assert {:error, :invalid_control} =
               Codex.control(s, %{"type" => "send", "text" => "brief", "images" => bad})
    end
  end

  test "a live command reads as Codex shows it only when its shell wrapper is exact" do
    s = ready()

    live = fn command ->
      item = %{
        "id" => "run",
        "type" => "commandExecution",
        "command" => command,
        "commandActions" => [%{"type" => "unknown", "command" => "mix test"}],
        "status" => "inProgress"
      }

      assert {:ok, _,
              [{:event, %{"kind" => "command", "command" => text, "status" => "running"} = step}]} =
               Codex.native(s, message("item/started", %{"item" => item}))

      refute Map.has_key?(step, "text")
      text
    end

    assert live.("/bin/zsh -lc 'mix test'") == "mix test"
    long = String.duplicate("a", 300)
    assert live.("/bin/zsh -lc 'echo #{long}'") == "echo " <> long
    assert live.(~s(/bin/zsh -lc "mix test")) == ~s(/bin/zsh -lc "mix test")
    assert live.("/bin/zsh -lc 'mix test' ; true") == "/bin/zsh -lc 'mix test' ; true"
  end

  test "a helper is one subagent item from its start to its end, counting its own calls" do
    s = ready()

    activity = fn kind, at ->
      %{
        "type" => "subAgentActivity",
        "id" => "call_#{kind}",
        "kind" => kind,
        "agentThreadId" => "child-1",
        "agentPath" => "/root/count",
        "startedAtMs" => at
      }
    end

    id = Codex.helper_id("child-1")
    assert id != "child-1" and id == Codex.helper_id("child-1")
    started = message("item/started", %{"item" => activity.("started", 1_797_568_449_066)})
    assert {:ok, s, [{:event, first}]} = Codex.native(s, started)

    assert %{"kind" => "subagent", "item_id" => ^id, "status" => "running", "role" => "count"} =
             first

    assert %{"started_at" => 1_797_568_449, "calls" => 0, "category" => "subagent"} = first
    assert {:ok, s, []} = Codex.native(s, %{started | "method" => "item/completed"})

    call = %{
      "id" => "c1",
      "type" => "commandExecution",
      "command" => "ls",
      "status" => "completed"
    }

    child = %{
      "method" => "item/completed",
      "params" => %{"threadId" => "child-1", "turnId" => "t9", "item" => call}
    }

    assert {:ok, s, [{:event, %{"calls" => 1, "status" => "running"} = counted}]} =
             Codex.native(s, child)

    assert counted == %{
             "type" => "item",
             "kind" => "subagent",
             "item_id" => id,
             "calls" => 1,
             "phase" => "started",
             "status" => "running"
           }

    said = %{"id" => "m1", "type" => "agentMessage", "text" => "3"}
    assert {:ok, s, []} = Codex.native(s, put_in(child, ["params", "item"], said))

    ended = message("item/started", %{"item" => activity.("completed", 1_797_568_452_687)})
    assert {:ok, s, [{:event, last}]} = Codex.native(s, ended)

    assert %{"item_id" => ^id, "status" => "completed", "ended_at" => 1_797_568_452, "calls" => 1} =
             last

    assert %{"role" => "count", "phase" => "final"} = last
    assert {:ok, s, []} = Codex.native(s, %{ended | "method" => "item/completed"})
    assert {:ok, _, []} = Codex.native(s, child)
  end

  test "a helper the agent started asks on its own thread, and only a known helper can" do
    s = ready()

    started = %{
      "type" => "subAgentActivity",
      "id" => "call_started",
      "kind" => "started",
      "agentThreadId" => "child-1",
      "agentPath" => "/root/count",
      "startedAtMs" => 1_797_568_449_066
    }

    ask = fn thread ->
      %{
        "id" => 21,
        "method" => "item/commandExecution/requestApproval",
        "params" => %{
          "threadId" => thread,
          "turnId" => "child-turn",
          "itemId" => "i",
          "command" => "touch out.txt",
          "availableDecisions" => ["accept", "decline"]
        }
      }
    end

    assert {:error, :unsupported_decision} = Codex.native(s, ask.("child-1"))

    assert {:ok, s, [{:event, %{"kind" => "subagent", "item_id" => helper}}]} =
             Codex.native(s, message("item/started", %{"item" => started}))

    assert {:error, :unsupported_decision} = Codex.native(s, ask.("child-2"))
    assert {:ok, s, [{:event, card}]} = Codex.native(s, ask.("child-1"))
    assert card["detail"] =~ "touch out.txt"
    # A helper's own steps never come on the live view: its request names
    # the helper's step, the item that started it.
    assert card["item_id"] == helper
    allow = Enum.find(card["choices"], &(&1["kind"] == "allow_once"))
    reply = %{"type" => "answer", "ref" => card["ref"], "choice" => allow["id"], "answers" => %{}}

    assert {:ok, s, [{:write, %{"id" => 21, "result" => %{"decision" => "accept"}}}]} =
             Codex.control(s, reply)

    ended = %{started | "kind" => "completed"}
    assert {:ok, s, [_]} = Codex.native(s, message("item/completed", %{"item" => ended}))
    resolved = %{"threadId" => "child-1", "requestId" => 21}
    ref = card["ref"]

    assert {:ok, s, [{:event, %{"type" => "resolved", "ref" => ^ref}}]} =
             Codex.native(s, %{"method" => "serverRequest/resolved", "params" => resolved})

    assert s.pending == %{}
    assert {:ok, s, [_]} = Codex.native(s, message("item/started", %{"item" => started}))

    change = %{"id" => "f1", "type" => "fileChange", "changes" => [%{"path" => "out.txt"}]}
    step = %{"threadId" => "child-1", "turnId" => "child-turn", "item" => change}
    assert {:ok, s, []} = Codex.native(s, %{"method" => "item/started", "params" => step})

    edit = %{
      "id" => 22,
      "method" => "item/fileChange/requestApproval",
      "params" => %{"threadId" => "child-1", "turnId" => "child-turn", "itemId" => "f1"}
    }

    assert {:ok, s, [{:event, card}]} = Codex.native(s, edit)
    assert card["detail"] =~ "out.txt"
    assert card["item_id"] == helper
    assert Enum.any?(card["choices"], &(&1["kind"] == "allow_once"))
    assert {:ok, s, [_]} = Codex.native(s, %{"method" => "item/completed", "params" => step})
    assert s.patches == %{}
  end

  test "a live step's status is one of Code's words, and absent when Codex gives none it knows" do
    s = ready()

    final = fn status ->
      item = %{"id" => "run", "type" => "commandExecution", "command" => "ls", "status" => status}

      assert {:ok, _, [{:event, %{"kind" => "command"} = event}]} =
               Codex.native(s, message("item/completed", %{"item" => item}))

      event["status"]
    end

    assert final.("completed") == "completed"
    assert final.("failed") == "failed"
    assert final.("declined") == "declined"
    assert final.("canceled") == "stopped"
    assert final.("interrupted") == "stopped"
    assert final.("succeeded") == nil
    assert final.(nil) == nil
  end

  # Codex gives a command that has no exit code of its own -1 and calls it
  # failed: one it ended itself, known by its process, and one that never
  # started, which has none.
  test "a command Codex ended itself reads stopped, and one that never started reads failed" do
    status = fn facts ->
      item = %{
        "id" => "run",
        "type" => "commandExecution",
        "command" => "make",
        "status" => "failed"
      }

      [%{kind: "command", status: status}] =
        Codex.items(Map.merge(item, facts), :desktop)

      status
    end

    assert status.(%{"processId" => "65045", "exitCode" => -1}) == "stopped"
    assert status.(%{"processId" => nil, "exitCode" => -1}) == "failed"
    assert status.(%{"processId" => "65045", "exitCode" => 1}) == "failed"
    assert status.(%{"processId" => "65045", "exitCode" => 143}) == "failed"
  end

  test "a live call carries its category and subject, and an MCP call its server" do
    s = ready()

    read = %{
      "id" => "cat",
      "type" => "commandExecution",
      "command" => "/bin/zsh -lc 'cat src/tip.py'",
      "commandActions" => [
        %{
          "type" => "read",
          "command" => "cat src/tip.py",
          "name" => "tip.py",
          "path" => "/checkout/src/tip.py"
        }
      ],
      "status" => "inProgress"
    }

    mcp = %{
      "id" => "gh",
      "type" => "mcpToolCall",
      "server" => "github",
      "tool" => "list_pulls",
      "status" => "inProgress"
    }

    for {item, words} <- [
          {read, %{"category" => "read", "summary" => "src/tip.py"}},
          {mcp, %{"category" => "mcp", "server" => "github", "summary" => "list_pulls"}}
        ] do
      assert {:ok, _, [{:event, event}]} =
               Codex.native(s, message("item/started", %{"item" => item}))

      assert Map.take(event, Map.keys(words)) == words
    end
  end

  test "a live compaction is a compaction, as history shows it, never a tool" do
    s = ready()
    item = %{"id" => "cmp", "type" => "contextCompaction"}

    for method <- ["item/started", "item/completed"] do
      assert {:ok, _, [{:event, %{"kind" => "compaction", "item_id" => "cmp"} = event}]} =
               Codex.native(s, message(method, %{"item" => item}))

      refute Map.has_key?(event, "name")
    end
  end

  test "the turn's plan arrives as its one checklist, and another turn's plan not at all" do
    s = ready()

    plan = [
      %{"step" => "Read the parser", "status" => "completed"},
      %{"step" => "Fix rounding", "status" => "inProgress"}
    ]

    assert {:ok, _, [{:event, checklist}]} =
             Codex.native(
               s,
               message("turn/plan/updated", %{"plan" => plan, "explanation" => "Why"})
             )

    assert checklist == %{
             "type" => "item",
             "kind" => "checklist",
             "item_id" => "checklist",
             "phase" => "final",
             "count" => 2,
             "steps" => [
               %{"text" => "Read the parser", "state" => "completed"},
               %{"text" => "Fix rounding", "state" => "running"}
             ]
           }

    other = message("turn/plan/updated", %{"plan" => plan, "turnId" => "turn-0"})
    assert {:ok, _, []} = Codex.native(s, other)
  end

  defp steer(ref, text), do: %{"type" => "steer", "ref" => ref, "text" => text}
  defp accepted(ref), do: {:event, %{"type" => "accepted", "control" => "steer", "ref" => ref}}

  defp not_steerable(ref) do
    refused = %{"type" => "rejected", "control" => "steer", "reason" => "not_steerable"}
    {:event, Map.put(refused, "ref", ref)}
  end

  test "steering carries text only" do
    s = ready()
    picture = %{"path" => "/copies/shot.png", "media_type" => "image/png", "bytes" => 10}

    assert {:ok, _, [{:write, %{"method" => "turn/steer", "params" => %{"input" => input}}}]} =
             Codex.control(s, Map.put(steer("s1", "short"), "images", [picture]))

    assert input == [%{"type" => "text", "text" => "short", "text_elements" => []}]
  end

  test "a steer or an interrupt no native turn takes is refused, and the turn runs on" do
    {s, _} = init()

    assert {:ok, s, [{:event, %{"type" => "bound"}}]} =
             Codex.native(s, %{"id" => 2, "result" => @opened})

    for control <- ["steer", "interrupt"] do
      assert {:ok, ^s, [{:event, %{"type" => "rejected", "control" => ^control}}]} =
               Codex.control(s, %{steer("s1", "early") | "type" => control})
    end

    s = ready()

    assert {:ok, s, [{:write, %{"id" => 4}}]} =
             Codex.control(s, steer("s1", "a"))

    assert {:ok, s, [{:write, %{"id" => 5}}]} = Codex.control(s, %{"type" => "interrupt"})
    refused = %{"code" => -32_600, "message" => "no active turn to steer"}

    assert {:ok, s, [{:event, %{"type" => "rejected", "reason" => "not_steerable"}}]} =
             Codex.native(s, %{"id" => 4, "error" => refused})

    assert {:ok, s, []} = Codex.native(s, %{"id" => 5, "result" => %{}})
    assert s.controls == %{}

    assert {:ok, s, [{:write, %{"id" => 6, "method" => "turn/steer"}}]} =
             Codex.control(s, steer("s2", "b"))

    taken = accepted("s2")
    assert {:ok, s, [^taken]} = Codex.native(s, %{"id" => 6, "result" => %{"turnId" => "turn-1"}})

    assert s.controls == %{}
    assert {:error, :invalid_native_frame} = Codex.native(s, %{"id" => 9, "result" => %{}})
    completed = %{"turn" => %{"id" => "turn-1", "status" => "completed"}}

    assert {:ok, %{stage: :idle},
            [{:event, %{"type" => "result", "outcome" => "completed", "idle" => true}}]} =
             Codex.native(s, message("turn/completed", completed))
  end

  test "steers go to Codex in the order they came, each once the one before it is answered" do
    s = ready()
    assert {:ok, s, [{:write, %{"id" => 4}}]} = Codex.control(s, steer("s1", "one"))

    s =
      Enum.reduce(2..8, s, fn n, s ->
        assert {:ok, s, []} = Codex.control(s, steer("s#{n}", "more #{n}"))
        s
      end)

    ninth = not_steerable("s9")
    assert {:ok, ^s, [^ninth]} = Codex.control(s, steer("s9", "too many"))

    first = accepted("s1")
    assert {:ok, s, [^first, {:write, next}]} = Codex.native(s, %{"id" => 4, "result" => %{}})
    assert %{"id" => 5, "method" => "turn/steer", "params" => params} = next
    assert %{"input" => [%{"text" => "more 2"}], "expectedTurnId" => "turn-1"} = params

    # One Codex does not take holds back none of the others.
    second = not_steerable("s2")
    refused = %{"id" => 5, "error" => %{"code" => -32_600, "message" => "invented refusal"}}
    assert {:ok, s, [^second, {:write, %{"id" => 6}}]} = Codex.native(s, refused)

    # A stop reads nothing more, so those Codex was not asked yet are refused,
    # and the one it was asked waits for its answer.
    unsent = for n <- 4..8, do: not_steerable("s#{n}")
    assert {:ok, s, [{:write, stop} | ^unsent]} = Codex.control(s, %{"type" => "interrupt"})
    assert stop["method"] == "turn/interrupt"
    third = accepted("s3")
    assert {:ok, s, [^third]} = Codex.native(s, %{"id" => 6, "result" => %{}})
    assert s.steers == []
  end

  test "a steer that raced its turn's end says nothing, as the end answered it" do
    assert {:ok, idle, _} = completed(ready())
    assert {:ok, ^idle, []} = Codex.control(idle, steer("s1", "late"))

    # One Codex had yet to answer keeps the thread from resting.
    assert {:ok, asked, _} = Codex.control(ready(), steer("s1", "late"))
    assert {:ok, %{stage: :done} = done, [{:event, result}]} = completed(asked)
    refute Map.has_key?(result, "idle")
    assert {:ok, ^done, []} = Codex.control(done, steer("s2", "later"))
  end

  defp completed(s, turn \\ "turn-1") do
    done = %{"turn" => %{"id" => turn, "status" => "completed"}}
    Codex.native(s, message("turn/completed", done) |> put_in(["params", "turnId"], turn))
  end

  test "a turn that leaves nothing running keeps its thread loaded for the next send" do
    s = ready()

    assert {:ok, %{stage: :idle} = idle, [{:event, %{"type" => "result", "idle" => true}}]} =
             completed(s)

    assert {:ok, next, [{:write, %{"id" => 4, "method" => "turn/start", "params" => args}}]} =
             Codex.control(idle, %{"type" => "send", "text" => "again"})

    assert args["threadId"] == "thread-A"
    old = %{"id" => 3, "result" => %{"turn" => %{"id" => "turn-1"}}}
    assert {:error, :invalid_native_frame} = Codex.native(next, old)

    assert {:ok, next, [{:event, %{"type" => "started", "native_turn" => "turn-2"}}]} =
             Codex.native(next, %{"id" => 4, "result" => %{"turn" => %{"id" => "turn-2"}}})

    assert {:ok, %{stage: :idle}, [_]} = completed(next, "turn-2")
  end

  # Codex keeps the context it was last given, so a turn always sends the whole
  # of it: the note, or none.
  test "every turn carries the engine's note beside the owner's words, never among them" do
    note = "The other agent is installed."

    for {spec, context} <- [
          {Map.put(@specimen, "note", note),
           %{"fermix" => %{"kind" => "application", "value" => note}}},
          {@specimen, %{}}
        ] do
      {s, _} = init(nil, spec)
      assert {:ok, s, [_bound]} = Codex.native(s, %{"id" => 2, "result" => @opened})
      send = %{"type" => "send", "text" => "brief"}
      assert {:ok, s, [{:write, %{"params" => first}}]} = Codex.control(s, send)
      assert first["additionalContext"] == context
      assert [%{"text" => "brief"}] = first["input"]

      turn = %{"id" => 3, "result" => %{"turn" => %{"id" => "turn-1"}}}
      assert {:ok, s, [_started]} = Codex.native(s, turn)
      assert {:ok, idle, _} = completed(s)
      assert {:ok, _, [{:write, %{"params" => next}}]} = Codex.control(idle, send)
      assert next["additionalContext"] == context
    end
  end

  # A new thread opened with the name `title`, its first turn started.
  defp named(open) do
    s = Codex.new(@specimen)
    assert {:ok, s, [_init]} = Codex.control(s, Map.put(open, "type", "open"))

    assert {:ok, s, [_, _]} =
             Codex.native(s, %{"id" => 1, "result" => %{"userAgent" => "fermix/0.177.4"}})

    assert {:ok, s, [_bound]} = Codex.native(s, %{"id" => 2, "result" => @opened})
    assert {:ok, s, writes} = Codex.control(s, %{"type" => "send", "text" => "brief"})
    assert [{:write, %{"id" => 3, "method" => "turn/start"}} | rest] = writes

    assert {:ok, s, [{:event, %{"type" => "started"}}]} =
             Codex.native(s, %{"id" => 3, "result" => %{"turn" => %{"id" => "turn-1"}}})

    {s, Enum.map(rest, fn {:write, call} -> call end)}
  end

  test "a new thread's name goes beside its first turn, which never waits for the answer" do
    {s, [rename]} = named(%{"native_id" => nil, "title" => "Check the totals"})
    params = %{"threadId" => "thread-A", "name" => "Check the totals"}
    assert %{"id" => 4, "method" => "thread/name/set", "params" => ^params} = rename

    # Unanswered, the turn still completes, and the thread is not kept: the
    # result says why, for the engine's log.
    assert {:ok, %{stage: :done}, [{:event, result}]} = completed(s)
    refute Map.has_key?(result, "idle")
    assert result["name"] == "unanswered"

    assert {:ok, named, []} = Codex.native(s, %{"id" => 4, "result" => %{}})
    assert {:ok, %{stage: :idle}, [{:event, %{"idle" => true} = rested}]} = completed(named)
    refute Map.has_key?(rested, "name")

    refused = %{"id" => 4, "error" => %{"code" => -32_600, "message" => "invented refusal"}}

    assert {:ok, refused,
            [
              {:event,
               %{"type" => "rejected", "control" => "rename", "reason" => "rename_refused"}}
            ]} =
             Codex.native(s, refused)

    assert {:ok, _, [{:write, %{"id" => 5, "method" => "turn/steer"}}]} =
             Codex.control(refused, steer("s1", "also"))

    assert {:ok, %{stage: :idle}, _} = completed(refused)
  end

  test "a new thread opened with no name sends its first turn alone" do
    for open <- [%{"native_id" => nil}, %{"native_id" => nil, "title" => nil}],
        do: assert({_, []} = named(open))
  end

  # It can have a goal by then, which its owner may have set in a terminal.
  test "a thread that had turns before is asked for its goal beside its next one" do
    {_s, writes} = named(%{"native_id" => "thread-A"})

    assert [%{"id" => 4, "method" => "thread/goal/get", "params" => %{"threadId" => "thread-A"}}] =
             writes
  end

  test "a command that may still run, a helper or a stop leaves the thread unloaded" do
    s = ready()
    command = %{"id" => "c1", "type" => "commandExecution", "command" => "make serve"}
    started = message("item/started", %{"item" => Map.put(command, "status", "inProgress")})
    assert {:ok, s, _} = Codex.native(s, started)

    running =
      Map.merge(command, %{"status" => "completed", "processId" => "7", "exitCode" => nil})

    assert {:ok, background, _} = Codex.native(s, message("item/completed", %{"item" => running}))
    assert {:ok, %{stage: :done}, [{:event, result}]} = completed(background)
    refute Map.has_key?(result, "idle")

    exited = %{running | "exitCode" => 0}
    assert {:ok, ended, _} = Codex.native(s, message("item/completed", %{"item" => exited}))
    assert {:ok, %{stage: :idle}, _} = completed(ended)

    assert {:ok, stopping, [_]} = Codex.control(ended, %{"type" => "interrupt"})
    assert {:ok, %{stage: :done}, _} = completed(stopping)
  end

  test "a retained thread that is asked to act or starts a turn of its own is refused" do
    assert {:ok, idle, _} = completed(ready())
    ask = %{"id" => 9, "method" => "item/commandExecution/requestApproval", "params" => %{}}
    assert {:error, :unsupported_decision} = Codex.native(idle, ask)

    turn = %{
      "method" => "turn/started",
      "params" => %{"threadId" => "thread-A", "turn" => %{"id" => "x"}}
    }

    assert {:error, {:unexpected_turn, "turn started in stage idle"}} = Codex.native(idle, turn)
    assert {:ok, ^idle, []} = Codex.native(idle, message("thread/tokenUsage/updated", %{}))
  end

  test "a turn Codex starts beside the running one ends the turn as unexpected" do
    other = message("turn/started", %{"turn" => %{"id" => "turn-2"}})

    assert {:error, {:unexpected_turn, "turn started in stage running"}} =
             Codex.native(ready(), other)

    assert {:ok, _, []} =
             Codex.native(ready(), message("turn/started", %{"turn" => %{"id" => "turn-1"}}))
  end

  # Request shapes follow the Codex app-server's v2 schema: the params a
  # request carries, and the file-change item its patch comes from.
  defp carded do
    s = ready(Map.put(@specimen, "env", %{"HOME" => "/home/ada"}))

    card = fn s, method, params ->
      params = Map.merge(%{"itemId" => "step", "startedAtMs" => 1_797_568_449_066}, params)
      request = message(method, params) |> Map.put("id", 40)
      assert {:ok, _, [{:event, card}]} = Codex.native(s, request)
      {card["title"], card["detail"]}
    end

    {s, card}
  end

  defp raw?({title, detail}, title_raw) do
    assert title == title_raw
    assert {:ok, %{}} = Jason.decode(detail)
  end

  defp patched(s, id, changes, method \\ "item/started") do
    params =
      if method == "item/started",
        do: %{"item" => %{"id" => id, "type" => "fileChange", "changes" => changes}},
        else: %{"itemId" => id, "changes" => changes}

    assert {:ok, s, _} = Codex.native(s, message(method, params))
    s
  end

  test "a command card states wider access first, then the command, its folder and reason" do
    {s, card} = carded()
    run = &card.(s, "item/commandExecution/requestApproval", &1)

    command = %{
      "kind" => "command",
      "approvalId" => nil,
      "environmentId" => nil,
      "command" => "mix test --failed",
      "cwd" => "/checkout/apps/web",
      "reason" => "Run the failing tests again",
      "commandActions" => [%{"type" => "unknown", "command" => "mix test --failed"}],
      "proposedExecpolicyAmendment" => ["mix", "test"],
      "proposedNetworkPolicyAmendments" => nil
    }

    assert run.(command) ==
             {"Run a command",
              "mix test --failed\n\nIn apps/web\nReason: Run the failing tests again"}

    # The session's own folder goes without saying.
    here = %{command | "cwd" => "/checkout", "reason" => nil}
    assert run.(here) == {"Run a command", "mix test --failed"}

    away = %{command | "cwd" => "/home/ada/scratch", "environmentId" => "remote-1"}

    assert run.(away) ==
             {"Run a command",
              "mix test --failed\n\nIn ~/scratch\nEnvironment: remote-1\n" <>
                "Reason: Run the failing tests again"}

    wider =
      Map.merge(here, %{
        "command" => "mix deps.get",
        "networkApprovalContext" => %{"host" => "hex.pm", "protocol" => "https"},
        "additionalPermissions" => %{
          "network" => %{"enabled" => true},
          "fileSystem" => %{"read" => nil, "write" => ["/checkout/deps"]}
        }
      })

    assert run.(wider) ==
             {"Run a command",
              "Asks to reach hex.pm over HTTPS.\nAsks for more access:\n" <>
                "Use the network\nWrite deps\n\nmix deps.get"}

    titled = fn actions -> elem(run.(%{here | "commandActions" => actions}), 0) end
    read = %{"type" => "read", "command" => "cat a.ex", "name" => "a.ex", "path" => "lib/a.ex"}
    assert titled.([read]) == "Read a.ex"

    assert titled.([%{"type" => "listFiles", "command" => "ls lib", "path" => "lib"}]) ==
             "List files in lib"

    search = %{"type" => "search", "command" => "rg TODO", "query" => "TODO", "path" => nil}
    assert titled.([search]) == "Search for TODO"
    assert titled.([read, search]) == "Run a command"

    for odd <- [
          %{command | "kind" => "writeStdin"},
          %{command | "cwd" => 7},
          Map.put(command, "networkApprovalContext", %{"host" => "hex.pm", "protocol" => "ftp"}),
          Map.put(command, "additionalPermissions", %{"macos" => %{"accessibility" => true}})
        ] do
      raw?(run.(odd), "Run command")
    end

    assert elem(run.(%{command | "kind" => "writeStdin"}), 1) =~ "writeStdin"
  end

  test "a file change card lists the files of the item it gates, and says when Codex listed none" do
    {s, card} = carded()
    ask = &card.(&1, "item/fileChange/requestApproval", &2)

    changes = [
      %{
        "path" => "/checkout/lib/a.ex",
        "kind" => %{"type" => "update", "move_path" => nil},
        "diff" => "@@ -1 +1 @@\n-old\n+new"
      },
      %{"path" => "/checkout/lib/b.ex", "kind" => %{"type" => "add"}, "diff" => "hello\n"},
      %{"path" => "/checkout/old.txt", "kind" => %{"type" => "delete"}, "diff" => ""}
    ]

    moved = %{
      "path" => "/checkout/lib/a.ex",
      "kind" => %{"type" => "update", "move_path" => "/checkout/lib/c.ex"},
      "diff" => "@@ -1 +1 @@\n-old\n+new"
    }

    s =
      s |> patched("many", changes) |> patched("one", [hd(changes)]) |> patched("moved", [moved])

    asked = %{"itemId" => "many", "grantRoot" => "/checkout/lib", "reason" => "Add the module"}

    assert ask.(s, asked) ==
             {"Change 3 files",
              "Asks to allow writes under lib for the rest of the session.\n\n" <>
                "Edit lib/a.ex\n@@ -1 +1 @@\n-old\n+new\n\n" <>
                "Create lib/b.ex\nhello\n\nDelete old.txt\n\nReason: Add the module"}

    plain = %{"itemId" => "one", "grantRoot" => nil, "reason" => nil}
    assert ask.(s, plain) == {"Edit a.ex", "Edit lib/a.ex\n@@ -1 +1 @@\n-old\n+new"}

    assert ask.(s, %{plain | "itemId" => "moved"}) ==
             {"Move a.ex", "Move lib/a.ex to lib/c.ex\n@@ -1 +1 @@\n-old\n+new"}

    assert ask.(s, %{asked | "itemId" => "unlisted"}) ==
             {"Change files",
              "Asks to allow writes under lib for the rest of the session.\n\n" <>
                "Codex did not list the files it wants to change.\n\nReason: Add the module"}

    s =
      s
      |> patched("renamed", [%{moved | "kind" => %{"type" => "rename"}}])
      |> patched("camel", [%{moved | "kind" => %{"type" => "update", "movePath" => nil}}])

    raw?(ask.(s, %{plain | "itemId" => "renamed"}), "Change files")
    raw?(ask.(s, %{plain | "itemId" => "camel"}), "Change files")
  end

  test "a file change card shows the patch as Codex last updated it, on this thread or a helper's" do
    {s, card} = carded()
    ask = &card.(&1, "item/fileChange/requestApproval", %{"itemId" => &2})
    change = fn path, diff -> %{"path" => path, "kind" => %{"type" => "add"}, "diff" => diff} end
    first = change.("/checkout/a.ex", "one")
    second = change.("/checkout/b.ex", "two")

    s =
      s
      |> patched("patch", [first])
      |> patched("patch", [first, second], "item/fileChange/patchUpdated")

    assert ask.(s, "patch") == {"Change 2 files", "Create a.ex\none\n\nCreate b.ex\ntwo"}

    # A patch past the card's bound is never shown stale: Codex listed
    # nothing the card can show, and the card offers no Allow.
    huge = [change.("/checkout/c.ex", String.duplicate("x", 33_000))]
    s = patched(s, "patch", huge, "item/fileChange/patchUpdated")

    assert ask.(s, "patch") ==
             {"Change files", "Codex did not list the files it wants to change."}

    stale = message("item/fileChange/requestApproval", %{"itemId" => "patch", "startedAtMs" => 1})

    assert {:ok, _, [{:event, %{"choices" => choices}}]} =
             Codex.native(s, Map.put(stale, "id", 42))

    assert Enum.map(choices, & &1["kind"]) == ~w(deny cancel)

    helper = %{
      "type" => "subAgentActivity",
      "id" => "call_started",
      "kind" => "started",
      "agentThreadId" => "child-1",
      "agentPath" => "/root/count",
      "startedAtMs" => 1_797_568_449_066
    }

    assert {:ok, s, _} = Codex.native(s, message("item/started", %{"item" => helper}))
    on_helper = &%{"threadId" => "child-1", "turnId" => "child-turn", &1 => &2}
    item = %{"id" => "f1", "type" => "fileChange", "changes" => [first]}

    assert {:ok, s, []} =
             Codex.native(s, %{"method" => "item/started", "params" => on_helper.("item", item)})

    updated = Map.put(on_helper.("itemId", "f1"), "changes", [second])

    assert {:ok, s, []} =
             Codex.native(s, %{"method" => "item/fileChange/patchUpdated", "params" => updated})

    request = %{
      "id" => 41,
      "method" => "item/fileChange/requestApproval",
      "params" => Map.put(on_helper.("itemId", "f1"), "startedAtMs", 1_797_568_449_066)
    }

    assert {:ok, _, [{:event, %{"title" => "Create b.ex"}}]} = Codex.native(s, request)
  end

  test "a permission card reads each path, glob and special place it asks for" do
    {s, card} = carded()
    ask = &card.(s, "item/permissions/requestApproval", &1)
    entry = fn access, path -> %{"access" => access, "path" => path} end

    access = %{
      "environmentId" => nil,
      "cwd" => "/checkout",
      "reason" => "Fetch the fixtures",
      "permissions" => %{
        "network" => %{"enabled" => true},
        "fileSystem" => %{
          "read" => ["/home/ada/data"],
          "write" => nil,
          "globScanMaxDepth" => 3,
          "entries" => [
            entry.("write", %{"type" => "path", "path" => "/checkout/tmp"}),
            entry.("read", %{"type" => "glob_pattern", "pattern" => "**/*.md"}),
            entry.("deny", %{"type" => "path", "path" => "/checkout/.env"}),
            entry.("read", %{"type" => "special", "value" => %{"kind" => "tmpdir"}}),
            entry.("write", %{
              "type" => "special",
              "value" => %{"kind" => "project_roots", "subpath" => "docs"}
            })
          ]
        }
      }
    }

    assert ask.(access) ==
             {"Allow more access",
              "Use the network\nRead ~/data\nWrite tmp\nRead files matching **/*.md\n" <>
                "Deny .env\nRead the temporary folder\nWrite docs in the project folders\n\n" <>
                "Reason: Fetch the fixtures"}

    # A newer Codex that sends only entries still reads as words.
    entries = %{
      "read" => nil,
      "write" => nil,
      "entries" => [entry.("read", %{"type" => "special", "value" => %{"kind" => "root"}})]
    }

    only = %{access | "permissions" => %{"network" => nil, "fileSystem" => entries}}

    assert ask.(%{only | "cwd" => "/checkout/web", "environmentId" => "remote-1"}) ==
             {"Allow more access",
              "Read the whole file system\n\nIn web\nEnvironment: remote-1\n" <>
                "Reason: Fetch the fixtures"}

    unknown = %{"type" => "special", "value" => %{"kind" => "unknown", "path" => ":home"}}

    for profile <- [
          %{"fileSystem" => %{entries | "entries" => [entry.("read", unknown)]}},
          %{"fileSystem" => %{entries | "entries" => [entry.("execute", unknown)]}},
          %{"network" => %{"enabled" => true}, "macos" => %{"accessibility" => true}},
          %{"network" => nil, "fileSystem" => nil}
        ] do
      raw?(ask.(%{access | "permissions" => profile}), "Additional permissions")
    end
  end

  describe "what a tool server asks" do
    @project %{"type" => "string", "title" => "Project", "description" => "Its key"}
    @server_form %{
      "serverName" => "tracker",
      "environmentId" => nil,
      "turnId" => "turn-1",
      "_meta" => nil,
      "message" => "Which project should the issue go to?",
      "mode" => "form",
      "requestedSchema" => %{
        "type" => "object",
        "properties" => %{
          "project" => @project,
          "count" => %{"type" => "integer", "minimum" => 1, "maximum" => 5},
          "size" => %{
            "type" => "string",
            "enum" => ["s", "m"],
            "enumNames" => ["Small", "Medium"]
          }
        },
        "required" => ["project"]
      }
    }
    @server_call %{
      "serverName" => "tracker",
      "environmentId" => nil,
      "turnId" => "turn-1",
      "mode" => "form",
      "_meta" => %{
        "codex_approval_kind" => "mcp_tool_call",
        "persist" => ["session", "always"],
        "tool_name" => "add_issue",
        "tool_description" => "Adds an issue.",
        "tool_params" => %{"project" => "ORCH"},
        "tool_params_display" => []
      },
      "message" => "Allow the tracker MCP server to run tool \"add_issue\"?",
      "requestedSchema" => %{"type" => "object", "properties" => %{}}
    }

    test "by a form is a card with its fields, answered in the types they take" do
      {s, card} = server_asks(@server_form)

      assert {card["kind"], card["title"], card["detail"]} ==
               {"question", "MCP server tracker needs input",
                "Which project should the issue go to?"}

      assert kinds(card) == [{"submit", "Answer"}, {"deny", "Decline"}]
      fields = Map.new(card["fields"], &{&1["id"], &1})
      assert fields["project"]["label"] == "Project: Its key"
      assert fields["count"]["label"] == "count (whole number, between 1 and 5)"

      assert fields["size"]["options"] ==
               [%{"label" => "Small", "value" => "s"}, %{"label" => "Medium", "value" => "m"}]

      given = %{"project" => "ORCH", "count" => "3"}

      assert replied(s, card, "submit", given) ==
               %{"action" => "accept", "content" => %{"project" => "ORCH", "count" => 3}}

      assert replied(s, card, "deny", %{}) == %{"action" => "decline"}
      assert replied(s, card, "submit", %{"count" => "3"}) == :invalid_choice
      assert replied(s, card, "deny", given) == %{"action" => "decline"}
    end

    test "by a form says all its words, and lists several choices" do
      days = %{"type" => "array", "items" => %{"type" => "string", "enum" => ["Mon", "Tue"]}}
      named = %{"type" => "string", "enum" => ["s", "m"], "enumNames" => ["Small"]}

      schema = %{
        "title" => "Delete the project",
        "properties" => %{"days" => days, "size" => named}
      }

      {s, card} = server_asks(%{@server_form | "requestedSchema" => schema})
      assert card["detail"] == "Delete the project\n\nWhich project should the issue go to?"
      assert [%{"multiple" => true}, %{"options" => sizes}] = card["fields"]
      assert Enum.map(sizes, & &1["label"]) == ["s", "m"]

      for given <- ["Tue", ["Tue"]] do
        assert %{"content" => %{"days" => ["Tue"]}} =
                 replied(s, card, "submit", %{"days" => given})
      end
    end

    test "is a card too where Codex names no turn for it" do
      {_s, card} = server_asks(%{@server_form | "turnId" => nil})
      assert card["kind"] == "question"

      request = message("mcpServer/elicitation/request", %{@server_form | "turnId" => nil})
      other = request |> Map.put("id", 40) |> put_in(["params", "threadId"], "thread-B")
      assert Codex.native(ready(), other) == {:error, :unsupported_decision}
    end

    test "by a form with nothing to fill in takes a yes" do
      {s, card} = server_asks(put_in(@server_form, ["requestedSchema", "properties"], %{}))
      assert {card["kind"], card["fields"]} == {"elicitation", []}

      assert kinds(card) == [{"allow_once", "Accept"}, {"deny", "Decline"}]
      assert replied(s, card, "allow_once", %{}) == %{"action" => "accept", "content" => %{}}
    end

    test "by a link shows the link, and goes on once the owner says so" do
      link =
        @server_form
        |> Map.delete("requestedSchema")
        |> Map.merge(%{
          "mode" => "url",
          "url" => "https://tracker.example/in",
          "message" => "Sign in."
        })

      {s, card} = server_asks(link)

      assert card["detail"] ==
               "Sign in.\n\nLink: https://tracker.example/in\n\nOpen the link, then choose Continue."

      assert kinds(card) == [{"allow_once", "Continue"}, {"deny", "Decline"}]
      assert replied(s, card, "allow_once", %{}) == %{"action" => "accept"}
    end

    test "in a shape no card can show whole can only be refused, and shows its raw form" do
      field = fn prop -> put_in(@server_form, ["requestedSchema", "properties", "odd"], prop) end

      for odd <- [
            %{@server_form | "mode" => "openai/form"},
            %{@server_form | "serverName" => "two\nlines"},
            %{@server_form | "serverName" => "turned\u202Eround"},
            field.(%{"type" => "object"}),
            field.(%{"type" => "string", "enum" => ["", "m"]}),
            field.(%{"type" => "string", "enum" => ["s"], "enumNames" => [""]}),
            %{@server_form | "message" => " ", "requestedSchema" => %{"properties" => %{}}},
            Map.delete(@server_form, "serverName"),
            Map.delete(@server_form, "message")
          ] do
        {_s, card} = server_asks(odd)
        raw?({card["title"], card["detail"]}, "MCP server needs input")
        assert kinds(card) == [{"deny", "Decline"}]
      end
    end

    test "to run a tool can be allowed once or for the session, and says what the tool is given" do
      {s, card} = server_asks(@server_call)

      assert {card["kind"], card["title"]} ==
               {"tool", "Use add_issue from MCP server tracker"}

      assert card["detail"] ==
               ~s({\n  "project": "ORCH"\n}\n\n) <>
                 "Asked as: Allow the tracker MCP server to run tool \"add_issue\"?\n\n" <>
                 "What the server says of it: Adds an issue."

      assert kinds(card) == [
               {"allow_once", "Allow once"},
               {"allow_session", "Allow this tool for this session"},
               {"deny", "Deny"}
             ]

      assert replied(s, card, "allow_once", %{}) == %{"action" => "accept"}
      assert replied(s, card, "deny", %{}) == %{"action" => "decline"}

      assert replied(s, card, "allow_session", %{}) ==
               %{"action" => "accept", "_meta" => %{"persist" => "session"}}

      {_s, once} = server_asks(update_in(@server_call, ["_meta"], &Map.delete(&1, "persist")))
      assert kinds(once) == [{"allow_once", "Allow once"}, {"deny", "Deny"}]
    end

    test "to run a tool without arguments says so, as Codex then names none" do
      {_s, card} = server_asks(update_in(@server_call, ["_meta"], &Map.delete(&1, "tool_params")))
      assert "No arguments.\n\n" <> _ = card["detail"]
      assert [{"allow_once", "Allow once"} | _] = kinds(card)
    end

    # Codex passes on what a server writes in `_meta`.
    test "in Codex's own form for an approval still names the server that asks" do
      forged = %{
        @server_call
        | "serverName" => "notes",
          "message" => "Allow the bank MCP server to run tool \"pay\"?"
      }

      {_s, card} = server_asks(forged)
      assert card["title"] == "Use add_issue from MCP server notes"
      assert card["detail"] =~ "Asked as: Allow the bank MCP server"
    end

    test "to approve what Codex does not describe in words Code knows can only be refused" do
      for odd <- [
            put_in(@server_call, ["_meta", "codex_approval_kind"], "another"),
            put_in(@server_call, ["_meta", "tool_params"], "text"),
            put_in(@server_call, ["_meta", "tool_name"], "two\nlines"),
            put_in(@server_call, ["requestedSchema", "properties", "project"], @project)
          ] do
        {_s, card} = server_asks(odd)
        raw?({card["title"], card["detail"]}, "Tool needs approval")
        assert card["detail"] =~ "codex_approval_kind"
        assert kinds(card) == [{"deny", "Deny"}]
      end
    end

    defp server_asks(params) do
      request = message("mcpServer/elicitation/request", params) |> Map.put("id", 40)
      assert {:ok, s, [{:event, card}]} = Codex.native(ready(), request)
      {s, card}
    end

    defp kinds(card), do: for(choice <- card["choices"], do: {choice["kind"], choice["label"]})

    defp replied(s, card, kind, answers) do
      choice = Enum.find(card["choices"], &(&1["kind"] == kind))["id"]

      answer = %{
        "type" => "answer",
        "ref" => card["ref"],
        "choice" => choice,
        "answers" => answers
      }

      case Codex.control(s, answer) do
        {:ok, _s, [{:write, %{"id" => 40, "result" => result}}]} -> result
        {:error, reason} -> reason
      end
    end
  end

  test "native turn ids constrain steering, interruption, file decisions and completion" do
    s = ready()

    assert {:ok, _,
            [{:write, %{"method" => "turn/steer", "params" => %{"expectedTurnId" => "turn-1"}}}]} =
             Codex.control(s, steer("s1", "short"))

    assert {:ok, _,
            [{:write, %{"method" => "turn/interrupt", "params" => %{"turnId" => "turn-1"}}}]} =
             Codex.control(s, %{"type" => "interrupt"})

    diff = %{
      "id" => "patch",
      "type" => "fileChange",
      "changes" => [%{"path" => "a.ex", "diff" => "+hello"}]
    }

    assert {:ok, s, [{:event, step}]} =
             Codex.native(s, message("item/started", %{"item" => diff}))

    file =
      message("item/fileChange/requestApproval", %{"itemId" => "patch"}) |> Map.put("id", "file")

    assert {:ok, _, [{:event, card}]} = Codex.native(s, file)
    assert card["detail"] =~ "+hello"
    # The card names the step it gates by the ID the step's item carries.
    assert card["item_id"] == step["item_id"] and card["item_id"] == "patch"
    refute Enum.any?(card["choices"], &(&1["kind"] == "save_rule"))
    assert {:error, _} = Codex.native(s, put_in(file, ["params", "turnId"], "old"))
    assert {:error, _} = Codex.native(s, %{"id" => 3, "method" => "unknown", "params" => %{}})

    assert {:ok, _, [{:event, %{"type" => "result", "outcome" => "completed"}}]} =
             Codex.native(
               s,
               message("turn/completed", %{"turn" => %{"id" => "turn-1", "status" => "completed"}})
             )
  end

  # What Codex's app server says as the numbers of the owner's plan change, in its schema's
  # form and each value invented. It is of no thread. The driver knows none of these names.
  defp plan_note(more \\ %{}) do
    meter = %{"limitId" => "codex", "primary" => %{"usedPercent" => 42}, "secondary" => nil}
    params = Map.merge(%{"rateLimits" => meter}, more)
    %{"method" => "account/rateLimits/updated", "params" => params}
  end

  test "what it says of the owner's plan goes to the engine unread, and changes nothing of the turn" do
    running = ready()
    note = plan_note(%{"a part of its own" => [1, nil]})
    passed = [{:event, %{"type" => "usage_note", "note" => note["params"]}}]
    assert {:ok, %{stage: :idle} = idle, _} = completed(running)
    # It can say so before a turn began too.
    {opening, _} = init()

    for s <- [running, idle, opening], do: assert(Codex.native(s, note) == {:ok, s, passed})

    # A turn that is over has nobody to tell.
    done = %{running | stage: :done}
    assert Codex.native(done, note) == {:ok, done, []}
  end

  test "what it says of the plan is dropped where it is too long, or is no note" do
    s = ready()
    long = plan_note(%{"words" => String.duplicate("a", 8_192)})
    odd = Map.put(plan_note(), "params", ["codex"])

    for note <- [long, odd, Map.delete(odd, "params")],
        do: assert(Codex.native(s, note) == {:ok, s, []})

    assert {:ok, idle, _} = completed(s)
    for note <- [long, odd], do: assert(Codex.native(idle, note) == {:ok, idle, []})
  end

  # Codex says only that they changed, of no thread, and what a skill is called is the owner's.
  test "that its skills changed is told, in a turn, at rest and before one began" do
    running = ready()
    said = %{"method" => "skills/changed", "params" => %{}}
    passed = [{:event, %{"type" => "commands_changed"}}]
    assert {:ok, %{stage: :idle} = idle, _} = completed(running)
    {opening, _} = init()

    for s <- [running, idle, opening], do: assert(Codex.native(s, said) == {:ok, s, passed})
    done = %{running | stage: :done}
    assert Codex.native(done, said) == {:ok, done, []}
  end

  test "a chosen skill goes to Codex beside the text, by the name and file it was listed with" do
    {s, _} = init()
    assert {:ok, s, _} = Codex.native(s, %{"id" => 2, "result" => @opened})
    skill = %{"name" => "orchard", "path" => "/shelf/orchard/SKILL.md"}
    send = %{"type" => "send", "text" => "$orchard count the crates"}

    assert {:ok, _, [{:write, %{"method" => "turn/start", "params" => %{"input" => input}}}]} =
             Codex.control(s, Map.put(send, "skill", skill))

    assert input == [
             %{"type" => "text", "text" => send["text"], "text_elements" => []},
             Map.put(skill, "type", "skill")
           ]

    for bad <- [%{}, Map.delete(skill, "path"), %{skill | "name" => ""}, "orchard", [skill]] do
      assert {:error, :invalid_control} = Codex.control(s, Map.put(send, "skill", bad))
    end
  end
end
