defmodule EmailValidation.Transport.HTTP.Pool do
  @moduledoc false
  # Idle keep-alive connections of the built-in transport, per {scheme, host, port}. The pool owns an idle socket
  # (passive mode, so nothing is lost while it waits); a checkout hands ownership to the attempt's process, a checkin
  # hands it back. A connection idle longer than the keep-alive timeout is closed instead of reused, and at most
  # `@max_idle` are kept per host.

  use GenServer

  @max_idle 8
  @keep_alive_ms 15_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc "An idle connection for `key` owned by the caller, or `:none`."
  def checkout(key) do
    case Process.whereis(__MODULE__) do
      nil -> :none
      pid -> GenServer.call(pid, {:checkout, key, self()})
    end
  catch
    :exit, _ -> :none
  end

  @doc "Hands a connection whose answer was read to the end back to the pool (or closes it)."
  def checkin(key, {module, socket} = conn) do
    with pid when is_pid(pid) <- Process.whereis(__MODULE__),
         :ok <- module.controlling_process(socket, pid) do
      GenServer.cast(pid, {:checkin, key, conn, System.monotonic_time(:millisecond)})
    else
      _ -> close(conn)
    end
  end

  @doc false
  def close({module, socket}), do: module.close(socket)

  @impl true
  def init(:ok), do: {:ok, %{}}

  @impl true
  def handle_call({:checkout, key, owner}, _from, idle) do
    now = System.monotonic_time(:millisecond)
    {fresh, stale} = idle |> Map.get(key, []) |> Enum.split_with(fn {_conn, at} -> now - at < @keep_alive_ms end)
    Enum.each(stale, fn {conn, _at} -> close(conn) end)

    case fresh do
      [{{module, socket} = conn, _at} | rest] ->
        reply = if module.controlling_process(socket, owner) == :ok, do: {:ok, conn}, else: :none
        if reply == :none, do: close(conn)
        {:reply, reply, Map.put(idle, key, rest)}

      [] ->
        {:reply, :none, Map.delete(idle, key)}
    end
  end

  @impl true
  def handle_cast({:checkin, key, conn, at}, idle) do
    list = Map.get(idle, key, [])

    if length(list) >= @max_idle do
      close(conn)
      {:noreply, idle}
    else
      {:noreply, Map.put(idle, key, [{conn, at} | list])}
    end
  end

  @impl true
  def handle_info(_message, idle), do: {:noreply, idle}
end
