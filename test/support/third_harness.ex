defmodule FermixTestSupport.ThirdHarness do
  @moduledoc """
  A computer with a script in the place of the program of `FermixTestSupport.PaperHarness`
  and `FermixTestSupport.PencilHarness`, so that what an app asks of one goes all the way to
  the program as it does for the harnesses Fermix ships: its version, its account, the menus
  and the launch.
  """
  import ExUnit.Assertions
  import FermixTestSupport.CodingDriver, only: [request: 3]

  alias FermixCore.Coding.Home.Service

  # What the program answers before a turn. Only Paper is asked what is left of its plan, and
  # only Pencil what is in its case.
  @answers ~S"""
  case "${1-}" in
    --version) echo "a program 3.1.4"; exit 0 ;;
    who) echo "folder@example.test"; exit 0 ;;
    left) cat "$HOME/left"; exit 0 ;;
    case) cat "$HOME/case.json"; exit 0 ;;
  esac
  """

  @pencils %{
    "side" => "front",
    "pencils" => [
      %{"grade" => "2H", "name" => "Hard", "pressures" => ["light", "firm"], "first" => true},
      %{"grade" => "8B", "name" => "Soft", "pressures" => ["light"]}
    ]
  }

  @account %{
    billing: :subscription,
    user: "someone",
    workspace: nil,
    name: nil,
    email: nil,
    expires: nil
  }

  @doc """
  The scope `s` with `script` as the program in the folder `home`, in place of one it had
  there. `more` is for the harness's own callbacks, and `left:` is what Paper's program says
  of its day's paper.
  """
  @spec computer(map(), Path.t(), String.t(), keyword()) :: map()
  def computer(s, home, script, more \\ []) when is_binary(home) and is_binary(script) do
    cli = path(home)
    # Under its own name at once, so one that still runs reads on in its own file.
    new = "#{cli}-#{System.unique_integer([:positive])}"
    File.write!(new, "#!/bin/sh\nset -eu\n" <> @answers <> script)
    File.chmod!(new, 0o755)
    File.rename!(new, cli)
    File.write!(Path.join(home, "case.json"), Jason.encode!(@pencils))
    {left, more} = Keyword.pop(more, :left, "80")
    File.write!(Path.join(home, "left"), left <> "\n")

    vendor = [
      home: home,
      path: "/usr/bin:/bin",
      user: "someone",
      system_root: home,
      find_executable: fn _name -> cli end,
      pencil_account: @account
    ]

    opts = s.opts |> Keyword.drop([:prepare, :check]) |> Keyword.put(:vendor_opts, vendor ++ more)
    %{s | opts: opts}
  end

  @doc "Where the program is, in the folder `home`."
  @spec path(Path.t()) :: Path.t()
  def path(home) when is_binary(home), do: Path.join(home, "third-harness")

  @doc "The menus an app shows for `fields`, a folder and a harness or one of their sessions."
  @spec options!(map(), map()) :: map()
  def options!(s, fields) when is_map(fields) do
    ask = Map.take(fields, ~w(task_id folder_id agent))
    assert {:ok, view} = Service.call(s, request(s, "options", ask))
    view
  end

  @doc """
  The fields of a Send with what `view` offers for them: its revision, and the first
  permissions where none are chosen yet, as an owner has to.
  """
  @spec chosen(map(), map()) :: map()
  def chosen(fields, view) when is_map(fields) and is_map(view) do
    fields = Map.put(fields, "policy_revision", view["policy_revision"])

    case view do
      %{"selected_permission_id" => nil, "permissions" => [%{"id" => first} | _]} ->
        Map.put_new(fields, "permission_id", first)

      _none_to_choose ->
        fields
    end
  end
end
