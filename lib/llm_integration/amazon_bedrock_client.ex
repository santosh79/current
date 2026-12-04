defmodule Current.LLMClient.Bedrock do
  @moduledoc """
  Amazon Bedrock client using the Converse API and bearer authentication.

  Model IDs and inference profile IDs are explicitly configured.
  Current does not discover or manage AWS resources.
  """

  @behaviour Current.LLMClient

  alias Current.LLMClient.{HTTP, Messages}

  @default_region "us-east-1"
  @region_pattern ~r/\A[a-z]{2}(?:-[a-z]+)+-\d+\z/

  @impl true
  def provider(), do: "bedrock"

  @impl true
  def list_models(_timeout_ms) do
    with {:ok, _key} <- api_key(),
         {:ok, _region} <- region() do
      models = Keyword.get(config(), :models, [])

      if is_list(models) and Enum.all?(models, &valid_model?/1) do
        {:ok, Enum.uniq(models)}
      else
        {:error, :invalid_bedrock_models}
      end
    end
  end

  @impl true
  def complete(messages, timeout_ms, model)
      when is_list(messages) and is_integer(timeout_ms) and timeout_ms > 0 and is_binary(model) do
    with {:ok, api_key} <- api_key(),
         {:ok, region} <- region(),
         {:ok, body} <- encode_request(messages),
         {:ok, response} <- request(api_key, region, model, body, timeout_ms) do
      decode_response(response)
    end
  end

  defp config do
    Application.get_env(:current, __MODULE__, [])
  end

  defp valid_model?(model) do
    is_binary(model) and model != "" and String.trim(model) == model
  end

  # Read per call, like the configured base URL.
  defp api_key do
    case System.get_env("AWS_BEARER_TOKEN_BEDROCK") do
      key when key in [nil, ""] -> {:error, :missing_bedrock_api_key}
      key -> {:ok, key}
    end
  end

  defp region do
    raw =
      non_empty_env("AWS_REGION") ||
        non_empty_env("AWS_DEFAULT_REGION") ||
        Keyword.get(config(), :region) ||
        @default_region

    if is_binary(raw) and Regex.match?(@region_pattern, raw) do
      {:ok, raw}
    else
      {:error, :invalid_aws_region}
    end
  end

  defp non_empty_env(name) do
    case System.get_env(name) do
      value when value in [nil, ""] -> nil
      value -> value
    end
  end

  defp request(api_key, region, model, body, timeout_ms) do
    base_url = "https://bedrock-runtime.#{region}.amazonaws.com"
    path = "/model/#{URI.encode(model, &URI.char_unreserved?/1)}/converse"

    headers = [
      {~c"authorization", ~c"Bearer " ++ String.to_charlist(api_key)}
    ]

    with {:ok, endpoint} <- HTTP.endpoint(__MODULE__, base_url, path) do
      HTTP.request(
        :post,
        {endpoint, headers, ~c"application/json", body},
        timeout_ms
      )
    end
  end

  @doc false
  def encode_request(messages) do
    {system, chat} = Messages.split_system(messages)

    body =
      %{
        "messages" => Enum.map(chat, &encode_message/1)
      }
      |> maybe_put_system(system)

    {:ok, JSON.encode!(body)}
  rescue
    error ->
      {:error, {:request_encode_failed, Exception.message(error)}}
  end

  defp encode_message(%{role: :user, content: content}),
    do: %{"role" => "user", "content" => [%{"text" => content}]}

  defp encode_message(%{role: :assistant, content: content}),
    do: %{"role" => "assistant", "content" => [%{"text" => content}]}

  defp maybe_put_system(payload, nil), do: payload
  defp maybe_put_system(payload, system), do: Map.put(payload, "system", [%{"text" => system}])

  @doc false
  def decode_response(body) do
    with {:ok, response} <- JSON.decode(body),
         {:ok, content} <- fetch_content(response),
         text when text != "" <- content_text(content) do
      {:ok, %{text: text, usage: normalize_usage(response["usage"])}}
    else
      {:error, reason} ->
        {:error, reason}

      "" ->
        {:error, :no_output_text}
    end
  end

  defp fetch_content(%{"stopReason" => "max_tokens"}) do
    {:error, {:truncated, :max_tokens}}
  end

  defp fetch_content(%{
         "stopReason" => "end_turn",
         "output" => %{"message" => %{"content" => content}}
       })
       when is_list(content) do
    {:ok, content}
  end

  defp fetch_content(%{"stopReason" => reason}) when reason != "end_turn" do
    {:error, {:unexpected_stop_reason, reason}}
  end

  defp fetch_content(_response) do
    {:error, :missing_output}
  end

  # Exclude reasoningContent and other non-text blocks so thinking text never
  # leaks into the JSON proposal.
  defp content_text(content) do
    content
    |> Enum.flat_map(fn
      %{"text" => text} when is_binary(text) -> [text]
      _ -> []
    end)
    |> Enum.join()
  end

  # Per AWS Bedrock Converse docs, when prompt caching is used, inputTokens holds
  # only non-cached input tokens; total input = inputTokens + cacheWrite + cacheRead.
  defp normalize_usage(%{"inputTokens" => input, "outputTokens" => output} = usage)
       when is_integer(input) and input >= 0 and is_integer(output) and output >= 0 do
    with {:ok, cache_write} <- optional_count(usage, "cacheWriteInputTokens"),
         {:ok, cache_read} <- optional_count(usage, "cacheReadInputTokens") do
      aggregate_input = input + cache_write + cache_read

      %{
        input_tokens: aggregate_input,
        output_tokens: output,
        total_tokens: aggregate_input + output
      }
      |> put_optional_count(
        usage,
        "cacheWriteInputTokens",
        :cache_creation_input_tokens,
        cache_write
      )
      |> put_optional_count(usage, "cacheReadInputTokens", :cache_read_input_tokens, cache_read)
    else
      :error -> nil
    end
  end

  defp normalize_usage(_usage), do: nil

  defp optional_count(usage, key) do
    case Map.fetch(usage, key) do
      :error -> {:ok, 0}
      {:ok, count} when is_integer(count) and count >= 0 -> {:ok, count}
      {:ok, _invalid} -> :error
    end
  end

  defp put_optional_count(normalized, source, source_key, target_key, count) do
    if Map.has_key?(source, source_key) do
      Map.put(normalized, target_key, count)
    else
      normalized
    end
  end
end
