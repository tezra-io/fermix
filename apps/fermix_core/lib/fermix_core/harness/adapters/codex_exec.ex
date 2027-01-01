defmodule FermixCore.Harness.Adapters.CodexExec do
  @moduledoc """
  Codex: `codex exec --json` (design §5.1).

  Renders `codex exec --json --skip-git-repo-check -C <cwd> [params] -o <slot>
  <prompt>` — or, when `resume` is set, `codex exec resume <thread_id> --json
  --skip-git-repo-check [params] -o <slot> <prompt>`. Verified against codex-cli
  0.144.4 `codex exec --help` / `codex exec resume --help`.

  Schema'd params: `model`, `effort` (rendered as `-c model_reasoning_effort=<v>`),
  `sandbox` (`-s`, or `-c sandbox_mode=<v>` on a resume), `add_dirs`,
  `ephemeral`, `profile`, `images`, `output_schema`, `resume`. `ephemeral`
  writes no session files, so it forces `resumable: false` and is rejected with
  `resume`. A `model` must be an id the signed-in account's Codex lists
  (`Vendors.codex_models/1`): Codex refuses any other only once it has started, so
  the caller would learn it from a failed run instead of the tool's answer.

  The `resume` subcommand accepts none of `-C`/`-s`/`--add-dir`/`-p` (verified —
  clap answers `-s` with "unexpected argument"), but a missing *flag* is not a
  missing *capability*, and the difference decides whether a param is refused or
  translated:

    * `sandbox` **is** honored on a resume, as `-c sandbox_mode=<v>` — a typed
      config override the resume head does accept. Verified live against codex-cli
      0.145.0: a resumed turn inherits the thread's recorded policy (a resume with
      no override kept `workspace-write` where the flagless default is
      `read-only`), and the override beats that inheritance (`sandbox_mode=read-only`
      on the same thread landed `read-only`). So it is only *needed* to change
      posture mid-thread — which is exactly when refusing it costs the caller a
      turn for nothing.
    * `add_dirs` and `profile` are still refused, each for its own reason.
      `-c profile=` is rejected by codex outright ("legacy `profile` config is no
      longer supported"), and the config analogue of `--add-dir`,
      `sandbox_workspace_write.writable_roots`, **replaces** the operator's
      configured list where the flag adds to it — honoring it that way could
      silently narrow a sandbox Fermix cannot read in order to merge.
  """

  @behaviour FermixCore.Harness.Adapter

  alias FermixCore.Harness.Adapter
  alias FermixCore.Harness.Vendors

  @cli "codex"

  # See `head_argv/2`: always rendered, on both the base and resume heads (both
  # accept it, verified).
  @skip_git_repo_check "--skip-git-repo-check"

  # `codex exec --json` says why a turn failed only in words: no event carries
  # a structured failure, as the app-server's `codexErrorInfo` does for an
  # interactive Code turn. So these words are this mode's one source of the
  # type (M98 D10): Codex's words on `turn.failed` when it cannot sign in,
  # from the codex-cli 0.166.0 binary and captured runs (fixtures
  # `codex_0_166_0_*.jsonl`). Every refresh failure ends on one of the first
  # two, and a run with no sign-in at all gets the API's 401 for a request
  # that carried no credential. "Not logged in" is `codex login status`'s
  # wording, never `codex exec`'s. Words that match none type nothing, so a
  # reworded CLI goes quiet, never wrong.
  @signed_out_phrases [
    "Please log out and sign in again",
    "logged out or signed in to another account. Please sign in again",
    "Missing bearer or basic authentication in header"
  ]

  # Codex reasoning-effort is a model config override with no fixed CLI enum;
  # sandbox has a documented closed vocabulary.
  @sandbox_modes ~w(read-only workspace-write danger-full-access)

  @arguments [
    sandbox: %{
      type: "string",
      enum: ["read-only", "workspace-write"],
      description:
        "Sandbox mode. Omit to use the operator's configured posture. `workspace-write` " <>
          "writes freely inside the admitted directories without prompting."
    },
    add_dirs: %{
      type: "array",
      items: %{type: "string"},
      description: "Extra writable directories (each --add-dir; also locked)."
    },
    ephemeral: %{type: "boolean", description: "Write no session files (not resumable)."},
    profile: %{type: "string", description: "Named profile."},
    images: %{
      type: "array",
      items: %{type: "string"},
      description: "Image file paths to attach (each -i)."
    },
    output_schema: %{type: "string", description: "Path to a JSON output-schema file."}
  ]
  @known_params [:model, :effort, :resume | Keyword.keys(@arguments)]

  # No expression on `codex exec resume` — not even a config one (see the
  # moduledoc: `profile` is rejected outright there, and `writable_roots` replaces
  # rather than adds). `sandbox` is absent from this list on purpose: its flag is
  # rejected on resume but its config form is honored, so it is translated in
  # `sandbox_args/1` rather than refused.
  @resume_incompatible ~w(add_dirs profile)a

  @impl true
  @spec vendor() :: String.t()
  def vendor, do: "codex"

  @impl true
  @spec arguments() :: [{atom(), map()}]
  def arguments, do: @arguments

  @impl true
  @spec plan(map(), map()) :: {:ok, Adapter.plan()} | {:error, term()}
  def plan(params, ctx) when is_map(params) and is_map(ctx) do
    with :ok <- reject_unknown(params),
         {:ok, cwd} <- fetch_cwd(ctx),
         {:ok, binary} <- Adapter.resolve_binary(@cli, ctx),
         {:ok, base_argv, resumable} <- head_argv(params, cwd),
         {:ok, opt_args, lock_roots} <- option_args(params, ctx) do
      {:ok,
       %{
         binary: binary,
         argv: base_argv ++ opt_args ++ ["-o", :output_file, :prompt],
         cwd: cwd,
         extra_lock_roots: lock_roots,
         resumable: resumable,
         env_names: []
       }}
    end
  end

  @impl true
  @spec terminal?(map()) :: boolean()
  def terminal?(%{"type" => type}) when type in ["turn.completed", "turn.failed"], do: true
  def terminal?(_event), do: false

  @impl true
  @spec extract(map()) :: map()
  def extract(%{"type" => "thread.started", "thread_id" => id}) when is_binary(id),
    do: %{vendor_session_id: id}

  def extract(%{"type" => "turn.completed", "usage" => usage}) when is_map(usage),
    do: %{usage: usage}

  def extract(%{
        "type" => "item.completed",
        "item" => %{"type" => "agent_message", "text" => text}
      })
      when is_binary(text),
      do: %{result_text: text, phase: "agent_message"}

  def extract(%{"type" => "item." <> _stage, "item" => %{"type" => item_type}})
      when is_binary(item_type),
      do: %{phase: item_type}

  # Codex says why a turn failed only here, and writes no `-o` result for it.
  # Older Codex nests the API's error as JSON inside the message; the sentence
  # inside is what the owner reads.
  def extract(%{"type" => "turn.failed", "error" => %{"message" => message}})
      when is_binary(message) and message != "" do
    sentence = failure_sentence(message)

    if String.contains?(sentence, @signed_out_phrases),
      do: %{failure_text: sentence, failure: "signed_out"},
      else: %{failure_text: sentence}
  end

  def extract(_event), do: %{}

  defp failure_sentence(message) do
    case Jason.decode(message) do
      {:ok, %{"error" => %{"message" => inner}}} when is_binary(inner) and inner != "" -> inner
      _plain_text -> message
    end
  end

  @impl true
  @spec resume_hint(map()) :: String.t() | nil
  def resume_hint(row) when is_map(row) do
    case {Map.get(row, :resumable), Map.get(row, :vendor_session_id), Map.get(row, :cwd)} do
      {false, _sid, _cwd} ->
        nil

      {_resumable, sid, cwd} when is_binary(sid) and is_binary(cwd) ->
        "cd #{cwd} && codex exec resume #{sid} --json"

      _incomplete ->
        nil
    end
  end

  # `codex exec [--json -C <cwd>]` vs `codex exec resume <thread_id> --json`, both
  # carrying `--skip-git-repo-check`.
  #
  # The flag is UNCONDITIONAL (design §23.5, owner decision): `codex exec` refuses
  # a non-git cwd ("Not inside a trusted directory…"), which killed every run in a
  # brand-new project in ~250 ms with the cause buried as a bare exit_1. This is
  # not a bypass — the flag exists because codex cannot tell whether a directory is
  # trusted, whereas this cwd has already passed Fermix's sandbox working-dir
  # enforcement (a granted root, or the workspace root under strict mode). That
  # gate always runs before spawn, so there is one code path and no branch.
  defp head_argv(params, cwd) do
    case Map.fetch(params, :resume) do
      :error -> {:ok, base_head(cwd), not Map.get(params, :ephemeral, false)}
      {:ok, thread_id} -> resume_head(params, thread_id)
    end
  end

  defp base_head(cwd), do: ["exec", "--json", @skip_git_repo_check, "-C", cwd]

  defp resume_head(params, thread_id) when is_binary(thread_id) and thread_id != "" do
    cond do
      Map.get(params, :ephemeral, false) ->
        {:error, :ephemeral_not_resumable}

      (conflict = resume_conflict(params)) != nil ->
        {:error, {:param_not_supported_with_resume, conflict}}

      true ->
        {:ok, ["exec", "resume", thread_id, "--json", @skip_git_repo_check], true}
    end
  end

  defp resume_head(_params, _thread_id), do: {:error, {:invalid_param, :resume}}

  defp resume_conflict(params), do: Enum.find(@resume_incompatible, &Map.has_key?(params, &1))

  # Rendered in a fixed order for deterministic argv. `resume` never reaches
  # here as an option (it is consumed by head_argv); the resume-incompatible
  # params were already rejected above, so they are simply absent under resume.
  defp option_args(params, ctx) do
    with {:ok, model} <- model_args(params, ctx),
         {:ok, effort} <- effort_args(params),
         {:ok, sandbox} <- sandbox_args(params),
         {:ok, profile} <- profile_args(params),
         {:ok, add_dirs, lock_roots} <- add_dir_args(params, ctx),
         {:ok, images} <- image_args(params, ctx),
         {:ok, schema} <- output_schema_args(params, ctx) do
      ephemeral = if Map.get(params, :ephemeral, false), do: ["--ephemeral"], else: []

      {:ok, model ++ effort ++ sandbox ++ profile ++ add_dirs ++ images ++ schema ++ ephemeral,
       lock_roots}
    end
  end

  defp model_args(%{model: model}, ctx) when is_binary(model) and model != "" do
    with {:ok, models} <- Vendors.codex_models(codex_home: Map.get(ctx, :codex_home)),
         :ok <- listed_model(model, models),
         do: {:ok, ["-m", model]}
  end

  defp model_args(%{model: bad}, _ctx), do: {:error, {:invalid_param, :model, bad}}
  defp model_args(_params, _ctx), do: {:ok, []}

  # The refusal names the ids Codex lists with the names it shows, so a caller
  # holding a display name ("Daybreak Blue") can find its id.
  defp listed_model(model, models) do
    if Enum.any?(models, &(&1.id == model)) do
      :ok
    else
      listed = for %{listed?: true} = listed <- models, do: {listed.id, listed.name}
      {:error, {:unknown_codex_model, model, listed}}
    end
  end

  defp effort_args(%{effort: effort}) when is_binary(effort) and effort != "",
    do: {:ok, ["-c", "model_reasoning_effort=" <> effort]}

  defp effort_args(%{effort: bad}), do: {:error, {:invalid_param, :effort, bad}}
  defp effort_args(_params), do: {:ok, []}

  # The resume clause comes first: the resume head rejects `-s`, so the same
  # posture rides the config override it does accept (moduledoc for the live
  # verification). One posture, two spellings — not two code paths.
  defp sandbox_args(%{sandbox: sandbox, resume: _thread_id}) when sandbox in @sandbox_modes,
    do: {:ok, ["-c", "sandbox_mode=" <> sandbox]}

  defp sandbox_args(%{sandbox: sandbox}) when sandbox in @sandbox_modes,
    do: {:ok, ["-s", sandbox]}

  defp sandbox_args(%{sandbox: bad}), do: {:error, {:invalid_sandbox, bad}}
  defp sandbox_args(_params), do: {:ok, []}

  defp profile_args(%{profile: profile}) when is_binary(profile) and profile != "",
    do: {:ok, ["-p", profile]}

  defp profile_args(%{profile: bad}), do: {:error, {:invalid_param, :profile, bad}}
  defp profile_args(_params), do: {:ok, []}

  defp add_dir_args(%{add_dirs: dirs}, ctx) do
    case Adapter.write_paths(:add_dirs, dirs, ctx) do
      {:ok, resolved} -> {:ok, Enum.flat_map(resolved, &["--add-dir", &1]), resolved}
      {:error, reason} -> {:error, reason}
    end
  end

  defp add_dir_args(_params, _ctx), do: {:ok, [], []}

  defp image_args(%{images: images}, ctx) do
    case Adapter.read_paths(:images, images, ctx) do
      {:ok, resolved} -> {:ok, Enum.flat_map(resolved, &["-i", &1])}
      {:error, reason} -> {:error, reason}
    end
  end

  defp image_args(_params, _ctx), do: {:ok, []}

  defp output_schema_args(%{output_schema: path}, ctx) when is_binary(path) do
    case Adapter.read_path(:output_schema, path, ctx) do
      {:ok, resolved} -> {:ok, ["--output-schema", resolved]}
      {:error, reason} -> {:error, reason}
    end
  end

  defp output_schema_args(%{output_schema: bad}, _ctx),
    do: {:error, {:invalid_param, :output_schema, bad}}

  defp output_schema_args(_params, _ctx), do: {:ok, []}

  defp reject_unknown(params) do
    case Enum.find(Map.keys(params), &(&1 not in @known_params)) do
      nil -> :ok
      key -> {:error, {:unknown_param, key}}
    end
  end

  defp fetch_cwd(ctx) do
    case Map.get(ctx, :cwd) do
      cwd when is_binary(cwd) and cwd != "" -> {:ok, cwd}
      _missing -> {:error, :missing_cwd}
    end
  end
end
