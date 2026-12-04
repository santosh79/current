defmodule Current.LLMIntegration.BedrockTest do
  use ExUnit.Case, async: false

  alias Current.LLMClient.Bedrock

  setup do
    previous_config = Application.fetch_env(:current, Bedrock)
    previous_key = System.get_env("AWS_BEARER_TOKEN_BEDROCK")
    previous_region = System.get_env("AWS_REGION")
    previous_default_region = System.get_env("AWS_DEFAULT_REGION")
    previous_models = System.get_env("CURRENT_BEDROCK_MODELS")

    on_exit(fn ->
      case previous_config do
        {:ok, value} -> Application.put_env(:current, Bedrock, value)
        :error -> Application.delete_env(:current, Bedrock)
      end

      restore_env("AWS_BEARER_TOKEN_BEDROCK", previous_key)
      restore_env("AWS_REGION", previous_region)
      restore_env("AWS_DEFAULT_REGION", previous_default_region)
      restore_env("CURRENT_BEDROCK_MODELS", previous_models)
    end)

    Application.delete_env(:current, Bedrock)
    System.delete_env("AWS_BEARER_TOKEN_BEDROCK")
    System.delete_env("AWS_REGION")
    System.delete_env("AWS_DEFAULT_REGION")
    System.delete_env("CURRENT_BEDROCK_MODELS")

    :ok
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)

  test "decodes Converse text while skipping reasoning blocks and normalizing cached usage" do
    body =
      JSON.encode!(%{
        "output" => %{
          "message" => %{
            "role" => "assistant",
            "content" => [
              %{"reasoningContent" => %{"reasoningText" => %{"text" => "internal thought"}}},
              %{"text" => ~s({"intents": []})}
            ]
          }
        },
        "stopReason" => "end_turn",
        "usage" => %{
          "inputTokens" => 20,
          "cacheWriteInputTokens" => 50,
          "cacheReadInputTokens" => 100,
          "outputTokens" => 30,
          "totalTokens" => 50
        }
      })

    assert {:ok,
            %{
              text: ~s({"intents": []}),
              usage: %{
                input_tokens: 170,
                output_tokens: 30,
                total_tokens: 200,
                cache_creation_input_tokens: 50,
                cache_read_input_tokens: 100
              }
            }} = Bedrock.decode_response(body)
  end

  test "treats max_tokens stopReason as truncation and missing/malformed usage as nil" do
    truncated =
      JSON.encode!(%{
        "output" => %{"message" => %{"role" => "assistant", "content" => [%{"text" => "cut"}]}},
        "stopReason" => "max_tokens"
      })

    assert Bedrock.decode_response(truncated) == {:error, {:truncated, :max_tokens}}

    no_usage =
      JSON.encode!(%{
        "output" => %{"message" => %{"role" => "assistant", "content" => [%{"text" => "ok"}]}},
        "stopReason" => "end_turn",
        "usage" => %{"inputTokens" => "bad", "outputTokens" => 4}
      })

    assert Bedrock.decode_response(no_usage) == {:ok, %{text: "ok", usage: nil}}
  end

  test "returns explicitly configured models without contacting AWS" do
    System.put_env("AWS_BEARER_TOKEN_BEDROCK", "test-key")
    models = ["amazon.nova-pro-v1:0", "us.anthropic.claude-sonnet-4-6"]

    Application.put_env(:current, Bedrock,
      models: models,
      base_url: "https://127.0.0.1:1"
    )

    assert Bedrock.list_models(1_000) == {:ok, models}
  end

  test "returns no models when none are configured" do
    System.put_env("AWS_BEARER_TOKEN_BEDROCK", "test-key")

    assert Bedrock.list_models(1_000) == {:ok, []}
  end

  test "rejects malformed model configuration" do
    System.put_env("AWS_BEARER_TOKEN_BEDROCK", "test-key")

    for models <- [nil, "model", [nil], [""], [" "], [" model-a "], [123]] do
      Application.put_env(:current, Bedrock, models: models)

      assert Bedrock.list_models(1_000) == {:error, :invalid_bedrock_models}
    end
  end

  test "deduplicates configured models" do
    System.put_env("AWS_BEARER_TOKEN_BEDROCK", "test-key")
    Application.put_env(:current, Bedrock, models: ["model-a", "model-b", "model-a"])

    assert Bedrock.list_models(1_000) == {:ok, ["model-a", "model-b"]}
  end

  test "runtime configuration trims, removes blanks and deduplicates environment models" do
    System.put_env("CURRENT_BEDROCK_MODELS", " model-a, ,model-b,,model-a ")

    config = Config.Reader.read!("config/runtime.exs", env: :test)

    assert config[:current][Bedrock][:models] == ["model-a", "model-b"]
  end

  test "an empty environment model list overrides application configuration" do
    for value <- ["", " , , "] do
      System.put_env("CURRENT_BEDROCK_MODELS", value)
      runtime = Config.Reader.read!("config/runtime.exs", env: :test)
      configured = [current: [{Bedrock, [models: ["existing-model"], region: "us-west-2"]}]]
      merged = Config.Reader.merge(configured, runtime)

      assert merged[:current][Bedrock][:models] == []
      assert merged[:current][Bedrock][:region] == "us-west-2"
    end
  end

  test "an unset environment model list preserves application configuration" do
    runtime = Config.Reader.read!("config/runtime.exs", env: :test)
    configured = [current: [{Bedrock, [models: ["existing-model"]]}]]
    merged = Config.Reader.merge(configured, runtime)

    assert merged[:current][Bedrock][:models] == ["existing-model"]
  end

  test "encodes a multi-turn conversation for Converse" do
    messages = [
      %{role: :system, content: "Produce a proposal."},
      %{role: :user, content: "Create hello.txt"},
      %{role: :assistant, content: "Requesting observations"},
      %{role: :user, content: "Here are the observations"}
    ]

    assert {:ok, body} = Bedrock.encode_request(messages)

    assert JSON.decode!(body) == %{
             "system" => [%{"text" => "Produce a proposal."}],
             "messages" => [
               %{"role" => "user", "content" => [%{"text" => "Create hello.txt"}]},
               %{"role" => "assistant", "content" => [%{"text" => "Requesting observations"}]},
               %{"role" => "user", "content" => [%{"text" => "Here are the observations"}]}
             ]
           }
  end

  test "encodes a conversation without a system message" do
    assert {:ok, body} = Bedrock.encode_request([%{role: :user, content: "Hello"}])

    assert JSON.decode!(body) == %{
             "messages" => [%{"role" => "user", "content" => [%{"text" => "Hello"}]}]
           }
  end

  test "refuses interrupted responses even when they contain text" do
    for reason <- [
          "guardrail_intervened",
          "content_filtered",
          "tool_use",
          "model_context_window_exceeded"
        ] do
      body =
        JSON.encode!(%{
          "stopReason" => reason,
          "output" => %{"message" => %{"content" => [%{"text" => ~s({"intents": []})}]}}
        })

      assert Bedrock.decode_response(body) == {:error, {:unexpected_stop_reason, reason}}
    end
  end

  test "requires a normal stop reason and nonempty output text" do
    missing_reason = %{"output" => %{"message" => %{"content" => [%{"text" => "ok"}]}}}
    assert Bedrock.decode_response(JSON.encode!(missing_reason)) == {:error, :missing_output}

    assert Bedrock.decode_response(JSON.encode!(%{"stopReason" => "end_turn"})) ==
             {:error, :missing_output}

    empty = %{
      "stopReason" => "end_turn",
      "output" => %{"message" => %{"content" => []}}
    }

    assert Bedrock.decode_response(JSON.encode!(empty)) == {:error, :no_output_text}
  end

  test "region precedence is AWS_REGION, AWS_DEFAULT_REGION, application config, default" do
    System.put_env("AWS_BEARER_TOKEN_BEDROCK", "test-key")

    for {region, default_region, configured_region, expected} <- [
          {"us-west-2", "invalid", "invalid", {:ok, []}},
          {"invalid", "us-west-2", "us-east-1", {:error, :invalid_aws_region}},
          {nil, "us-west-2", "invalid", {:ok, []}},
          {"", "us-west-2", "invalid", {:ok, []}},
          {nil, "invalid", "us-east-1", {:error, :invalid_aws_region}},
          {nil, nil, "us-west-2", {:ok, []}},
          {"", "", "us-west-2", {:ok, []}},
          {nil, nil, "invalid", {:error, :invalid_aws_region}},
          {nil, nil, nil, {:ok, []}},
          {"", "", nil, {:ok, []}}
        ] do
      restore_env("AWS_REGION", region)
      restore_env("AWS_DEFAULT_REGION", default_region)
      Application.put_env(:current, Bedrock, region: configured_region)

      assert Bedrock.list_models(1_000) == expected,
             "unexpected region precedence for #{inspect({region, default_region, configured_region})}"
    end
  end

  test "rejects missing bearer token or invalid AWS region" do
    System.delete_env("AWS_BEARER_TOKEN_BEDROCK")
    assert Bedrock.list_models(1_000) == {:error, :missing_bedrock_api_key}

    assert Bedrock.complete([], 1_000, "amazon.nova-pro-v1:0") ==
             {:error, :missing_bedrock_api_key}

    System.put_env("AWS_BEARER_TOKEN_BEDROCK", "test-key")
    System.put_env("AWS_REGION", "us-east-1.evil.example")
    assert Bedrock.list_models(1_000) == {:error, :invalid_aws_region}
    assert Bedrock.complete([], 1_000, "amazon.nova-pro-v1:0") == {:error, :invalid_aws_region}
  end
end
