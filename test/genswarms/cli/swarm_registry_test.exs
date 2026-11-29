defmodule Genswarms.CLI.SwarmRegistryTest do
  use ExUnit.Case, async: false

  alias Genswarms.CLI.SwarmRegistry

  setup do
    tmp =
      Path.join(System.tmp_dir!(), "swarm_registry_test_#{System.unique_integer([:positive])}")

    swarms_dir = Path.join(tmp, "swarms")
    File.mkdir_p!(swarms_dir)

    orig_data_dir = Application.get_env(:genswarms, :swarm_data_dir)
    Application.put_env(:genswarms, :swarm_data_dir, swarms_dir)
    SwarmRegistry.init()

    on_exit(fn ->
      if is_nil(orig_data_dir) do
        Application.delete_env(:genswarms, :swarm_data_dir)
      else
        Application.put_env(:genswarms, :swarm_data_dir, orig_data_dir)
      end

      File.rm_rf!(tmp)
    end)

    {:ok, tmp: tmp, swarms_dir: swarms_dir}
  end

  test "delete_swarm_files/1 rejects path traversal names without touching parent files", %{
    tmp: tmp,
    swarms_dir: swarms_dir
  } do
    victim = Path.join(tmp, "victim")
    File.mkdir_p!(victim)
    victim_file = Path.join(victim, "keep.txt")
    File.write!(victim_file, "important")

    for bad_name <- ["..", ".", "../victim", "../../etc", "foo/bar", "foo\\bar", "", "a\0b"] do
      assert {:error, :invalid_swarm_name} = SwarmRegistry.delete_swarm_files(bad_name)
    end

    assert File.exists?(victim_file)
    assert File.dir?(swarms_dir)
  end

  test "delete_swarm_files/1 removes valid swarm directory inside swarms_dir", %{
    swarms_dir: swarms_dir
  } do
    swarm_name = "valid-swarm-#{System.unique_integer([:positive])}"
    swarm_dir = Path.join(swarms_dir, swarm_name)
    File.mkdir_p!(swarm_dir)
    File.write!(Path.join(swarm_dir, "state.txt"), "data")

    assert :ok = SwarmRegistry.delete_swarm_files(swarm_name)
    refute File.exists?(swarm_dir)
  end

  test "delete_swarm/1 removes matching swarm_commands rows" do
    swarm = "cmd-cleanup-#{System.unique_integer([:positive])}"
    other = "cmd-other-#{System.unique_integer([:positive])}"

    on_exit(fn ->
      SwarmRegistry.delete_swarm(swarm)
      SwarmRegistry.delete_swarm(other)
    end)

    {:ok, _} = SwarmRegistry.register_swarm(swarm, 999_999, "/tmp/a.exs")
    {:ok, cmd_id} = SwarmRegistry.enqueue_command(swarm, :restart_agent, %{name: "a"})
    {:ok, other_cmd_id} = SwarmRegistry.enqueue_command(other, :restart_agent, %{name: "b"})

    assert [%{id: ^cmd_id}] = SwarmRegistry.get_pending_commands(swarm)

    assert :ok = SwarmRegistry.delete_swarm(swarm)
    assert {:error, :not_found} = SwarmRegistry.get_swarm(swarm)
    assert SwarmRegistry.get_pending_commands(swarm) == []
    assert SwarmRegistry.get_command_result(cmd_id) == nil

    # Other swarm's commands remain intact
    assert [%{id: ^other_cmd_id}] = SwarmRegistry.get_pending_commands(other)
  end
end
