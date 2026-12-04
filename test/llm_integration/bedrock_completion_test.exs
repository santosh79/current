defmodule Current.LLMIntegration.BedrockCompletionTest do
  use ExUnit.Case, async: false

  alias Current.LLMClient.{Bedrock, HTTP}

  @moduletag :capture_log
  @timeout_ms 5_000

  setup do
    previous_config =
      for module <- [Bedrock, HTTP],
          do: {module, Application.fetch_env(:current, module)}

    previous_env =
      for name <- ["AWS_BEARER_TOKEN_BEDROCK", "AWS_REGION", "AWS_DEFAULT_REGION"],
          do: {name, System.get_env(name)}

    on_exit(fn ->
      for {module, value} <- previous_config do
        case value do
          {:ok, config} -> Application.put_env(:current, module, config)
          :error -> Application.delete_env(:current, module)
        end
      end

      for {name, value} <- previous_env do
        if value == nil, do: System.delete_env(name), else: System.put_env(name, value)
      end
    end)

    System.put_env("AWS_BEARER_TOKEN_BEDROCK", "local-test-key")
    System.put_env("AWS_REGION", "us-east-1")
    System.delete_env("AWS_DEFAULT_REGION")
    :ok
  end

  test "complete posts an encoded conversation over verified HTTPS and decodes text and usage" do
    # The same generated-CA approach as HTTPHostnameTest: trust only this root,
    # with peer and hostname verification left enabled in the real transport.
    san = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}

    chain = %{
      root: [key: {:rsa, 2048, 65537}],
      intermediates: [],
      peer: [key: {:rsa, 2048, 65537}, extensions: [san]]
    }

    %{server_config: server_config, client_config: client_config} =
      :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})

    options =
      Keyword.take(server_config, [:cert, :key]) ++
        [ip: {127, 0, 0, 1}, active: false, mode: :binary, reuseaddr: true]

    {:ok, listener} = :ssl.listen(0, options)
    on_exit(fn -> :ssl.close(listener) end)
    {:ok, {_ip, port}} = :ssl.sockname(listener)

    Application.put_env(:current, HTTP, cacerts: Keyword.fetch!(client_config, :cacerts))
    Application.put_env(:current, Bedrock, base_url: "https://localhost:#{port}")

    response =
      JSON.encode!(%{
        "stopReason" => "end_turn",
        "output" => %{"message" => %{"content" => [%{"text" => "Completed."}]}},
        "usage" => %{"inputTokens" => 12, "outputTokens" => 3, "totalTokens" => 15}
      })

    owner = self()
    start_supervised!({Task, fn -> serve(listener, owner, response) end})

    messages = [
      %{role: :system, content: "Be concise."},
      %{role: :user, content: "Hello"},
      %{role: :assistant, content: "Hi"},
      %{role: :user, content: "Finish"}
    ]

    model = "arn:aws:bedrock:us-east-1:123456789012:inference-profile/example"

    assert Bedrock.complete(messages, @timeout_ms, model) ==
             {:ok,
              %{
                text: "Completed.",
                usage: %{input_tokens: 12, output_tokens: 3, total_tokens: 15}
              }}

    assert_receive {:request_received, head, body}, @timeout_ms
    [request_line | header_lines] = String.split(head, "\r\n")

    assert request_line ==
             "POST /model/arn%3Aaws%3Abedrock%3Aus-east-1%3A123456789012%3Ainference-profile%2Fexample/converse HTTP/1.1"

    headers =
      Map.new(header_lines, fn line ->
        [name, value] = String.split(line, ":", parts: 2)
        {String.downcase(name), String.trim(value)}
      end)

    assert headers["authorization"] == "Bearer local-test-key"
    assert headers["content-type"] == "application/json"

    assert JSON.decode!(body) == %{
             "system" => [%{"text" => "Be concise."}],
             "messages" => [
               %{"role" => "user", "content" => [%{"text" => "Hello"}]},
               %{"role" => "assistant", "content" => [%{"text" => "Hi"}]},
               %{"role" => "user", "content" => [%{"text" => "Finish"}]}
             ]
           }
  end

  defp serve(listener, owner, response) do
    {:ok, socket} = :ssl.transport_accept(listener, @timeout_ms)
    {:ok, socket} = :ssl.handshake(socket, @timeout_ms)

    try do
      {:ok, head, body} = read_request(socket)
      send(owner, {:request_received, head, body})

      :ok =
        :ssl.send(
          socket,
          "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" <>
            "Content-Length: #{byte_size(response)}\r\nConnection: close\r\n\r\n" <> response
        )
    after
      :ssl.close(socket)
    end
  end

  # TLS records need not align with the HTTP header or body boundaries.
  defp read_request(socket, acc \\ "") do
    case :binary.split(acc, "\r\n\r\n") do
      [head, body] ->
        [_, length] = Regex.run(~r/content-length:\s*(\d+)/i, head)

        if byte_size(body) >= String.to_integer(length) do
          {:ok, head, body}
        else
          read_more(socket, acc)
        end

      _ ->
        read_more(socket, acc)
    end
  end

  defp read_more(socket, acc) do
    case :ssl.recv(socket, 0, @timeout_ms) do
      {:ok, data} -> read_request(socket, acc <> data)
      {:error, _reason} = error -> error
    end
  end
end
