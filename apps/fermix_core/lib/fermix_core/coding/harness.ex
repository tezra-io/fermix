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
      Shared code reads that from the module, never from the name.
    * A callback answers from what it is given and keeps nothing. Options, where
      it takes them, come last and are the ones its caller was given, so a test
      can stand in for the program.
    * A store asks from inside its own writer, for a name, so a harness module
      never calls a store.
    * A name on no list fails loudly (`Harnesses.fetch!/1`), except where a
      name comes from outside this engine: a request, a file or another
      computer is checked with `Harnesses.member?/1` and refused.
  """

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
end
