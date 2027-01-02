defmodule FermixCore.Coding.Harness do
  @moduledoc """
  What Code asks a coding harness: the program whose sessions Fermix opens, such as Codex or
  Claude Code. A harness is one module that answers these questions, and one line in
  `FermixCore.Coding.Harnesses`. Deleting both removes it.

  ## To write one

    1. Its module, `FermixCore.Coding.Harness.<Name>`, answers every required callback, and its
       line goes on the list. What speaks the program's protocol or reads its files is a module
       with that program's name (`ClaudeHost`, `CodexRPC`), which its harness alone calls.
    2. Its driver, a module of the coding worker (`FermixCoding.Driver`), reads what the program
       prints as a turn runs and what it keeps of a session. `c:driver/0` names it.
    3. It answers the optional callbacks its program has an answer for, and no other. What is
       offered to an app, and what is refused, follows from that alone.

  Nothing else has to know it: not an app, the store, a home or the link to another computer.
  Three tests say what is still missing. `harnesses_test.exs` holds every harness on the list to
  what is said here, `harness_names_test.exs` wants the harness's own files on its list, and
  `settings_generation_test.exs` a new generation, since a settings file may now name it as the
  default. `test/support/paper_harness.ex` is a small one, whole.

  ## What only some can do

  A harness without one of these is offered nothing of the kind, and a request for it is refused
  in words an app already knows. `Harnesses.can?/2` is the one way to ask, and what offers the
  thing and what does it both ask there. Those named together come together.

    * `c:source/0` and `c:scan/3`: it lists its sessions, whoever started them. Without them Code
      has the ones Fermix started in it, and nothing is watched or looked for.
    * `c:folders/1`, `c:files/2` and `c:refresh/3`: the sessions it lists are files, so what is
      new in one is seen as it is written. Without them its whole list is read again at each
      regular check (`FermixCore.Coding.Executor.Index`). Where its program alone knows them, it
      has the program asked (`FermixCore.Coding.Executor.ProgramSessions`), and what that one
      says it can do narrows what is offered.
    * `c:holds/1`: it can be asked who else has a session open, and `c:live_session/1` goes with
      it where its profile has a `live` folder. One that cannot be asked can name processes that
      follow it (`c:watches/0`).
    * `c:facts/3`: what can be chosen for a turn. Without it there are no menus, and a turn runs
      as the program's settings have it. It can stand alone, and then there are models to choose
      and no permissions. One whose program says it only as it opens a session answers with what
      was kept of that (`FermixCore.Coding.Executor.ProgramOffers`).
    * `c:permission_fields/0`, `c:permission_choices/1`, `c:permission_label/1` and
      `c:permits?/3`, with `c:facts/3`: a turn's permissions can be chosen too. `c:ran_with/2`
      tells what another app chose.
    * `c:unattended/2`: it can work where nobody sits to answer it, as in a session that a chat or
      a job starts. It needs none of the others.
    * `c:fork/4`: a new session can begin as a copy of another.
    * `c:resumable/2` and `c:claim/4`, each alone: what is checked before a message goes into a
      session it had already.
    * `c:image_limits/0`: a message can have files with it. `c:readable/1` lets a turn read them
      where the program would ask and is told as it starts that it need not. Where it can only be
      answered as it asks, its driver does that.
    * `c:tools/0`: a session can call the tools Fermix gives it.
    * `c:rename/4` and `c:rename_opens?/0`: a session's name can be changed in its own list.
    * `c:compact/0`: the owner can ask for a session's history to be shortened.
    * `c:rewind/0` and `c:rewind_point/3`: the owner can go back to one of their messages, and
      the session goes on from before it. `c:rewind_files/4`, for one that keeps the files too.
    * `c:goal/0`, `c:goal_now/3` and `c:change_goal/4`: a session can be given a goal, which it
      then works toward by itself.
    * `c:extra_folders/0`: a session can work in more folders than its own. `c:kept_folders/2`
      goes with it where the program keeps such a list with the session itself.
    * `c:command/2`, with the `commands` of its `c:facts/3`: a message can be written from the
      commands and skills its program lists in a folder. `c:commands_said/1` goes with it where
      the program cannot be asked for them and says them in each session.
    * `c:aside/2`: a copy of a session can be asked a question, which a recap is made of.
    * `c:terminal_children/0`: what it asks in a terminal can be answered from an app.
    * `c:login/2`, or `c:terminal_login/0` where only its own command signs it in: an app can
      sign it in.
    * `c:usage/2`: it says what is left of the owner's plan, which the apps show beside its name.
      `c:usage_note/1`, for one that says a part of it unasked as a turn runs: the numbers move
      with the turn.
    * `c:settings/0`, `c:rule_files/0` and `c:title_from/0`, each alone: settings of its own, where
      it saves a rule, and when it titles a session itself.

  ## The rules

    * Shared code asks. It takes a session's name, gets the harness from `Harnesses`, and does
      what the answer says. It never compares a name, and `harness_names_test.exs` fails on a
      line of shared code that has one.
    * One callback is one question. It says what the harness can do or where it keeps something,
      never which screen or store wants to know. Its `@doc` is that question.
    * A callback answers from what it is given and keeps nothing. Options, where it takes them,
      come last and are the ones its caller was given, so a test can stand in for the program.
    * A harness never calls a store, which asks it from inside its own writer. What it finds that
      is to be kept, it answers, or gives to a function it was handed (`t:keep/0`).
    * A harness says where its things are (`c:profile/0`) and never looks for them itself.
      `FermixCore.Harness.Vendors` and `FermixCore.Harness.Identity` find its program, folder and
      files from that, for a session and for a run that is started once.
    * A name on no list fails loudly (`Harnesses.fetch!/1`), except where a name comes from
      outside this engine: a request, a file or another computer is checked with
      `Harnesses.member?/1` and refused.

  ## A turn

  The harness plans it (`c:plan/4`, `c:fork/4`) and shared code runs it, doing what the plan says
  of itself (`t:launch/0`) without asking whose it is. The driver says how it stands. What was
  chosen is what the program was asked for, and what holds is what the driver then reports.

  A turn whose program ended without a result is failed or unknown, as its launch says. Fermix
  asks after an unknown one (`c:evidence/3`) whenever the session's file changes. For a harness
  without files it asks at each regular check, for a week.

  ## A session

  Its records are in the harness's own form, and its driver alone reads one. The harness finds
  them: those of a page (`c:page/4`), those written since (`c:anchor/2`, `c:since/3`) and the one a
  handle names (`c:record/3`). One that keeps no file Fermix reads has its program say the session
  again, and hands on what that said (`FermixCore.Coding.Executor.ReplayHistory`). Such a session
  has no tail. The items an app reads are made of each in one place
  (`FermixCore.Coding.Executor.HistoryRecord`), so they are the same live, in history and in a tail.
  Who has a session open is taken in at one place too, whether it was asked or a process followed
  it (`FermixCore.Coding.Executor.Shown.take/4`), and no rule that reads a hold asks whose it is.
  """

  @typedoc """
  What its program is called and where its files are:

    * `program`: the program's name on `PATH`.
    * `folder`: its config folder, as it is called in the owner's home folder.
    * `folder_env`: the variable that moves that folder, nil where none does. It is
      given to the program only where something moved it.
    * `folder_option`: what a caller's options call a folder of their own, which
      goes before every other.
    * `folder_set`: the folder the owner's settings name, nil for none.
    * `sessions`: the one folder in it that holds its sessions, nil where they are
      in the config folder itself.
    * `live`: the folder in it where it keeps a small `.json` file for each of its
      processes while that runs, nil where it keeps none. A change there is a sign that
      who has which session open may have changed: what a file says of that is
      `c:live_session/1`, and who has it, `c:holds/1`.
    * `sign_in_file`: the file in it that holds the sign-in, nil where none is known
      to, so that no file proves who is signed in and its program is asked.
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
          folder_env: String.t() | nil,
          folder_option: atom(),
          folder_set: Path.t() | nil,
          sessions: String.t() | nil,
          live: String.t() | nil,
          sign_in_file: String.t() | nil,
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

  @typedoc """
  What holds for every session it lists:

    * `time_trusted`: whether the time it lists a session by is when that session was
      last worked in. Where it is not, that time is a hint: it places a session where
      the list first has it, and after that it moves no session, makes none open
      elsewhere and is the end of no work a recap is owed for.
    * `free_trusted`: whether a session it lists as open in no other app is free. Where
      it is not, the harness lists one that another process has as free too, so a look at
      a session ends no hold: only the answer to who has it open does.
    * `free_known`: whether it can be known, by any way there is, that a session is open in no
      other app. Where it cannot, a session Fermix did not start takes no message: a terminal
      that still has it would show none of what was sent. The owner goes on in a copy.
    * `starts_program`: whether each look at a changed file starts its program, so
      that changes are gathered until its files are quiet.
    * `origins`: its own words for where a session came from (a row's `source`), each
      with what it means. `:terminal` and `:editor` are a person at work there. A
      `:program` started the session by itself, for one run that is over as its
      process is. A `:helper` is one the harness started for another session, and is
      none of the owner's without that one. A word that is not here says nothing.
    * `followed`: from which of those places a running turn can be followed to its end,
      where the owner asks to hear of it: `c:evidence/3` can prove that it runs, and
      later how it ended.
  """
  @type source :: %{
          time_trusted: boolean(),
          free_trusted: boolean(),
          free_known: boolean(),
          starts_program: boolean(),
          origins: %{String.t() => :terminal | :editor | :program | :helper},
          followed: [String.t()]
        }

  @typedoc """
  What becomes of what a scan finds, as functions it is handed:

    * `pages`: takes the sessions in, page by page. `fetch` answers the page at a place
      it gave before (nil is the first), its rows, fifty at most, and the place of the
      next, nil after the last. The reason beside it is why the harness could not tell
      all it knows of them, in the words of coding.schema.json, nil where it could.
    * `settled`: which of these files need no new look, each with the mark it had then.
    * `holds`: takes in who had its sessions open as read at that time, and answers the
      sessions that moved, or that a later reading came first.
    * `abilities`: takes in which of the actions only some harnesses take its program says
      it can do (`FermixCore.Coding.Harnesses.reported/1`), and answers how much of the list
      moved with it. Only where the program says so, and before the first page: the rows
      offer what it says. Where a scan never calls it, the harness's callbacks alone decide.
    * `listed`: takes in which sessions there are in all, by their IDs, and answers how many
      left the list for being none of these. For a harness without files, whose program names
      every session at once: with files, one whose file is gone leaves it by itself. A session
      Fermix ran a turn in stays.
  """
  @type keep :: %{
          pages: ((place :: term() -> {:ok, [map()], place :: term()} | {:error, term()}),
                  reason :: String.t() | nil ->
                    {:ok, map()} | {:error, term()}),
          settled: ([Path.t()] -> {:ok, %{Path.t() => String.t()}} | {:error, term()}),
          holds: (map(), read_at :: integer() ->
                    {:ok, [String.t()]} | {:error, :older_list | term()}),
          abilities: ([String.t()] -> {:ok, non_neg_integer()} | {:error, term()}),
          listed: ([String.t()] -> {:ok, non_neg_integer()} | {:error, term()})
        }

  @typedoc """
  Who has its sessions open besides Fermix:

    * `held`: each session another app has open, by the harness's own ID. It is `:working`
      where that app is at work in it and `:quiet` where it is at its prompt; neither
      takes a turn of Fermix's. `:unsaid` is one the harness could not tell of this time,
      which leaves what was known of it. A session that is not there is free.
    * `processes`: which process has which session, where the harness names one. Fermix
      unloads what it keeps loaded of a session that such a process has too.
  """
  @type holds :: %{
          held: %{(session :: String.t()) => :working | :quiet | :unsaid},
          processes: [{session :: String.t(), pid :: integer()}]
        }

  @typedoc """
  The session whose history is read: the fields its row in the store has, and who reads.

    * `audience`: the app, a phone or a desktop.
    * `helper`: the ID of the helper whose own history it is, nil for the session's.
    * `reference` and `copies`: what an app's handles are made with, and the folder
      Fermix copies a message's files into (`FermixCore.Coding.Executor.HistoryRecord`).
  """
  @type session :: map()

  @typedoc """
  A place in a session's history to read on from, in the harness's own form. An app gets
  it back sealed, as a page's cursor, and JSON has it meanwhile: its keys are strings then.
  """
  @type place :: map()

  @typedoc """
  Where a tail reads on from: how far the file it watches was read, and what else the
  harness needs to know there.
  """
  @type position :: {non_neg_integer(), term()}

  @typedoc """
  How a turn ended, or that it runs: in Fermix's words, whatever the harness has for it.
  """
  @type evidence :: %{native_turn: String.t(), outcome: :running | String.t()}

  @typedoc """
  What a launch says of itself, so that whoever runs it knows what to do with it and what to
  make of its end. Every plan has all four:

    * `runs`: `:on` is a program that stays up and is spoken with through its driver. It is
      told which session to open, and can be told more while its turn runs. `:once` is one
      that runs its one turn and ends. It finds an empty input, nothing more is said to it, and
      a Stop ends it.
    * `message`: `:sent` is given to the program once its session is open. `:argument` is part
      of the launch: the last argument of the command, after the plan's own, as it was written
      and through no shell. It can begin with a dash, so the plan's own arguments end with
      what makes the next one words. Such a message has no files with it, and this computer's
      list of processes shows it while the program runs. A program that runs once is given its
      message so.
    * `no_result`: what it means that the program ended and gave no result. `:failed` is that
      the turn is over. `:unknown` is that it may go on, or have ended, where nobody here sees
      it, and that holds only once the agent had the message: before that nothing ran.
    * `stop_ms`: how long a program that was asked to end its turn has for it, in milliseconds,
      before its processes are ended. That end misses a command the program started in a group
      of its own, so one that ends such a command itself, and takes a while, says as long as
      that takes. An engine that stops gives none of them more than it has itself
      (`FermixCore.EngineStop`). A program that runs once is asked nothing and says 0.
  """
  @type launch :: %{
          runs: :on | :once,
          message: :sent | :argument,
          no_result: :failed | :unknown,
          stop_ms: non_neg_integer()
        }

  @typedoc """
  A launch as its harness gives it: the program, its arguments and all of its environment
  (`FermixCore.Coding.Executor.Native.spec/2`), its `launch`, and whatever else its driver has to
  know. What the owner chose (`t:selected/0`) and the session's folder (`cwd`) are added to every
  plan, so the driver finds them beside the rest. Two more say what the session takes:

    * `steer`: true where it takes more of the owner's words while its turn runs.
    * `resume_claim`: true where `c:claim/4` is asked before a message goes into a session it
      had already.
  """
  @type plan :: %{required(:launch) => launch(), optional(atom()) => term()}

  @typedoc """
  What the owner chose for a turn, of what its harness offered: a `model` by the program's own
  name for it, one of that model's `efforts` and the parts of a set of permissions. Nil, and a
  set that names no part, leave it to the program's settings. `fast` and `ultracode` are the
  positions of those switches, on or off, and nil where the model or the program has none.
  `extra_folders` are the paths of the folders the session works in beside its own, and nil for
  a harness that takes none.
  """
  @type selected :: %{
          required(:model) => String.t() | nil,
          required(:effort) => String.t() | nil,
          required(:permissions) => permissions(),
          optional(atom()) => term()
        }

  @typedoc """
  What its program says of itself in a folder. Its menus and its plans are made of this:

    * `models`: the rows a turn can be run on. In each, `model` is the program's own name
      for it and `label` what people call it, `efforts` are the words the program takes for
      how hard to think, `default` is true where the program marks the row itself, and
      `overflow` where it is one to show below the rest. One that runs a model by another
      name says which (`resolved`). One that can be run faster has `fast`, with the program's
      own line on what that gives and costs (`note`) where it has one.
    * `default_model`: the model its settings run where a launch names none, nil where they
      name none.
    * `config`: what its settings there say. When it changes, what was offered is out of date,
      and so it is with `requirements`, what an administrator allows, where there is such.
    * `ultracode`: whether that switch is on, nil or left out where there is none.
    * `fast`: whether its settings run a model that has `fast` that way.
    * `commands`: what its program lists there that a message can run (`c:command/2`), as
      `FermixCore.Coding.Executor.Commands.kept/2` keeps it. It is left out where the program
      says nothing of them, as one from before it could does. It is empty, and not left out,
      for a program that says them only in a session (`c:commands_said/1`): what one says of
      the folder then stands over it.

  Anything else in it is between the harness's own callbacks.
  """
  @type facts :: %{
          required(:models) => [map()],
          required(:default_model) => String.t() | nil,
          required(:config) => map(),
          optional(atom()) => term()
        }

  @typedoc """
  What a program lets its client choose for a session it opened (`FermixCoding.Wire.offer/1`),
  one entry for each thing. Each has its `kind`, the program's own `name` for it, the `value` it
  has where nothing is chosen, and the `choices` it can have, each a `value` and its `name`.
  """
  @type offer :: [%{(field :: String.t()) => String.t() | [%{String.t() => String.t()}]}]

  @typedoc """
  What a turn may do: a value for each part of it (`c:permission_fields/0`), in the
  harness's own words. A set to choose names the parts it sets, and none of them where the
  program's own settings are to decide.
  """
  @type permissions :: %{(field :: String.t()) => String.t() | boolean() | nil}

  @typedoc """
  One part of a set of permissions: its `label`, what people call its values (`words`), and
  who sets it (`set_by`). A `:choice` does, or the program's own `:settings`, which are only
  shown. With `:policy` a choice does too, and where it has one value left, an administrator's
  policy took the others. `row` is true on the one that a session's row says, where that is not
  the first. `without`, of a part that only some versions of the program have, is the value
  that says what the others do in every turn. Such a part is not shown where neither the
  settings nor a choice say anything of it.
  """
  @type permission_field :: %{
          required(:id) => String.t(),
          required(:label) => String.t(),
          required(:words) => %{String.t() => String.t()},
          required(:set_by) => :choice | :policy | :settings,
          optional(:row) => true,
          optional(:without) => String.t()
        }

  @typedoc """
  What a turn can be let do here: `own` is what the program's settings say, and each of the
  `choices` is a set to choose, with what it `brings`: what those settings add to it that the
  set does not say.
  """
  @type permission_choices :: %{
          own: permissions(),
          choices: [%{sets: permissions(), brings: permissions()}]
        }

  @typedoc """
  The place before one of the owner's messages that opened a turn, for a session to go on from:

    * `message`: the harness's own name of that message.
    * `to`: its name of the place, nil where it has none.
    * `by`: what is told it, the plan of a program started for the turn (`:launch`), which a
      program that is running can't be, or the driver beside the message (`:driver`), as
      `rewind_to`.
    * `itself`: whether the session can go back there, and not only a copy of it.
    * `turns`: how many of the owner's turns that takes back, the one of the message with them.
  """
  @type point :: %{
          message: String.t(),
          to: String.t() | nil,
          by: :launch | :driver,
          itself: boolean(),
          turns: pos_integer()
        }

  @typedoc """
  What a session works toward by itself, as every app is told it: `coding_goal` of
  coding.schema.json. Its driver says it so too (`FermixCoding.Driver`).
  """
  @type goal :: %{String.t() => String.t() | non_neg_integer() | nil}

  @typedoc """
  Asks a copy of a session one question, by the harness's program. The answer has its
  `text`, the `model` it came from and the `tokens` it took.
  """
  @type aside :: (program :: Path.t(), question :: String.t() -> {:ok, map()} | {:error, term()})

  @typedoc """
  A file of a project's folder, by its path in that folder, or every file of one of its folders
  (`:tree`). `:checkout` is a file that is kept once for a checkout and its linked worktrees, in
  the checkout.
  """
  @type startup_file :: {:file | :tree | :checkout, String.t()}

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
  program's output, but for the last words of one that ended with an error, which
  go with the reason to the owner (`t:FermixCore.Coding.Executor.Native.unanswered/0`).
  """
  @callback account(program :: Path.t(), opts :: keyword()) ::
              {:ok, account()} | {:error, {step :: String.t(), reason :: term()}}

  @doc """
  What is left of the owner's plan with it, as `program` says now with no model called? Each
  limit in the one form (`t:FermixCore.Coding.Usage.limit/0`), and its marks are decided here,
  where its own words are known: that it will not go on, or that paid use carries on. An answer
  that it does not know is an error and no guess, with the step the question failed at and why,
  in Fermix's own terms and with none of the program's output. One that names families of models
  and no model of them says so where those are all it has (`t:FermixCore.Coding.Usage.answer/0`).
  It is asked only for an account that has a plan (`billing: :subscription`).
  """
  @callback usage(program :: Path.t(), opts :: keyword()) ::
              {:ok, FermixCore.Coding.Usage.answer()}
              | {:error, {step :: String.t(), reason :: term()}}

  @doc """
  Which limits of the plan does this note prove? A note is what the program said of the plan
  unasked in a turn, as its driver passed it on (`FermixCoding.Driver.usage_note/1`), and the
  limits are in the form and by the rules of `c:usage/2`. It is a part and never the whole: what is
  not known of it is left out, with the rest used, and one that proves nothing gives none. It never
  fails, whatever the note has in it.
  """
  @callback usage_note(note :: map()) :: [FermixCore.Coding.Usage.limit()]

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

  @doc """
  How does its program update itself? The arguments after the program, as its maker wrote
  them. The owner starts it from the harness's row (`FermixCore.Management.HarnessUpdate`),
  and a harness without this has no Update there.
  """
  @callback update_command() :: [String.t(), ...]

  @doc "What holds for every session it lists?"
  @callback source() :: source()

  @doc """
  Which sessions does it have? `source` is whose they are listed for, with `dir`, the
  folder its profile says they are in. What it finds goes to `keep`, and so does the
  answer. It is asked for all of them each time by a harness whose sessions are not files.
  """
  @callback scan(source :: map(), keep(), opts :: keyword()) :: {:ok, map()} | {:error, term()}

  @doc """
  Which folders hold the files of its sessions, `dir` being the one its profile names?
  They are watched, and no file outside them is ever read as a session's.
  """
  @callback folders(dir :: Path.t()) :: [Path.t(), ...]

  @doc """
  Which files of its sessions come after `file` in their order, nil for the first of
  them? One more than a page of fifty, so that the answer says whether there are more.
  """
  @callback files(dir :: Path.t(), file :: Path.t() | nil) :: {:ok, [Path.t()]} | {:error, term()}

  @doc """
  What do these files, fifty at most and each with its mark, say of their sessions now?
  One that cannot be read yet is left out, and is asked for again.
  """
  @callback refresh(source :: map(), [{Path.t(), mark :: String.t()}], opts :: keyword()) ::
              {:ok, [map()]} | {:error, term()}

  @doc """
  Who has its sessions open now, on this computer and besides Fermix? It may take a second
  to say, so no process that others wait for asks. It is asked again and again while an app
  has one of its sessions open in Code, when its `live` folder changed, and once before a
  turn or a message is refused for what was known.
  """
  @callback holds(opts :: keyword()) :: {:ok, holds()} | {:error, term()}

  @doc """
  Which session does one of its processes have, by what that process's file in the `live`
  folder says? Nil is none, or none that the file tells.
  """
  @callback live_session(said :: binary()) :: String.t() | nil

  @doc """
  Which processes of its own must run for Fermix to learn who has its sessions open? None
  where it can be asked (`c:holds/1`), and none where nobody but Fermix opens them. Each
  is a child of the executor's supervisor and starts with nothing known.
  """
  @callback watches() :: [Supervisor.child_spec() | {module(), term()} | module()]

  @doc """
  Which driver speaks with it, and reads what it recorded? A module of the coding worker
  (`FermixCoding.Driver`), which the engine has too.
  """
  @callback driver() :: module()

  @doc """
  How is a turn launched in this session, the one it has by its `native_id` or, where that is
  nil, a new one? `host` is what its program said of itself in the session's folder
  (`c:facts/3`), with the program's file (`binary`) and `version`, which are there for a harness
  that says nothing of itself too.
  """
  @callback plan(session(), host :: map(), selected(), opts :: keyword()) ::
              {:ok, plan()} | {:error, term()}

  @doc """
  How is a turn launched in a new session that begins as a copy of another, by that one's ID
  (`fork_of`)? The other stays as it was, and another app may have it open meanwhile.
  """
  @callback fork(session(), host :: map(), selected(), opts :: keyword()) ::
              {:ok, plan()} | {:error, term()}

  @doc """
  Can it resume this session from what is on this computer? The answer is the session with
  the file it is resumed from (`source_path`). It is for a harness that needs that file: one
  without it tells as it opens a session whether it has it.
  """
  @callback resumable(session(), opts :: keyword()) :: {:ok, session()} | {:error, term()}

  @doc """
  Does the process `pid`, which Fermix started, have this session, and no other app? It is for
  a harness that lets two processes have one session, so it is asked before a message goes in,
  and what Fermix keeps loaded of a session is used again only where the session's history
  ends in Fermix's own turn. A harness without it refuses the second process itself.
  """
  @callback claim(
              program :: Path.t(),
              session :: String.t(),
              pid :: pos_integer(),
              opts :: keyword()
            ) :: :ok | {:error, atom()}

  @doc """
  How does it call the tools Fermix gives a session
  (`FermixCore.Coding.Executor.SessionTools`)? `:driver` is through its driver, and `:address`
  at a listener of the engine's, by an address and a key
  (`FermixCore.Coding.Executor.SessionDoor`). A session of a harness that has no way to is
  given none and told of none.
  """
  @callback tools() :: :driver | :address

  @doc """
  Which arguments let a turn read exactly these files without asking? It is for a harness that
  asks before it reads one outside the session's folder, and has such arguments. The driver of
  one that has none is told the files with the message, and answers the program for the owner.
  """
  @callback readable([Path.t()]) :: [String.t()]

  @doc """
  What can be chosen for a turn in this folder (`cwd`), and what holds there where nothing is
  chosen? A failed question names the step it failed at. A harness without an answer has no
  menus: its turns run as its own settings have it.

  `folder` has with it what the program last offered as it opened a session on this computer
  (`offered`, `t:offer/0`), for the account it is signed in to now. It is nil, or left out,
  where nothing is kept of that, as for a program that says nothing then.
  """
  @callback facts(program :: Path.t(), folder :: map(), opts :: keyword()) ::
              {:ok, facts()} | {:error, {step :: String.t(), reason :: term()} | term()}

  @doc """
  Of which parts is a set of its permissions made, in the order they are shown? What a
  session's row says of it is the first, or the one marked `row`.
  """
  @callback permission_fields() :: [permission_field(), ...]

  @doc "Which sets of permissions can a turn be given, by these facts?"
  @callback permission_choices(facts()) :: permission_choices()

  @doc "What do people call this set?"
  @callback permission_label(permissions()) :: String.t()

  @doc "May a turn on `model` run with this set? Nil is the model that runs where none is named."
  @callback permits?(facts(), permissions(), model :: String.t() | nil) :: boolean()

  @doc """
  With nobody there to answer, which sets let a turn on `model` edit in its folder and run
  ordinary commands, the best first? What the owner's settings say always holds, also where it
  lets the turn do less: a set names only the parts they leave unsaid, and none where they say it
  all. A turn on `model` may run with each set that is given, and nobody asks `c:permits?/3` of
  it, which is for what the owner chooses. No set at all means that nothing here lets it work
  so, as where an administrator took them or `model` has not what they say. Nil is the model
  that runs where none is named. A harness without an answer cannot be started by a chat or a job.
  """
  @callback unattended(facts(), model :: String.t() | nil) :: [permissions()]

  @doc """
  With which permissions did another app run the newest turn of this session, as its record
  says? `source` is whose sessions they are, with `dir`, the folder they are in. Nil is a
  record that does not say, or says two things. It is never less than that turn could do.
  """
  @callback ran_with(source :: map(), session()) :: {:ok, permissions() | nil} | {:error, term()}

  @doc """
  How is a session given `title` in the harness's own list of them? A failure names the step
  it was at, and `"rename"` is the one the program refuses the name at.
  """
  @callback rename(session(), program :: Path.t(), title :: String.t(), opts :: keyword()) ::
              :ok | {:error, {step :: String.t(), reason :: term()} | term()}

  @doc """
  Does its program open a session to rename it? One that does is launched in the session's
  folder, so it waits as a turn does for a review of the startup files there, for an app that is
  at work in the session, and for a turn. One that does not is asked beside them all.
  """
  @callback rename_opens?() :: boolean()

  @doc """
  Of which size can a picture in a message be? What is left out has no limit but Fermix's own.
  A message to a harness without an answer takes no file.
  """
  @callback image_limits() :: %{
              optional(:bytes) => pos_integer(),
              optional(:side) => pos_integer(),
              optional(:total) => pos_integer(),
              optional(:animation) => boolean()
            }

  @doc """
  How can the owner ask its program to shorten a session's history, so that the session goes on
  with a summary of it? `words` is whether they can say with it what the summary is to keep. That
  is a turn as any other, for which the harness's driver is told `compact` in place of a message
  (`FermixCoding.Driver`), and it takes no steer.
  """
  @callback compact() :: %{words: boolean()}

  @doc """
  What can be taken back when the owner goes back to one of their messages? The conversation
  always can: the next message goes in where that one stood, and what came after it is no part
  of the session any more. `files` is whether the files the session changed since can be given
  back as well.
  """
  @callback rewind() :: %{files: boolean()}

  @doc """
  Where does this session go on from, for its next message to stand where the owner's message
  `item` does? `item` is the ID that an app was given for it. It is `:rewind_unavailable` where
  the session holds no such message, or where that one opened no turn of the owner's. `c:plan/4`
  and `c:fork/4` find the answer in the session, as its `rewind`, nil where the owner goes back
  nowhere.
  """
  @callback rewind_point(session(), item :: String.t(), opts :: keyword()) ::
              {:ok, point()} | {:error, term()}

  @doc """
  Which files would its program give back as they were before the owner's message `message` (the
  `message` of a `t:point/0`), and how many lines would that add and take away? It changes
  nothing, and runs nothing of the owner's. It is `:unavailable` where the program keeps none for
  that message. Only for a program whose driver is told `restore_files` in place of a message, in
  a turn of its own as `c:compact/0` has it (`FermixCoding.Driver`). A step of the program's that
  failed comes back named, for the log.
  """
  @callback rewind_files(
              session(),
              program :: Path.t(),
              message :: String.t(),
              opts :: keyword()
            ) ::
              {:ok,
               %{
                 changed: [Path.t()],
                 insertions: non_neg_integer(),
                 deletions: non_neg_integer()
               }}
              | {:error, :unavailable | {step :: String.t(), term()}}

  @doc """
  How can the owner give a session a goal? It is a sentence the session then works toward by
  itself: as one turn of the program's ends the program starts the next, until the goal is done
  or something stops it. That is one turn of Fermix's, whose driver is told `goal` with a message
  that is the sentence, or `resume_goal` in place of one, to go on with the goal there is
  (`FermixCoding.Driver`). `not_with` is the permissions under which the program leaves a goal
  alone, so a turn with all of those takes none.

  A turn of another session's message opens the session with `goal` as `held`: the goal there is
  its owner's, so the driver sees to it that none goes on, or is set, in that program.
  """
  @callback goal() :: %{not_with: permissions()}

  @doc """
  What is the goal of this session, in which no turn of Fermix's runs, and nil where it has none?
  To look changes nothing and opens no session, so nothing goes on with the goal.
  """
  @callback goal_now(session(), program :: Path.t(), opts :: keyword()) ::
              {:ok, goal() | nil} | {:error, term()}

  @doc """
  What is that goal once its program paused it (`"pause"`) or cleared it (`"clear"`)? That opens
  no session either.
  """
  @callback change_goal(
              session(),
              program :: Path.t(),
              action :: String.t(),
              opts :: keyword()
            ) :: {:ok, goal() | nil} | {:error, term()}

  @doc """
  How can the owner have a session work in more folders than its own? `remove` is whether one
  can be taken away again. Its driver is given the whole list with each turn, as `extra_folders`
  of its plan: the folders' paths. The program works in those and, where one can be taken away,
  in no other that it kept with the session. One that answers another list than it was told has
  to end the turn.
  """
  @callback extra_folders() :: %{remove: boolean()}

  @doc """
  Which folders beside its own does a session's own record say it last worked in? nil where the
  record says nothing of them. Asked of a session that Code has no list for yet, so that it goes
  on with the ones a terminal gave it. Only for a program that keeps the list with the session.
  """
  @callback kept_folders(source :: map(), session()) :: {:ok, [Path.t()] | nil} | {:error, term()}

  @doc """
  What does its driver need beside `text`, the message as the owner wrote it, for the program to
  run `entry`, the one of its `commands` (`c:facts/3`) they chose for it? It is nothing where
  the words alone do that, or where the message no longer names the entry.
  """
  @callback command(entry :: map(), text :: String.t()) :: map()

  @doc """
  What are the commands and skills that a session of its program said there are
  (`FermixCoding.Driver.commands_changed/1`), each with a `name` and a `description`? The answer
  has a row for each that a message can be written from, as
  `FermixCore.Coding.Executor.Commands.kept/2` takes it: also with its `kind`, and the `sign`
  that is written before its name. Only for a program that cannot be asked for them.
  """
  @callback commands_said(listed :: [map()]) :: [map()]

  @doc """
  How is a copy of this session asked a question, on the session's own model? The copy can do
  nothing, is saved nowhere, and leaves the session as it was. The answer may take
  `opts[:answer_ms]`. An error is why this one cannot be asked, before anything is started.
  """
  @callback aside(session(), opts :: keyword()) :: {:ok, aside()} | {:error, term()}

  @doc """
  Which processes of its own must run for the owner to answer from an app what a session asks
  in their terminal? Each is a child of the executor's supervisor. The executor's own
  (`FermixCore.Coding.Executor.TerminalRequests`) holds what they bring.
  """
  @callback terminal_children() :: [Supervisor.child_spec() | {module(), term()} | module(), ...]

  @doc """
  Which settings of `[fermix_core.harness]` are this harness's own, by their keys? Each is this
  computer's, in its `machine.toml` (`FermixCore.Harness.Config`). A `:folder` is where the owner
  keeps its files, when they moved them. A `:switch` is turned on and off by a process of the
  harness's alone, which writes it in that file itself, so nothing else here stores it or says
  how it stands.
  """
  @callback settings() :: [{atom(), :folder | :switch}, ...]

  @doc """
  Does it work on the files of its session's folder? Where it does not, how that folder stands
  and what is in it say nothing of the session: its row has no branch, commit, count of changed
  files or worktree, only the hosted repository the folder is of, and an app is given none of
  the folder's files for it. It says nothing of where its program starts, so a turn of either
  kind waits for a review of the folder's changed startup files.
  """
  @callback works_in_folder?() :: boolean()

  @doc """
  Which files of a project does its program run or obey as it starts, without asking? They are
  reviewed when they change (`FermixCore.Harness.VendorConfig`). None where it reads none.
  """
  @callback startup_files() :: [startup_file()]

  @doc """
  Into which of its `c:startup_files/0` does it save a rule that the owner tells it to always
  follow, by its own word for the place? A place that is none of them is left out.
  """
  @callback rule_files() :: %{(place :: String.t()) => String.t()}

  @doc """
  From how many characters of its first message does it title a session of its own accord? One
  that titles none takes Code's title for it.
  """
  @callback title_from() :: pos_integer()

  @doc """
  What stands on the page of a session's history that ends at `from`, nil for the newest?
  The page has as many items as it holds, `limit` at most (`FermixCore.Coding.Executor.HistoryPage`),
  and beside it is where the next one ends, nil once the history starts. `opts[:read]` is
  what `c:anchor/2` read, for the page after it. `:unwritten` says that nothing of the
  session is written yet, and `:stale_page` that the place is no longer there.
  """
  @callback page(session(), from :: place() | nil, limit :: pos_integer(), opts :: keyword()) ::
              {:ok, page :: map(), place() | nil}
              | {:error, :unwritten | :stale_page | term()}

  @doc """
  Where does a session's history end now, and which file grows as more is written? With
  it comes what was read to find that, which the page after it need not read again, nil
  for nothing. A harness with no such file answers an error, and an app that has the session
  open reads its newest page again instead.
  """
  @callback anchor(session(), opts :: keyword()) ::
              {:ok, position(), file :: Path.t(), read :: term()} | {:error, term()}

  @doc """
  What did it write after `position`? The items in the order they ran, each as a page
  shows it, and the position after them.
  """
  @callback since(session(), position(), opts :: keyword()) ::
              {:ok, [map()], position()} | {:error, term()}

  @doc "Which record stands at `place`, where a page named one, and does it still?"
  @callback record(session(), place :: term(), opts :: keyword()) ::
              {:ok, map()} | {:error, term()}

  @doc """
  How did this turn of a session end, or its newest where `turn` is nil? Only what the
  harness itself recorded proves an end (`FermixCore.Coding.Executor.NativeEvidence`): one
  it cannot prove is an error, never a guess, and Fermix asks again. `opts[:dir]` is the folder
  its profile says its sessions are in.
  """
  @callback evidence(session :: map(), turn :: String.t() | nil, opts :: keyword()) ::
              {:ok, evidence()} | {:error, term()}

  @optional_callbacks usage: 2,
                      usage_note: 1,
                      login: 2,
                      terminal_login: 0,
                      update_command: 0,
                      source: 0,
                      scan: 3,
                      folders: 1,
                      files: 2,
                      refresh: 3,
                      holds: 1,
                      live_session: 1,
                      fork: 4,
                      resumable: 2,
                      claim: 4,
                      tools: 0,
                      readable: 1,
                      facts: 3,
                      permission_fields: 0,
                      permission_choices: 1,
                      permission_label: 1,
                      permits?: 3,
                      unattended: 2,
                      ran_with: 2,
                      rename: 4,
                      rename_opens?: 0,
                      image_limits: 0,
                      compact: 0,
                      rewind: 0,
                      rewind_point: 3,
                      rewind_files: 4,
                      goal: 0,
                      goal_now: 3,
                      change_goal: 4,
                      extra_folders: 0,
                      kept_folders: 2,
                      command: 2,
                      commands_said: 1,
                      aside: 2,
                      terminal_children: 0,
                      settings: 0,
                      rule_files: 0,
                      title_from: 0
end
