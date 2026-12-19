defmodule FermixOpik.HttpTest do
  use ExUnit.Case, async: true

  alias FermixOpik.Http

  defmodule StubReq do
    @moduledoc false
    # Http.post runs in the caller, so `self()` is the test pid.
    def post(url, options) do
      send(self(), {:post, url, options})
      {:ok, %{status: 202, body: ""}}
    end
  end

  describe "post/3" do
    test "hands the URL and the Req options to an injected :req_module unchanged" do
      options = [json: %{data: []}, retry: :transient, max_retries: 2]

      assert {:ok, %{status: 202}} =
               Http.post("http://localhost:6006/v1/projects/p/spans", options,
                 req_module: StubReq
               )

      assert_receive {:post, "http://localhost:6006/v1/projects/p/spans", ^options}
    end
  end

  describe "sanitize/1" do
    test "replaces every binary that is not UTF-8, in keys, values and lists" do
      payload = %{
        "page" => <<0xFF>>,
        <<0xFE, 0xFF>> => "key",
        list: ["ok", <<0xC3>>, %{deep: <<0xFF, 0xFF, 0xFF>>}]
      }

      assert Http.sanitize(payload) == %{
               "page" => "[non-utf8: 1 bytes]",
               "[non-utf8: 2 bytes]" => "key",
               list: ["ok", "[non-utf8: 1 bytes]", %{deep: "[non-utf8: 3 bytes]"}]
             }
    end

    test "leaves valid text, other terms and structs as they are" do
      at = ~U[2026-12-19 09:15:02Z]
      payload = %{text: "héllo", count: 3, flag: true, none: nil, at: at}

      assert Http.sanitize(payload) == payload
    end
  end
end
