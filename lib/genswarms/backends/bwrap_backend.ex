defmodule Genswarms.Backends.BwrapBackend do
  @moduledoc """
  Bubblewrap (bwrap) backend for lightweight agent sandboxing.

  Enables scaling to 10k+ agents on a single NixOS machine by using
  bubblewrap for process isolation instead of Docker containers.

  ## Resource Comparison

  | Metric | Docker | Bwrap |
  |--------|--------|-------|
  | RAM per agent | ~50MB | ~500KB |
  | Startup time | 2-3s | ~50ms |
  | External daemon | Yes (SPOF) | No |
  | 10k agents RAM | ~500GB | ~5GB |

  ## Usage in Swarm Config

      %{
        name: :researcher,
        backend: :bwrap,  # Use defaults
        skills: ["web.md"]
      }

      %{
        name: :coder,
        backend: {:bwrap, %{memory_limit: "256M", presets: [:base, :code]}},
        skills: ["code.md"]
      }

  ## Privilege modes

  `privilege_mode` selects how per-agent resource limits are enforced:

  - `:cgroup` (default) — each sandbox is a `systemd-run --user` scope with
    kernel-hard MemoryMax/CPUWeight/TasksMax. Needs systemd as the container's
    PID 1 and `SYS_ADMIN` to manage delegated cgroups. Best on a DEDICATED host.
  - `:rootless` — plain-POSIX limits (RLIMIT_AS + `nice`) via a small launcher;
    **zero elevated capabilities**. For SHARED/managed infra (Kubernetes) where
    the pod is the hard boundary and bwrap is defence-in-depth inside it. The
    trade: memory is a per-process address-space cap (allocation fails) instead
    of a cgroup OOM kill, and per-agent task caps are not enforced (bound the
    aggregate at the pod level). Cleanup rides the PID namespace +
    `--die-with-parent`, so no scope is needed.

        backend: {:bwrap, %{privilege_mode: :rootless, memory_limit: "32M"}}

  ## Requirements

  - bubblewrap installed; user namespaces enabled
    (`kernel.unprivileged_userns_clone = 1`, or a seccomp profile / `hostUsers:
    false` that permits `clone(CLONE_NEWUSER)`)
  - Pre-built sandbox base layers (via `nix build .#sandboxBase-*`)
  - `:cgroup` mode additionally needs systemd + `SYS_ADMIN` and fuse-overlayfs
    with `/dev/fuse`; `:rootless` needs neither. Its per-agent writable root is
    materialized from the Nix base's symlink forest without a kernel mount.
  """

  @behaviour Genswarms.Backends.BackendBehaviour

  require Logger

  alias Genswarms.Backends.Bwrap.{
    OverlayManager,
    CgroupManager,
    RootlessLauncher,
    AgentTelemetry,
    StoreClosure,
    SeccompProfile
  }

  alias Genswarms.Backends.{EgressGuard, OciCli}
  alias Genswarms.Observability.LogStore

  defstruct [
    :port,
    :name,
    :sandbox_id,
    :overlay_dir,
    :workspace,
    :cgroup_path,
    :skills_dir,
    :scope_name,
    :egress,
    :buffer
  ]

  @type t :: %__MODULE__{
          port: port() | nil,
          name: String.t(),
          sandbox_id: String.t(),
          overlay_dir: String.t(),
          workspace: String.t() | nil,
          cgroup_path: String.t() | nil,
          skills_dir: String.t() | nil,
          scope_name: String.t() | nil,
          egress: Genswarms.Backends.EgressGuard.t() | nil,
          buffer: binary()
        }

  # Default resource limits
  @default_memory_limit "256M"
  @default_cpu_shares 100
  @default_tasks_max 50

  @impl true
  def backend_type, do: :bwrap

  @impl true
  def start(name, config) do
    swarm_name = Map.get(config, :swarm_name, "default")
    sandbox_id = generate_sandbox_id(swarm_name, name)
    skills_dir = Map.get(config, :skills_dir)
    presets = Map.get(config, :presets, [:base])

    workspace =
      Map.get(config, :workspace, "/tmp/szc-workspace/#{sandbox_id}")
      |> Path.expand()

    # Ensure workspace exists
    File.mkdir_p!(workspace)

    rootless? = Map.get(config, :privilege_mode, :cgroup) == :rootless

    # Setup the per-agent root. :cgroup mounts fuse-overlayfs and binds the
    # merged dir as /; :rootless materializes the Nix base's directory/symlink
    # skeleton into merged/ — no nested overlay, fuse process, or /dev/fuse.
    # Seed files (DNS + harness config) go into upper/ BEFORE any mount:
    # in :cgroup mode the seed callback runs pre-fuse-overlayfs (writing
    # upper/ under a live mount is undefined and broke the sandbox's
    # /root/.subzeroclaw bind targets — bwrap exit 1 at launch); in
    # :rootless stages the same upper/ seed and merges it while materializing.
    seed = fn agent_dir ->
      setup_dns_config(agent_dir)
      setup_harness_config(agent_dir, config)
      setup_api_key_secret(agent_dir, config)
      setup_extra_env_file(agent_dir, config)
    end

    overlay_result =
      if rootless? do
        OverlayManager.setup_overlay(sandbox_id, presets, mode: :rootless, seed: seed)
      else
        case OverlayManager.setup_overlay(sandbox_id, presets, seed: seed) do
          {:ok, dir} -> {:ok, dir, nil}
          error -> error
        end
      end

    case overlay_result do
      {:ok, overlay_dir, _base_layer} ->
        # Compute the /nix/store bind set. `:full` (default) = the legacy single
        # /nix/store bind; `:closure` = the minimal per-path closure. Fail closed:
        # a closure failure tears down the overlay and aborts rather than running
        # an agent with a wrong/empty store view.
        store_mode = Map.get(config, :store, :full)
        subzeroclaw_binary = find_subzeroclaw_binary(config)

        case StoreClosure.bind_args(store_mode, presets, subzeroclaw_binary, config) do
          {:ok, store_binds} ->
            # Create cgroup scope for resource limits
            memory_limit = Map.get(config, :memory_limit, @default_memory_limit)
            cpu_shares = Map.get(config, :cpu_shares, @default_cpu_shares)
            tasks_max = Map.get(config, :tasks_max, @default_tasks_max)

            cgroup_opts = %{
              memory_max: memory_limit,
              cpu_shares: cpu_shares,
              tasks_max: tasks_max
            }

            # Build bwrap argument vector (each element is a discrete argv entry —
            # never a shell string, so untrusted values like workspace/model/env
            # cannot break out into shell commands).
            bwrap_args =
              build_bwrap_args(
                sandbox_id,
                overlay_dir,
                skills_dir,
                workspace,
                presets,
                config,
                store_binds
              )

            bwrap_args =
              SeccompProfile.maybe_wrap_bwrap_args!(sandbox_id, overlay_dir, bwrap_args, config)

            # Wrap for resource isolation — :cgroup (systemd) or :rootless
            # (plain-POSIX). See resource_wrapper/4.
            {executable, full_args, scope_name} =
              resource_wrapper(config, sandbox_id, bwrap_args, cgroup_opts)

            port_opts = [
              :binary,
              :exit_status,
              {:line, 16_384},
              {:env, build_env(name, config)},
              :use_stdio,
              :stderr_to_stdout
            ]

            # Network isolation: start the egress forwarder (and write the sandbox
            # .curlrc) before the sandbox so the LLM socket is ready on first call.
            egress_result =
              if EgressGuard.isolated?(config) do
                EgressGuard.start_forwarder(workspace, config)
              else
                {:ok, nil}
              end

            with {:ok, egress} <- egress_result do
              try do
                # spawn_executable runs execvp directly with an argv list — no /bin/sh,
                # so no command injection via any argument value.
                port =
                  Port.open({:spawn_executable, executable}, [{:args, full_args} | port_opts])

                if scope_name && not CgroupManager.await_scope_active(scope_name) do
                  raise "cgroup unit #{scope_name} did not become active"
                end

                ref = %__MODULE__{
                  port: port,
                  name: name,
                  sandbox_id: sandbox_id,
                  overlay_dir: overlay_dir,
                  # the RESOLVED workspace: without an explicit config the
                  # backend invents a per-sandbox dir the caller cannot know
                  # (the sandbox_id carries a timestamp) — expose it so the
                  # LogWatcher can poll the right .outbox (swarm-msg ask/send)
                  workspace: workspace,
                  cgroup_path: CgroupManager.get_cgroup_path(scope_name),
                  skills_dir: skills_dir,
                  scope_name: scope_name,
                  egress: egress,
                  buffer: ""
                }

                # Log to telemetry instead of Logger at scale
                AgentTelemetry.log_event(sandbox_id, :started, %{
                  presets: presets,
                  memory_limit: memory_limit
                })

                LogStore.log(:info, :backend, :bwrap_start, "Started bwrap sandbox #{sandbox_id}",
                  swarm: swarm_name,
                  agent: String.to_atom(name),
                  metadata: %{sandbox_id: sandbox_id, presets: presets}
                )

                {:ok, ref}
              rescue
                e ->
                  # Cleanup on failure
                  EgressGuard.stop_forwarder(egress)
                  OverlayManager.cleanup_overlay(sandbox_id)
                  CgroupManager.kill_scope(scope_name)

                  LogStore.log(
                    :error,
                    :backend,
                    :bwrap_start_failed,
                    "Failed to start bwrap: #{inspect(e)}",
                    swarm: swarm_name,
                    agent: String.to_atom(name),
                    metadata: %{sandbox_id: sandbox_id, error: inspect(e)}
                  )

                  {:error, {:start_failed, e}}
              end
            else
              {:error, reason} ->
                # Egress forwarder failed to start; tear down the overlay/scope so we
                # never run an "isolated" agent that actually has no network at all.
                OverlayManager.cleanup_overlay(sandbox_id)
                CgroupManager.kill_scope(scope_name)

                LogStore.log(
                  :error,
                  :backend,
                  :bwrap_egress_failed,
                  "Failed to start egress forwarder: #{inspect(reason)}",
                  swarm: swarm_name,
                  agent: String.to_atom(name),
                  metadata: %{sandbox_id: sandbox_id, reason: inspect(reason)}
                )

                {:error, {:egress_failed, reason}}
            end

          {:error, reason} ->
            # Store closure could not be computed — tear down the overlay and
            # abort rather than spawn an agent with a wrong/empty /nix/store view.
            OverlayManager.cleanup_overlay(sandbox_id)

            LogStore.log(
              :error,
              :backend,
              :store_closure_failed,
              "Failed to compute store closure (store: #{inspect(store_mode)}): #{inspect(reason)}",
              swarm: swarm_name,
              agent: String.to_atom(name),
              metadata: %{sandbox_id: sandbox_id, reason: inspect(reason)}
            )

            {:error, {:store_closure_failed, reason}}
        end

      {:error, reason} ->
        LogStore.log(
          :error,
          :backend,
          :overlay_setup_failed,
          "Failed to setup overlay: #{inspect(reason)}",
          swarm: swarm_name,
          agent: String.to_atom(name),
          metadata: %{sandbox_id: sandbox_id, reason: inspect(reason)}
        )

        {:error, {:overlay_setup_failed, reason}}
    end
  end

  @impl true
  def stop(%__MODULE__{
        port: port,
        sandbox_id: sandbox_id,
        scope_name: scope_name,
        egress: egress,
        name: name
      }) do
    AgentTelemetry.log_event(sandbox_id, :stopping, %{})

    # Close the port
    if port do
      try do
        Port.close(port)
      rescue
        _ -> :ok
      end
    end

    # Stop the egress forwarder (isolated agents) and remove its socket
    EgressGuard.stop_forwarder(egress)

    # Kill the cgroup scope (terminates all processes)
    if scope_name do
      CgroupManager.kill_scope(scope_name)
    end

    # Cleanup overlay filesystem
    OverlayManager.cleanup_overlay(sandbox_id)

    AgentTelemetry.log_event(sandbox_id, :stopped, %{})

    LogStore.log(:info, :backend, :bwrap_stop, "Stopped bwrap sandbox #{sandbox_id}",
      agent: String.to_atom(name),
      metadata: %{sandbox_id: sandbox_id}
    )

    :ok
  end

  @impl true
  def send_input(%__MODULE__{port: port}, message) when is_binary(message) do
    data =
      if String.ends_with?(message, "\n") do
        message
      else
        message <> "\n"
      end

    try do
      Port.command(port, data)
      :ok
    rescue
      e ->
        {:error, {:send_failed, e}}
    end
  end

  @impl true
  def deploy_skills(%__MODULE__{} = ref, skills_dir) do
    # Skills are bind-mounted read-only, updating requires restart
    # or re-mounting (not implemented for simplicity)
    {:ok, %{ref | skills_dir: skills_dir}}
  end

  @impl true
  def health_check(%__MODULE__{port: port, scope_name: scope_name}) do
    port_alive =
      case Port.info(port) do
        nil -> false
        info when is_list(info) -> true
      end

    scope_alive = scope_name && CgroupManager.scope_active?(scope_name)

    cond do
      not port_alive -> {:error, :port_closed}
      scope_name && not scope_alive -> {:error, :scope_dead}
      true -> :ok
    end
  end

  @impl true
  def handle_output(%__MODULE__{buffer: buffer, sandbox_id: sandbox_id}, data) do
    combined = buffer <> data
    {messages, remaining} = parse_json_lines(combined)

    # Log to telemetry ring buffer instead of Logger
    Enum.each(messages, fn msg ->
      AgentTelemetry.log_output(sandbox_id, msg)
    end)

    {:ok, messages, remaining}
  end

  # Private functions

  defp generate_sandbox_id(swarm_name, agent_name) do
    timestamp = System.system_time(:millisecond)
    "#{swarm_name}-#{agent_name}-#{timestamp}"
  end

  defp setup_dns_config(overlay_dir) do
    # Copy DNS configuration files to the overlay's upper layer
    # This is required because the sandbox base /etc is read-only.
    # MUST run BEFORE the overlay is mounted (see the seed callback in
    # start/2): mutating upper/ behind a live fuse-overlayfs is undefined —
    # its cache never sees the entries, and writing THROUGH the mount is
    # blocked by base-layer permissions (/etc and /root are root-owned).
    upper_etc = Path.join([overlay_dir, "upper", "etc"])
    File.mkdir_p!(upper_etc)

    # Copy resolv.conf for DNS resolution
    if File.exists?("/etc/resolv.conf") do
      File.cp!("/etc/resolv.conf", Path.join(upper_etc, "resolv.conf"))
    end

    # Copy hosts file for local hostname resolution
    if File.exists?("/etc/hosts") do
      File.cp!("/etc/hosts", Path.join(upper_etc, "hosts"))
    end

    :ok
  end

  @doc false
  # Write the harness config file into the overlay's upper layer, where it
  # materializes as $HOME/.subzeroclaw/config inside the sandbox (HOME=/root).
  # MUST run pre-mount (same rule as setup_dns_config — see the seed
  # callback in start/2). Currently carries one knob: `max_turns` —
  # subzeroclaw's per-turn step budget (genswarms#53 G3), integer-guarded.
  # No max_turns ⇒ no file ⇒ harness defaults. Public for tests.
  def setup_harness_config(overlay_dir, config) do
    case Map.get(config, :max_turns) do
      n when is_integer(n) and n > 0 ->
        dir = Path.join([overlay_dir, "upper", "root", ".subzeroclaw"])
        File.mkdir_p!(dir)
        File.write!(Path.join(dir, "config"), "max_turns = #{n}\n")
        :ok

      nil ->
        :ok

      bad ->
        # An operator who set a budget believes it's on — never drop it
        # silently (the integer guard is the injection defense, not a parser).
        Logger.warning(
          "bwrap: ignoring non-integer max_turns #{inspect(bad)} — step budget NOT applied"
        )

        :ok
    end
  end

  @doc false
  # Keep the provider credential out of both the bwrap/systemd argv and the
  # launcher environment. The wrapper reads this fixed, private path inside the
  # sandbox and exports the value only for subzeroclaw. EndpointPolicy is still
  # the authority here: a server-env key is never materialized for an
  # untrusted/custom endpoint.
  #
  # MUST run before the overlay is mounted (see the seed callback in start/2).
  # Public for focused tests.
  def setup_api_key_secret(overlay_dir, config) do
    case Genswarms.Backends.EndpointPolicy.resolve(config) do
      {_endpoint, nil} ->
        :ok

      {_endpoint, api_key} ->
        dir = Path.join([overlay_dir, "upper", "run", "secrets"])
        path = Path.join(dir, "subzeroclaw-api-key")
        File.mkdir_p!(dir)
        # Protect the creation window too: File.write/3 follows the process
        # umask, so the final chmod alone could briefly leave a new file 0644.
        File.chmod!(dir, 0o700)
        File.write!(path, api_key, [:binary])
        File.chmod!(path, 0o600)
        :ok
    end
  end

  @doc false
  # Keep `extra_env` out of the bwrap argv: /proc/<pid>/cmdline is world-readable,
  # and with `proc_mount: :bind` every other sandbox sees the outer bwrap's argv.
  # The values go to a private overlay file (NUL-separated NAME=VALUE) that the
  # szc-wrapper exports before anything else, so precedence is unchanged.
  # Names must be shell identifiers (the wrapper `export`s them); nil/false
  # values are skipped as before. MUST run pre-mount (see the seed callback).
  #
  # Bash owns some names: under --setenv it reset, ignored or made them read-only
  # at startup, but the wrapper's `export` would crash (OPTIND="a b"), error, or
  # change the wrapper itself (IFS, GLOBIGNORE). Measured on bash 5.2 and 5.3;
  # they never reached the agent as given, so drop them. Plus the loader's own
  # loop variable.
  @bash_owned_env ~w(
    BASH BASHOPTS BASHPID BASH_ALIASES BASH_ARGC BASH_ARGV BASH_ARGV0 BASH_CMDS
    BASH_COMMAND BASH_EXECUTION_STRING BASH_LINENO BASH_MONOSECONDS BASH_SOURCE
    BASH_SUBSHELL BASH_VERSINFO BASH_VERSION COMP_WORDBREAKS DIRSTACK
    EPOCHREALTIME EPOCHSECONDS EUID FUNCNAME GLOBIGNORE GROUPS HISTCMD IFS LINENO
    OLDPWD OPTERR OPTIND PIPESTATUS PPID PS1 PS2 PWD RANDOM SECONDS SHELLOPTS
    SHLVL SRANDOM UID _ _genswarms_env_kv
  )
  def setup_extra_env_file(overlay_dir, config) do
    entries =
      config
      |> Map.get(:extra_env, %{})
      |> Enum.flat_map(fn {key, value} ->
        name = to_string(key)
        value = if value, do: to_string(value)

        cond do
          is_nil(value) ->
            []

          not Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, name) or
            name in @bash_owned_env or String.contains?(value, <<0>>) ->
            Logger.warning(
              "bwrap: dropping extra_env entry #{inspect(name)} (bad or reserved name, or NUL)"
            )

            []

          true ->
            [name, "=", value, <<0>>]
        end
      end)

    if entries != [] do
      dir = Path.join([overlay_dir, "upper", "run", "secrets"])
      path = Path.join(dir, "genswarms-env")
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      File.write!(path, "")
      File.chmod!(path, 0o600)
      File.write!(path, entries, [:binary])
    end

    :ok
  end

  @doc false
  # Chooses the resource-isolation wrapper for a sandbox and returns the
  # `{executable, argv, scope_name}` triple spawned via execvp. Two paths:
  #
  #   :cgroup   (default) — systemd-run --user scope. Kernel-hard per-agent
  #             limits (MemoryMax/CPUWeight/TasksMax), but needs systemd as the
  #             container's PID 1 and SYS_ADMIN to manage delegated cgroups.
  #   :rootless — plain-POSIX launcher (RLIMIT_AS + nice). ZERO elevated
  #             capabilities: the Kubernetes / shared-node path where the pod is
  #             the hard boundary and bwrap is defence-in-depth inside it. No
  #             scope (scope_name = nil); cleanup rides the sandbox's PID
  #             namespace + --die-with-parent, which the stop/health paths
  #             already handle for a nil scope.
  #
  # Public for tests — the branch is verified without needing bwrap infra.
  def resource_wrapper(config, sandbox_id, bwrap_args, cgroup_opts) do
    case Map.get(config, :privilege_mode, :cgroup) do
      :rootless ->
        RootlessLauncher.launch_spec(bwrap_args, %{
          memory_max: Map.get(cgroup_opts, :memory_max),
          nice: Map.get(config, :nice, 19)
        })

      _ ->
        CgroupManager.create_scope(sandbox_id, bwrap_args, cgroup_opts)
    end
  end

  @doc false
  # Builds the bwrap argument vector as a list of discrete argv entries.
  # Returns `[bwrap_path | args]`. Returning a list (rather than a joined
  # string) is what prevents OS command injection: untrusted values such as
  # workspace paths and model names each occupy exactly one argv slot and are
  # passed to execvp verbatim, never interpreted by a shell. extra_env is not
  # in the argv at all (see setup_extra_env_file/2).
  def build_bwrap_args(
        sandbox_id,
        overlay_dir,
        skills_dir,
        workspace,
        _presets,
        config,
        store_binds
      ) do
    subzeroclaw_binary = find_subzeroclaw_binary(config)
    wrapper_path = find_wrapper_path()
    name = Map.get(config, :name, sandbox_id)

    # Use full path for bwrap (required for Port.open which uses /bin/sh)
    bwrap_path = find_executable("bwrap")

    # Get environment variables to pass to sandbox. EndpointPolicy withholds the
    # server-env API key from an untrusted/custom endpoint (SSRF guard, #28).
    {endpoint, _api_key} = Genswarms.Backends.EndpointPolicy.resolve(config)
    # subzeroclaw no longer reads SUBZEROCLAW_MODEL — the model + routing policy
    # ride in SUBZEROCLAW_REQUEST_EXTRA (a bare model is wrapped for back-compat);
    # the compaction policy in SUBZEROCLAW_COMPACT_EXTRA. No SUBZEROCLAW_MODEL env
    # fallback: it is the dead var, and it would clobber an inherited
    # SUBZEROCLAW_REQUEST_EXTRA routing policy with a bare {"model": ...}.
    model = Map.get(config, :model)

    request_extra =
      OciCli.config_json(config, :request_extra) || (model && Jason.encode!(%{"model" => model}))

    compact_extra = OciCli.config_json(config, :compact_extra)
    mock_script = Map.get(config, :mock_script) || System.get_env("SUBZEROCLAW_MOCK_SCRIPT")
    # If recording enabled, always write to workspace inside bwrap
    record_script =
      case System.get_env("SUBZEROCLAW_RECORD_SCRIPT") do
        nil -> nil
        _ -> "/workspace/.recorded_responses.json"
      end

    # Derive logs directory from skills directory (sibling directory)
    logs_dir =
      if skills_dir do
        logs_path = skills_dir |> Path.dirname() |> Path.join("logs")
        File.mkdir_p!(logs_path)
        logs_path
      else
        nil
      end

    # Core bwrap arguments
    # ORDER MATTERS: overlay as root first, then other mounts on top
    # User namespace isolation
    # Root filesystem (MUST be first): merged/ is either the host-side FUSE
    # union (:cgroup) or a per-agent materialized Nix symlink forest
    # (:rootless). Both use the same bind argv and remain writable per agent.
    # Nix store binds — `:full` = the single /nix/store bind; `:closure` =
    # per-path closure binds. Spliced at the SAME position the legacy bind
    # held (right after the root, before all other binds), so the existing
    # arg ordering is preserved.
    root_args = ["--bind", Path.join(overlay_dir, "merged"), "/"]

    args =
      ([
         bwrap_path,
         "--unshare-user",
         "--unshare-pid",
         "--unshare-uts",
         "--unshare-ipc",
         "--uid",
         "1000",
         "--gid",
         "1000"
       ] ++
         root_args ++
         store_binds ++
         [
           # Skills directory (if provided) - read-only
           # Subzeroclaw reads from $HOME/.subzeroclaw/skills
           skills_dir && "--ro-bind",
           skills_dir && skills_dir,
           skills_dir && "/root/.subzeroclaw/skills",

           # Logs directory - writable for subzeroclaw to write conversation logs
           # Subzeroclaw writes to $HOME/.subzeroclaw/logs/ so we bind mount there
           logs_dir && "--bind",
           logs_dir && logs_dir,
           logs_dir && "/root/.subzeroclaw/logs",

           # Workspace for agent to write files
           "--bind",
           workspace,
           "/workspace",

           # Mount subzeroclaw binary into sandbox at /usr/local/bin
           subzeroclaw_binary && "--ro-bind",
           subzeroclaw_binary && subzeroclaw_binary,
           subzeroclaw_binary && "/usr/local/bin/subzeroclaw",

           # Mount the real szc-wrapper script (with JSON protocol translation)
           wrapper_path && "--ro-bind",
           wrapper_path && wrapper_path,
           wrapper_path && "/usr/local/bin/szc-wrapper"
         ])
      |> Enum.filter(&(&1 != nil))

    # Extra read-only bind mounts from config (e.g., project dirs, tool installations)
    extra_ro_binds = Map.get(config, :extra_ro_binds, [])

    extra_bind_args =
      Enum.flat_map(extra_ro_binds, fn {host_path, container_path} ->
        if File.exists?(host_path) do
          ["--ro-bind", Path.expand(host_path), container_path]
        else
          []
        end
      end)

    # Build PATH with optional extra directories
    extra_path = Map.get(config, :extra_path, [])
    base_path = "/bin:/usr/local/bin"

    path_value =
      case extra_path do
        [] -> base_path
        dirs -> Enum.join(dirs, ":") <> ":" <> base_path
      end

    # /proc for the sandbox. :new (default) mounts a fresh procfs — correct
    # wherever the source /proc is unmasked. :bind recursively ro-binds the
    # host's /proc instead: on Kubernetes the runtime masks /proc paths
    # (procMount: Default) and the kernel refuses a fresh procfs mount in a
    # userns over a masked source — every spawn dies with EPERM
    # "Can't mount proc". The recursive bind carries the masks along (no
    # unmasking), and --unshare-pid still blocks signaling the outer world;
    # the trade is that the sandbox can SEE the outer pid namespace's
    # process list. /proc/self keeps working (the reader resolves via its
    # pid in the procfs's own namespace).
    proc_args =
      case Map.get(config, :proc_mount, :new) do
        b when b in [:bind, "bind"] -> ["--ro-bind", "/proc", "/proc"]
        _ -> ["--proc", "/proc"]
      end

    rest_args =
      (proc_args ++
         [
           # Essential virtual filesystems
           "--tmpfs",
           "/tmp",
           "--dev",
           "/dev",

           # Provide /usr/bin/env so shebangs like `#!/usr/bin/env bash` work.
           # The base layer ships env at /bin/env; this symlink makes the standard
           # POSIX path resolve to it.
           "--symlink",
           "/bin/env",
           "/usr/bin/env",

           # Hostname
           "--hostname",
           sandbox_hostname(sandbox_id),

           # Die when parent dies (prevents orphan processes)
           "--die-with-parent",

           # Never inherit the orchestrator/service environment into the
           # sandbox. Only the explicit --setenv entries below cross the
           # boundary (provider credentials arrive via /run/secrets).
           "--clearenv",

           # Set working directory
           "--chdir",
           "/workspace",

           # Set environment inside sandbox
           "--setenv",
           "PATH",
           path_value,
           "--setenv",
           "HOME",
           "/root",
           "--setenv",
           "TERM",
           "xterm-256color",
           "--setenv",
           "SSL_CERT_FILE",
           "/etc/ssl/certs/ca-bundle.crt",
           "--setenv",
           "SUBZEROCLAW_AGENT_NAME",
           to_string(name),

           # Logs directory env var for subzeroclaw
           logs_dir && "--setenv",
           logs_dir && "SUBZEROCLAW_LOGS",
           logs_dir && "/logs",

           # Mock script (if set, subzeroclaw skips API calls)
           mock_script && "--setenv",
           mock_script && "SUBZEROCLAW_MOCK_SCRIPT",
           mock_script && mock_script,

           # Record script (if set, subzeroclaw saves API responses for later replay)
           record_script && "--setenv",
           record_script && "SUBZEROCLAW_RECORD_SCRIPT",
           record_script && "/workspace/.recorded_responses.json",

           # Routing policy + model: subzeroclaw reads SUBZEROCLAW_REQUEST_EXTRA (a
           # bare {"model": ...} for back-compat, or the full routing policy_ir).
           request_extra && "--setenv",
           request_extra && "SUBZEROCLAW_REQUEST_EXTRA",
           request_extra && request_extra,

           # Compaction policy (optional): keep_recent + cheap-summariser policy_ir.
           compact_extra && "--setenv",
           compact_extra && "SUBZEROCLAW_COMPACT_EXTRA",
           compact_extra && compact_extra,

           # Endpoint (optional)
           endpoint && "--setenv",
           endpoint && "SUBZEROCLAW_ENDPOINT",
           endpoint && endpoint
         ])
      |> Enum.filter(&(&1 != nil))

    # extra_env is NOT in the argv: it reaches the sandbox through the private
    # file written by setup_extra_env_file/2 (argv is readable via /proc).
    # Re-bind that file and the API key file after extra_ro_binds so a bind
    # over /run or /run/secrets cannot hide them: they land on top, or bwrap
    # fails loudly. upper/ is the seed layer in both :cgroup and :rootless modes.
    env_file_args =
      Enum.flat_map(["genswarms-env", "subzeroclaw-api-key"], fn secret ->
        file = Path.join([overlay_dir, "upper", "run", "secrets", secret])
        if File.exists?(file), do: ["--ro-bind", file, "/run/secrets/" <> secret], else: []
      end)

    cmd_args =
      [
        # Command to run - use bind-mounted szc-wrapper (with JSON protocol translation)
        # szc-wrapper is at /usr/local/bin/szc-wrapper (bind-mounted from priv/)
        # subzeroclaw is at /usr/local/bin/subzeroclaw (bind-mounted)
        "--",
        "/usr/local/bin/szc-wrapper",
        sandbox_id,
        "/usr/local/bin/subzeroclaw",
        # Skills are mounted to $HOME/.subzeroclaw/skills, pass that path
        if(skills_dir, do: "/root/.subzeroclaw/skills", else: "")
      ]
      |> Enum.filter(&(&1 != nil))

    # Network isolation (network: :isolated): drop the network namespace and
    # point the agent's curl at the bind-mounted egress socket via CURL_HOME.
    # These are discrete argv entries, never joined into a shell string.
    net_args = EgressGuard.bwrap_net_args(config)

    curl_env_args =
      if EgressGuard.isolated?(config) do
        ["--setenv", "CURL_HOME", "/workspace"]
      else
        []
      end

    args ++
      net_args ++ extra_bind_args ++ env_file_args ++ rest_args ++ curl_env_args ++ cmd_args
  end

  defp build_env(name, config) do
    base_env = [
      # Port environments extend the parent environment by default. Explicitly
      # remove the standard provider variable from the host-side launcher;
      # the sandbox wrapper receives it from the private overlay file instead.
      {~c"SUBZEROCLAW_API_KEY", false},
      {~c"SUBZEROCLAW_AGENT_NAME", String.to_charlist(name)},
      {~c"HOME", ~c"/root"},
      {~c"PATH", ~c"/nix/base/bin:/usr/bin:/bin"},
      {~c"SSL_CERT_FILE", ~c"/nix/store/cacert/etc/ssl/certs/ca-bundle.crt"}
    ]

    {policy_endpoint, _policy_api_key} = Genswarms.Backends.EndpointPolicy.resolve(config)

    # Model + routing policy ride in SUBZEROCLAW_REQUEST_EXTRA (bare model wrapped
    # for back-compat); compaction policy in SUBZEROCLAW_COMPACT_EXTRA. No dead
    # SUBZEROCLAW_MODEL var — it would clobber an inherited REQUEST_EXTRA policy.
    request_extra_env =
      case OciCli.config_json(config, :request_extra) ||
             (Map.get(config, :model) && Jason.encode!(%{"model" => Map.get(config, :model)})) do
        nil -> []
        json -> [{~c"SUBZEROCLAW_REQUEST_EXTRA", String.to_charlist(json)}]
      end

    compact_extra_env =
      case OciCli.config_json(config, :compact_extra) do
        nil -> []
        json -> [{~c"SUBZEROCLAW_COMPACT_EXTRA", String.to_charlist(json)}]
      end

    endpoint_env =
      case policy_endpoint do
        nil -> []
        endpoint -> [{~c"SUBZEROCLAW_ENDPOINT", String.to_charlist(endpoint)}]
      end

    topology_env =
      case Map.get(config, :connections, []) do
        [] ->
          []

        connections ->
          topology_str = connections |> Enum.map(&to_string/1) |> Enum.join(",")
          [{~c"SWARM_TOPOLOGY", String.to_charlist(topology_str)}]
      end

    base_env ++ request_extra_env ++ compact_extra_env ++ endpoint_env ++ topology_env
  end

  defp find_subzeroclaw_binary(config) do
    # Check explicit config first
    explicit_path =
      Map.get(config, :subzeroclaw_path) ||
        Application.get_env(:genswarms, :subzeroclaw_path)

    if explicit_path && File.exists?(explicit_path) do
      explicit_path
    else
      # Search common locations — check both CWD siblings and source repo siblings
      swarm_src = Path.expand("../..", :code.priv_dir(:genswarms) |> to_string())

      search_paths =
        [
          # Sibling to CWD (when running from the swarm repo directly)
          Path.expand("../subzeroclaw/subzeroclaw", File.cwd!()),
          # Sibling to genswarms source (when running from a dependency)
          Path.expand("../subzeroclaw/subzeroclaw", swarm_src),
          # Environment variable
          System.get_env("SUBZEROCLAW_PATH"),
          # In PATH
          find_in_path("subzeroclaw")
        ]
        |> Enum.filter(&(&1 != nil))

      Enum.find(search_paths, fn path ->
        File.exists?(path) && File.stat!(path).type == :regular
      end)
    end
  end

  defp find_in_path(binary_name) do
    case System.cmd("which", [binary_name], stderr_to_stdout: true) do
      {path, 0} -> String.trim(path)
      _ -> nil
    end
  end

  defp find_wrapper_path do
    # Find the szc-wrapper script — use :code.priv_dir which resolves correctly
    # even when genswarms is a transitive dependency
    search_paths = [
      Path.join(:code.priv_dir(:genswarms), "szc-wrapper-fifo.sh"),
      Path.join(:code.priv_dir(:genswarms), "szc-wrapper.sh")
    ]

    Enum.find(search_paths, &File.exists?/1)
  end

  defp find_executable(name) do
    # Check common NixOS paths first, then fall back to a PATH lookup. An
    # absolute path is required because the sandbox is spawned via
    # spawn_executable (execvp on a path), not through a shell that resolves
    # bare names against PATH.
    paths = [
      "/run/current-system/sw/bin/#{name}",
      "/usr/bin/#{name}",
      "/bin/#{name}"
    ]

    Enum.find(paths, &File.exists?/1) || System.find_executable(name) || name
  end

  defp parse_json_lines(data) do
    lines = String.split(data, "\n")

    {complete_lines, [remaining]} =
      case lines do
        [] -> {[], [""]}
        _ -> Enum.split(lines, -1)
      end

    messages =
      complete_lines
      |> Enum.filter(&(&1 != ""))
      |> Enum.map(&parse_json_message/1)
      |> Enum.filter(&(&1 != nil))

    {messages, remaining}
  end

  defp parse_json_message(line) do
    case Jason.decode(line) do
      {:ok, message} ->
        message

      {:error, _} ->
        # Not valid JSON, treat as raw output
        %{"type" => "output", "content" => line}
    end
  end

  # Linux sethostname(2) enforces HOST_NAME_MAX (64 bytes, 63-byte DNS label cap).
  defp sandbox_hostname(sandbox_id) when byte_size(sandbox_id) <= 63, do: sandbox_id

  defp sandbox_hostname(sandbox_id) do
    hash =
      :crypto.hash(:sha256, sandbox_id)
      |> Base.encode16(case: :lower)
      |> binary_part(0, 8)

    prefix = sandbox_id |> binary_part(0, 54) |> String.trim_trailing("-")
    "#{prefix}-#{hash}"
  end
end
