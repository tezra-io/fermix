defmodule FermixCore.Coding.Harness do
  @moduledoc """
  What Code asks a coding harness: the program whose sessions Fermix opens,
  such as Codex or Claude Code.

  A harness is one module that answers these questions, and one line in
  `FermixCore.Coding.Harnesses`. Deleting both removes it.

  ## The rules

    * Shared code asks. It takes a session's name, gets the harness from
      `Harnesses`, and does what the answer says. It never compares a name, so
      a new harness needs no new clause in it. `harness_names_test.exs` counts
      the lines that still name one, and its count only goes down.
    * One callback is one question. It says what the harness can do or where it
      keeps something, never which screen or store wants to know. Its `@doc` is
      that question.
    * The harness module is the door to everything of its own. A module that
      speaks one program's protocol or reads its files keeps that program's name
      (`ClaudeHost`, `CodexRPC`), and shared code reaches it through a callback.
    * A callback every harness must answer is required. One that only some can
      answer is optional, and a harness without it does not offer the thing.
      `Harnesses.can?/2` is the one way to ask whether it does. What offers the
      thing and what does it both ask there, so a harness that cannot is offered
      nothing, and a request for it is refused with the words an app already
      knows.
    * The helpers that find a program, its folder and its files
      (`FermixCore.Harness.Vendors`, `FermixCore.Harness.Identity`) serve the runs
      that are started once too. They take a harness's name and read the rest from
      its `c:profile/0`, so a harness says where its things are and never looks for
      them itself.
    * A callback answers from what it is given and keeps nothing. Options, where
      it takes them, come last and are the ones its caller was given, so a test
      can stand in for the program.
    * A store asks from inside its own writer, for a name, so a harness module
      never calls a store.
    * A name on no list fails loudly (`Harnesses.fetch!/1`), except where a
      name comes from outside this engine: a request, a file or another
      computer is checked with `Harnesses.member?/1` and refused.
  """

  @typedoc """
  What its program is called and where its files are:

    * `program`: the program's name on `PATH`.
    * `folder`: its config folder, as it is called in the owner's home folder.
    * `folder_env`: the variable that moves that folder. It is given to the
      program only where something moved it.
    * `folder_option`: what a caller's options call a folder of their own, which
      goes before every other.
    * `folder_set`: the folder the owner's settings name, nil for none.
    * `sessions`: the one folder in it that holds its sessions, nil where they are
      in the config folder itself.
    * `sign_in_file`: the file in it that holds the sign-in.
    * `sign_in_also`: the file in it that can change whose sign-in is used, nil
      where the sign-in file alone decides it, so that what was found of an account
      holds while that file is as it was.
    * `settings`: the files its models, permission modes, effort and policy come
      from, whether or not they are there, so that one that appears is a change. A
      file it rewrites in ordinary use is not among them.
  """
  @type profile :: %{
          program: String.t(),
          folder: String.t(),
          folder_env: String.t(),
          folder_option: atom(),
          folder_set: Path.t() | nil,
          sessions: String.t() | nil,
          sign_in_file: String.t(),
          sign_in_also: String.t() | nil,
          settings: [settings_file()]
        }

  @typedoc """
  A file of its config folder, one of the machine's (from the system's root), every
  `.json` in a folder of the machine's, or a macOS configuration profile's settings.
  """
  @type settings_file ::
          {:folder, String.t()}
          | {:system, String.t()}
          | {:system_folder, String.t()}
          | {:preferences, String.t()}

  @typedoc """
  Whose sign-in it is, as its program says. `user` and `workspace` tell one account
  from another and are never shown; `name` and `email` are what a label is made of.
  `:unverified` is an answer that does not say.
  """
  @type account ::
          :signed_out
          | :unverified
          | %{
              billing: :subscription | :api | :unknown,
              user: String.t() | nil,
              workspace: String.t() | nil,
              name: String.t() | nil,
              email: String.t() | nil,
              expires: String.t() | integer() | nil
            }

  @typedoc """
  A sign-in that waits for the owner: what the app is `given`, the `stream` that
  `{:cancel_login, stream}` ends, and `takes`, which is given the answer their
  browser came back with. That is nil where no browser's answer is awaited, refuses
  one that answers another sign-in, and else answers the work of passing it on.
  """
  @type challenge :: %{
          given: map(),
          stream: reference(),
          takes: (String.t() -> {:ok, (-> :ok | {:error, String.t()})} | {:error, atom()}) | nil
        }

  @doc """
  What is it called in the store and in every message? It is kept with each
  session, so it never changes.
  """
  @callback name() :: String.t()

  @doc "What do people call it? This is the name on every screen."
  @callback label() :: String.t()

  @doc "What is it called in the middle of a sentence, where its whole name is too long?"
  @callback short_label() :: String.t()

  @doc "What does the owner run in a terminal to sign in to it?"
  @callback login_command() :: String.t()

  @doc """
  Which files and folders hold its sign-in, for the account whose home folder is
  `home`? The answer is every place it may keep one, there or not, and no task
  that Fermix runs may read or change them (`FermixCore.Sandbox.PathPolicy`). A
  folder the owner moved it to is found as a run finds it
  (`FermixCore.Harness.Identity`), so what is protected is what a run reads.
  """
  @callback sign_in_stores(home :: Path.t()) :: [Path.t(), ...]

  @doc "What is its program called, and where are its files?"
  @callback profile() :: profile()

  @doc """
  What do its files say of its sign-in, with nothing started? `folder` is its config
  folder. `:unverified` is a folder in use whose sign-in is kept elsewhere.
  """
  @callback sign_in_state(folder :: Path.t()) :: :authenticated | :unverified | :absent

  @doc """
  Who is signed in to it, as `program` says? A question that failed answers the step
  it failed at and why, in Fermix's own terms: no account data and none of the
  program's output.
  """
  @callback account(program :: Path.t(), opts :: keyword()) ::
              {:ok, account()} | {:error, {step :: String.t(), reason :: term()}}

  @doc """
  How does an app sign it in? By `opts[:method]`: with a `:device_code`, unless told,
  or in the `:browser`. It runs in a process of its own, gives `show` the challenge
  once there is one, and answers when the sign-in has ended: who is signed in now, as
  `c:account/2` tells it, or why nobody new is.
  """
  @callback login(show :: (challenge() -> :ok), opts :: keyword()) ::
              {:ok, account()} | {:error, atom()}

  @doc """
  What does an app run in the owner's terminal to sign it in? The arguments after its
  program. It is for a harness that takes its sign-in only from its own command.
  """
  @callback terminal_login() :: [String.t(), ...]

  @optional_callbacks login: 2, terminal_login: 0
end
