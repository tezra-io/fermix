defmodule FermixCore.Release.IrohHelper do
  @moduledoc """
  Puts the pinned `fermix-iroh` helper, which "Reach from anywhere" runs, into
  a release tree (M62 stage 5): at `<priv>/iroh_helper/bin/fermix-iroh`, or
  `<priv>/iroh_helper/bin/Fermix Network` on a Mac, with its third-party
  notices at `<priv>/iroh_helper/THIRD-PARTY-NOTICES.txt`, from
  `priv/iroh_helper/PIN.json`, which `scripts/release/pin_iroh_helper.py` alone
  writes.

  How a helper is placed, kept and refused is `Release.PinnedHelper`'s; this
  module names the helper. It is a Burrito step (`execute/1`), the app
  engine's release step (`place_in_release/2`) and what
  `mix fermix.iroh_helper` places in a checkout (`place/3`).
  """

  alias FermixCore.Release.PinnedHelper

  # The helper runs as its own responsible process, so macOS asks "Allow ... to
  # find devices on local networks?" with this file's name, and lists it under
  # that name in System Settings. macOS reads no other name (one in an embedded
  # Info.plist or a wrapping app bundle changes nothing), and cuts this one after
  # 15 characters. The answer is kept under the signing identifier, which stays
  # `fermix-iroh`, so whoever answered before is not asked again.
  @helper %{name: "fermix-iroh", dir: "iroh_helper", mac_file: "Fermix Network"}

  @doc "The source tree's `fermix_core` priv, where a checkout's helper lives."
  @spec source_priv_dir() :: Path.t()
  def source_priv_dir, do: PinnedHelper.source_priv_dir()

  @doc "The checked-in pin the release steps read by default."
  @spec pin_path() :: Path.t()
  def pin_path, do: PinnedHelper.pin_path(@helper)

  @doc "The helper this module places, as `Release.PinnedHelper` takes it."
  @spec helper() :: PinnedHelper.helper()
  def helper, do: @helper

  @doc "Where the running release, or checkout, carries the helper on this system."
  @spec installed_path({atom(), atom()}) :: Path.t()
  def installed_path(os_type \\ :os.type())
  def installed_path({:unix, :darwin}), do: installed_file(@helper.mac_file)
  def installed_path({_family, _name}), do: installed_file(@helper.name)

  defp installed_file(file),
    do: Application.app_dir(:fermix_core, Path.join(["priv", @helper.dir, "bin", file]))

  @doc "Reads and checks a pin, as `PinnedHelper.read_pin!/2` does."
  @spec read_pin!(Path.t()) :: map()
  def read_pin!(path \\ pin_path()) when is_binary(path),
    do: PinnedHelper.read_pin!(@helper, path)

  @doc "Places `target`'s pinned helper and its notices, as `PinnedHelper.place/4` does."
  @spec place(atom() | String.t(), Path.t(), keyword()) :: PinnedHelper.outcome()
  def place(target, priv_dir, opts \\ []), do: PinnedHelper.place(@helper, target, priv_dir, opts)

  @doc "Fetches one asset exactly as served, once, as `PinnedHelper.fetch/2` does."
  @spec fetch(String.t(), keyword()) :: {:ok, binary()} | {:error, term()}
  def fetch(url, req_options \\ []), do: PinnedHelper.fetch(url, req_options)

  @doc "Burrito's step entry point, run after the patch phase."
  @spec execute(map()) :: map()
  def execute(context) when is_map(context), do: run(context, [])

  @doc "The Burrito step with `place/3`'s options, as `PinnedHelper.run/3` does."
  @spec run(map(), keyword()) :: map()
  def run(context, opts), do: PinnedHelper.run(@helper, context, opts)

  @doc "The app engine's release step, as `PinnedHelper.place_in_release/3` does."
  @spec place_in_release(map(), keyword()) :: map()
  def place_in_release(release, opts \\ []),
    do: PinnedHelper.place_in_release(@helper, release, opts)
end
