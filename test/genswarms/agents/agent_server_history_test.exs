defmodule Genswarms.Agents.AgentServerHistoryTest do
  use ExUnit.Case, async: false

  alias Genswarms.Agents.AgentServer
  alias Genswarms.SwarmManager

  test "state.history is bounded at 1000 entries and retains newest entries" do
    swarm = "history-cap-#{System.unique_integer([:positive])}"

    {:ok, ^swarm} =
      SwarmManager.start_from_config(%{
        name: swarm,
        agents: [%{name: :hist_agent, backend: :mock}],
        topology: []
      })

    on_exit(fn -> SwarmManager.stop(swarm) end)

    pid = GenServer.whereis(AgentServer.via_tuple(swarm, :hist_agent))
    assert is_pid(pid)
    assert :idle == AgentServer.get_state(swarm, :hist_agent)

    # Each task + completion records 2 history entries (task + outgoing),
    # so 600 turns generate 1200 entries, exceeding the 1000-entry cap.
    for i <- 1..600 do
      assert :ok = AgentServer.send_task(swarm, :hist_agent, "task-#{i}")
      send(pid, {:mock_port, {:data, "<<TURN_COMPLETE>>"}})
    end

    state = :sys.get_state(pid)
    history = AgentServer.get_history(swarm, :hist_agent, 2000)

    assert length(state.history) == 1000
    assert length(history) == 1000

    task_contents =
      history
      |> Enum.filter(&(&1.type == :task))
      |> Enum.map(& &1.content)

    assert hd(task_contents) == "task-600"
    refute "task-1" in task_contents
  end
end
