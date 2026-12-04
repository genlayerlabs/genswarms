defmodule Genswarms.Objects.ObjectServer do
  @moduledoc """
  GenServer that wraps an object handler or backend process.

  Manages the lifecycle of a non-agentic object in the swarm:
  - Receives messages via `deliver_message/4`
  - For native objects: calls handler's `handle_message/3`
  - For Docker/SSH objects: sends JSON via stdin, parses stdout
  - Routes outbound messages via Router

  ## Backend Modes

  **Native (`:local` or no backend):**
  Uses an Elixir module implementing `ObjectHandler` behaviour.
  Fast, runs in the same BEAM VM.

  **Docker (`{:docker, image}` or `{:docker, image, opts}`):**
  Runs a container that communicates via JSON over stdin/stdout.
  Container receives: `{"from": "agent_name", "content": "..."}`
  Container responds: `{"action": "reply|send|broadcast", "to": "target", "content": "..."}`

  **SSH (`{:ssh, host}` or `{:ssh, host, opts}`):**
  Runs on remote machine via SSH, same JSON protocol as Docker.
  """

  use GenServer
  require Logger

  alias Genswarms.Agents.AgentServer
  alias Genswarms.Agents.Ask
  alias Genswarms.Config.SwarmConfig
  alias Genswarms.Routing.Router
  alias Genswarms.Observability.LogStore

  defstruct [
    :name,
    :swarm_name,
    :handler,
    :handler_state,
    :config,
    :backend_module,
    :backend_ref,
    :backend_config,
    :init_error,
    # :native | :process
    mode: :native,
    state: :initializing,
    buffer: "",
    message_count: 0,
    started_at: nil,
    last_activity: nil,
    init_waiters: []
  ]

  @type t :: %__MODULE__{
          name: atom(),
          swarm_name: String.t(),
          handler: module() | nil,
          handler_state: term(),
          config: map(),
          backend_module: module() | nil,
          backend_ref: term(),
          backend_config: map(),
          init_error: term(),
          mode: :native | :process,
          state: :initializing | :idle | :working | :error,
          buffer: String.t(),
          message_count: non_neg_integer(),
          started_at: DateTime.t() | nil,
          last_activity: DateTime.t() | nil,
          init_waiters: [GenServer.from()]
        }

  # Client API

  @doc """
  Starts an object server.
  """
  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    swarm_name = Keyword.fetch!(opts, :swarm_name)
    registry_name = via_tuple(swarm_name, name)
    GenServer.start_link(__MODULE__, opts, name: registry_name)
  end

  @doc """
  Returns the via tuple for Registry lookup.
  """
  def via_tuple(swarm_name, object_name) do
    {:via, Registry, {Genswarms.AgentRegistry, {swarm_name, object_name}, :object}}
  end

  @doc """
  Delivers a message from an agent or another object.
  """
  def deliver_message(swarm_name, object_name, from, content) do
    GenServer.cast(via_tuple(swarm_name, object_name), {:deliver_message, from, content})
  end

  @doc "Delivers an engine-completed reply with host-only task context to a native sink."
  def deliver_agent_reply(swarm_name, object_name, from, text, context) do
    GenServer.cast(
      via_tuple(swarm_name, object_name),
      {:deliver_agent_reply, from, text, context}
    )
  end

  @doc """
  Delivers a synchronous ask from an agent (`swarm-msg ask` → `Router.ask/5`).

  The handler runs exactly as for `deliver_message/4`, but its `{:reply, …}`
  is wrapped in the typed ask envelope and written to the calling agent's
  reply file (via `AgentServer.deliver_ask_reply/4`) instead of being routed
  back as a new inbound turn. Handler returns that produce no reply
  (`{:noreply, …}`, `{:send, …}`, …) still acknowledge the ask with a
  `result: nil` envelope — the asker never waits out its timeout for a
  handler that has already finished.
  """
  def deliver_ask(swarm_name, object_name, from, content, correlation_id) do
    GenServer.cast(
      via_tuple(swarm_name, object_name),
      {:deliver_ask, from, content, correlation_id}
    )
  end

  @doc """
  Blocks until the object's init has resolved, returning `:ok` once the
  handler (native mode) or backend (process mode) has actually come up, or
  `{:error, reason}` if it rejected/failed.

  `start_link`/`ObjectSupervisor.start_object` return as soon as this
  GenServer's own `init/1` callback returns `{:ok, state}` — which happens
  BEFORE the handler's `init/1` runs, since that's deferred via
  `send(self(), :init_object)` so a slow handler/backend start doesn't block
  `DynamicSupervisor.start_child`. A caller that needs to know whether the
  object *actually* came up — e.g. `update_object_config`'s
  reject-and-roll-back path (see #80) — must await this separately instead
  of treating `start_object`'s `{:ok, pid}` as success.
  """
  def await_init(swarm_name, object_name, timeout \\ 5_000) do
    GenServer.call(via_tuple(swarm_name, object_name), :await_init, timeout)
  end

  @doc """
  Gets the current state of the object.
  """
  def get_state(swarm_name, object_name) do
    GenServer.call(via_tuple(swarm_name, object_name), :get_state)
  end

  @doc """
  Gets object status info.
  """
  def get_status(swarm_name, object_name) do
    GenServer.call(via_tuple(swarm_name, object_name), :get_status)
  end

  @doc """
  Gets the object's interface schema.
  """
  def get_interface(swarm_name, object_name) do
    GenServer.call(via_tuple(swarm_name, object_name), :get_interface)
  end

  @doc """
  Stops the object.
  """
  def stop(swarm_name, object_name) do
    GenServer.stop(via_tuple(swarm_name, object_name))
  end

  @doc """
  Log a message from an object to the centralized LogStore.

  This can be called by ObjectHandler implementations to log custom messages.

  ## Examples

      ObjectServer.log(:info, swarm_name, object_name, "Game started", %{players: 2})
      ObjectServer.log(:warning, swarm_name, object_name, "Invalid move attempted")
      ObjectServer.log(:error, swarm_name, object_name, "Game error", %{reason: reason})
  """
  def log(level, swarm_name, object_name, message, metadata \\ %{}) do
    LogStore.log(level, :object, :custom, message,
      swarm: swarm_name,
      agent: object_name,
      metadata: metadata
    )
  end

  # Server callbacks

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    swarm_name = Keyword.fetch!(opts, :swarm_name)
    handler = Keyword.get(opts, :handler)
    backend = Keyword.get(opts, :backend)
    config = Keyword.get(opts, :config, %{})

    # Determine mode based on backend
    {mode, backend_module, backend_config} = determine_mode(backend, handler)

    state = %__MODULE__{
      name: name,
      swarm_name: swarm_name,
      handler: handler,
      config: config,
      mode: mode,
      backend_module: backend_module,
      backend_config: backend_config,
      started_at: DateTime.utc_now()
    }

    # Initialize based on mode
    send(self(), :init_object)

    {:ok, state}
  end

  defp determine_mode(nil, handler) when not is_nil(handler) do
    # No backend specified, use native handler
    {:native, nil, %{}}
  end

  defp determine_mode(:local, handler) when not is_nil(handler) do
    # Explicit local backend, use native handler
    {:native, nil, %{}}
  end

  defp determine_mode({:docker, _} = backend, _handler) do
    {:process, SwarmConfig.backend_module(backend), SwarmConfig.backend_config(backend)}
  end

  defp determine_mode({:docker, _, _} = backend, _handler) do
    {:process, SwarmConfig.backend_module(backend), SwarmConfig.backend_config(backend)}
  end

  defp determine_mode(:apple_container = backend, _handler) do
    {:process, SwarmConfig.backend_module(backend), SwarmConfig.backend_config(backend)}
  end

  defp determine_mode({:apple_container, _} = backend, _handler) do
    {:process, SwarmConfig.backend_module(backend), SwarmConfig.backend_config(backend)}
  end

  defp determine_mode({:apple_container, _, _} = backend, _handler) do
    {:process, SwarmConfig.backend_module(backend), SwarmConfig.backend_config(backend)}
  end

  defp determine_mode({:ssh, _} = backend, _handler) do
    {:process, SwarmConfig.backend_module(backend), SwarmConfig.backend_config(backend)}
  end

  defp determine_mode({:ssh, _, _} = backend, _handler) do
    {:process, SwarmConfig.backend_module(backend), SwarmConfig.backend_config(backend)}
  end

  defp determine_mode(_backend, handler) when not is_nil(handler) do
    # Fallback to native if handler is provided
    {:native, nil, %{}}
  end

  defp determine_mode(_backend, _handler) do
    # No handler and no recognized backend - error state
    {:native, nil, %{}}
  end

  # Call this from every place init/backend-start resolves (success or
  # failure) so callers blocked in await_init/3 get released, and so a
  # caller that calls await_init/3 AFTER resolution (state is no longer
  # :initializing) still gets the right answer via init_error.
  @spec resolve_init(t(), :ok | {:error, term()}) :: t()
  defp resolve_init(state, result) do
    reply = if result == :ok, do: :ok, else: result

    Enum.each(state.init_waiters, &GenServer.reply(&1, reply))

    init_error =
      case result do
        :ok -> nil
        {:error, reason} -> reason
      end

    %{state | init_waiters: [], init_error: init_error}
  end

  defp initialize_native(state) do
    Logger.info(
      "[#{state.swarm_name}/#{state.name}] Initializing native object handler #{state.handler}"
    )

    # A native object should own no long-lived links, but handler code that
    # shells out (System.cmd opens a LINKED port) or links by accident turns
    # any abnormal linked exit into a silent kill: no terminate callback, and
    # the proc_lib crash report is domain [otp, sasl] — suppressed by default,
    # so nothing reaches stdout OR LogStore (observed live 2026-07-07: a prod
    # sender object crash-looped with zero evidence anywhere). Trap exits so
    # a linked death becomes a queryable {:EXIT, ...} info message below;
    # parent (supervisor) exits still shut the object down normally —
    # gen_server handles those before handle_info.
    Process.flag(:trap_exit, true)

    if state.handler do
      case state.handler.init(state.config) do
        {:ok, handler_state} ->
          Logger.info("[#{state.swarm_name}/#{state.name}] Object handler initialized")

          emit_telemetry(:object_started, state, %{mode: :native})

          {:noreply,
           resolve_init(
             %{
               state
               | handler_state: handler_state,
                 state: :idle,
                 last_activity: DateTime.utc_now()
             },
             :ok
           )}

        {:ok, handler_state, {:send, to, content}} ->
          Logger.info(
            "[#{state.swarm_name}/#{state.name}] Object handler initialized, sending initial message to #{to}"
          )

          emit_telemetry(:object_started, state, %{mode: :native})
          # Send the initial message
          Router.route(state.swarm_name, state.name, to, content)

          {:noreply,
           resolve_init(
             %{
               state
               | handler_state: handler_state,
                 state: :idle,
                 last_activity: DateTime.utc_now()
             },
             :ok
           )}

        {:ok, handler_state, {:multi, messages}} ->
          Logger.info(
            "[#{state.swarm_name}/#{state.name}] Object handler initialized, sending #{length(messages)} initial messages"
          )

          emit_telemetry(:object_started, state, %{mode: :native})

          # Send all initial messages
          Enum.each(messages, fn
            {:send, to, content} ->
              Router.route(state.swarm_name, state.name, to, content)

            {:broadcast, content} ->
              Router.broadcast(state.swarm_name, state.name, content)
          end)

          {:noreply,
           resolve_init(
             %{
               state
               | handler_state: handler_state,
                 state: :idle,
                 last_activity: DateTime.utc_now()
             },
             :ok
           )}

        {:error, _reason} ->
          initialization_failed(state, :rejected)
      end
    else
      Logger.error("[#{state.swarm_name}/#{state.name}] No handler specified for native object")

      LogStore.log(:error, :object, :no_handler, "Object #{state.name} has no handler specified",
        swarm: state.swarm_name,
        agent: state.name
      )

      {:noreply, resolve_init(%{state | state: :error}, {:error, :no_handler})}
    end
  end

  @impl true
  def handle_info(:init_object, %{mode: :native} = state) do
    initialize_native(state)
  rescue
    _ -> initialization_failed(state, :exception)
  catch
    kind, _ -> initialization_failed(state, kind)
  end

  def handle_info(:init_object, %{mode: :process} = state) do
    Logger.info(
      "[#{state.swarm_name}/#{state.name}] Starting object backend #{inspect(state.backend_module)}"
    )

    config =
      state.backend_config
      |> Map.put(:swarm_name, state.swarm_name)
      # Signal to backend that this is an object
      |> Map.put(:object_mode, true)

    case state.backend_module.start(to_string(state.name), config) do
      {:ok, ref} ->
        Logger.info("[#{state.swarm_name}/#{state.name}] Object backend started")

        emit_telemetry(:object_started, state, %{mode: :process, backend: state.backend_module})

        {:noreply,
         resolve_init(
           %{state | backend_ref: ref, state: :idle, last_activity: DateTime.utc_now()},
           :ok
         )}

      {:error, reason} ->
        Logger.error(
          "[#{state.swarm_name}/#{state.name}] Failed to start backend: #{inspect(reason)}"
        )

        emit_telemetry(:object_error, state, %{
          reason: inspect(reason),
          backend: state.backend_module,
          phase: :start
        })

        {:noreply, resolve_init(%{state | state: :error}, {:error, reason})}
    end
  end

  # Handle Port messages for process-mode objects
  def handle_info(
        {port, {:data, {:eol, line}}},
        %{mode: :process, backend_ref: %{port: port}} = state
      ) do
    handle_process_output(line, state)
  end

  def handle_info(
        {port, {:data, {:noeol, chunk}}},
        %{mode: :process, backend_ref: %{port: port}} = state
      ) do
    {:noreply, %{state | buffer: state.buffer <> chunk}}
  end

  def handle_info(
        {port, {:exit_status, status}},
        %{mode: :process, backend_ref: %{port: port}} = state
      ) do
    Logger.warning(
      "[#{state.swarm_name}/#{state.name}] Object backend exited with status #{status}"
    )

    emit_telemetry(:object_stopped, state, %{exit_status: status})
    {:noreply, %{state | state: :error}}
  end

  def handle_info({_port, {:data, data}}, %{mode: :process} = state) when is_binary(data) do
    handle_process_output(data, state)
  end

  # Trapped linked exits (native mode traps in :init_object). :normal is the
  # routine System.cmd port-close noise; anything else is the previously
  # silent killer — log it where operators can query it and keep serving.
  def handle_info({:EXIT, _from, :normal}, %{mode: :native} = state), do: {:noreply, state}

  def handle_info({:EXIT, from, reason}, %{mode: :native} = state) do
    detail = inspect(reason)

    Logger.error(
      "[#{state.swarm_name}/#{state.name}] linked process #{inspect(from)} exited: #{detail}"
    )

    LogStore.log(
      :error,
      :object,
      :linked_exit,
      "Object #{state.name} received abnormal linked exit: #{String.slice(detail, 0, 300)}",
      swarm: state.swarm_name,
      agent: state.name,
      metadata: %{from: inspect(from), reason: String.slice(detail, 0, 500)}
    )

    emit_telemetry(:object_error, state, %{reason: detail, phase: :linked_exit})
    {:noreply, state}
  end

  def handle_info(msg, %{mode: :native, handler: handler} = state)
      when not is_nil(handler) do
    # Check if handler implements handle_info/2
    if function_exported?(handler, :handle_info, 2) do
      dispatch_native_info(msg, state)
    else
      Logger.debug("[#{state.swarm_name}/#{state.name}] Unhandled message: #{inspect(msg)}")
      {:noreply, state}
    end
  end

  def handle_info(msg, state) do
    Logger.debug("[#{state.swarm_name}/#{state.name}] Unhandled message: #{inspect(msg)}")
    {:noreply, state}
  end

  # Same containment as handle_native_message: a handler timer callback that
  # raises (or returns a shape the case below doesn't know, which
  # CaseClauseErrors here) must log-and-survive, not wipe the object's state.
  defp dispatch_native_info(msg, %{handler: handler} = state) do
    try do
      case handler.handle_info(msg, state.handler_state) do
        {:reply, _response, handler_state} ->
          # Reply doesn't make sense for handle_info, but handle it anyway
          Logger.debug("[#{state.swarm_name}/#{state.name}] handle_info returned reply")
          {:noreply, %{state | handler_state: handler_state}}

        {:send, to, message, handler_state} ->
          route_message(state.swarm_name, state.name, to, message)
          {:noreply, %{state | handler_state: handler_state, last_activity: DateTime.utc_now()}}

        {:broadcast, message, handler_state} ->
          Router.broadcast(state.swarm_name, state.name, message)
          {:noreply, %{state | handler_state: handler_state, last_activity: DateTime.utc_now()}}

        {:noreply, handler_state} ->
          {:noreply, %{state | handler_state: handler_state}}

        {:multi, messages, handler_state} ->
          Enum.each(messages, fn
            {:send, to, msg} -> route_message(state.swarm_name, state.name, to, msg)
            {:broadcast, msg} -> Router.broadcast(state.swarm_name, state.name, msg)
          end)

          {:noreply, %{state | handler_state: handler_state, last_activity: DateTime.utc_now()}}

        {:send_many, messages, handler_state} ->
          Enum.each(messages, fn
            {:send, to, msg} -> route_message(state.swarm_name, state.name, to, msg)
            {:broadcast, msg} -> Router.broadcast(state.swarm_name, state.name, msg)
            {to, msg} -> route_message(state.swarm_name, state.name, to, msg)
          end)

          {:noreply, %{state | handler_state: handler_state, last_activity: DateTime.utc_now()}}
      end
    rescue
      e ->
        log_handler_crash(state, :handle_info, "raised", Exception.message(e), __STACKTRACE__)
        {:noreply, state}
    catch
      :throw, value ->
        log_handler_crash(state, :handle_info, "threw", inspect(value), __STACKTRACE__)
        {:noreply, state}

      :exit, reason ->
        log_handler_crash(state, :handle_info, "exited", inspect(reason), __STACKTRACE__)
        {:noreply, state}
    end
  end

  @impl true
  def handle_call(:await_init, from, %{state: :initializing} = state) do
    # Not resolved yet — queue the caller and reply later from
    # resolve_init/2, whichever handle_info clause gets there first.
    {:noreply, %{state | init_waiters: [from | state.init_waiters]}}
  end

  def handle_call(:await_init, _from, %{state: :error} = state) do
    {:reply, {:error, state.init_error || :init_failed}, state}
  end

  def handle_call(:await_init, _from, state) do
    {:reply, :ok, state}
  end

  def handle_call(:get_state, _from, state) do
    {:reply, state.state, state}
  end

  def handle_call(:get_status, _from, state) do
    status = %{
      name: state.name,
      swarm_name: state.swarm_name,
      type: :object,
      handler: state.handler,
      backend: if(state.mode == :process, do: state.backend_module, else: :native),
      mode: state.mode,
      state: state.state,
      message_count: state.message_count,
      started_at: state.started_at,
      last_activity: state.last_activity
    }

    {:reply, status, state}
  end

  def handle_call(:get_interface, _from, %{mode: :native} = state) do
    interface =
      if state.handler && function_exported?(state.handler, :interface, 0) do
        state.handler.interface()
      else
        %{}
      end

    {:reply, interface, state}
  end

  def handle_call(:get_interface, _from, %{mode: :process} = state) do
    # For process-mode objects, we don't have a handler interface
    # Could potentially query the process for its interface
    {:reply, %{note: "Process-mode object - interface not available"}, state}
  end

  # Catch-all handlers for AgentServer calls that might be made on objects
  def handle_call(:get_logs, _from, state) do
    {:reply, [], state}
  end

  def handle_call(:get_skills_content, _from, state) do
    {:reply, [], state}
  end

  def handle_call({:get_history, _limit}, _from, state) do
    {:reply, [], state}
  end

  def handle_call({:send_task, _task}, _from, state) do
    {:reply, {:error, :not_an_agent}, state}
  end

  def handle_call({:send_task, _task, _context}, _from, state) do
    {:reply, {:error, :not_an_agent}, state}
  end

  def handle_call({:update_skill, _name, _content}, _from, state) do
    {:reply, {:error, :not_an_agent}, state}
  end

  @impl true
  def handle_cast({:deliver_agent_reply, from, text, context}, state) do
    if state.mode == :native and state.state != :error and
         function_exported?(state.handler, :handle_agent_reply, 4) do
      handle_native_message(
        from,
        text,
        %{state | state: :working, last_activity: DateTime.utc_now()},
        {:agent_reply, context}
      )
    else
      Logger.warning(
        "[#{state.swarm_name}/#{state.name}] Refused context-bearing agent reply: sink unavailable or unsupported"
      )

      emit_telemetry(:agent_reply_refused, state, %{from: from})
      {:noreply, state}
    end
  end

  def handle_cast({:deliver_message, from, content}, state) do
    if state.state == :error do
      Logger.warning(
        "[#{state.swarm_name}/#{state.name}] Object in error state, dropping message from #{from}"
      )

      LogStore.log(
        :warning,
        :object,
        :message_dropped,
        "Object #{state.name} dropped message (in error state)",
        swarm: state.swarm_name,
        agent: state.name,
        metadata: %{from: from, reason: :error_state}
      )

      {:noreply, state}
    else
      Logger.debug("[#{state.swarm_name}/#{state.name}] Received message from #{from}")

      # Truncate content for logging if too long
      content_preview =
        if is_binary(content) and String.length(content) > 200 do
          String.slice(content, 0, 200) <> "..."
        else
          content
        end

      LogStore.log(
        :info,
        :object,
        :message_received,
        "Object #{state.name} received message from #{from}",
        swarm: state.swarm_name,
        agent: state.name,
        metadata: %{from: from, content: content_preview}
      )

      new_state = %{state | state: :working, last_activity: DateTime.utc_now()}

      case state.mode do
        :native -> handle_native_message(from, content, new_state)
        :process -> handle_process_message(from, content, new_state)
      end
    end
  end

  @impl true
  def handle_cast({:deliver_ask, from, content, corr}, state) do
    cond do
      state.state == :error ->
        Logger.warning(
          "[#{state.swarm_name}/#{state.name}] Object in error state, refusing ask from #{from}"
        )

        ask_reply(
          state,
          from,
          corr,
          Ask.error_envelope(
            corr,
            "object_error_state",
            "object #{state.name} is in error state",
            "transient"
          )
        )

        {:noreply, state}

      state.mode != :native ->
        # A process-mode object's replies arrive asynchronously on its own
        # stdout — there is nothing to correlate the ask against. Answer with
        # a typed permanent error instead of letting the asker time out.
        ask_reply(
          state,
          from,
          corr,
          Ask.error_envelope(
            corr,
            "not_supported",
            "object #{state.name} is process-mode; ask requires a native object"
          )
        )

        {:noreply, state}

      true ->
        Logger.debug("[#{state.swarm_name}/#{state.name}] Received ask from #{from}")

        LogStore.log(
          :info,
          :object,
          :message_received,
          "Object #{state.name} received ask from #{from}",
          swarm: state.swarm_name,
          agent: state.name,
          metadata: %{from: from, ask: true}
        )

        new_state = %{state | state: :working, last_activity: DateTime.utc_now()}
        handle_native_ask(from, content, corr, new_state)
    end
  end

  @impl true
  def terminate(reason, %{mode: :native} = state) do
    if is_atom(state.handler) and state.handler != nil and
         function_exported?(state.handler, :terminate, 2) do
      state.handler.terminate(reason, state.handler_state)
    end

    :ok
  end

  def terminate(_reason, %{mode: :process} = state) do
    if state.backend_ref && state.backend_module do
      state.backend_module.stop(state.backend_ref)
    end

    :ok
  end

  # Private functions - Native mode

  # The single dispatcher for every ObjectHandler return shape, shared by the
  # async message path and the ask path. A {:reply, …} payload is RETURNED
  # (tagged) rather than acted on — the caller decides what a reply means in
  # its mode: async routes it back to the sender, ask wraps it in the reply
  # envelope. Every other shape performs its side effects here, exactly once,
  # so a future return shape is added in one place.
  defp dispatch_handler_return(result, state) do
    case result do
      {:reply, response, handler_state} ->
        {{:reply, response}, handler_state}

      {:send, to, message, handler_state} ->
        route_message(state.swarm_name, state.name, to, message)
        {nil, handler_state}

      {:broadcast, message, handler_state} ->
        content_preview =
          if is_binary(message) and String.length(message) > 200 do
            String.slice(message, 0, 200) <> "..."
          else
            message
          end

        LogStore.log(:info, :object, :broadcast, "Object #{state.name} broadcast message",
          swarm: state.swarm_name,
          agent: state.name,
          metadata: %{content: content_preview}
        )

        Router.broadcast(state.swarm_name, state.name, message)
        {nil, handler_state}

      {:noreply, handler_state} ->
        {nil, handler_state}

      {:multi, messages, handler_state} ->
        # Send multiple messages (tagged format)
        Enum.each(messages, fn
          {:send, to, msg} -> route_message(state.swarm_name, state.name, to, msg)
          {:broadcast, msg} -> Router.broadcast(state.swarm_name, state.name, msg)
        end)

        {nil, handler_state}

      {:send_many, messages, handler_state} ->
        # Send multiple messages (keyword/tuple format: [{target, msg}, ...])
        Enum.each(messages, fn
          {:send, to, msg} -> route_message(state.swarm_name, state.name, to, msg)
          {:broadcast, msg} -> Router.broadcast(state.swarm_name, state.name, msg)
          {to, msg} -> route_message(state.swarm_name, state.name, to, msg)
        end)

        {nil, handler_state}
    end
  end

  # Like the ask path below, a raising handler must not take the ObjectServer
  # down with it: the supervisor restart wipes the handler's accumulated state
  # (bindings, counters, timers) and the reason only reaches stdout — the
  # LogStore shows a bare object_started and nothing else, which is
  # undiagnosable in a container. Contain the crash, log it WITH the
  # stacktrace where operators can query it, and keep the state the failed
  # call never replaced.
  defp handle_native_message(from, content, state, delivery \\ :message) do
    result =
      try do
        returned =
          case delivery do
            :message ->
              state.handler.handle_message(from, content, state.handler_state)

            {:agent_reply, context} ->
              state.handler.handle_agent_reply(from, content, context, state.handler_state)
          end

        {:ok,
         dispatch_handler_return(
           returned,
           state
         )}
      rescue
        e ->
          log_handler_crash(state, from, "raised", Exception.message(e), __STACKTRACE__)
          :crashed
      catch
        :throw, value ->
          log_handler_crash(state, from, "threw", inspect(value), __STACKTRACE__)
          :crashed

        :exit, reason ->
          log_handler_crash(state, from, "exited", inspect(reason), __STACKTRACE__)
          :crashed
      end

    case result do
      {:ok, {reply, handler_state}} ->
        case reply do
          {:reply, response} -> route_message(state.swarm_name, state.name, from, response)
          nil -> :ok
        end

        {:noreply,
         %{
           state
           | handler_state: handler_state,
             state: :idle,
             message_count: state.message_count + 1
         }}

      :crashed ->
        {:noreply, %{state | state: :idle, message_count: state.message_count + 1}}
    end
  end

  defp log_handler_crash(state, from, verb, detail, stacktrace) do
    formatted = Exception.format_stacktrace(stacktrace)

    Logger.error(
      "[#{state.swarm_name}/#{state.name}] handler #{verb} on message from #{from}: " <>
        "#{detail}\n#{formatted}"
    )

    LogStore.log(
      :error,
      :object,
      :handler_crashed,
      "Object #{state.name} handler #{verb} on message from #{from}: " <>
        String.slice(detail, 0, 300),
      swarm: state.swarm_name,
      agent: state.name,
      metadata: %{
        from: from,
        detail: String.slice(detail, 0, 500),
        stacktrace: String.slice(formatted, 0, 2_000)
      }
    )

    emit_telemetry(:object_error, state, %{reason: detail, phase: :message})
  end

  # The ask variant: the handler and dispatcher run identically, but a
  # {:reply, …} becomes a typed envelope written to the asker's reply file
  # instead of a routed message, and every non-reply shape still acknowledges
  # the ask (result: nil) after performing its usual side effects — the blocked
  # asker never waits out its timeout for a handler that already finished.
  defp handle_native_ask(from, content, corr, state) do
    started = System.monotonic_time(:millisecond)

    {reply, handler_state} =
      try do
        dispatch_handler_return(
          state.handler.handle_message(from, content, state.handler_state),
          state
        )
      rescue
        e ->
          # A raising handler — or one returning an unknown shape, which
          # CaseClauseErrors in the dispatcher — must not strand the asker for
          # its full timeout (nor crash this object): answer with a typed
          # error. The handler state is unchanged — the failed call never
          # produced a new one.
          Logger.error(
            "[#{state.swarm_name}/#{state.name}] ask handler raised: #{Exception.message(e)}"
          )

          {{:handler_error, Exception.message(e)}, state.handler_state}
      catch
        # rescue only covers raises — a throw would bubble to gen_server as a
        # bad return value and an exit would stop this ObjectServer, both
        # stranding the asker (review round 3 finding 5). Same typed envelope.
        :throw, value ->
          Logger.error("[#{state.swarm_name}/#{state.name}] ask handler threw: #{inspect(value)}")

          {{:handler_error, "handler threw: #{inspect(value)}"}, state.handler_state}

        :exit, reason ->
          Logger.error(
            "[#{state.swarm_name}/#{state.name}] ask handler exited: #{inspect(reason)}"
          )

          {{:handler_error, "handler exited: #{inspect(reason)}"}, state.handler_state}
      end

    duration_ms = System.monotonic_time(:millisecond) - started

    envelope =
      case reply do
        {:handler_error, message} ->
          Ask.error_envelope(corr, "handler_error", message, "unknown")

        {:reply, response} ->
          Ask.envelope(response, corr, duration_ms)

        nil ->
          Ask.envelope(nil, corr, duration_ms)
      end

    ask_reply(state, from, corr, envelope)

    {:noreply,
     %{
       state
       | handler_state: handler_state,
         state: :idle,
         message_count: state.message_count + 1
     }}
  end

  # Hand the envelope to the asking agent's server, which owns the workspace
  # path and writes the reply file. A dead/unknown asker makes this a no-op
  # (the cast does not crash the object) — the reply is simply dropped.
  defp ask_reply(state, from, corr, envelope) do
    AgentServer.deliver_ask_reply(state.swarm_name, from, corr, envelope)
  end

  # Private functions - Process mode

  defp handle_process_message(from, content, state) do
    # Send message to backend process as JSON
    message = Jason.encode!(%{from: from, content: content})
    send_to_backend(state, message)
    {:noreply, state}
  end

  defp send_to_backend(%{backend_ref: %{port: port}}, message) do
    Port.command(port, message <> "\n")
  end

  defp send_to_backend(%{backend_module: module, backend_ref: ref}, message) do
    module.send_input(ref, message)
  end

  defp handle_process_output(data, state) do
    full_data = state.buffer <> data

    # Try to parse as JSON response
    case Jason.decode(full_data) do
      {:ok, response} ->
        process_backend_response(response, state)

      {:error, _} ->
        # Incomplete JSON, keep buffering
        {:noreply, %{state | buffer: full_data}}
    end
  end

  defp process_backend_response(response, state) do
    # Backend responds with: {"action": "reply|send|broadcast|noreply", "to": "target", "content": "..."}
    action = Map.get(response, "action", "noreply")
    to = Map.get(response, "to")
    content = Map.get(response, "content", "")

    case action do
      action when action in ["reply", "send"] and is_binary(to) ->
        route_process_message(state, to, content)

      "broadcast" ->
        Router.broadcast(state.swarm_name, state.name, content)

      _ ->
        :ok
    end

    new_state = %{state | buffer: "", state: :idle, message_count: state.message_count + 1}
    {:noreply, new_state}
  end

  defp route_process_message(state, to, content) do
    route_message(state.swarm_name, state.name, String.to_existing_atom(to), content)
  rescue
    ArgumentError ->
      Logger.warning(
        "[#{state.swarm_name}/#{state.name}] Dropping unknown target: #{inspect(String.slice(to, 0, 100))}"
      )
  end

  defp route_message(swarm_name, from, to, content) do
    # Log the outgoing message
    content_preview =
      if is_binary(content) and String.length(content) > 200 do
        String.slice(content, 0, 200) <> "..."
      else
        content
      end

    LogStore.log(:info, :object, :message_sent, "Object #{from} sent message to #{to}",
      swarm: swarm_name,
      agent: from,
      metadata: %{to: to, content: content_preview}
    )

    # Route is now async (cast), always returns :ok
    Router.route(swarm_name, from, to, content)
  end

  defp initialization_failed(state, kind) do
    # Keep a failed init queryable instead of repeatedly restarting the handler.
    # Exception/throw values may contain credentials or full domain config.
    Logger.error("[#{state.swarm_name}/#{state.name}] Object initialization failed (#{kind})")
    emit_telemetry(:object_error, state, %{phase: :init, failure_kind: kind})
    # Release callers blocked in await_init/3 with the sanitized kind only.
    {:noreply, resolve_init(%{state | state: :error}, {:error, kind})}
  end

  defp emit_telemetry(event, state, metadata) do
    :telemetry.execute(
      [:genswarms, :object, event],
      %{time: System.system_time()},
      Map.merge(metadata, %{object: state.name, swarm: state.swarm_name, handler: state.handler})
    )
  end
end
