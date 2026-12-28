defmodule EmailValidation.Webhooks do
  @moduledoc """
  Webhook signature verification (the Standard Webhooks scheme).

  The signed content is `<webhook-id>.<webhook-timestamp>.<raw body>`, HMAC-SHA256 with the endpoint secret (the part
  after `whsec_`, base64-decoded); the `webhook-signature` header holds `v1,<base64>` entries separated by spaces.

      {:ok, event} = EmailValidation.Webhooks.verify(raw_body, conn.req_headers, secret)

  Deduplicate on the `webhook-id` header (retries reuse it), answer `2xx` quickly and do slow work afterwards.
  `webhook.test` events come from "Send test" in the dashboard.
  """

  alias EmailValidation.Internal.Json
  alias EmailValidation.{WebhookEvent, WebhookVerificationError}

  @default_tolerance 300
  @timestamp ~r/\A[0-9]{1,12}\z/
  @base64 ~r"\A[A-Za-z0-9+/]*={0,2}\z"

  @typedoc """
  Request headers: a map of name to value (a string or a list of strings), a list of `{name, value}` pairs (Plug's
  `conn.req_headers`, repeated names allowed), or a map with a `:req_headers` list (a `Plug.Conn`). Names match in
  any case; several values of one name are joined with a space.
  """
  @type headers :: map() | [{String.t() | atom(), String.t() | [String.t()]}]

  @doc "The default tolerance between the delivery's timestamp and now, in seconds (300)."
  @spec default_tolerance() :: pos_integer()
  def default_tolerance, do: @default_tolerance

  @doc """
  Verifies a delivery and returns `{:ok, %EmailValidation.WebhookEvent{}}`, or
  `{:error, %EmailValidation.WebhookVerificationError{}}` (answer `400` then).

    * `payload`: the raw request body exactly as received, before any JSON parsing (a binary, or iodata).
    * `headers`: the request headers (see `t:headers/0`).
    * `secret`: the endpoint's signing secret (`whsec_...`).

  Options: `:tolerance` (seconds the timestamp may differ from now; default 300, `nil` means the default) and `:now`
  (the current time as Unix seconds or a `DateTime`, for tests).
  """
  @spec verify(iodata(), headers(), String.t(), keyword()) ::
          {:ok, WebhookEvent.t()} | {:error, WebhookVerificationError.t()}
  def verify(payload, headers, secret, opts \\ []) do
    {:ok, verify!(payload, headers, secret, opts)}
  rescue
    error in WebhookVerificationError -> {:error, error}
  end

  @doc "Like `verify/4`, but returns the event and raises `EmailValidation.WebhookVerificationError` on failure."
  @spec verify!(iodata(), headers(), String.t(), keyword()) :: WebhookEvent.t()
  def verify!(payload, headers, secret, opts \\ []) do
    body = bytes!(payload)
    msg_id = header(headers, "webhook-id")
    timestamp = header(headers, "webhook-timestamp")
    signatures = header(headers, "webhook-signature")

    if Enum.any?([msg_id, timestamp, signatures], &(&1 in [nil, ""])), do: fail!(:missing_headers)
    unless Regex.match?(@timestamp, timestamp), do: fail!(:invalid_timestamp)

    tolerance =
      case Keyword.get(opts, :tolerance) do
        nil -> @default_tolerance
        value when is_integer(value) and value >= 0 -> value
        _ -> raise ArgumentError, "tolerance must be a non-negative integer of seconds"
      end

    if abs(now(Keyword.get(opts, :now)) - String.to_integer(timestamp)) > tolerance do
      fail!(:timestamp_out_of_tolerance)
    end

    expected = :crypto.mac(:hmac, :sha256, secret_key!(secret), [msg_id, ".", timestamp, ".", body])

    if Enum.any?(String.split(signatures, ~r/ +/, trim: true), &matches?(&1, expected)) do
      parse_event!(body)
    else
      fail!(:no_matching_signature)
    end
  end

  @doc """
  The `webhook-signature` value (`"v1,<base64>"`) the service would send for this payload: useful to test your
  endpoint locally. `timestamp` is Unix seconds.
  """
  @spec sign(String.t(), integer() | String.t(), iodata(), String.t()) :: String.t()
  def sign(msg_id, timestamp, payload, secret) when is_binary(msg_id) do
    timestamp = if is_integer(timestamp), do: Integer.to_string(timestamp), else: timestamp
    digest = :crypto.mac(:hmac, :sha256, secret_key!(secret), [msg_id, ".", timestamp, ".", bytes!(payload)])
    "v1," <> Base.encode64(digest)
  end

  # One trailing "," is stripped, so values a stack joined with ", " still verify.
  defp matches?(entry, expected) do
    entry = String.replace_suffix(entry, ",", "")

    with [version, signature] <- String.split(entry, ",", parts: 2),
         "v1" <- version,
         {:ok, given} <- decode64(signature),
         true <- byte_size(given) == byte_size(expected) do
      :crypto.hash_equals(given, expected)
    else
      _ -> false
    end
  end

  defp secret_key!(secret) when is_binary(secret) and secret != "" do
    case secret |> String.replace_prefix("whsec_", "") |> decode64() do
      {:ok, key} when key != "" -> key
      _ -> fail!(:invalid_secret)
    end
  end

  defp secret_key!(_secret), do: fail!(:missing_secret)

  # Strict base64 (RFC 4648 §4): the alphabet, "=" padding to a multiple of 4, no whitespace.
  defp decode64(text) do
    if Regex.match?(@base64, text) and rem(byte_size(text), 4) == 0, do: Base.decode64(text), else: :error
  end

  defp parse_event!(body) do
    case Json.decode(body) do
      {:ok, map} when is_map(map) -> WebhookEvent.from_map(map)
      _ -> fail!(:invalid_body)
    end
  end

  defp header(%{req_headers: headers}, name) when is_list(headers), do: header(headers, name)
  defp header(headers, name) when is_map(headers), do: header(Map.to_list(headers), name)

  defp header(headers, name) when is_list(headers) do
    values =
      Enum.flat_map(headers, fn
        {key, value} when is_binary(key) or is_atom(key) ->
          if String.downcase(to_string(key)) == name, do: values!(value), else: []

        _other ->
          fail!(:missing_headers)
      end)

    if values == [], do: nil, else: Enum.join(values, " ")
  end

  defp header(_headers, _name), do: fail!(:missing_headers)

  defp values!(value) when is_binary(value), do: [value]

  defp values!(values) when is_list(values) do
    if Enum.all?(values, &is_binary/1), do: values, else: fail!(:missing_headers)
  end

  defp values!(_value), do: fail!(:missing_headers)

  defp bytes!(payload) when is_binary(payload), do: payload

  defp bytes!(payload) when is_list(payload) do
    IO.iodata_to_binary(payload)
  rescue
    ArgumentError -> raise ArgumentError, "payload must be the raw body (a binary or iodata)"
  end

  defp bytes!(_payload), do: raise(ArgumentError, "payload must be the raw body (a binary or iodata)")

  defp now(nil), do: System.system_time(:second)
  defp now(%DateTime{} = now), do: DateTime.to_unix(now)
  defp now(now) when is_integer(now), do: now
  defp now(_now), do: raise(ArgumentError, "now must be Unix seconds or a DateTime")

  defp fail!(reason), do: raise(WebhookVerificationError.new(reason))
end
