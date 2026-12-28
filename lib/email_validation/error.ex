defmodule EmailValidation.Error do
  @moduledoc """
  Every failure of an API call: one exception struct, returned as `{:error, %EmailValidation.Error{}}` (or raised by
  the `!` functions). Branch on `kind` or on `code`, never on `message` (it is for people and may change).

  Fields:

    * `kind`: the error kind (below).
    * `status`: the HTTP status, or `0` when no answer arrived (or the SDK refused the call before sending).
    * `code`: an API error code (`"insufficient_credits"`, `"rate_limited"`, ...) or a client code
      (`"connection_error"`, `"timeout"`, `"unexpected_response"`).
    * `message`: the API's message, or the SDK's own text.
    * `request_id`: our id for the request (quote it to support), when the API answered.
    * `retry_after`: whole seconds from the `Retry-After` header, or `nil`.
    * `headers`: the answer's response headers (a map of lower-case names), `%{}` when no answer arrived.
    * `cause`: for a `:connection` error, the `EmailValidation.Transport.Error` behind it (its `cause` holds the
      low-level reason, such as `:econnrefused` or a TLS alert); for a `Bulk.download/4` file failure, the file
      error's reason (`:enospc`, `:eacces`, ...); `nil` otherwise.

  Kinds:

  | `kind` | When |
  |---|---|
  | `:invalid_request` | 400, 411, 413, any other 4xx, the local job id check (status 0), a range answered without 206 |
  | `:authentication` | 401 |
  | `:insufficient_credits` | 402 (nothing charged) |
  | `:permission_denied` | 403 |
  | `:not_found` | 404 |
  | `:conflict` | 409 |
  | `:rate_limit` | 429 |
  | `:service_unavailable` | 503 |
  | `:server` | 500, any other status >= 500, and any other unexpected status (a 3xx redirect is never followed) |
  | `:connection` | no answer: network failure (`connection_error`), attempt timeout or `Bulk.wait/3` deadline (`timeout`) |
  | `:email_validation` | a 2xx answer whose body is not JSON, or a `Bulk.download/4` answer that does not continue its partial file (`unexpected_response`) |

  `Exception.message/1` (what an uncaught error prints) shows the kind, status, code and request id; it never holds
  the API key, the request body or the checked address.
  """

  @kinds [
    :email_validation,
    :invalid_request,
    :authentication,
    :insufficient_credits,
    :permission_denied,
    :not_found,
    :conflict,
    :rate_limit,
    :service_unavailable,
    :server,
    :connection
  ]

  @kind_names %{
    email_validation: "EmailValidationError",
    invalid_request: "InvalidRequestError",
    authentication: "AuthenticationError",
    insufficient_credits: "InsufficientCreditsError",
    permission_denied: "PermissionDeniedError",
    not_found: "NotFoundError",
    conflict: "ConflictError",
    rate_limit: "RateLimitError",
    service_unavailable: "ServiceUnavailableError",
    server: "ServerError",
    connection: "ConnectionError"
  }

  @by_status %{
    400 => :invalid_request,
    401 => :authentication,
    402 => :insufficient_credits,
    403 => :permission_denied,
    404 => :not_found,
    409 => :conflict,
    411 => :invalid_request,
    413 => :invalid_request,
    429 => :rate_limit,
    503 => :service_unavailable
  }

  @type kind ::
          :email_validation
          | :invalid_request
          | :authentication
          | :insufficient_credits
          | :permission_denied
          | :not_found
          | :conflict
          | :rate_limit
          | :service_unavailable
          | :server
          | :connection

  @type t :: %__MODULE__{
          kind: kind(),
          status: non_neg_integer(),
          code: String.t(),
          message: String.t(),
          request_id: String.t() | nil,
          retry_after: non_neg_integer() | nil,
          headers: %{optional(String.t()) => String.t()},
          cause: term()
        }

  defexception kind: :email_validation,
               status: 0,
               code: "unexpected_response",
               message: "unexpected_response",
               request_id: nil,
               retry_after: nil,
               headers: %{},
               cause: nil

  @doc "Every error kind."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc ~S'The canonical (cross-language) name of a kind: `kind_name(:rate_limit)` is `"RateLimitError"`.'
  @spec kind_name(kind() | t()) :: String.t()
  def kind_name(%__MODULE__{kind: kind}), do: kind_name(kind)
  def kind_name(kind) when is_map_key(@kind_names, kind), do: Map.fetch!(@kind_names, kind)

  @doc "The kind of an error answer with this HTTP status."
  @spec kind_for_status(integer()) :: kind()
  def kind_for_status(status) when is_map_key(@by_status, status), do: Map.fetch!(@by_status, status)
  def kind_for_status(status) when status >= 400 and status <= 499, do: :invalid_request
  def kind_for_status(_status), do: :server

  @impl true
  def message(%__MODULE__{} = error) do
    "#{error.message} (#{kind_name(error.kind)}: status=#{error.status} code=#{error.code} " <>
      "request_id=#{error.request_id || "-"})"
  end
end

defimpl String.Chars, for: EmailValidation.Error do
  def to_string(error), do: Exception.message(error)
end

defmodule EmailValidation.WebhookVerificationError do
  @moduledoc """
  A webhook delivery failed a header, timestamp, secret, signature or body check (`EmailValidation.Webhooks`). Not
  part of the `EmailValidation.Error` family: answer `400` to the delivery.

  `reason` is one of `:missing_headers`, `:invalid_timestamp`, `:timestamp_out_of_tolerance`, `:missing_secret`,
  `:invalid_secret`, `:no_matching_signature`, `:invalid_body`; `message` is the fixed text for it.
  """

  @type reason ::
          :missing_headers
          | :invalid_timestamp
          | :timestamp_out_of_tolerance
          | :missing_secret
          | :invalid_secret
          | :no_matching_signature
          | :invalid_body

  @type t :: %__MODULE__{reason: reason(), message: String.t()}

  defexception [:reason, :message]

  @messages %{
    missing_headers: "Missing webhook headers.",
    invalid_timestamp: "Invalid webhook timestamp.",
    timestamp_out_of_tolerance: "Webhook timestamp is outside the allowed tolerance.",
    missing_secret: "Missing webhook secret.",
    invalid_secret: "The webhook secret is not valid (expected whsec_ followed by base64).",
    no_matching_signature: "No webhook signature matched.",
    invalid_body: "The webhook body is not JSON."
  }

  @doc false
  @spec new(reason()) :: t()
  def new(reason), do: %__MODULE__{reason: reason, message: Map.fetch!(@messages, reason)}
end
