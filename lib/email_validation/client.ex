defmodule EmailValidation.Client do
  @moduledoc """
  A configured client: build it once with `new/1` and pass it to every call (`EmailValidation.validate/3`,
  `EmailValidation.Bulk.create/2`, ...). It is an immutable value, safe to share between processes.

      client = EmailValidation.Client.new(api_key: System.fetch_env!("EV_API_KEY"))

  Options:

    * `:api_key` (required): your key (`ev_live_...`). Keep it on the server. It is never shown by `inspect/1`, in
      errors or in logs, and is held inside a function, so even the raw term printer of a crash report (`~p`) does not print it.
    * `:base_url`: `EmailValidation.default_base_url/0` by default; `EmailValidation.eu_base_url/0` for EU data
      residency. Must be `https://` (plain `http://` only to `localhost`, `127.0.0.1` or `[::1]`). Trailing slashes are
      removed.
    * `:timeout`: per attempt, default 30 seconds. Milliseconds as a positive integer, or anything `to_timeout/1` takes
      (`[second: 30]`, a `Duration`). For JSON calls it bounds the whole attempt (connect, send and the whole
      answer); for transfers (a file upload, a results download) it is an idle timeout. Every call also takes
      `:request_timeout`, which replaces it for that one call.
    * `:max_retries`: retries after the first attempt, default 2 (negative values count as 0).
    * `:max_retry_wait`: the longest single wait the client accepts before giving up, default 10 seconds (same forms
      as `:timeout`; negative values count as 0).
    * `:transport`: a module implementing `EmailValidation.Transport`, or `{module, opts}`. Default
      `EmailValidation.Transport.HTTP`.
    * `:sleep`, `:clock`: injectable for tests: `sleep.(milliseconds)` and `clock.()` returning the current
      `DateTime` (used to read a `Retry-After` date).

  A missing key, a key with anything but visible ASCII, a bad `base_url` or a `timeout` that is not a positive number of
  milliseconds raises `ArgumentError`.
  """

  @version "1.0.2"

  @default_base_url "https://api.email-validation.org"
  @default_timeout 30_000
  @default_max_retries 2
  @default_max_retry_wait 10_000

  # https, or plain http to a loopback host only: anywhere else the key would cross the network in clear.
  @base_url_pattern ~r{\A(?:https://|http://(?:localhost|127\.0\.0\.1|\[::1\])(?::[0-9]+)?(?:/|\z))}
  # visible ASCII, as every key is
  @key_pattern ~r/\A[!-~]+\z/

  @type t :: %__MODULE__{
          base_url: String.t(),
          timeout: pos_integer(),
          max_retries: non_neg_integer(),
          max_retry_wait: non_neg_integer(),
          transport: {module(), term()},
          sleep: (non_neg_integer() -> any()),
          clock: (-> DateTime.t()),
          user_agent: String.t(),
          authorization: (-> String.t())
        }

  @enforce_keys [:base_url, :authorization]
  defstruct [
    :base_url,
    :authorization,
    :user_agent,
    timeout: @default_timeout,
    max_retries: @default_max_retries,
    max_retry_wait: @default_max_retry_wait,
    transport: {EmailValidation.Transport.HTTP, []},
    sleep: &Process.sleep/1,
    clock: &DateTime.utc_now/0
  ]

  @doc "Builds a client. See the module documentation for the options."
  @spec new(keyword() | map()) :: t()
  def new(options) when is_list(options) or is_map(options) do
    options = Map.new(options)
    known = [:api_key, :base_url, :timeout, :max_retries, :max_retry_wait, :transport, :sleep, :clock]

    case Map.keys(options) -- known do
      [] -> :ok
      unknown -> raise ArgumentError, "unknown option(s): #{inspect(unknown)}"
    end

    api_key = Map.get(options, :api_key)

    unless valid_key?(api_key) do
      raise ArgumentError, "api_key is required (visible ASCII characters, without whitespace)"
    end

    %__MODULE__{
      base_url: base_url(Map.get(options, :base_url)),
      authorization: authorization(api_key),
      user_agent: user_agent(),
      timeout: timeout!(Map.get(options, :timeout, @default_timeout), "timeout"),
      max_retries: max_retries(Map.get(options, :max_retries, @default_max_retries)),
      max_retry_wait: retry_wait(Map.get(options, :max_retry_wait, @default_max_retry_wait)),
      transport: transport(Map.get(options, :transport, EmailValidation.Transport.HTTP)),
      sleep: function!(Map.get(options, :sleep, &Process.sleep/1), 1, "sleep"),
      clock: function!(Map.get(options, :clock, &DateTime.utc_now/0), 0, "clock")
    }
  end

  def new(_options), do: raise(ArgumentError, "options must be a keyword list or a map")

  @doc "The SDK version (Semantic Versioning), sent in the User-Agent header."
  @spec version() :: String.t()
  def version, do: @version

  @doc false
  # Checks a timeout given as milliseconds, a Duration or a to_timeout/1 keyword list; returns milliseconds.
  @spec timeout!(term(), String.t()) :: pos_integer()
  def timeout!(value, name) do
    case to_millis(value) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> raise ArgumentError, "#{name} must be a positive number of milliseconds (or a Duration)"
    end
  end

  @doc false
  def to_millis(value) when is_integer(value), do: value
  def to_millis(%Duration{} = value), do: safe_to_timeout(value)

  def to_millis(value) when is_list(value) and value != [] do
    if Keyword.keyword?(value), do: safe_to_timeout(value), else: :invalid
  end

  def to_millis(_value), do: :invalid

  defp safe_to_timeout(value) do
    case to_timeout(value) do
      ms when is_integer(ms) -> ms
      _ -> :invalid
    end
  rescue
    ArgumentError -> :invalid
  end

  defp valid_key?(key) when is_binary(key), do: Regex.match?(@key_pattern, key)
  defp valid_key?(_key), do: false

  # The key lives only inside this closure: printing the struct, even with the raw Erlang printer of a crash report,
  # shows a function, never the key.
  defp authorization(api_key) do
    header = "Bearer " <> api_key
    fn -> header end
  end

  defp base_url(nil), do: @default_base_url

  defp base_url(url) when is_binary(url) do
    message = "base_url must be an https:// URL (plain http:// only to localhost, 127.0.0.1 or [::1])"
    unless Regex.match?(@base_url_pattern, url) and names_host?(url), do: raise(ArgumentError, message)

    trimmed = String.replace(url, ~r{/+\z}, "")

    # "https://" alone (or "https:///v1") passes the pattern but names no host, a port past 65535 cannot be dialled,
    # and a query or fragment would swallow the request path (URLs are base_url <> path): every call would fail later
    case URI.parse(trimmed) do
      %URI{host: host, port: port, query: nil, fragment: nil}
      when is_binary(host) and host != "" and port in 1..65_535 ->
        trimmed

      _ ->
        raise ArgumentError, message
    end
  end

  defp base_url(_url), do: raise(ArgumentError, "base_url must be a string")

  # The authority (after "://", up to the first "/", "\", "?" or "#") without its user info and port, or
  # the inside of its "[...]", percent-decoded, must hold a byte other than "." and ":", and no space or control byte
  defp names_host?(url) do
    [_scheme, rest] = String.split(url, "://", parts: 2)
    [authority | _] = String.split(rest, ["/", "\\", "?", "#"], parts: 2)

    host =
      case authority |> String.split("@") |> List.last() do
        "[" <> inner ->
          case :binary.split(inner, "]") do
            [inside, _] -> inside
            [_] -> nil
          end

        host ->
          host |> String.split(":", parts: 2) |> hd()
      end

    if is_binary(host) and not Regex.match?(~r/%(?![0-9A-Fa-f]{2})/, host) do
      bytes = :binary.bin_to_list(URI.decode(host))
      Enum.any?(bytes, &(&1 not in [?., ?:])) and Enum.all?(bytes, &(&1 > 0x20 and &1 != 0x7F))
    else
      false
    end
  end

  defp max_retries(value) when is_integer(value), do: max(value, 0)
  defp max_retries(_value), do: raise(ArgumentError, "max_retries must be an integer")

  defp retry_wait(value) do
    case to_millis(value) do
      ms when is_integer(ms) -> max(ms, 0)
      _ -> raise ArgumentError, "max_retry_wait must be a number of milliseconds (or a Duration)"
    end
  end

  defp transport({module, opts}) when is_atom(module), do: {loaded!(module), opts}
  defp transport(module) when is_atom(module) and not is_nil(module), do: {loaded!(module), []}
  defp transport(_other), do: raise(ArgumentError, "transport must be a module or {module, opts}")

  defp loaded!(module) do
    case Code.ensure_loaded(module) do
      {:module, ^module} ->
        if function_exported?(module, :request, 3) do
          module
        else
          raise ArgumentError, "transport #{inspect(module)} must implement EmailValidation.Transport (request/3)"
        end

      _ ->
        raise ArgumentError, "transport #{inspect(module)} is not available"
    end
  end

  defp function!(fun, arity, _name) when is_function(fun, arity), do: fun
  defp function!(_fun, arity, name), do: raise(ArgumentError, "#{name} must be a function of arity #{arity}")

  defp user_agent do
    "email-validation-elixir/#{@version} (elixir #{System.version()}; otp #{System.otp_release()})"
  end

  defimpl Inspect do
    def inspect(client, _opts) do
      {transport, _} = client.transport

      "#EmailValidation.Client<base_url=#{inspect(client.base_url)} timeout=#{client.timeout} " <>
        "max_retries=#{client.max_retries} max_retry_wait=#{client.max_retry_wait} " <>
        "transport=#{inspect(transport)} api_key=[hidden]>"
    end
  end
end
