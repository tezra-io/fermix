defmodule FermixTestSupport.PaperHarness do
  @moduledoc """
  A coding harness that no computer has. It stands for the next one: whatever
  Code does for it, it does from what this module answers, because nothing else
  in the tree knows its name. It lists no sessions of its own: the ones Code has of it
  are those Fermix started. `FermixTestSupport.PencilHarness` is one that lists its own.

  `config/test.exs` puts it on the list of known harnesses
  (`FermixCore.Coding.Harnesses`), so every check and label meets it. A listing
  shows it only to a test that asks, with `harnesses: [..., #{inspect(__MODULE__)}]`.
  """

  @behaviour FermixCore.Coding.Harness

  alias FermixCore.Coding.Executor.Native

  @impl true
  def name, do: "paper"

  @impl true
  def label, do: "Paper Harness"

  @impl true
  def short_label, do: "Paper"

  @impl true
  def login_command, do: "paper login"

  @impl true
  def sign_in_stores(home), do: [Path.join(home, ".paper")]

  @impl true
  def profile do
    %{
      program: "paper",
      folder: ".paper",
      folder_env: "PAPER_HOME",
      folder_option: :paper_home,
      folder_set: nil,
      sessions: "sheets",
      live: nil,
      sign_in_file: "token",
      sign_in_also: nil,
      settings: [{:folder, "paper.toml"}, {:system, "etc/paper/paper.toml"}]
    }
  end

  @impl true
  def sign_in_state(folder) do
    if File.regular?(Path.join(folder, "token")), do: :authenticated, else: :absent
  end

  # `paper who` says whose account it is, and nothing where nobody is signed in.
  @impl true
  def account(program, opts) do
    with {:ok, spec} <- Native.setup(name(), program, ["who"], opts),
         {:ok, %{exit: 0, stdout: said}} <- Native.run(spec, opts) do
      {:ok, who(String.trim(said))}
    else
      {:error, reason} -> {:error, {"who", reason}}
      _ -> {:error, {"who", :unreadable_answer}}
    end
  end

  defp who(""), do: :signed_out

  defp who(email) do
    %{
      billing: :subscription,
      user: email,
      workspace: nil,
      name: nil,
      email: email,
      expires: nil
    }
  end
end
