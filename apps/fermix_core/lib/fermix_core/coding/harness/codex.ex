defmodule FermixCore.Coding.Harness.Codex do
  @moduledoc "Codex, OpenAI's coding harness (`FermixCore.Coding.Harness`)."

  @behaviour FermixCore.Coding.Harness

  alias FermixCore.Harness.Identity

  @impl true
  def name, do: "codex"

  @impl true
  def label, do: "Codex"

  @impl true
  def short_label, do: "Codex"

  @impl true
  def login_command, do: "codex login"

  # Codex keeps nothing in its folder that an owner asks a task to edit, so the
  # folder is protected whole, and so is the one `CODEX_HOME` names.
  @impl true
  def sign_in_stores(home) when is_binary(home),
    do: [Path.join(home, ".codex") | List.wrap(Identity.vendor_config_dir(name()))]
end
