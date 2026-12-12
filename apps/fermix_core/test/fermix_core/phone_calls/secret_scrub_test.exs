defmodule FermixCore.PhoneCalls.SecretScrubTest do
  @moduledoc """
  The scrub every word a voice vendor says passes through before it reaches
  a call's worker (`PhoneCalls.SecretScrub`): every form a secret can take
  inside a message, and the walk over any term. Pure; every key and password
  is invented.
  """

  use ExUnit.Case, async: true

  alias FermixCore.PhoneCalls.SecretScrub

  @api_key "sk-invented-key-0001"
  @password "pw-Invented-7731"
  # A password with characters `inspect/1` and JSON write escaped.
  @odd_password ~s(pw"In\\vent/é-7731)

  describe "scrubber/1" do
    test "every form a message can carry a secret in is scrubbed" do
      scrub = SecretScrub.scrubber([@api_key <> "\n", @odd_password])

      for carried <- [
            @api_key,
            "Bearer " <> @api_key,
            @odd_password,
            inspect(@odd_password),
            Jason.encode!(%{"password" => @odd_password}),
            Jason.encode!(%{"password" => @odd_password}, escape: :unicode_safe),
            Jason.encode!(%{"password" => @odd_password}, escape: :html_safe),
            Jason.encode!(%{"auth" => "Bearer " <> @api_key})
          ] do
        scrubbed = scrub.("vendor said: " <> carried)
        assert scrubbed =~ "[REDACTED]", carried
        refute scrubbed =~ @api_key, carried
        refute scrubbed =~ "In", carried
      end
    end

    test "every string of a term is scrubbed, its keys too, and its shape kept" do
      scrub = SecretScrub.scrubber([@api_key, @password])

      event =
        {:unknown, "vendor.#{@api_key}",
         %{
           "detail" => ["ok", %{@password => {:nested, "Bearer #{@api_key}"}}],
           "count" => 3
         }}

      assert scrub.(event) ==
               {:unknown, "vendor.[REDACTED]",
                %{
                  "detail" => ["ok", %{"[REDACTED]" => {:nested, "Bearer [REDACTED]"}}],
                  "count" => 3
                }}

      error = %RuntimeError{message: "refused #{@password}"}

      assert scrub.({:transport, error}) ==
               {:transport, %RuntimeError{message: "refused [REDACTED]"}}

      assert scrub.({:closed, :local_close, 1000, self()}) ==
               {:closed, :local_close, 1000, self()}
    end

    test "a part nested past the bound is replaced whole, never passed on unread" do
      scrub = SecretScrub.scrubber([@api_key])
      deep = Enum.reduce(1..40, @api_key, fn _level, inner -> [inner] end)

      refute inspect(scrub.(deep), limit: :infinity) =~ @api_key
      assert inspect(scrub.(deep), limit: :infinity) =~ "[REDACTED]"
    end

    test "the function prints none of the secrets it scrubs" do
      scrub = SecretScrub.scrubber([@api_key, @password])
      printed = inspect(scrub, limit: :infinity, printable_limit: :infinity)

      refute printed =~ @api_key
      refute printed =~ @password
    end

    test "the encodings a credential travels in are scrubbed too" do
      scrub = SecretScrub.scrubber([@api_key, @odd_password])
      percent = URI.encode(@odd_password, &URI.char_unreserved?/1)

      for carried <- [
            URI.encode_www_form(@odd_password),
            percent,
            String.replace(percent, ~r/%[0-9A-F]{2}/, &String.downcase/1),
            Base.encode64(@api_key),
            Base.url_encode64(@api_key, padding: false),
            # Basic auth: the password at any offset inside a longer encoding.
            Base.encode64("fermixtrunk01:" <> @odd_password),
            Base.encode64("u:" <> @odd_password),
            Base.encode64("ab:" <> @odd_password <> "!")
          ] do
        scrubbed = scrub.("auth=" <> carried <> "; next")
        assert scrubbed =~ "[REDACTED]", carried
        refute scrubbed =~ carried, carried
      end
    end

    test "a charlist, the shape of Erlang's transport reasons, is scrubbed and kept a charlist" do
      scrub = SecretScrub.scrubber([@api_key])

      reason =
        {:tls_alert, {:handshake_failure, ~c"refused Bearer " ++ String.to_charlist(@api_key)}}

      assert scrub.(reason) == {:tls_alert, {:handshake_failure, ~c"refused Bearer [REDACTED]"}}
    end

    test "any term is answered, an improper list and a bitstring included, and nothing raises" do
      scrub = SecretScrub.scrubber([@api_key])

      assert scrub.([@api_key | "Bearer " <> @api_key]) == ["[REDACTED]" | "Bearer [REDACTED]"]
      assert scrub.([1, 2 | :tail]) == [1, 2 | :tail]
      assert scrub.(<<1::3>>) == <<1::3>>
      assert scrub.(<<255, 0>> <> @api_key) == <<255, 0>> <> "[REDACTED]"
      assert scrub.(%{{@api_key, 1} => [@api_key]}) == %{{"[REDACTED]", 1} => ["[REDACTED]"]}
      assert is_function(scrub.(&String.upcase/1), 1)
    end

    # The shared scrub knows no vendor's way of quoting a key back: that rule
    # is the engine's own (`OpenAILive.scrubber/1`).
    test "a key quoted back masked is no form of it here" do
      masked = "Incorrect API key provided: sk-inve************0001."
      assert SecretScrub.scrubber([@api_key]).(masked) == masked
    end
  end

  describe "forms/1, text/2 and term/2" do
    test "the forms are longest first, and anything but a non-empty string is no secret" do
      forms = SecretScrub.forms([@password, "", nil, 7])

      assert @password in forms
      assert forms == Enum.sort_by(forms, &byte_size/1, :desc)
      assert SecretScrub.forms(["", nil]) == []
    end

    test "text/2 replaces each form; term/2 applies a rule to every string, keys included" do
      forms = SecretScrub.forms([@password])
      assert SecretScrub.text("pw=#{@password}.", forms) == "pw=[REDACTED]."

      assert SecretScrub.term(%{"a" => {"b", [~c"c"]}}, &String.upcase/1) ==
               %{"A" => {"B", [~c"C"]}}
    end
  end
end
