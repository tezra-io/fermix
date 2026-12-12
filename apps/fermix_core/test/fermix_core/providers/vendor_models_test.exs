defmodule FermixCore.Providers.VendorModelsTest do
  # The fixtures are trimmed copies of the vendors' own answers recorded on
  # 2026-12-06 (OpenAI `GET /v1/models`, Anthropic `GET /v1/models?limit=1000`,
  # xAI `GET /v1/language-models`): one entry per case rather than the whole
  # list, every field as the vendor sent it but Anthropic's `capabilities`.
  use ExUnit.Case, async: true

  alias FermixCore.Providers.VendorModels

  @url "https://vendor.invalid/v1/models"
  @fixtures Path.expand("../../fixtures/providers", __DIR__)

  setup_all do
    read = fn name -> @fixtures |> Path.join(name) |> File.read!() |> Jason.decode!() end

    %{
      openai: read.("openai_models.json"),
      anthropic: read.("anthropic_models.json"),
      xai: read.("xai_language_models.json")
    }
  end

  describe "the recorded lists" do
    test "OpenAI keeps the current chat models it has facts for, newest first", ctx do
      assert VendorModels.read(:openai, ctx.openai, @url) ==
               {:ok,
                [
                  "gpt-6.2-sol",
                  "gpt-6.2-astra",
                  "gpt-6-luna",
                  "gpt-6-sol",
                  "gpt-6-astra",
                  "gpt-5.5",
                  "gpt-5.4-mini",
                  "gpt-5.4"
                ]}
    end

    # gpt-live-1 is on its way out; gpt-5.2 and the embedding model are from
    # before 2026; the healthcare, image, realtime, pro and chat-latest models
    # have no shipped sibling; gpt-5.5-2026-04-23 is a dated snapshot.
    test "OpenAI drops what is retiring, old, without a sibling or dated", ctx do
      {:ok, ids} = VendorModels.read(:openai, ctx.openai, @url)

      for id <- ~w(gpt-live-1 gpt-5.2 text-embedding-3-large gpt-6.2-sol-healthcare
                   gpt-image-2.6-flare gpt-realtime-2.1 gpt-5.5-pro chat-latest
                   gpt-5.5-2026-04-23) do
        refute id in ids, id
      end
    end

    # claude-sonnet-5 is newer than the shipped claude-sonnet-4-6, so it takes
    # its facts; claude-opus-4-7 is older than every shipped Opus, so it has none.
    test "Anthropic keeps the active ones, newer siblings included, newest first", ctx do
      assert VendorModels.read(:anthropic, ctx.anthropic, @url) ==
               {:ok,
                [
                  "claude-fable-5-2",
                  "claude-sonnet-5-5",
                  "claude-opus-5-5",
                  "claude-sonnet-5",
                  "claude-opus-4-8",
                  "claude-sonnet-4-6"
                ]}
    end

    test "xAI keeps its models but the multi-agent one; a tie on created goes by id", ctx do
      assert VendorModels.read(:xai, ctx.xai, @url) ==
               {:ok,
                [
                  "grok-4.7",
                  "grok-4.6",
                  "grok-4.5",
                  "grok-4.3",
                  "grok-4.20-0309-non-reasoning",
                  "grok-4.20-0309-reasoning"
                ]}
    end
  end

  # Each entry here fails one rule and passes the rest, so each rule is seen
  # dropping a model on its own.
  describe "each rule alone" do
    test "an OpenAI shutdown date drops a model that would otherwise be kept" do
      body = %{"data" => [openai("gpt-5.5", "2027-06-01"), openai("gpt-5.4", nil)]}
      assert VendorModels.read(:openai, body, @url) == {:ok, ["gpt-5.4"]}
    end

    test "a deprecated or retired Anthropic model is dropped; one with no lifecycle is kept" do
      body = %{
        "data" => [
          anthropic("claude-opus-4-8", "deprecated"),
          anthropic("claude-opus-5", "retired"),
          anthropic("claude-sonnet-4-6", "active"),
          Map.delete(anthropic("claude-fable-5-1", "active"), "lifecycle")
        ],
        "has_more" => false
      }

      assert VendorModels.read(:anthropic, body, @url) ==
               {:ok, ["claude-fable-5-1", "claude-sonnet-4-6"]}
    end

    test "a model released before 2026 is dropped, one released at its first second is kept" do
      first_second = DateTime.to_unix(~U[2026-01-01 00:00:00Z])

      body = %{
        "models" => [
          %{"id" => "grok-4.6", "created" => first_second},
          %{"id" => "grok-4.5", "created" => first_second - 1}
        ]
      }

      assert VendorModels.read(:xai, body, @url) == {:ok, ["grok-4.6"]}
    end

    test "a model with no usable date is dropped" do
      openai_body = %{
        "data" => [
          %{"id" => "gpt-5.5", "shutdown_date" => nil},
          %{"id" => "gpt-5.4", "created" => "1772691852", "shutdown_date" => nil}
        ]
      }

      assert VendorModels.read(:openai, openai_body, @url) == {:ok, []}

      anthropic_body = %{
        "data" => [
          Map.put(anthropic("claude-opus-4-8", "active"), "created_at", "last spring"),
          Map.delete(anthropic("claude-opus-5", "active"), "created_at")
        ]
      }

      assert VendorModels.read(:anthropic, anthropic_body, @url) == {:ok, []}
    end

    test "an entry without a string id is dropped and the rest are kept" do
      body = %{
        "models" => [
          %{"created" => 1_788_307_200},
          %{"id" => 47, "created" => 1_788_307_200},
          %{"id" => "grok-4.7", "created" => 1_788_307_200},
          "grok-4.6"
        ]
      }

      assert VendorModels.read(:xai, body, @url) == {:ok, ["grok-4.7"]}
    end
  end

  describe "a body of the wrong shape" do
    test "is an unexpected response naming the address" do
      expected = {:error, "unexpected response from #{@url}"}

      assert VendorModels.read(:openai, %{"models" => []}, @url) == expected
      assert VendorModels.read(:anthropic, %{"data" => "none"}, @url) == expected
      assert VendorModels.read(:xai, %{"data" => []}, @url) == expected
    end

    test "an Anthropic list with more pages is refused rather than read in part" do
      body = %{"data" => [anthropic("claude-opus-5-5", "active")], "has_more" => true}

      assert {:error, sentence} = VendorModels.read(:anthropic, body, @url)
      assert sentence =~ "more than one page"
      assert sentence =~ @url
    end
  end

  defp openai(id, shutdown_date),
    do: %{"id" => id, "created" => 1_776_824_847, "shutdown_date" => shutdown_date}

  defp anthropic(id, lifecycle),
    do: %{"id" => id, "created_at" => "2026-05-28T00:00:00Z", "lifecycle" => lifecycle}
end
