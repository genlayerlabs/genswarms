defmodule Genswarms.Backends.Bwrap.EnvIsolationTest do
  @moduledoc """
  Runtime proof that the bwrap sandbox does not inherit the orchestrator's
  environment.

  `BwrapBackend.build_bwrap_args/7` emits `--clearenv` ahead of its explicit
  `--setenv` allowlist, and `build_env/2` only *merges* its curated entries
  into the BEAM environment (Erlang `Port.open({:env, ...})` semantics). The
  argv-shape tests in `BwrapBackendTest` can only assert that `--clearenv` is
  present and ordered; they cannot show that an arbitrary host variable is
  actually absent inside a live sandbox.

  These tests execute bwrap for real, so they are skipped when bwrap is missing
  or when user namespaces are unavailable in the environment.
  """
  use ExUnit.Case, async: false

  alias Genswarms.Backends.BwrapBackend

  @sentinel "GENSWARMS_HOST_SECRET_SENTINEL"
  @base_flags ["--ro-bind", "/", "/", "--dev", "/dev", "--unshare-all"]

  setup_all do
    sentinel = @sentinel
    value = "s3cr3t-#{Base.encode16(:crypto.strong_rand_bytes(8))}"
    previous = System.get_env(sentinel)
    System.put_env(sentinel, value)

    on_exit(fn ->
      if previous, do: System.put_env(sentinel, previous), else: System.delete_env(sentinel)
    end)

    case probe() do
      {:ok, bwrap_bin, env_bin} ->
        {:ok, bwrap_bin: bwrap_bin, env_bin: env_bin, sentinel: sentinel, value: value}

      :error ->
        {:ok, skip: true}
    end
  end

  defp probe do
    with path when is_binary(path) <- System.find_executable("bwrap"),
         env_bin when is_binary(env_bin) <- System.find_executable("env"),
         {_, 0} <-
           System.cmd(path, @base_flags ++ ["--clearenv", env_bin], stderr_to_stdout: true) do
      {:ok, path, env_bin}
    else
      _ -> :error
    end
  end

  defp production_env_argv(config \\ %{extra_env: %{"GENSWARMS_ALLOWED" => "allowed-value"}}) do
    args =
      BwrapBackend.build_bwrap_args(
        "sentinel-agent",
        "/tmp/overlay",
        nil,
        "/tmp/workspace",
        [:base],
        config,
        ["--ro-bind", "/nix/store", "/nix/store"]
      )

    case Enum.find_index(args, &(&1 == "--clearenv")) do
      nil ->
        []

      clear_idx ->
        seg =
          args
          |> Enum.slice((clear_idx + 1)..(length(args) - 1))
          |> Enum.take_while(&(&1 != "--"))

        pairs =
          seg
          |> Enum.chunk_every(1)
          |> Enum.reduce({[], nil}, fn
            ["--setenv"], {acc, nil} -> {acc, :want_name}
            [name], {acc, :want_name} -> {acc, {:name, name}}
            [value], {acc, {:name, name}} -> {[{name, value} | acc], nil}
            _, acc -> acc
          end)
          |> elem(0)
          |> Enum.reverse()

        setenv_pairs = Enum.flat_map(pairs, fn {name, value} -> ["--setenv", name, value] end)

        ["--clearenv" | setenv_pairs]
    end
  end

  defp sandbox_env(bwrap, env_bin, env_argv) do
    {out, 0} = System.cmd(bwrap, @base_flags ++ env_argv ++ [env_bin], stderr_to_stdout: true)
    out
  end

  @tag :bwrap
  test "a host environment variable is absent inside the sandbox", ctx do
    if Map.get(ctx, :skip) do
      IO.puts("Skipping: bwrap or user namespaces unavailable in this environment")
    else
      env_argv = production_env_argv()
      assert "--clearenv" in env_argv, "production argv lost --clearenv"

      inside = sandbox_env(ctx.bwrap_bin, ctx.env_bin, env_argv)

      refute inside =~ "#{ctx.sentinel}=",
             "host variable #{ctx.sentinel} leaked into the sandbox"

      assert inside =~ "PATH="
      assert inside =~ "HOME=/root"
      # extra_env travels in a private file the wrapper loads, not in argv.
      refute inside =~ "GENSWARMS_ALLOWED="
    end
  end

  @tag :bwrap
  test "extra_env reaches the sandboxed process via the env file, byte-exact", ctx do
    if Map.get(ctx, :skip) do
      IO.puts("Skipping: bwrap or user namespaces unavailable in this environment")
    else
      overlay =
        Path.join(System.tmp_dir!(), "bwrap-envfile-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf!(overlay) end)

      value = "x y; $(echo EVAL) `echo EVAL` 'q' \"d\" $HOME =z\nline2"
      config = %{extra_env: %{"GENSWARMS_ALLOWED" => value}}
      :ok = BwrapBackend.setup_extra_env_file(overlay, config)
      file = Path.join([overlay, "upper", "run", "secrets", "genswarms-env"])

      env_argv = production_env_argv(config)
      refute Enum.any?(env_argv, &String.contains?(&1, "GENSWARMS_ALLOWED"))

      # The production wrapper's own loader, run inside the sandbox.
      src = File.read!(Path.join(:code.priv_dir(:genswarms), "szc-wrapper-fifo.sh"))
      [loader] = Regex.run(~r/^ENV_FILE=.*?\nfi\n/ms, src)

      {out, 0} =
        System.cmd(
          ctx.bwrap_bin,
          @base_flags ++
            ["--tmpfs", "/run", "--ro-bind", file, "/run/secrets/genswarms-env"] ++
            env_argv ++
            [System.find_executable("bash"), "-c", loader <> ~s(printf '%s' "$GENSWARMS_ALLOWED")]
        )

      assert out == value
    end
  end

  @tag :bwrap
  test "a read-only bind over /run cannot silently hide the env file", ctx do
    if Map.get(ctx, :skip) do
      IO.puts("Skipping: bwrap or user namespaces unavailable in this environment")
    else
      root = Path.join(System.tmp_dir!(), "bwrap-envrun-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(root) end)
      overlay = Path.join(root, "overlay")
      value = "run-bind-value"
      :ok = BwrapBackend.setup_extra_env_file(overlay, %{extra_env: %{"GS_RUN" => value}})
      src = File.read!(Path.join(:code.priv_dir(:genswarms), "szc-wrapper-fifo.sh"))
      [loader] = Regex.run(~r/^ENV_FILE=.*?\nfi\n/ms, src)

      # A host /run that already has the mount point, and an empty one.
      with_mountpoint = Path.join(root, "run-a")
      File.mkdir_p!(Path.join(with_mountpoint, "secrets"))
      File.touch!(Path.join([with_mountpoint, "secrets", "genswarms-env"]))
      empty = Path.join(root, "run-b")
      File.mkdir_p!(empty)

      run = fn host_run ->
        args =
          BwrapBackend.build_bwrap_args(
            "run-agent",
            overlay,
            nil,
            "/tmp/workspace",
            [:base],
            %{extra_ro_binds: [{host_run, "/run"}]},
            []
          )

        # The production extra bind followed by the production env-file bind.
        idx = Enum.find_index(args, &(&1 == host_run))
        binds = Enum.slice(args, idx - 1, 6)

        System.cmd(
          ctx.bwrap_bin,
          @base_flags ++
            binds ++
            [System.find_executable("bash"), "-c", loader <> ~s(printf '%s' "$GS_RUN")],
          stderr_to_stdout: true
        )
      end

      # Lands on top of the extra bind.
      assert {^value, 0} = run.(with_mountpoint)
      # Cannot create the mount point inside the read-only bind: loud failure.
      {out, status} = run.(empty)
      assert status != 0
      assert out =~ "Read-only file system"
      refute out =~ value
    end
  end

  @tag :bwrap
  test "the same argv without --clearenv leaks the host variable", ctx do
    if Map.get(ctx, :skip) do
      IO.puts("Skipping: bwrap or user namespaces unavailable in this environment")
    else
      inside =
        sandbox_env(ctx.bwrap_bin, ctx.env_bin, List.delete(production_env_argv(), "--clearenv"))

      assert inside =~ "#{ctx.sentinel}=",
             "expected the host variable to be inherited without --clearenv, " <>
               "so the isolation test above is not meaningful"
    end
  end
end
