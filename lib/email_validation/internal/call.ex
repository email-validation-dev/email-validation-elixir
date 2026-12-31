defmodule EmailValidation.Internal.Call do
  @moduledoc false
  # One API call with the retry policy:
  #
  #   - our 429 and 503 answers are never charged: retried for every method (not `key_daily_cap`), waiting
  #     `Retry-After` or the backoff, while the wait is at most `max_retry_wait`;
  #   - no answer (network failure or timeout): retried only for GET and for a request with an Idempotency-Key
  #     (`Bulk.create/2`), which the API applies once;
  #   - 409 with `Retry-After` to a request with that key (the first upload is still being stored): retried like 429;
  #   - nothing else is retried.

  alias EmailValidation.{Client, Error, Vocabulary}
  alias EmailValidation.Internal.{Attempt, Json, RetryAfter}
  alias EmailValidation.Transport
  alias EmailValidation.Transport.{Request, Response}

  @json "application/json"
  @not_json "The API answered with something other than JSON."

  @doc "Sends a JSON call and decodes the answer with `decoder`."
  def json(client, method, path, opts, decoder) do
    with {:ok, response} <- request(client, method, path, opts),
         {:ok, map} <- decode_json(response) do
      {:ok, decoder.(map)}
    end
  end

  @doc "Sends a buffered call (JSON, or a file upload with `transfer: true`) and returns the 2xx response."
  def request(client, method, path, opts) do
    request = build(client, method, path, opts)
    retry(client, request, fn -> Attempt.run_buffered(client.transport, request) end, 0)
  end

  @doc """
  Opens a results download as a stream. Returns `{:ok, {:stream, attempt, status, headers}}` (a 2xx head, body still
  to read), `{:ok, {:whole, response}}` (a transport that buffered the 2xx body), `{:ok, {:refused, status, headers}}`
  (a whole file answered to a range, or an answer that is not CSV: dropped unread) or `{:error, error}`. With `whole_ok: true` a whole file
  answered to a range is streamed like any 2xx (`Bulk.download/4` writes it from byte 0).
  """
  def open_stream(client, path, opts) do
    {whole_ok, opts} = Keyword.pop(opts, :whole_ok, false)
    request = build(client, "GET", path, Keyword.merge(opts, accept: "text/csv", transfer: true))
    range? = not whole_ok and Keyword.has_key?(opts, :headers) and List.keymember?(opts[:headers], "range", 0)

    decide = fn
      status, headers when status in 200..299 -> if refused?(status, headers, range?), do: :discard, else: :stream
      _status, _headers -> :buffer
    end

    retry(client, request, fn -> open_attempt(client, request, decide, range?) end, 0)
  end

  defp open_attempt(client, request, decide, range?) do
    attempt = Attempt.start_stream(client.transport, request, decide)

    case Attempt.await_head(attempt) do
      {:head, status, headers, :stream} ->
        {:ok, {:stream, attempt, status, headers}}

      {:head, status, headers, :discard} ->
        # the refused answer can be the whole 100 MB file: stop the attempt (its socket closes) without reading it
        Attempt.abort(attempt)
        {:ok, {:refused, status, headers}}

      {:head, _status, _headers, :buffer} ->
        Attempt.await_rest(attempt)

      {:result, {:ok, %Response{status: status} = response}} when status in 200..299 ->
        if refused?(status, response.headers, range?),
          do: {:ok, {:refused, status, response.headers}},
          else: {:ok, {:whole, response}}

      {:result, result} ->
        result
    end
  end

  defp refused?(status, headers, range?), do: (range? and status != 206) or not_csv(status, headers) != nil

  @doc "The error for a 2xx that is not CSV (a proxy's web page must never become the results file), else nil."
  def not_csv(status, headers) do
    headers = header_map(headers)
    type = (headers["content-type"] || "") |> String.split(";") |> hd() |> String.trim() |> String.downcase()

    if type != "text/csv" do
      said =
        cond do
          type in ["text/html", "text/plain", "application/json"] -> type
          type == "" -> "no content type"
          # a stranger's text is not quoted
          true -> "another type"
        end

      %Error{
        kind: :email_validation,
        status: status,
        code: "unexpected_response",
        message: "The API answered with something other than CSV (HTTP #{status}, #{said}).",
        request_id: headers["x-request-id"],
        headers: headers
      }
    end
  end

  # --- retry loop -----------------------------------------------------------------------------------------------

  defp retry(client, request, attempt_fun, attempt) do
    case without_key(client, attempt_fun.()) do
      {:ok, %Response{status: status}} = ok when status in 200..299 ->
        ok

      {:ok, %Response{} = response} ->
        error = error_from(client, response)

        case retry_wait(client, error, attempt, request) do
          nil ->
            {:error, error}

          wait ->
            client.sleep.(wait)
            retry(client, request, attempt_fun, attempt + 1)
        end

      {:ok, _streaming} = ok ->
        ok

      {:error, %Transport.Error{} = transport_error} ->
        if (request.method == "GET" or keyed?(request)) and attempt < client.max_retries do
          client.sleep.(backoff(attempt))
          retry(client, request, attempt_fun, attempt + 1)
        else
          {:error, connection_error(client, transport_error)}
        end
    end
  end

  # The answer without the headers that quote the key or an address: they go into errors.
  defp without_key(client, {:ok, %Response{} = response}),
    do: {:ok, %{response | headers: kept(client, response.headers)}}

  defp without_key(client, {:ok, {:whole, response}}),
    do: {:ok, {:whole, %{response | headers: kept(client, response.headers)}}}

  defp without_key(client, {:ok, {:stream, attempt, status, headers}}),
    do: {:ok, {:stream, attempt, status, kept(client, headers)}}

  defp without_key(client, {:ok, {:refused, status, headers}}), do: {:ok, {:refused, status, kept(client, headers)}}
  defp without_key(_client, other), do: other

  defp kept(client, headers),
    do:
      Enum.reject(headers, fn {name, value} -> quotes_request?(client, to_string(name) <> "\n" <> to_string(value)) end)

  # Whether a text holds 12 characters of the key in a row, a shorter key as a whole, or an address (an @, or the %40 a
  # URL has for it): a proxy in front of the API can repeat the request, and an error's text ends in logs.
  defp quotes_request?(client, text) do
    "Bearer " <> key = client.authorization.()
    run = min(12, byte_size(key))

    :binary.match(text, ["@", "%40"]) != :nomatch or
      Enum.any?(0..(byte_size(key) - run), &(:binary.match(text, binary_part(key, &1, run)) != :nomatch))
  end

  defp keyed?(request), do: List.keymember?(request.headers, "idempotency-key", 0)

  defp retry_wait(client, %Error{status: status, code: code, retry_after: retry_after} = error, attempt, request) do
    keyed = keyed?(request)
    # a 429 or 503 of a proxy or gateway does not say whether the API got the request: like no answer
    ours = code != "unexpected_response" and String.starts_with?(error.request_id || "", "req_")
    busy = status in [429, 503] and code != "key_daily_cap" and (ours or request.method == "GET" or keyed)
    arriving = keyed and status == 409 and is_integer(retry_after)

    if (busy or arriving) and attempt < client.max_retries do
      wait = if is_integer(retry_after), do: retry_after * 1000, else: backoff(attempt)
      if wait <= client.max_retry_wait, do: wait
    end
  end

  @doc "Exponential backoff with jitter, in milliseconds: 250-500, 500-1000, 1000-2000, ... capped at 4000-8000."
  def backoff(attempt) do
    base = min(8000, 500 * Integer.pow(2, min(attempt, 10)))
    round(base / 2 + :rand.uniform() * base / 2)
  end

  # --- errors ---------------------------------------------------------------------------------------------------

  @doc "The error for a transport failure (no HTTP answer), without a cause that quotes the key or an address."
  def connection_error(client, %Transport.Error{reason: reason} = cause) do
    # a transport of the caller's own may put its request there
    text = inspect(cause, structs: false, limit: :infinity, printable_limit: :infinity)

    cond do
      not quotes_request?(client, text) -> connection_error(cause)
      reason == :timeout -> connection_error(Transport.Error.timeout())
      true -> connection_error(Transport.Error.connection(nil))
    end
  end

  defp connection_error(%Transport.Error{reason: :timeout} = cause) do
    %Error{kind: :connection, status: 0, code: "timeout", message: "The request timed out.", cause: cause}
  end

  defp connection_error(%Transport.Error{} = cause) do
    %Error{
      kind: :connection,
      status: 0,
      code: "connection_error",
      message: "The API could not be reached.",
      cause: cause
    }
  end

  @doc "The error for a non-2xx answer. A message or request id that quotes the key or an address is left out."
  def error_from(client, %Response{status: status} = response) do
    headers = header_map(response.headers)
    retry_after = RetryAfter.parse(headers["retry-after"], client.clock.())

    {code, message, request_id} =
      case Json.decode(response.body) do
        {:ok, %{"error" => %{"code" => code} = envelope}} when is_binary(code) ->
          if code in Vocabulary.error_codes() do
            message = own(client, envelope["message"]) || code
            id = own(client, envelope["request_id"]) || headers["x-request-id"]
            {code, message, id}
          else
            unexpected(status, headers)
          end

        _ ->
          unexpected(status, headers)
      end

    %Error{
      kind: Error.kind_for_status(status),
      status: status,
      code: code,
      message: message,
      request_id: request_id,
      retry_after: retry_after,
      headers: headers
    }
  end

  defp own(client, text), do: if(is_binary(text) and not quotes_request?(client, text), do: text)

  defp unexpected(status, headers),
    do: {"unexpected_response", "Unexpected HTTP #{status} from the API.", headers["x-request-id"]}

  @doc "Decodes a 2xx JSON answer; anything but a JSON object is `unexpected_response`."
  def decode_json(%Response{} = response) do
    case Json.decode(response.body) do
      {:ok, map} when is_map(map) ->
        {:ok, map}

      _ ->
        # never the parser's error: it can quote the body (a checked address, result rows)
        headers = header_map(response.headers)

        {:error,
         %Error{
           kind: :email_validation,
           status: response.status,
           code: "unexpected_response",
           message: @not_json,
           request_id: headers["x-request-id"],
           headers: headers
         }}
    end
  end

  @doc "Response headers as a map of lower-case names (several values joined with \", \")."
  def header_map(headers) do
    Enum.reduce(headers, %{}, fn {name, value}, acc ->
      name = name |> to_string() |> String.downcase()
      value = to_string(value)
      Map.update(acc, name, value, &(&1 <> ", " <> value))
    end)
  end

  # --- requests -------------------------------------------------------------------------------------------------

  @doc "Checks a per-call `:request_timeout` (before any request) and returns the attempt timeout in milliseconds."
  def attempt_timeout(client, opts) do
    case Keyword.get(opts, :request_timeout) do
      nil -> client.timeout
      value -> Client.timeout!(value, "request_timeout")
    end
  end

  defp build(%Client{} = client, method, path, opts) do
    timeout = attempt_timeout(client, opts)
    query = encode_query(Keyword.get(opts, :query, []))
    url = if query == "", do: client.base_url <> path, else: client.base_url <> path <> "?" <> query

    headers = [
      {"authorization", client.authorization.()},
      {"accept", Keyword.get(opts, :accept, @json)},
      {"user-agent", client.user_agent}
    ]

    {body, headers} =
      cond do
        Keyword.has_key?(opts, :json) ->
          {JSON.encode!(opts[:json]), headers ++ [{"content-type", @json}]}

        is_binary(opts[:body]) ->
          {opts[:body], headers ++ [{"content-type", Keyword.fetch!(opts, :content_type)}]}

        true ->
          {nil, headers}
      end

    %Request{
      method: method,
      url: url,
      headers: headers ++ Keyword.get(opts, :headers, []),
      body: body,
      timeout: timeout,
      transfer: Keyword.get(opts, :transfer, false)
    }
  end

  defp encode_query(pairs) do
    pairs
    |> Enum.reject(fn {_name, value} -> is_nil(value) end)
    |> Enum.map(fn {name, value} -> {to_string(name), query_value(name, value)} end)
    |> URI.encode_query(:rfc3986)
  end

  defp query_value(_name, true), do: "true"
  defp query_value(_name, false), do: "false"
  defp query_value(_name, value) when is_integer(value), do: Integer.to_string(value)
  defp query_value(_name, value) when is_binary(value), do: value
  defp query_value(_name, %Date{} = value), do: Date.to_iso8601(value)
  defp query_value(_name, value) when is_atom(value), do: Atom.to_string(value)

  defp query_value(name, _value),
    do: raise(ArgumentError, "#{name} must be a string, an integer, a boolean or a Date")
end
