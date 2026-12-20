defmodule FermixCore.Coding.ReviewStoreTest do
  # A reviewer's reply becomes findings once, when the review settles: each
  # finding is one item of the reply with the text that belongs to it, and
  # keeps the file anchor and severity it had against the reviewed files.
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Store.ReviewStore
  alias FermixCore.Coding.Store.Schema
  alias FermixCore.StoreSql, as: DB

  @manifest [%{"name" => "lib/retry.ex", "sha256" => "a1"}, %{"name" => "README.md"}]

  setup do
    {:ok, conn} = Exqlite.Sqlite3.open(":memory:")
    on_exit(fn -> :ok = Exqlite.Sqlite3.close(conn) end)

    # The review's own table, the two columns of each parent it reads, and
    # the names of the models it shows.
    for sql <- [
          Schema.reviews(),
          Schema.model_labels(),
          "CREATE TABLE coding_threads (thread_id TEXT, task_id TEXT, role TEXT, vendor TEXT, model TEXT)",
          "CREATE TABLE coding_turns (thread_id TEXT, status TEXT)",
          "INSERT INTO coding_threads VALUES ('r1','t1','review','claude','opus')",
          "INSERT INTO coding_turns VALUES ('r1','completed')"
        ],
        do: :ok = Exqlite.Sqlite3.execute(conn, sql)

    review = %{base: "c0ffee", files: @manifest, fingerprint: "f1"}
    assert :ok = ReviewStore.begin(conn, %{review: review, holder: "r1", source_turn_id: "turn1"})
    %{conn: conn}
  end

  defp settle(ctx, text) do
    r = %{action: "review_once", finding: text, thread_id: "r1"}
    assert :ok = ReviewStore.finish(ctx.conn, r, "completed")
    assert {:ok, row} = ReviewStore.execute(ctx.conn, {:read, %{task_id: "t1"}, "r1"})
    row.findings
  end

  defp texts(findings), do: Enum.map(findings, & &1.text)

  test "a finding written over two paragraphs and a code block stays one finding", ctx do
    text = """
    Two issues:

    1. [P1] `lib/retry.ex:42` charges before it checks the key.

       A reconnecting phone pays twice, because the check runs after the charge:

       ```
       - charge()
       - check()
       ```

    2. [P2] README.md:7 still says retries are safe.
    """

    findings = settle(ctx, text)

    assert texts(findings) == [
             "Two issues:",
             """
             1. [P1] `lib/retry.ex:42` charges before it checks the key.

                A reconnecting phone pays twice, because the check runs after the charge:

                ```
                - charge()
                - check()
                ```\
             """,
             "2. [P2] README.md:7 still says retries are safe."
           ]

    assert Enum.map(findings, &{&1.anchor, &1.severity}) == [
             {nil, nil},
             {%{file: "lib/retry.ex", line: 42}, "P1"},
             {%{file: "README.md", line: 7}, "P2"}
           ]
  end

  test "headed and bold-titled findings each stand alone", ctx do
    text = """
    ### [P1] Double charge in lib/retry.ex:42
    The check runs late.

    More detail on the same issue.

    **[P3] Naming.** The helper name is vague.

    It could say what it checks.
    """

    assert [first, second] = settle(ctx, text)
    assert first.text =~ "More detail on the same issue."
    assert second.text =~ "It could say what it checks."
    assert second.severity == "P3"
  end

  test "more than sixteen findings stay apart, and past thirty-two the last keeps the rest",
       ctx do
    twenty = Enum.map_join(1..20, "\n", &"- Finding #{&1} needs a look.")
    assert length(settle(ctx, twenty)) == 20

    forty = Enum.map_join(1..40, "\n", &"- Finding #{&1} needs a look.")
    findings = settle(ctx, forty)
    assert length(findings) == 32
    assert List.last(findings).text =~ "Finding 32 needs a look."
    assert List.last(findings).text =~ "Finding 40 needs a look."
  end

  test "an anchor is the one recorded when the review settled", ctx do
    settle(ctx, "- [P1] lib/retry.ex:42 charges twice.")
    sql = "UPDATE coding_reviews SET manifest='[]' WHERE review_id='r1'"
    assert :ok = DB.execute(ctx.conn, sql, [])

    assert {:ok, %{findings: [finding]}} =
             ReviewStore.execute(ctx.conn, {:read, %{task_id: "t1"}, "r1"})

    assert finding.anchor == %{file: "lib/retry.ex", line: 42}
  end

  test "a review that is not there is unknown", ctx do
    assert ReviewStore.execute(ctx.conn, {:read, %{task_id: "t1"}, "nope"}) ==
             {:error, :unknown_review}
  end
end
