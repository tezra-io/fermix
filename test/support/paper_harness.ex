defmodule FermixTestSupport.PaperHarness do
  @moduledoc """
  A coding harness that no computer has. It stands for the next one: whatever
  Code does for it, it does from what this module answers, because nothing else
  in the tree knows its name.

  `config/test.exs` puts it on the list of known harnesses
  (`FermixCore.Coding.Harnesses`), so every check and label meets it. A listing
  shows it only to a test that asks, with `harnesses: [..., #{inspect(__MODULE__)}]`.
  """

  @behaviour FermixCore.Coding.Harness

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
end
