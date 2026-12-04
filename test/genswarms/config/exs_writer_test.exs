defmodule Genswarms.Config.ExsWriterTest do
  @moduledoc """
  Snapshots (`ExsWriter.to_exs_source/1`) must not persist secrets in cleartext
  (audit finding 30, CWE-312), while preserving non-secret config.
  """
  use ExUnit.Case, async: true

  alias Genswarms.Config.{ExsWriter, SwarmConfig}

  defp source(agents) do
    ExsWriter.to_exs_source(%SwarmConfig{
      name: "s",
      agents: agents,
      objects: [],
      topology: []
    })
  end

  test "redacts secret-looking keys in agent :config but keeps non-secret keys" do
    src =
      source([
        %{
          name: :worker,
          backend: :bwrap,
          config: %{
            api_key: "sk-live-SECRET",
            extra_env: %{"DB_PASSWORD" => "pw-SECRET", "LOG_LEVEL" => "info"},
            population_size: 10
          }
        }
      ])

    # secrets gone
    refute src =~ "sk-live-SECRET"
    refute src =~ "pw-SECRET"
    assert src =~ "[REDACTED]"

    # non-secret config preserved
    assert src =~ "population_size"
    assert src =~ "LOG_LEVEL"
    assert src =~ "info"
  end

  test "redacts secrets nested inside backend opts tuples" do
    src = source([%{name: :w, backend: {:docker, "img", %{api_key: "sk-SECRET2"}}}])

    refute src =~ "sk-SECRET2"
    assert src =~ "[REDACTED]"
    # non-secret backend data preserved
    assert src =~ "docker"
    assert src =~ "img"
  end

  test "catches assorted secret key spellings (token, password, secret, credential)" do
    src =
      source([
        %{
          name: :w,
          backend: :mock,
          config: %{
            "API_TOKEN" => "tok-SECRET",
            "service_secret" => "sec-SECRET",
            "user_password" => "pw-SECRET",
            "aws_credential" => "cred-SECRET"
          }
        }
      ])

    for leaked <- ["tok-SECRET", "sec-SECRET", "pw-SECRET", "cred-SECRET"] do
      refute src =~ leaked, "leaked #{leaked}"
    end
  end

  test "output remains valid, parseable Elixir" do
    src =
      source([%{name: :worker, backend: :bwrap, config: %{api_key: "sk-SECRET", n: 1}}])

    assert {:ok, _ast} = Code.string_to_quoted(src)
  end

  test "round-trips long and escaped literal data without inspection truncation" do
    values = %{
      "quoted \"map\" field" => %{"string field" => {:ok, "café🚀"}},
      numbers: Enum.to_list(1..80),
      text: String.duplicate("quoted \"value\"\n", 500),
      interpolation: ~S(#{raise "snapshot interpolation executed"}),
      bytes: <<255, 0, 34, 92>>,
      charlist: [65, 66, 67]
    }

    agent = %{
      name: :worker,
      backend: {:ssh, "user@host", %{key_path: "~/.ssh/id", port: 2222}},
      skills: ["quoted \"skill\".md"],
      model: "provider/model",
      endpoint: "https://example.test/v1",
      presets: [:base],
      config: values
    }

    object = %{name: :sink, handler: Genswarms.Objects.ObjectHandler, config: values}

    config = %SwarmConfig{
      name: "snapshot",
      agents: [agent],
      objects: [object],
      topology: [{:worker, :sink}]
    }

    src = ExsWriter.to_exs_source(config)
    assert {:ok, _ast} = Code.string_to_quoted(src)
    {restored, []} = Code.eval_string(src)

    assert restored == %{
             name: "snapshot",
             agents: [agent],
             objects: [object],
             topology: [{:worker, :sink}]
           }
  end

  test "agents without secrets are unaffected" do
    src = source([%{name: :plain, backend: :local, config: %{population_size: 5}}])
    refute src =~ "[REDACTED]"
    assert src =~ "population_size"
  end

  test "key_path is NOT redacted (it is a filename, not a secret)" do
    # Round-trip must preserve key_path so restored SSH agents still work.
    src = source([%{name: :sshagent, backend: :local, config: %{key_path: "~/.ssh/id_ed25519"}}])
    assert src =~ "~/.ssh/id_ed25519"
    refute src =~ "[REDACTED]"
  end

  test "api_key alongside key_path: only the secret is redacted" do
    src =
      source([
        %{name: :a, backend: :local, config: %{api_key: "sk-SECRET", key_path: "~/.ssh/id"}}
      ])

    refute src =~ "sk-SECRET"
    assert src =~ "~/.ssh/id"
    assert src =~ "[REDACTED]"
  end

  # A downstream app can pass a runtime struct (e.g. an API client) in agent
  # config. Structs don't implement Enumerable, so walking one with Map.new/2
  # used to raise Protocol.UndefinedError and crash the snapshot.
  defmodule FakeClient do
    defstruct [:base_url, :api_key]
  end

  test "structs in agent config do not crash the snapshot and still get redacted" do
    src =
      source([
        %{
          name: :w,
          backend:
            {:docker, "img", %{client: %FakeClient{base_url: "https://x", api_key: "sk-S"}}},
          config: %{
            client: %FakeClient{base_url: "https://api.example.com", api_key: "sk-STRUCT"},
            endpoint: %URI{scheme: "https", host: "example.com"}
          }
        }
      ])

    refute src =~ "sk-STRUCT"
    refute src =~ "sk-S\""
    assert src =~ "[REDACTED]"
    assert src =~ "https://api.example.com"
    assert src =~ "example.com"
  end

  test "structs keep their type through redaction" do
    src =
      source([
        %{name: :w, backend: :local, config: %{client: %FakeClient{api_key: "sk-T"}}}
      ])

    {snapshot, _} = Code.eval_string(src)
    [agent] = snapshot.agents
    assert %FakeClient{api_key: "[REDACTED]"} = agent.config.client
  end
end
