defmodule Skein.Runtime.Llm.RedirectTest do
  @moduledoc """
  A model call carries the prompt and a key. When the server answers with a
  redirect, nothing may go to the address that it names.
  """
  use ExUnit.Case, async: false

  alias Skein.Runtime.Llm.AnthropicBackend
  alias Skein.Runtime.Llm.AwsSsoProvider
  alias Skein.Runtime.Llm.AwsWebIdentityProvider
  alias Skein.Runtime.Llm.BedrockBackend
  alias Skein.Runtime.Llm.Error
  alias Skein.Runtime.Llm.OpenAiCompatibleBackend
  alias Skein.Runtime.ScriptedServer

  @statuses [301, 302, 303, 307, 308]

  # Two servers: the first sends every request to the second.
  defp redirect(status) do
    second =
      ScriptedServer.start(fn _number, _request ->
        ["HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 2\r\n\r\n{}"]
      end)

    first =
      ScriptedServer.start(fn _number, _request ->
        [
          "HTTP/1.1 #{status} Moved\r\nlocation: http://127.0.0.1:#{second}/elsewhere\r\n" <>
            "content-length: 0\r\n\r\n"
        ]
      end)

    {first, second}
  end

  defp assert_stays({first, second}) do
    assert_received {:request, ^first, _request}
    refute_received {:request, ^first, _request}
    refute_received {:request, ^second, _request}
  end

  defp put_app_env(key, value) do
    previous = Application.fetch_env(:skein_runtime, key)
    Application.put_env(:skein_runtime, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:skein_runtime, key, value)
        :error -> Application.delete_env(:skein_runtime, key)
      end
    end)
  end

  defp put_system_env(variables) do
    previous = Map.new(variables, fn {name, _value} -> {name, System.get_env(name)} end)
    System.put_env(variables)
    on_exit(fn -> System.put_env(previous) end)
  end

  defp anthropic(port, function, arguments) do
    put_app_env(:anthropic_api_key, "test-key")
    put_app_env(:anthropic_api_url, "http://127.0.0.1:#{port}/v1/messages")
    apply(AnthropicBackend, function, arguments)
  end

  defp openai_compatible(port, function, arguments) do
    config = %{base_url: "http://127.0.0.1:#{port}/v1", api_key: "test-key"}
    apply(OpenAiCompatibleBackend, function, arguments ++ [config])
  end

  defp bedrock(port, function, arguments) do
    config = %{
      base_url: "http://127.0.0.1:#{port}",
      region: "us-west-2",
      access_key_id: "AKIATESTKEY",
      secret_access_key: "test-secret"
    }

    apply(BedrockBackend, function, arguments ++ [config])
  end

  @calls [
    {:anthropic, :chat, ["model", "system", "prompt"]},
    {:anthropic, :json, ["model", "system", "prompt", Macro.escape(%{"type" => "object"})]},
    {:anthropic, :stream, ["model", "system", "prompt"]},
    {:openai_compatible, :chat, ["model", "system", "prompt"]},
    {:openai_compatible, :json,
     ["model", "system", "prompt", Macro.escape(%{"type" => "object"})]},
    {:openai_compatible, :stream, ["model", "system", "prompt"]},
    {:openai_compatible, :embed, ["model", "prompt"]},
    {:bedrock, :chat, ["model", "system", "prompt"]},
    {:bedrock, :json, ["model", "system", "prompt", Macro.escape(%{"type" => "object"})]},
    {:bedrock, :stream, ["model", "system", "prompt"]},
    {:bedrock, :embed, ["amazon.titan-embed-text-v2:0", "prompt"]}
  ]

  for {backend, function, arguments} <- @calls do
    test "#{backend}: llm.#{function} does not follow a redirect" do
      for status <- @statuses do
        {first, _second} = servers = redirect(status)

        assert {:error, %Error{kind: :provider_error, detail: detail}} =
                 unquote(backend)(first, unquote(function), unquote(arguments))

        assert detail.code == "#{status}"
        assert detail.message =~ "redirect"
        assert_stays(servers)
      end
    end
  end

  test "an AWS web identity token does not follow a redirect" do
    token_file = Path.join(System.tmp_dir!(), "skein-token-#{System.unique_integer([:positive])}")
    File.write!(token_file, "the-oidc-token")
    on_exit(fn -> File.rm(token_file) end)

    put_system_env(%{
      "AWS_WEB_IDENTITY_TOKEN_FILE" => token_file,
      "AWS_ROLE_ARN" => "arn:aws:iam::123456789012:role/skein-service"
    })

    for status <- @statuses do
      {first, _second} = servers = redirect(status)

      assert {:error, {:sts_error, ^status}} =
               AwsWebIdentityProvider.fetch(%{sts_base_url: "http://127.0.0.1:#{first}"})

      assert_stays(servers)
    end
  end

  @tag :tmp_dir
  test "an AWS single sign-on token does not follow a redirect", %{tmp_dir: folder} do
    config_file = Path.join(folder, "config")

    File.write!(config_file, """
    [profile dev]
    sso_start_url = https://my-org.awsapps.com/start
    sso_region = us-east-1
    sso_account_id = 123456789012
    sso_role_name = Developer
    """)

    name = :crypto.hash(:sha, "https://my-org.awsapps.com/start") |> Base.encode16(case: :lower)

    File.write!(
      Path.join(folder, name <> ".json"),
      Jason.encode!(%{"accessToken" => "the-sso-token", "expiresAt" => "2099-01-01T00:00:00Z"})
    )

    for status <- @statuses do
      {first, _second} = servers = redirect(status)

      assert {:error, {:sso_portal_error, ^status}} =
               AwsSsoProvider.fetch(%{
                 profile: "dev",
                 config_file: config_file,
                 sso_cache_dir: folder,
                 sso_portal_base_url: "http://127.0.0.1:#{first}"
               })

      assert_stays(servers)
    end
  end
end
