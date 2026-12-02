defmodule Genswarms.Agents.WorkspaceSymlinkTest do
  @moduledoc """
  The agent owns its workspace (and its logs dir), so any entry in it may be a
  link it planted. Host-side writes, reads and deletes must stay inside.
  """
  use ExUnit.Case, async: false

  alias Genswarms.Agents.{Ask, LogWatcher}
  alias Genswarms.Backends.EgressGuard
  alias Genswarms.SwarmManager

  setup do
    base = Path.join(System.tmp_dir!(), "ws_link_#{System.unique_integer([:positive])}")
    ws = Path.join(base, "ws")
    outside = Path.join(base, "outside")
    File.mkdir_p!(ws)
    File.mkdir_p!(outside)
    on_exit(fn -> File.rm_rf(base) end)
    {:ok, ws: ws, outside: outside}
  end

  defp reply, do: Ask.envelope(nil, "c1", 0)

  defp old!(path), do: File.touch!(path, System.os_time(:second) - 10_000)

  describe "ask replies" do
    test "a linked .inbox is not followed", %{ws: ws, outside: outside} do
      File.ln_s!(outside, Path.join(ws, ".inbox"))
      assert {:error, _} = Ask.write_reply(ws, "c1", reply())
      assert File.ls!(outside) == []
    end

    test "a linked .inbox/replies is not followed or swept", %{ws: ws, outside: outside} do
      File.mkdir_p!(Path.join(ws, ".inbox"))
      File.ln_s!(outside, Path.join(ws, ".inbox/replies"))
      File.write!(Path.join(outside, "keep.json"), "host")
      old!(Path.join(outside, "keep.json"))

      assert {:error, _} = Ask.write_reply(ws, "c1", reply())
      assert File.ls!(outside) == ["keep.json"]
      assert File.read!(Path.join(outside, "keep.json")) == "host"
    end

    test "links at the tmp or final name are replaced, not written through",
         %{ws: ws, outside: outside} do
      dir = Path.join(ws, ".inbox/replies")
      File.mkdir_p!(dir)
      victim = Path.join(outside, "victim")
      File.write!(victim, "host")
      File.ln_s!(victim, Path.join(dir, ".tmp_c1"))
      File.ln_s!(victim, Path.join(dir, "c1.json"))

      assert :ok = Ask.write_reply(ws, "c1", reply())
      assert File.read!(victim) == "host"
      assert {:ok, %{type: :regular}} = File.lstat(Path.join(dir, "c1.json"))
    end
  end

  describe "file inbox" do
    test "message delivery does not follow a linked .inbox", %{ws: ws, outside: outside} do
      File.ln_s!(outside, Path.join(ws, ".inbox"))
      swarm = "ws-link-#{System.unique_integer([:positive])}"

      {:ok, ^swarm} =
        SwarmManager.start_from_config(%{
          name: swarm,
          agents: [%{name: :a, backend: :mock, config: %{workspace: ws}}],
          topology: []
        })

      on_exit(fn -> SwarmManager.stop(swarm) end)

      Genswarms.Agents.AgentServer.deliver_message(swarm, :a, :someone, "hi")
      Genswarms.Agents.AgentServer.get_status(swarm, :a)
      assert File.ls!(outside) == []
    end
  end

  describe "outbox and logs" do
    defp watcher(ws, logs) do
      start_supervised!(
        {LogWatcher, swarm_name: "ws-link", agent_name: :a, log_dir: logs, workspace: ws}
      )
    end

    test "a linked .outbox is neither read nor emptied", %{ws: ws, outside: outside} do
      File.ln_s!(outside, Path.join(ws, ".outbox"))
      host = Path.join(outside, "x.json")
      File.write!(host, ~s({"to":"nobody","content":"secret"}))

      pid = watcher(ws, Path.join(ws, "logs"))
      LogWatcher.sweep_outbox(pid)
      assert File.exists?(host)
    end

    test "a linked outbox file is not read", %{ws: ws, outside: outside} do
      host = Path.join(outside, "x.json")
      File.write!(host, ~s({"to":"nobody","content":"secret"}))
      File.mkdir_p!(Path.join(ws, ".outbox"))
      link = Path.join(ws, ".outbox/a.json")
      File.ln_s!(host, link)

      pid = watcher(ws, Path.join(ws, "logs"))
      assert LogWatcher.sweep_outbox(pid) == []
      # Skipped untouched (the old drain read it, then removed the link).
      assert {:ok, %{type: :symlink}} = File.lstat(link)
    end

    test "a FIFO in .outbox is skipped, not opened", %{ws: ws} do
      File.mkdir_p!(Path.join(ws, ".outbox"))
      {_, 0} = System.cmd("mkfifo", [Path.join(ws, ".outbox/f.json")])

      pid = watcher(ws, Path.join(ws, "logs"))
      assert LogWatcher.sweep_outbox(pid, 2_000) == []
    end

    test "a linked log file is not read", %{ws: ws, outside: outside} do
      logs = Path.join(ws, "logs")
      File.mkdir_p!(logs)
      host = Path.join(outside, "secret.txt")
      File.write!(host, "host secret")
      File.ln_s!(host, Path.join(logs, "a.txt"))

      pid = watcher(ws, logs)
      send(pid, :poll)
      assert :sys.get_state(pid).last_positions == %{}
    end
  end

  test "a link deeper in the path is refused (tmux turn dirs)", %{ws: ws, outside: outside} do
    File.ln_s!(outside, Path.join(ws, ".genswarms"))

    assert {:error, _} =
             Genswarms.Agents.WorkspaceFS.write(ws, ".genswarms/turns/s/a/t1/task.md", "x")

    assert File.ls!(outside) == []
  end

  test "rm_regular never deletes through a linked dir", %{ws: ws, outside: outside} do
    host = Path.join(outside, "x.json")
    File.write!(host, "host")
    File.ln_s!(outside, Path.join(ws, ".outbox"))

    assert {:error, _} = Genswarms.Agents.WorkspaceFS.rm_regular(ws, ".outbox/x.json")
    assert File.exists?(host)

    File.rm!(Path.join(ws, ".outbox"))
    File.mkdir_p!(Path.join(ws, ".outbox"))
    File.write!(Path.join(ws, ".outbox/x.json"), "mine")
    assert :ok = Genswarms.Agents.WorkspaceFS.rm_regular(ws, ".outbox/x.json")
    refute File.exists?(Path.join(ws, ".outbox/x.json"))
  end

  test "rm_regular never runs an agent-planted rm via a relative PATH", %{ws: ws} do
    outbox = Path.join(ws, ".outbox")
    File.mkdir_p!(outbox)
    File.write!(Path.join(outbox, "x.json"), "mine")
    fake = Path.join(outbox, "rm")
    File.write!(fake, "#!/bin/sh\ntouch \"$(dirname \"$0\")/pwned\"\n")
    File.chmod!(fake, 0o755)

    path = System.get_env("PATH")
    System.put_env("PATH", ".:" <> path)
    on_exit(fn -> System.put_env("PATH", path) end)

    Genswarms.Agents.WorkspaceFS.rm_regular(ws, ".outbox/x.json")
    refute File.exists?(Path.join(outbox, "pwned"))
    refute File.exists?(Path.join(outbox, "x.json"))
  end

  test ".curlrc left as a link is replaced, not written through", %{ws: ws, outside: outside} do
    victim = Path.join(outside, "victim")
    File.write!(victim, "host")
    File.ln_s!(victim, Path.join(ws, ".curlrc"))

    case EgressGuard.start_forwarder(ws, %{}) do
      {:ok, t} -> EgressGuard.stop_forwarder(t)
      _ -> :ok
    end

    assert File.read!(victim) == "host"
  end
end
