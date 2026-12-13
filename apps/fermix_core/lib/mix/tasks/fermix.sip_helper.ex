defmodule Mix.Tasks.Fermix.SipHelper do
  @shortdoc "Installs this host's pinned fermix-sip phone helper into the source checkout"

  @moduledoc """
  Installs the pinned `fermix-sip` phone helper for this host into the source
  checkout, so a development daemon can place a phone call on Grok (M108):

      mix fermix.sip_helper

  Release builds carry the helper; a checkout has none until this runs, and
  its phone calls on Grok read Needs setup, naming the helper. It puts the
  host's pinned helper at `apps/fermix_core/priv/sip_helper/bin/fermix-sip` and
  its third-party notices beside `bin/` at `THIRD-PARTY-NOTICES.txt` (git
  ignores both) through `FermixCore.Release.SipHelper.place/3`: a file already
  there with its pinned digest is kept, anything else is fetched once from the
  pinned release and checked against the pin. Nothing else installs them.
  """

  use Mix.Task

  alias FermixCore.Release.SipHelper
  alias Mix.Tasks.Fermix.PinnedHelper, as: PinnedHelperTask

  @impl Mix.Task
  def run(args) do
    # Compiled code only: the task starts no application of this project.
    Mix.Task.run("compile")
    execute(args)
  end

  @doc false
  # `opts` stand in for the host and the tree in tests, as
  # `Mix.Tasks.Fermix.PinnedHelper.execute/4` takes them.
  @spec execute([String.t()], keyword()) :: :ok
  def execute(args, opts \\ []) when is_list(args) and is_list(opts) do
    PinnedHelperTask.execute(SipHelper.helper(), Mix.Task.task_name(__MODULE__), args, opts)
  end

  @doc false
  @spec default_priv_dir() :: Path.t()
  def default_priv_dir, do: SipHelper.source_priv_dir()
end
