defmodule EmailValidation.Internal.Attempt do
  @moduledoc false
  # One HTTP attempt, run in a short-lived worker process linked to the caller, so the SDK itself bounds it whatever
  # the transport does:
  #
  # - a JSON call gets a hard bound on the whole attempt: `timeout` (+ the drain allowance for a large body);
  # - a transfer gets an idle bound: until the response head, `timeout + drain + size / 128 KiB/s` for a transport
  #   that reports no progress, extended to `timeout + drain` from each progress report; then `timeout` for each body
  #   chunk, counted only while the caller waits for it (pull-based: the worker hands over one chunk per demand and
  #   reads at most one chunk ahead).
  #
  # When a bound passes, the worker is unlinked and killed: the sockets it owns close with it, so a connection whose
  # answer was not read to the end is never reused. The caller of a killed attempt dies with it (the link), so a
  # cancelled call (a Task shut down) never sends another request.

  alias EmailValidation.Transport
  alias EmailValidation.Transport.{Error, Response}

  @upload_rate 128 * 1024
  @drain_cap 4 * 1024 * 1024

  @enforce_keys [:pid, :ref, :request]
  defstruct [:pid, :ref, :request]

  @type t :: %__MODULE__{}

  @doc "Runs a buffered attempt (a JSON call, or a file upload) and returns the transport's answer."
  def run_buffered(transport, request) do
    attempt = start(transport, request, nil)
    size = body_size(request)

    if request.transfer do
      first = request.timeout + drain(size) + upload_time(size)
      wait_result(attempt, deadline(first), {:extend, request.timeout + drain(size)})
    else
      wait_result(attempt, deadline(request.timeout + drain(size)), :fixed)
    end
  end

  @doc """
  Starts a streaming attempt. `decide.(status, headers)` runs in the worker when the head arrives and returns
  `:stream`, `:buffer` or `:discard`.
  """
  def start_stream(transport, request, decide), do: start(transport, request, decide)

  @doc "Waits for the response head: `{:head, status, headers, decision}` or `{:result, ...}`."
  def await_head(%__MODULE__{request: request} = attempt) do
    size = body_size(request)
    first = request.timeout + drain(size) + upload_time(size)
    wait_head(attempt, deadline(first), request.timeout + drain(size))
  end

  @doc "After a `:buffer` decision: waits for the buffered answer (idle-bounded by `timeout`)."
  def await_rest(%__MODULE__{request: request} = attempt) do
    wait_result(attempt, deadline(request.timeout), {:extend, request.timeout})
  end

  @doc """
  After a `:stream` decision: asks for the next chunk and waits at most `timeout` for it. Returns `{:chunk, binary}`,
  `{:done, response}` (the body ended) or `{:error, transport_error}`.
  """
  def next_chunk(%__MODULE__{pid: pid, ref: ref, request: request} = attempt) do
    send(pid, {ref, :next})
    wait_chunk(attempt, deadline(request.timeout))
  end

  @doc "Stops an attempt that is still running (its sockets close); a finished one is left as it is."
  def abort(%__MODULE__{pid: pid, ref: ref}) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
    # A fresh monitor answers at once (noproc) when the worker is already gone, so abort/1 is idempotent; its DOWN
    # comes after every message the worker sent, which flush/2 then drops.
    monitor = Process.monitor(pid)

    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    end

    flush(ref, pid)
  end

  # --- worker ---------------------------------------------------------------------------------------------------

  defp start({module, opts}, request, decide) do
    owner = self()
    ref = make_ref()
    callers = [owner | Process.get(:"$callers", [])]
    pid = spawn_link(fn -> worker(owner, ref, callers, module, opts, request, decide) end)
    %__MODULE__{pid: pid, ref: ref, request: request}
  end

  defp worker(owner, ref, callers, module, opts, request, decide) do
    Process.put(:"$callers", callers)
    Process.put(Transport.progress_key(), {owner, ref})
    on_head = if decide, do: fn status, headers -> head(owner, ref, decide, status, headers) end

    result =
      try do
        case module.request(request, on_head, opts) do
          {:ok, %Response{status: status, body: body}} = ok when is_integer(status) and is_binary(body) -> ok
          {:error, %Error{}} = error -> error
          _other -> {:bad_return, module}
        end
      catch
        kind, reason -> {:caught, kind, reason, __STACKTRACE__}
      end

    send(owner, {ref, :result, result})

    # Stay until the caller has the result and stops this process (it is linked, so it never outlives the caller).
    receive do
      {^ref, :never} -> :ok
    end
  end

  defp head(owner, ref, decide, status, headers) do
    decision = decide.(status, headers)
    send(owner, {ref, :head, status, headers, decision})

    case decision do
      :stream -> {:stream, fn chunk -> hand_over(owner, ref, chunk) end}
      other -> other
    end
  end

  # Pull-based: a chunk goes to the caller only when it asks for one.
  defp hand_over(owner, ref, chunk) do
    receive do
      {^ref, :next} ->
        send(owner, {ref, :chunk, IO.iodata_to_binary(chunk)})
        :ok
    end
  end

  # --- caller side ----------------------------------------------------------------------------------------------

  defp wait_result(%__MODULE__{ref: ref} = attempt, deadline, extend) do
    receive do
      {^ref, :progress} -> wait_result(attempt, extended(deadline, extend), extend)
      {^ref, :head, _status, _headers, _decision} -> wait_result(attempt, deadline, extend)
      {^ref, :result, result} -> finish(attempt, result)
    after
      remaining(deadline) -> timed_out(attempt)
    end
  end

  defp wait_head(%__MODULE__{ref: ref} = attempt, deadline, extension) do
    receive do
      {^ref, :progress} -> wait_head(attempt, extended(deadline, {:extend, extension}), extension)
      {^ref, :head, status, headers, decision} -> {:head, status, headers, decision}
      {^ref, :result, result} -> {:result, finish(attempt, result)}
    after
      remaining(deadline) -> {:result, timed_out(attempt)}
    end
  end

  defp wait_chunk(%__MODULE__{ref: ref} = attempt, deadline) do
    receive do
      {^ref, :progress} ->
        wait_chunk(attempt, deadline)

      {^ref, :chunk, chunk} ->
        {:chunk, chunk}

      {^ref, :result, result} ->
        case finish(attempt, result) do
          {:ok, response} -> {:done, response}
          {:error, error} -> {:error, error}
        end
    after
      remaining(deadline) ->
        timed_out(attempt)
    end
  end

  defp finish(attempt, result) do
    abort(attempt)

    case result do
      {:ok, _response} = ok -> ok
      {:error, _error} = error -> error
      {:caught, kind, reason, stacktrace} -> :erlang.raise(kind, reason, stacktrace)
      {:bad_return, module} -> raise ArgumentError, "transport #{inspect(module)} returned an invalid value"
    end
  end

  defp timed_out(attempt) do
    abort(attempt)
    {:error, Error.timeout(:attempt_deadline)}
  end

  defp flush(ref, pid) do
    receive do
      message when is_tuple(message) and tuple_size(message) > 1 and elem(message, 0) == ref -> flush(ref, pid)
      {:EXIT, ^pid, _reason} -> flush(ref, pid)
    after
      0 -> :ok
    end
  end

  defp body_size(%{body: body}) when is_binary(body), do: byte_size(body)
  defp body_size(_request), do: 0

  @doc false
  def drain(size), do: div(min(size, @drain_cap) * 1000, @upload_rate)

  @doc false
  def upload_time(size), do: div(size * 1000, @upload_rate)

  defp now, do: System.monotonic_time(:millisecond)
  defp deadline(ms), do: now() + ms
  defp remaining(deadline), do: max(deadline - now(), 0)

  defp extended(deadline, :fixed), do: deadline
  defp extended(deadline, {:extend, ms}), do: max(deadline, now() + ms)
end
