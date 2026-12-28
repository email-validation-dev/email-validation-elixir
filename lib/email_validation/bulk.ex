defmodule EmailValidation.Bulk do
  @moduledoc """
  Bulk jobs (a key with the `bulk` scope): validate lists of up to 100,000 addresses (sent as JSON) or files up to
  100 MB.

      {:ok, job} = EmailValidation.Bulk.create(client, emails: ["accepted@sandbox.email-validation.org"])
      {:ok, job} = EmailValidation.Bulk.wait(client, job.id)
      {:ok, csv} = EmailValidation.Bulk.results(client, job.id)

  Every function takes the client first and `:request_timeout` among its options (milliseconds per attempt for that
  one call, instead of the client's `timeout`). A job id is checked locally before any request (`job_` followed by 22
  letters and digits); a malformed one gives an `:invalid_request` error with status `0`.
  """

  alias EmailValidation.{BulkJob, Client, Error, Vocabulary}
  alias EmailValidation.Internal.{Attempt, Call, PartFile}

  @job_id ~r/\Ajob_[0-9A-Za-z]{22}\z/
  @content_types ["text/csv", "text/plain"]
  @bad_job_id "Not a bulk job id (expected job_ followed by 22 letters and digits)."
  @not_rangeable "This download cannot be fetched in parts: use filter \"all\" (or valid, invalid or unknown " <>
                   "alone with escape_formulas: false) and columns \"original\" with a range."
  # The single statuses the API serves in parts: catch_all and disposable share one stored file, so either alone is
  # answered with the whole file, built on the fly.
  @ranged_statuses ["valid", "invalid", "unknown"]
  @mismatch "The partial download does not match the result file."

  @typedoc "`\"all\"`, one status, or a non-empty list of statuses (strings or atoms)."
  @type filter :: String.t() | atom() | [String.t() | atom()]

  @type result(value) :: {:ok, value} | {:error, Error.t()}

  @doc """
  Creates a job (HTTP 202) and returns its `EmailValidation.BulkJob`. Pass exactly one of:

    * `:emails`: a list of addresses, sent as JSON (up to 100,000 addresses / 4 MB);
    * `:file`: the CSV or plain-text file (up to 100 MB) as a binary (the content, never a path), iodata,
      `{:path, path}` (read once), or any enumerable of binaries such as `File.stream!/2` (read to the end once),
      with `:content_type` `"text/csv"` (default) or `"text/plain"`.

  Options: `:column` (1-512 or a header name), `:has_header`, `:start` (server default `true`; with `false` the job
  waits in `"ready"` until `start/3`), `:webhook_endpoint_id`, `:idempotency_key`, `:request_timeout`.

  Sent with an `Idempotency-Key`, the same on every attempt of this call, so a retry after a lost answer makes no
  second job. `:idempotency_key` sets your own (1 to 255 visible ASCII characters, no personal data), the same each
  time you send the same list, such as the SHA-256 of the file: within 24 hours the API answers with the first job and
  charges nothing again. Without it every call sends a new random key, which protects only that call's own retries.

  The file is held in memory once and sent with its length (never chunked), so a retry resends the same bytes. A
  file upload is a transfer: the timeout is an idle timeout, so a slow but progressing upload is never cut. An upload
  that still ends in a `:connection` error (or a cancelled call) may have created the job: see the README.
  """
  @spec create(Client.t(), keyword()) :: result(BulkJob.t())
  def create(%Client{} = client, opts) when is_list(opts) do
    emails = Keyword.get(opts, :emails)
    file = Keyword.get(opts, :file)
    content_type = Keyword.get(opts, :content_type, "text/csv")

    if is_nil(emails) == is_nil(file), do: raise(ArgumentError, "pass exactly one of :emails or :file")

    unless content_type in @content_types do
      raise ArgumentError, ~s(content_type must be "text/csv" or "text/plain")
    end

    query = [
      column: Keyword.get(opts, :column),
      has_header: Keyword.get(opts, :has_header),
      start: Keyword.get(opts, :start),
      webhook_endpoint_id: Keyword.get(opts, :webhook_endpoint_id)
    ]

    headers = [{"idempotency-key", list_key!(Keyword.get(opts, :idempotency_key))}]
    call = [query: query, headers: headers, request_timeout: Keyword.get(opts, :request_timeout)]

    if is_nil(file) do
      Call.json(client, "POST", "/v1/bulk", [json: %{"emails" => emails!(emails)}] ++ call, &BulkJob.from_map/1)
    else
      upload = [body: file!(file), content_type: content_type, transfer: true] ++ call
      Call.json(client, "POST", "/v1/bulk", upload, &BulkJob.from_map/1)
    end
  end

  @doc "Like `create/2`, but returns the job and raises `EmailValidation.Error` on failure."
  @spec create!(Client.t(), keyword()) :: BulkJob.t()
  def create!(client, opts), do: unwrap!(create(client, opts))

  @doc "The job's current state (`GET /v1/bulk/{id}`)."
  @spec get(Client.t(), String.t(), keyword()) :: result(BulkJob.t())
  def get(%Client{} = client, job_id, opts \\ []) do
    with {:ok, path} <- job_path(job_id) do
      Call.json(client, "GET", path, call_opts(opts), &BulkJob.from_map/1)
    end
  end

  @doc "Like `get/3`, but raises on failure."
  @spec get!(Client.t(), String.t(), keyword()) :: BulkJob.t()
  def get!(client, job_id, opts \\ []), do: unwrap!(get(client, job_id, opts))

  @doc "Starts a job waiting in `\"ready\"` (`POST /v1/bulk/{id}/start`); credits are held now."
  @spec start(Client.t(), String.t(), keyword()) :: result(BulkJob.t())
  def start(%Client{} = client, job_id, opts \\ []) do
    with {:ok, path} <- job_path(job_id, "/start") do
      Call.json(client, "POST", path, call_opts(opts), &BulkJob.from_map/1)
    end
  end

  @doc "Like `start/3`, but raises on failure."
  @spec start!(Client.t(), String.t(), keyword()) :: BulkJob.t()
  def start!(client, job_id, opts \\ []), do: unwrap!(start(client, job_id, opts))

  @doc "Cancels a job (`DELETE /v1/bulk/{id}`); unused credits are returned."
  @spec cancel(Client.t(), String.t(), keyword()) :: result(BulkJob.t())
  def cancel(%Client{} = client, job_id, opts \\ []) do
    with {:ok, path} <- job_path(job_id) do
      Call.json(client, "DELETE", path, call_opts(opts), &BulkJob.from_map/1)
    end
  end

  @doc "Like `cancel/3`, but raises on failure."
  @spec cancel!(Client.t(), String.t(), keyword()) :: BulkJob.t()
  def cancel!(client, job_id, opts \\ []), do: unwrap!(cancel(client, job_id, opts))

  @doc """
  Downloads the result CSV and returns it whole (UTF-8, unchanged; never parsed).

  Options:

    * `:filter`: `"all"`, one status, or a non-empty list of statuses (`["valid", "catch_all"]`).
    * `:columns`: `"original"` (default) or `"email_only"`.
    * `:escape_formulas`: server default `true`.
    * `:range`: e.g. `"bytes=0-1048575"`, to fetch one part of the file. Only `filter: "all"` (or `valid`, `invalid`
      or `unknown` alone with `escape_formulas: false`) and `columns: "original"` can be served in parts; any other shape gives an
      `:invalid_request` error (status = the answer's) instead of the whole file, and that body is dropped unread.
    * `:request_timeout`.

  A download is a transfer: the timeout is an idle timeout. It is retried after a network failure only before the
  answer's head arrived. For a large file, use `results_stream/3` or `download/4`.
  """
  @spec results(Client.t(), String.t(), keyword()) :: result(binary())
  def results(%Client{} = client, job_id, opts \\ []) do
    case fold_results(client, job_id, opts, [], fn chunk, acc -> [acc | chunk] end) do
      {:ok, chunks} -> {:ok, IO.iodata_to_binary(chunks)}
      {:error, error, _chunks} -> {:error, error}
    end
  end

  @doc "Like `results/3`, but returns the CSV and raises on failure."
  @spec results!(Client.t(), String.t(), keyword()) :: binary()
  def results!(client, job_id, opts \\ []), do: unwrap!(results(client, job_id, opts))

  @doc """
  The result CSV as a lazy stream of binary chunks, so a large file never sits in memory:

      client
      |> EmailValidation.Bulk.results_stream(job_id, filter: "valid")
      |> Stream.into(File.stream!("status-valid.csv"))
      |> Stream.run()

  Takes the options of `results/3`. The request starts when the stream is enumerated; a failure raises
  `EmailValidation.Error` (also while reading: a read that waits more than the timeout for data raises a
  `:connection` error with code `timeout`). The timer runs only while the stream waits for data, never while your
  code handles a chunk. Halting the stream early closes the connection.
  """
  @spec results_stream(Client.t(), String.t(), keyword()) :: Enumerable.t()
  def results_stream(%Client{} = client, job_id, opts \\ []) do
    Stream.resource(
      fn -> open!(client, job_id, opts) end,
      &next_chunk/1,
      &close/1
    )
  end

  @doc """
  Streams the result CSV into the file at `path` and returns `{:ok, bytes_in_the_file}`; the body never sits in
  memory.

  The download goes into a partial file beside `path`, named `<path>.<job id>.<filter>-<columns>-<escaping>.part`
  (e.g. `results.csv.job_7Hq2LmX9cV4bN8tR1zK6wD.all-original-escaped.part`), and is moved onto `path` once it is
  complete. A file already at `path` is replaced only then; a failed or cancelled call leaves it as it was. The file
  at `path` is never read or resumed, so the same path can be reused for several jobs; a second call after a
  success downloads the file again. Run one download per destination at a time.

  With `resume: true` (default), a partial file of this job and shape left by a failed call is continued: only the
  missing end is fetched (`Range: bytes=<size>-`) and appended. Only the shapes the API serves in parts can resume
  (`filter: "all"`, or `valid`, `invalid` or `unknown` alone with `escape_formulas: false`, and
  `columns: "original"`); any other shape always downloads from the start, and its partial file is deleted when the call fails. `resume: false` starts the partial
  file again from byte 0. An answer that does not continue the partial file gives an `:email_validation` error
  (status 206, code `unexpected_response`).

  A symbolic link at `path` is followed (its target is replaced) and the file keeps its permissions. A link that does
  not resolve, or a directory or other non-file at `path`, is a file error (`:invalid_request`, status 0) before any
  request.

  Nothing is written through a link at the partial file's name: a symbolic link or other non-file at its name is a file error
  (cause `:not_a_regular_file`) before any request, and one with a second name (a hard link) or of another user is
  replaced, never continued. A new partial file is readable only by its owner (`0600`), and so is a new file at
  `path`; a partial file replaced during the download is a file error (cause `:replaced_during_download`). On Windows
  the owner check and the permission bits do not apply.

  Options: `:resume`, `:filter`, `:columns`, `:escape_formulas`, `:request_timeout`.
  """
  @spec download(Client.t(), String.t(), Path.t(), keyword()) :: result(non_neg_integer())
  def download(%Client{} = client, job_id, path, opts \\ []) do
    with {:ok, _path} <- job_path(job_id) do
      {resume, opts} = Keyword.pop(opts, :resume, true)
      opts = Keyword.take(opts, [:filter, :columns, :escape_formulas, :request_timeout])
      _ = results_filter(Keyword.get(opts, :filter))

      case destination(IO.chardata_to_string(path), 0) do
        {:ok, path} -> download_to(client, job_id, path, resume, opts)
        {:error, reason} -> {:error, file_error(reason)}
      end
    end
  end

  defp download_to(client, job_id, path, resume, opts) do
    part = part_path(path, job_id, opts)
    resumable = resumable?(opts)

    # before any request: a link or other non-file at the partial file's name is refused (and left there)
    case PartFile.find(part) do
      {:error, reason} ->
        {:error, file_error(reason)}

      {:ok, found} ->
        found = if resume and resumable and continue?(found), do: found

        result =
          try do
            with {:complete, file} <- fetch_part(client, job_id, part, found, opts) do
              PartFile.finish!(file, path, PartFile.size!(file))
              {:ok, file_size(path)}
            end
          catch
            {__MODULE__, :file_error, reason} -> {:error, file_error(reason)}
          end

        # a partial file of a shape that cannot be resumed is of no use: deleted (best effort)
        if match?({:error, _}, result) and not resumable, do: File.rm(part)
        result
    end
  end

  defp continue?(nil), do: false
  defp continue?(found), do: found.size > 0 and PartFile.continuable?(found)

  @doc "Like `download/4`, but returns the byte count and raises on failure."
  @spec download!(Client.t(), String.t(), Path.t(), keyword()) :: non_neg_integer()
  def download!(client, job_id, path, opts \\ []), do: unwrap!(download(client, job_id, path, opts))

  @doc """
  Polls a job until it is completed, failed, cancelled or expired, or until it is `"ready"` with an `error_code`
  (its start was refused, e.g. `insufficient_credits`: buy credits, then call `start/3`). Returns the last
  `EmailValidation.BulkJob`; check its `status` before downloading results.

  Options:

    * `:interval`: time between polls, default 5 seconds (also for `nil`), at least 1 second. Milliseconds, or a
      `Duration` / `to_timeout/1` keyword list.
    * `:timeout`: give up with a `:connection` error (code `timeout`) when it would pass before the next poll;
      default none.
    * `:on_progress`: a function called with every polled job.
    * `:request_timeout`: per attempt of each poll.

  A job created with `start: false` waits in `"ready"` until you call `start/3`, so call `start/3` before `wait/3`.
  """
  @spec wait(Client.t(), String.t(), keyword()) :: result(BulkJob.t())
  def wait(%Client{} = client, job_id, opts \\ []) do
    with {:ok, _path} <- job_path(job_id) do
      _ = Call.attempt_timeout(client, opts)
      interval = max(millis!(Keyword.get(opts, :interval) || 5000, "interval"), 1000)
      timeout = Keyword.get(opts, :timeout)
      deadline = if timeout, do: monotonic() + millis!(timeout, "timeout")
      progress = Keyword.get(opts, :on_progress)
      if progress && not is_function(progress, 1), do: raise(ArgumentError, "on_progress must be a function of arity 1")
      poll(client, job_id, interval, deadline, progress, Keyword.take(opts, [:request_timeout]))
    end
  end

  @doc "Like `wait/3`, but returns the job and raises on failure."
  @spec wait!(Client.t(), String.t(), keyword()) :: BulkJob.t()
  def wait!(client, job_id, opts \\ []), do: unwrap!(wait(client, job_id, opts))

  # --- wait -----------------------------------------------------------------------------------------------------

  defp poll(client, job_id, interval, deadline, progress, opts) do
    with {:ok, job} <- get(client, job_id, opts) do
      if progress, do: progress.(job)

      cond do
        BulkJob.terminal?(job) or BulkJob.stuck?(job) ->
          {:ok, job}

        deadline && monotonic() + interval > deadline ->
          # the id asked for, and the status only when it is one of ours: the answer could quote the key
          state =
            if job.status in EmailValidation.Vocabulary.bulk_job_statuses(), do: job.status, else: "in an unknown state"

          {:error,
           %Error{kind: :connection, status: 0, code: "timeout", message: "Bulk job #{job_id} is still #{state}."}}

        true ->
          client.sleep.(interval)
          poll(client, job_id, interval, deadline, progress, opts)
      end
    end
  end

  defp millis!(value, name) do
    case Client.to_millis(value) do
      ms when is_integer(ms) and ms >= 0 -> ms
      _ -> raise ArgumentError, "#{name} must be a number of milliseconds (or a Duration)"
    end
  end

  defp monotonic, do: System.monotonic_time(:millisecond)

  # --- results --------------------------------------------------------------------------------------------------

  # Reduces the body's chunks with `fun`: {:ok, acc}, or {:error, %Error{}, acc} with what was reduced so far.
  defp fold_results(client, job_id, opts, acc, fun) do
    case open(client, job_id, opts) do
      {:ok, state} ->
        try do
          drain(state, acc, fun)
        after
          close(state)
        end

      {:error, error} ->
        {:error, error, acc}
    end
  end

  defp drain(state, acc, fun) do
    case next(state) do
      {:chunk, chunk, state} -> drain(state, fun.(chunk, acc), fun)
      {:done, _state} -> {:ok, acc}
      {:error, error, _state} -> {:error, error, acc}
    end
  end

  defp open!(client, job_id, opts) do
    case open(client, job_id, opts) do
      {:ok, state} -> state
      {:error, error} -> raise error
    end
  end

  defp next_chunk(state) do
    case next(state) do
      {:chunk, chunk, state} -> {[chunk], state}
      {:done, state} -> {:halt, state}
      {:error, error, _state} -> raise error
    end
  end

  defp open(client, job_id, opts) do
    with {:ok, state, _status, _headers} <- open_head(client, job_id, Keyword.delete(opts, :whole_ok)),
         do: {:ok, state}
  end

  # {:ok, state, status, headers (a map)} | {:error, error}. State: {:stream, attempt, client} | {:whole, body} | :done.
  # Internal option `:whole_ok` (download): a whole file answered to the range is the body, not a refusal.
  defp open_head(client, job_id, opts) do
    with {:ok, path} <- job_path(job_id, "/results") do
      range = Keyword.get(opts, :range)

      query = [
        filter: results_filter(Keyword.get(opts, :filter)),
        columns: Keyword.get(opts, :columns),
        escape_formulas: Keyword.get(opts, :escape_formulas)
      ]

      headers = if range, do: [{"range", range!(range)}], else: []

      call = [
        query: query,
        headers: headers,
        request_timeout: Keyword.get(opts, :request_timeout),
        whole_ok: Keyword.get(opts, :whole_ok, false)
      ]

      case Call.open_stream(client, path, call) do
        {:ok, {:stream, attempt, status, headers}} ->
          {:ok, {:stream, attempt, client}, status, Call.header_map(headers)}

        {:ok, {:whole, response}} ->
          {:ok, {:whole, response.body}, response.status, Call.header_map(response.headers)}

        {:ok, {:refused, status, headers}} ->
          {:error, Call.not_csv(status, headers) || refused(status, headers)}

        {:error, _} = error ->
          error
      end
    end
  end

  defp next({:stream, attempt, client} = state) do
    case Attempt.next_chunk(attempt) do
      {:chunk, ""} -> next(state)
      {:chunk, chunk} -> {:chunk, chunk, state}
      # a transport that ignored the sink and buffered the body hands it over in one piece
      {:done, %{body: body}} when body != "" -> {:chunk, body, :done}
      {:done, _response} -> {:done, :done}
      {:error, transport_error} -> {:error, Call.connection_error(client, transport_error), :done}
    end
  end

  defp next({:whole, ""}), do: {:done, :done}
  defp next({:whole, body}), do: {:chunk, body, :done}
  defp next(:done), do: {:done, :done}

  defp close({:stream, attempt, _client}), do: Attempt.abort(attempt)
  defp close(_state), do: :ok

  defp range!(range) when is_binary(range) do
    if String.contains?(range, ["\r", "\n"]), do: raise(ArgumentError, "range must not contain a line break")
    range
  end

  defp range!(_range), do: raise(ArgumentError, ~s[range must be a string such as "bytes=0-1048575"])

  defp refused(status, headers) do
    %Error{
      kind: :invalid_request,
      status: status,
      code: "invalid_request",
      message: @not_rangeable,
      request_id: Call.header_map(headers)["x-request-id"],
      headers: Call.header_map(headers)
    }
  end

  # "all", one status, or a non-empty list of statuses (no "all" in it). Retired names and "risky" are refused like
  # any other unknown value.
  defp results_filter(nil), do: nil

  defp results_filter([]), do: raise(ArgumentError, ~s[filter must not be an empty list (omit it, or use "all")])

  defp results_filter(list) when is_list(list) do
    parts = Enum.map(list, &filter_part/1)
    if "all" in parts, do: raise(ArgumentError, ~s(filter "all" cannot be combined with statuses))
    Enum.each(parts, &check_filter/1)
    Enum.join(parts, ",")
  end

  defp results_filter(value) do
    part = filter_part(value)
    check_filter(part)
    part
  end

  defp filter_part(value) when is_binary(value), do: value
  defp filter_part(value) when is_atom(value) and not is_nil(value) and not is_boolean(value), do: Atom.to_string(value)
  defp filter_part(_value), do: raise(ArgumentError, ~s(filter must be "all", a status or a list of statuses))

  defp check_filter(part) do
    unless part == "all" or part in Vocabulary.statuses() do
      raise ArgumentError, ~s[unknown filter: #{inspect(part)} (use "all" or a status)]
    end
  end

  # --- download -------------------------------------------------------------------------------------------------

  # Downloads into `part` and returns {:complete, open partial file} or {:error, error}; a file error is thrown. A
  # partial file `found` before the request (nil: none to continue) is resumed.
  defp fetch_part(client, job_id, part, found, opts) do
    size = if found, do: found.size, else: 0
    opts = if size > 0, do: Keyword.merge(opts, range: "bytes=#{size}-", whole_ok: true), else: opts

    case open_head(client, job_id, opts) do
      {:ok, state, 206, headers} when size > 0 ->
        case content_range(headers["content-range"]) do
          {^size, last, total} when last >= size and total > last ->
            append_checked(state, part, found, total, headers)

          _ ->
            close_with(state, {:error, mismatch(headers)})
        end

      # a fresh download, or the whole file answered to the range: written into a new partial file
      {:ok, state, _status, _headers} ->
        write_body(state, fn -> PartFile.create!(part) end)

      {:error, %Error{status: 416, headers: headers} = error} when size > 0 ->
        if headers["content-range"] == "bytes */#{size}" do
          # already complete: still the very file checked
          {:complete, PartFile.continue!(part, found)}
        else
          # longer than the result file, so not a prefix of it
          _ = File.rm(part)
          {:error, error}
        end

      {:error, _error} = error ->
        error
    end
  end

  # the very file checked before the request (never a link put there meanwhile)
  defp append_checked(state, part, found, total, headers) do
    with {:complete, file} <- write_body(state, fn -> PartFile.continue!(part, found) end) do
      if PartFile.size!(file) == total do
        {:complete, file}
      else
        PartFile.close(file)
        {:error, mismatch(headers)}
      end
    end
  end

  defp content_range(value) when is_binary(value) do
    case Regex.run(~r{\Abytes (\d+)-(\d+)/(\d+)\z}, value, capture: :all_but_first) do
      [first, last, total] -> {String.to_integer(first), String.to_integer(last), String.to_integer(total)}
      nil -> nil
    end
  end

  defp content_range(_value), do: nil

  defp mismatch(headers) do
    %Error{
      kind: :email_validation,
      status: 206,
      code: "unexpected_response",
      message: @mismatch,
      request_id: headers["x-request-id"],
      headers: headers
    }
  end

  defp close_with(state, result) do
    close(state)
    result
  end

  # Streams the body into the partial file `opening` returns (called only once the 2xx head is here, so a refused
  # call leaves it as it was): {:complete, file}, still open, or {:error, error} with the file closed.
  defp write_body(state, opening) do
    file = opening.()

    try do
      writing = fn chunk, acc ->
        PartFile.write!(file, chunk)
        acc
      end

      case drain(state, :ok, writing) do
        {:ok, :ok} ->
          {:complete, file}

        {:error, error, :ok} ->
          PartFile.close(file)
          {:error, error}
      end
    catch
      kind, reason ->
        PartFile.close(file)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  after
    close(state)
  end

  # The result's file name: `<path>.<job id>.<filter>-<columns>-<escaping>.part`, beside `path`.
  defp part_path(path, job_id, opts) do
    filter =
      case Keyword.get(opts, :filter) do
        nil -> "all"
        list when is_list(list) -> Enum.map_join(list, "+", &filter_part/1)
        value -> filter_part(value)
      end

    columns = if Keyword.get(opts, :columns) in [nil, "original", :original], do: "original", else: "email_only"
    escaping = if Keyword.get(opts, :escape_formulas) == false, do: "raw", else: "escaped"
    "#{path}.#{job_id}.#{filter}-#{columns}-#{escaping}.part"
  end

  # The shapes the API serves in parts: columns "original" and filter "all", or valid, invalid or unknown alone with
  # escape_formulas false.
  defp resumable?(opts) do
    columns = Keyword.get(opts, :columns)

    parts =
      case Keyword.get(opts, :filter) do
        nil -> []
        list when is_list(list) -> Enum.map(list, &filter_part/1)
        value -> [filter_part(value)]
      end

    columns in [nil, "original", :original] and
      (parts in [[], ["all"]] or
         (match?([_], parts) and hd(parts) in @ranged_statuses and Keyword.get(opts, :escape_formulas) == false))
  end

  defp file_size(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} -> size
      _ -> 0
    end
  end

  # The download's destination, settled before any request: `path`, or the file a symbolic link there resolves to
  # (every link, relative ones against the link's directory); a link that does not resolve (dangling, a loop) or a
  # destination that is not a regular file (a directory, a FIFO, a device) is {:error, reason}.
  defp destination(path, hops) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :symlink}} when hops >= 40 ->
        {:error, :eloop}

      {:ok, %File.Stat{type: :symlink}} ->
        with {:ok, target} <- File.read_link(path) do
          target = if Path.type(target) == :absolute, do: target, else: Path.join(Path.dirname(path), target)
          destination(target, hops + 1)
        end

      {:ok, %File.Stat{type: :regular}} ->
        {:ok, path}

      {:ok, %File.Stat{type: :directory}} ->
        {:error, :eisdir}

      {:ok, %File.Stat{}} ->
        {:error, :einval}

      # nothing there yet: created by the move (but a link must lead to a file)
      {:error, :enoent} when hops == 0 ->
        {:ok, path}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp file_error(reason) do
    message =
      case reason do
        :not_a_regular_file -> "The partial download file is not a regular file: remove it."
        :replaced_during_download -> "The partial download file was replaced during the download."
        _ -> "The results file could not be opened or written."
      end

    %Error{kind: :invalid_request, status: 0, code: "invalid_request", message: message, cause: reason}
  end

  # --- shared ---------------------------------------------------------------------------------------------------

  defp job_path(job_id, suffix \\ "") do
    if is_binary(job_id) and Regex.match?(@job_id, job_id) do
      {:ok, "/v1/bulk/" <> job_id <> suffix}
    else
      {:error, %Error{kind: :invalid_request, status: 0, code: "invalid_request", message: @bad_job_id}}
    end
  end

  defp call_opts(opts), do: [request_timeout: Keyword.get(opts, :request_timeout)]

  defp emails!(emails) when is_binary(emails),
    do: raise(ArgumentError, "emails must be a list of addresses, not a string")

  defp emails!(emails) do
    list =
      try do
        Enum.to_list(emails)
      rescue
        Protocol.UndefinedError -> raise ArgumentError, "emails must be a list of addresses"
      end

    if Enum.all?(list, &is_binary/1), do: list, else: raise(ArgumentError, "emails must be a list of strings")
  end

  # The caller's Idempotency-Key, checked, or a new random one for this call.
  defp list_key!(nil), do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  defp list_key!(given) do
    if is_binary(given) and given =~ ~r/\A[\x21-\x7e]{1,255}\z/ do
      given
    else
      raise ArgumentError, "idempotency_key must be 1 to 255 visible ASCII characters without spaces"
    end
  end

  defp file!(content) when is_binary(content), do: content
  defp file!({:path, path}), do: File.read!(path)

  defp file!(other) when is_list(other) do
    IO.iodata_to_binary(other)
  rescue
    ArgumentError -> raise ArgumentError, "file must be a binary, iodata, {:path, path} or a stream of binaries"
  end

  defp file!(other) do
    if Enumerable.impl_for(other) do
      other
      |> Enum.map(fn
        chunk when is_binary(chunk) -> chunk
        _ -> raise ArgumentError, "a file stream must yield binaries"
      end)
      |> IO.iodata_to_binary()
    else
      raise ArgumentError, "file must be a binary, iodata, {:path, path} or a stream of binaries"
    end
  end

  defp unwrap!({:ok, value}), do: value
  defp unwrap!({:error, error}), do: raise(error)
end
