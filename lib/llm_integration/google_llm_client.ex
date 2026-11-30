defmodule Current.LLMClient.Google do
  @behaviour Current.LLMClient

  alias Current.LLMClient.{HTTP, Messages}

  @base_url "https://generativelanguage.googleapis.com/v1beta"

  @impl true
  def provider(), do: "google"

  @impl true
  def list_models(timeout_ms) when is_integer(timeout_ms) and timeout_ms > 0 do
    with {:ok, api_key} <- api_key(),
         {:ok, body} <- request_models(api_key, timeout_ms) do
      decode_models(body)
    end
  end

  @impl true
  def complete(messages, timeout_ms, model)
      when is_list(messages) and is_integer(timeout_ms) and timeout_ms > 0 and is_binary(model) do
    with {:ok, api_key} <- api_key(),
         {:ok, body} <- encode_request(messages),
         {:ok, response} <- request(api_key, model, body, timeout_ms) do
      decode_response(response)
    end
  end

  # Read per call, like the configured base URL.
  defp api_key do
    case System.get_env("GEMINI_API_KEY") do
      key when key in [nil, ""] -> {:error, :missing_gemini_api_key}
      key -> {:ok, key}
    end
  end

  defp request_models(api_key, timeout_ms) do
    headers = [
      {~c"x-goog-api-key", String.to_charlist(api_key)}
    ]

    with {:ok, endpoint} <- HTTP.endpoint(__MODULE__, @base_url, "/models?pageSize=1000") do
      HTTP.request(:get, {endpoint, headers}, timeout_ms)
    end
  end

  defp decode_models(body) do
    with {:ok, %{"models" => models}} when is_list(models) <- JSON.decode(body) do
      model_ids =
        models
        |> Enum.flat_map(fn
          %{"name" => "models/" <> id, "supportedGenerationMethods" => methods}
          when is_binary(id) and id != "" and is_list(methods) ->
            if "generateContent" in methods, do: [id], else: []

          _ ->
            []
        end)
        |> Enum.sort()

      {:ok, model_ids}
    else
      {:ok, _unexpected} -> {:error, :missing_models}
      {:error, reason} -> {:error, {:decode_failed, reason}}
    end
  end

  defp request(api_key, model, body, timeout_ms) do
    headers = [
      {~c"x-goog-api-key", String.to_charlist(api_key)}
    ]

    path = "/models/#{URI.encode(model, &URI.char_unreserved?/1)}:generateContent"

    with {:ok, endpoint} <- HTTP.endpoint(__MODULE__, @base_url, path) do
      HTTP.request(:post, {endpoint, headers, ~c"application/json", body}, timeout_ms)
    end
  end

  defp encode_request(messages) do
    {system, chat} = Messages.split_system(messages)

    body =
      %{
        "contents" => Enum.map(chat, &encode_message/1)
      }
      |> then(fn payload ->
        if system do
          Map.put(payload, "systemInstruction", %{"parts" => [%{"text" => system}]})
        else
          payload
        end
      end)

    {:ok, JSON.encode!(body)}
  rescue
    error ->
      {:error, {:request_encode_failed, Exception.message(error)}}
  end

  # Gemini uses "model" rather than "assistant" for prior model turns.
  defp encode_message(%{role: :assistant, content: content}),
    do: %{"role" => "model", "parts" => [%{"text" => content}]}

  defp encode_message(%{role: :user, content: content}),
    do: %{"role" => "user", "parts" => [%{"text" => content}]}

  @doc false
  def decode_response(body) do
    with {:ok, response} <- JSON.decode(body),
         {:ok, parts} <- fetch_parts(response),
         text when text != "" <- parts_text(parts) do
      {:ok, %{text: text, usage: normalize_usage(response["usageMetadata"])}}
    else
      {:error, reason} ->
        {:error, reason}

      "" ->
        {:error, :no_output_text}
    end
  end

  defp fetch_parts(%{"candidates" => [%{"finishReason" => "MAX_TOKENS"} | _]}) do
    {:error, {:truncated, :max_tokens}}
  end

  defp fetch_parts(%{"candidates" => [%{"content" => %{"parts" => parts}} | _]})
       when is_list(parts) do
    {:ok, parts}
  end

  defp fetch_parts(_response) do
    {:error, :missing_candidates}
  end

  # Exclude thinking/thought parts so they are never concatenated into the JSON proposal.
  defp parts_text(parts) do
    parts
    |> Enum.flat_map(fn
      %{"text" => text, "thought" => true} when is_binary(text) -> []
      %{"text" => text} when is_binary(text) -> [text]
      _ -> []
    end)
    |> Enum.join()
  end

  defp normalize_usage(%{"promptTokenCount" => input} = usage)
       when is_integer(input) and input >= 0 do
    with {:ok, candidates} <- optional_count(usage, "candidatesTokenCount"),
         {:ok, thoughts} <- optional_count(usage, "thoughtsTokenCount"),
         {:ok, cached} <- optional_count(usage, "cachedContentTokenCount") do
      output = candidates + thoughts

      total =
        case Map.get(usage, "totalTokenCount") do
          n when is_integer(n) and n >= 0 -> n
          _ -> input + output
        end

      %{
        input_tokens: input,
        output_tokens: output,
        total_tokens: total
      }
      |> then(fn normalized ->
        if Map.has_key?(usage, "cachedContentTokenCount") do
          Map.put(normalized, :cache_read_input_tokens, cached)
        else
          normalized
        end
      end)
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
end
