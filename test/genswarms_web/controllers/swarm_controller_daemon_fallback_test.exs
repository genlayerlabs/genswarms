defmodule GenswarmsWeb.SwarmControllerDaemonFallbackTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest

  alias Genswarms.CLI.SwarmRegistry
  alias GenswarmsWeb.SwarmController

  setup do
    SwarmRegistry.init()
    tmp = Path.join(System.tmp_dir!(), "daemon_fallback_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)

    swarm = "daemon-fb-#{System.unique_integer([:positive])}"
    config_path = Path.join(tmp, "#{swarm}.exs")

    File.write!(config_path, """
    %{
      name: #{inspect(swarm)},
      agents: [
        %{name: :bw, backend: :bwrap},
        %{name: :mk, backend: :mock}
      ],
      topology: []
    }
    """)

    {:ok, _} = SwarmRegistry.register_swarm(swarm, 999_999_999, config_path)

    on_exit(fn ->
      SwarmRegistry.delete_swarm(swarm)
      File.rm_rf!(tmp)
    end)

    {:ok, swarm: swarm, config_path: config_path}
  end

  test "show/2 falls back to SQLite registry when SwarmManager returns {:error, :not_found} and formats bwrap/mock backends",
       %{swarm: swarm} do
    conn = build_conn() |> SwarmController.show(%{"name" => swarm})
    assert conn.status == 200

    body = Jason.decode!(conn.resp_body)
    assert body["name"] == swarm
    assert body["status"] == "stopped"

    backends_by_name = Map.new(body["agents"], fn a -> {a["name"], a["backend_type"]} end)
    assert backends_by_name["bw"] == "bwrap"
    assert backends_by_name["mk"] == "mock"
  end

  test "delete/2 falls back to stop_daemon_swarm when SwarmManager returns {:error, :not_found}",
       %{swarm: swarm, config_path: config_path} do
    conn = build_conn() |> SwarmController.delete(%{"name" => swarm})
    assert conn.status == 200

    body = Jason.decode!(conn.resp_body)
    assert body["status"] == "stopped"
    assert body["swarm_name"] == swarm
    assert body["config_path"] == config_path

    assert {:ok, %{status: :stopped}} = SwarmRegistry.get_swarm(swarm)
  end

  test "pause/2 and resume/2 return 404 for unknown swarms" do
    unknown = "does-not-exist-#{System.unique_integer([:positive])}"

    pause_conn = build_conn() |> SwarmController.pause(%{"name" => unknown})
    assert pause_conn.status == 404

    resume_conn = build_conn() |> SwarmController.resume(%{"name" => unknown})
    assert resume_conn.status == 404
  end

  test "daemon launcher passes config_path and log_file as positional args without shell interpolation" do
    evil_config = "/tmp/$(touch /tmp/pwned)'\";`id`.exs"
    evil_log = "/tmp/log with spaces $(whoami).log"

    {sh, args} = Mix.Tasks.Genswarms.Start.build_daemon_exec(evil_config, evil_log)

    assert is_binary(sh)
    assert ["-c", script, "--", ^evil_config, ^evil_log] = args
    refute String.contains?(script, evil_config)
    refute String.contains?(script, evil_log)
    assert String.contains?(script, ~S("$1"))
    assert String.contains?(script, ~S("$2"))
  end
end
