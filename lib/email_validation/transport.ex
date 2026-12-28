defmodule EmailValidation.Transport do
  @moduledoc """
  The seam between the client and the HTTP stack. The default is `EmailValidation.Transport.HTTP` (OTP's `:ssl` and
  `:gen_tcp`, keep-alive, redirects never followed); pass your own as `transport: MyTransport` or
  `transport: {MyTransport, opts}` to `EmailValidation.Client.new/1`.

  A transport is a module with `c:request/3`. It gets an `EmailValidation.Transport.Request` and returns
  `{:ok, %EmailValidation.Transport.Response{}}`, or `{:error, %EmailValidation.Transport.Error{}}` when no HTTP answer
  arrived (`reason: :timeout` for a timeout, `:connection` for anything else).

  Streaming is optional. When `on_head` is a function, call it once with `(status, headers)` as soon as the response
  head arrives and act on its answer:

    * `:buffer`: read the whole body into the response's `body`, as without `on_head`;
    * `{:stream, sink}`: call `sink.(chunk)` with each body chunk as it arrives (instead of buffering) and return a
      response with an empty body;
    * `:discard`: do not read the body; close the connection and return a response with an empty body.

  A transport that ignores `on_head` still works: the body is handed over in one piece.

  Each attempt runs in a short-lived process linked to the caller, so the SDK bounds it even when the transport
  ignores `request.timeout`: when the bound passes, that process is killed (its sockets close with it) and the call
  fails with a `:connection` error, code `timeout`. A transport may call `report_progress/0` after each write or read
  of a transfer, so the SDK knows a slow upload is still moving (the built-in transport does).

  Two rules keep a transport from returning wrong data or charging twice: never reuse a connection whose answer was
  not read to the end, and never retry a request yourself (turn off your HTTP library's retries): the client's retry
  rules decide what may be sent again.
  """

  alias EmailValidation.Transport.{Error, Request, Response}

  @typedoc "What `on_head` answers: buffer the body, stream it to a sink, or drop it unread."
  @type head_decision :: :buffer | {:stream, (binary() -> any())} | :discard

  @typedoc "Called once with the response head; `nil` when the client wants the body buffered."
  @type on_head :: nil | (non_neg_integer(), [{String.t(), String.t()}] -> head_decision())

  @doc "Sends one request and returns its answer, or an error when no HTTP answer arrived."
  @callback request(Request.t(), on_head(), opts :: term()) :: {:ok, Response.t()} | {:error, Error.t()}

  @progress_key {__MODULE__, :progress}

  @doc """
  Tells the client that the current transfer is moving (a chunk of the upload was handed to the socket, or a chunk of
  the answer arrived). Optional: without it, a caller transport's upload gets `timeout + size / 128 KiB/s` until the
  response head. Does nothing outside an SDK attempt.
  """
  @spec report_progress() :: :ok
  def report_progress do
    case Process.get(@progress_key) do
      {owner, ref} ->
        send(owner, {ref, :progress})
        :ok

      _ ->
        :ok
    end
  end

  @doc false
  def progress_key, do: @progress_key
end

defmodule EmailValidation.Transport.Request do
  @moduledoc """
  One HTTP request as the client hands it to a transport.

    * `method`: `"GET"`, `"POST"` or `"DELETE"`.
    * `url`: the full URL (never holds the key or an address).
    * `headers`: a list of `{name, value}` with lower-case names; `authorization` carries the key.
    * `body`: a binary, or `nil` for no body. Send it with a `content-length` (never chunked).
    * `timeout`: milliseconds per attempt. For a JSON call it bounds the whole attempt; for a transfer
      (`transfer: true`: a file upload or a results download) it is an idle timeout: the longest time without a byte
      sent or received.

  `inspect/1` hides the headers (they carry the API key) and the body (it carries the checked address).
  """

  @type t :: %__MODULE__{
          method: String.t(),
          url: String.t(),
          headers: [{String.t(), String.t()}],
          body: binary() | nil,
          timeout: pos_integer(),
          transfer: boolean()
        }

  @enforce_keys [:method, :url, :headers, :timeout]
  defstruct [:method, :url, :body, :timeout, headers: [], transfer: false]

  defimpl Inspect do
    def inspect(request, _opts) do
      "#EmailValidation.Transport.Request<#{request.method} #{request.url} headers=[hidden] body=[hidden]>"
    end
  end
end

defmodule EmailValidation.Transport.Response do
  @moduledoc """
  One HTTP answer as a transport hands it back: `status`, `headers` (a list of `{name, value}`, names in any case) and
  `body` (a binary; `""` when the body was streamed to a sink or discarded).
  """

  @type t :: %__MODULE__{status: non_neg_integer(), headers: [{String.t(), String.t()}], body: binary()}

  @enforce_keys [:status]
  defstruct [:status, headers: [], body: ""]

  defimpl Inspect do
    def inspect(response, _opts) do
      "#EmailValidation.Transport.Response<status=#{response.status} bytes=#{byte_size(response.body || "")}>"
    end
  end
end

defmodule EmailValidation.Transport.Error do
  @moduledoc """
  Returned by a transport when a request got no HTTP answer: `reason` is `:timeout` (the attempt timed out) or
  `:connection` (anything else: refused, reset, TLS failure, a body cut short). `cause` is the underlying term, for
  debugging; it never holds the request's headers or body.
  """

  @type t :: %__MODULE__{reason: :timeout | :connection, cause: term(), message: String.t()}

  defexception reason: :connection, cause: nil, message: "The API could not be reached."

  @doc false
  def timeout(cause \\ :timeout), do: %__MODULE__{reason: :timeout, cause: cause, message: "The request timed out."}

  @doc false
  def connection(cause), do: %__MODULE__{reason: :connection, cause: cause, message: "The API could not be reached."}
end
