defmodule Genswarms.Agents.WorkspaceFS do
  @moduledoc """
  Host-side file access inside a directory the agent controls (its workspace,
  its logs dir). The agent can replace any entry with a link, so a plain
  `File.write/2` on `<ws>/.inbox/x` may land anywhere the host can write.

  Every path component under `root` is checked with `lstat` and must be a real
  directory; files are created with `O_EXCL` under a random name (so a planted
  link, hard link or FIFO is never opened), verified by inode, then renamed
  into place (rename replaces a link at the final name, it never follows it).
  Reads open the file and check the descriptor is the regular file `lstat` saw.

  `root` itself is trusted: it is host-chosen and is the sandbox's mount point.

  Deletes run in a shell anchored (cwd) on the checked dir, so they cannot be
  redirected. ponytail: no openat/O_NOFOLLOW in the BEAM, so for writes and
  reads a parent dir swapped between our check and the next syscall (a µs
  window) is not caught: a write can then leave an empty randomly-named file
  elsewhere, a read can see a same-named file elsewhere. Closing that fully
  needs host-owned control dirs bound in as their own mounts.
  """

  @doc "Atomically write `data` to `root/rel` without following agent links."
  @spec write(String.t(), String.t(), iodata()) :: :ok | {:error, term()}
  def write(root, rel, data) do
    with {:ok, parts} <- split(rel),
         {dirs, [name]} = Enum.split(parts, -1),
         {:ok, dir} <- walk(root, dirs, true) do
      tmp = Path.join(dir, ".tmp-" <> Base.url_encode64(:crypto.strong_rand_bytes(12)))

      with {:ok, io} <- :file.open(tmp, [:write, :exclusive, :binary, :raw]) do
        result =
          try do
            with {:ok, info} <- fstat(io),
                 {:ok, ^dir} <- walk(root, dirs, false),
                 {:ok, %File.Stat{type: :regular, links: 1} = st} <- File.lstat(tmp),
                 true <- same_file?(st, info) || {:error, :file_replaced},
                 :ok <- :file.write(io, data) do
              :ok
            else
              {:ok, _} -> {:error, :unsafe_path}
              error -> error
            end
          after
            :file.close(io)
          end

        # Random name: rm only ever removes our own file (or nothing).
        with :ok <- result, :ok <- File.rename(tmp, Path.join(dir, name)) do
          :ok
        else
          error ->
            _ = File.rm(tmp)
            error
        end
      end
    end
  end

  @doc "`root/rel` if every component is a real directory (nothing is created)."
  @spec dir(String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def dir(root, rel) do
    with {:ok, parts} <- split(rel), do: walk(root, parts, false)
  end

  @doc """
  Open `path` for reading only if it is a regular file (not a link, FIFO, …),
  checked on the opened descriptor. Returns `{:ok, io, file_info}`; the caller
  closes `io`.
  """
  @spec open_regular(String.t()) :: {:ok, term(), File.Stat.t()} | {:error, term()}
  def open_regular(path) do
    with {:ok, %File.Stat{type: :regular} = st} <- File.lstat(path),
         {:ok, io} <- :file.open(path, [:read, :binary, :raw]) do
      case fstat(io) do
        {:ok, %File.Stat{type: :regular} = info} ->
          if same_file?(st, info), do: {:ok, io, info}, else: close(io, :file_replaced)

        {:ok, _} ->
          close(io, :not_regular)

        {:error, reason} ->
          close(io, reason)
      end
    else
      {:ok, %File.Stat{}} -> {:error, :not_regular}
      error -> error
    end
  end

  @doc "Read a whole regular file (see `open_regular/1`)."
  @spec read_regular(String.t()) :: {:ok, binary()} | {:error, term()}
  def read_regular(path) do
    with {:ok, io, info} <- open_regular(path) do
      try do
        case :file.read(io, max(info.size, 1)) do
          :eof -> {:ok, ""}
          other -> other
        end
      after
        :file.close(io)
      end
    end
  end

  # The shell `cd`s into the dir, checks it really is `<root>/<dir>` (not a
  # link), then unlinks relative to its cwd: a swap after the check cannot
  # redirect the delete. Constant script; untrusted values are argv only.
  @rm_script ~S"""
  cd -P -- "$1" && r=$(pwd -P) && cd -P -- "$2" && [ "$(pwd -P)" = "$r/$2" ] &&
  [ -f "$3" ] && [ ! -L "$3" ] && exec rm -f -- "$3"
  """

  @doc "Remove `root/rel` if it is a regular file in a real directory."
  @spec rm_regular(String.t(), String.t()) :: :ok | {:error, term()}
  def rm_regular(root, rel) do
    with {:ok, parts} <- split(rel),
         {dirs, [name]} when dirs != [] <- Enum.split(parts, -1) do
      args = ["-c", @rm_script, "sh", Path.expand(root), Path.join(dirs), name]

      # Fixed absolute PATH: an inherited relative entry ("." etc.) would
      # resolve `rm` inside the agent's dir after the `cd`.
      env = [{"PATH", "/run/current-system/sw/bin:/usr/bin:/bin"}]

      case System.cmd("/bin/sh", args, env: env, stderr_to_stdout: true) do
        {_, 0} -> :ok
        _ -> {:error, :not_removed}
      end
    else
      _ -> {:error, :invalid_path}
    end
  end

  defp split(rel) do
    parts = Path.split(rel)

    if parts != [] and Path.type(rel) == :relative and
         Enum.all?(parts, &(&1 not in [".", ".."])),
       do: {:ok, parts},
       else: {:error, :invalid_path}
  end

  defp walk(root, parts, create?) do
    root = Path.expand(root)
    # The root is host-chosen (not agent-controlled), as before.
    if create?, do: File.mkdir_p(root)

    Enum.reduce_while(parts, {:ok, root}, fn part, {:ok, dir} ->
      path = Path.join(dir, part)
      # mkdir never follows a link at `path`; lstat then decides.
      if create?, do: File.mkdir(path)

      case File.lstat(path) do
        {:ok, %File.Stat{type: :directory}} -> {:cont, {:ok, path}}
        {:ok, %File.Stat{}} -> {:halt, {:error, {:unsafe_path, path}}}
        error -> {:halt, error}
      end
    end)
  end

  defp fstat(io) do
    with {:ok, info} <- :file.read_file_info(io), do: {:ok, File.Stat.from_record(info)}
  end

  defp same_file?(a, b),
    do: {a.inode, a.major_device, a.minor_device} == {b.inode, b.major_device, b.minor_device}

  defp close(io, reason) do
    :file.close(io)
    {:error, reason}
  end
end
