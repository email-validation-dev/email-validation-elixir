defmodule EmailValidation do
  @moduledoc """
  Official Elixir client for the [email-validation.org](https://email-validation.org) API: validate single addresses,
  read credits, usage and service status, run bulk jobs (`EmailValidation.Bulk`) and verify webhook signatures
  (`EmailValidation.Webhooks`).

      client = EmailValidation.Client.new(api_key: System.fetch_env!("EV_API_KEY"))
      {:ok, result} = EmailValidation.validate(client, "accepted@sandbox.email-validation.org")
      result.status
      #=> "valid"

  Every call returns `{:ok, value}` or `{:error, %EmailValidation.Error{}}`; the `!` variants return the value and
  raise the error. Argument mistakes (a missing option, an unknown filter) raise `ArgumentError` before any request.

  Retries: our answers 429 and 503 are never charged, so they are retried for every method with backoff (honouring
  `Retry-After`) up to `max_retries` times, unless the wait would be longer than `max_retry_wait` (and never for
  `key_daily_cap`). Network failures and timeouts are retried only for GET and for `EmailValidation.Bulk.create/2`,
  whose `Idempotency-Key` makes a second upload the first job: another call that reached the service may already have
  been charged.

  Documentation: https://email-validation.org/docs/sdks/elixir/
  """

  alias EmailValidation.{Client, Credits, Error, ServiceStatus, UsageResponse, ValidationResult, Vocabulary}
  alias EmailValidation.Internal.Call

  @type result(value) :: {:ok, value} | {:error, Error.t()}

  @default_base_url "https://api.email-validation.org"
  @eu_base_url "https://api-eu.email-validation.org"
  @sandbox_domain "sandbox.email-validation.org"

  # --- operations -----------------------------------------------------------------------------------------------

  @doc """
  Checks one address (`POST /v1/validate`; the address is never put in a URL) and returns an
  `EmailValidation.ValidationResult`. Costs 1 credit unless the result is `unknown` or the answer is local
  (malformed and sandbox addresses are free).

  Options:

    * `:ip_address`: the address the signup came from.
    * `:timeout`: seconds the service may spend on the check (5-15, server default 10). This is not the client's
      per-attempt timeout, which should stay a few seconds above it.
    * `:fresh`: `true` checks the address again even when it was checked in the last 12 months (by default the
      earlier definite result may be returned; `processed_at` is when the answer was produced).
    * `:request_timeout`: milliseconds per attempt for this call only, instead of the client's `timeout` (every call
      takes it).

  A validation is never retried after a network failure or timeout (it may already have been charged).
  """
  @spec validate(Client.t(), String.t(), keyword()) :: result(ValidationResult.t())
  def validate(%Client{} = client, email, opts \\ []) when is_list(opts) do
    unless is_binary(email), do: raise(ArgumentError, "email must be a string")

    body =
      [email: email, ip_address: opts[:ip_address], timeout: opts[:timeout], fresh: opts[:fresh]]
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)

    call = [json: body, request_timeout: opts[:request_timeout]]
    Call.json(client, "POST", "/v1/validate", call, &ValidationResult.from_map/1)
  end

  @doc "Like `validate/3`, but returns the result and raises `EmailValidation.Error` on failure."
  @spec validate!(Client.t(), String.t(), keyword()) :: ValidationResult.t()
  def validate!(client, email, opts \\ []), do: unwrap!(validate(client, email, opts))

  @doc "Balance, debt, pending credits and credit lots, soonest-expiring first (`GET /v1/credits`)."
  @spec credits(Client.t(), keyword()) :: result(Credits.t())
  def credits(%Client{} = client, opts \\ []) do
    Call.json(client, "GET", "/v1/credits", [request_timeout: opts[:request_timeout]], &Credits.from_map/1)
  end

  @doc "Like `credits/2`, but raises on failure."
  @spec credits!(Client.t(), keyword()) :: Credits.t()
  def credits!(client, opts \\ []), do: unwrap!(credits(client, opts))

  @doc """
  Credit usage by day (default) or by API key (`group_by: "key"`), `GET /v1/usage`. `:from` and `:to` are
  `"YYYY-MM-DD"` strings (UTC) or `Date` values.
  """
  @spec usage(Client.t(), keyword()) :: result(UsageResponse.t())
  def usage(%Client{} = client, opts \\ []) do
    query = [from: opts[:from], to: opts[:to], group_by: opts[:group_by]]
    call = [query: query, request_timeout: opts[:request_timeout]]
    Call.json(client, "GET", "/v1/usage", call, &UsageResponse.from_map/1)
  end

  @doc "Like `usage/2`, but raises on failure."
  @spec usage!(Client.t(), keyword()) :: UsageResponse.t()
  def usage!(client, opts \\ []), do: unwrap!(usage(client, opts))

  @doc "The public service status, overall and per component (`GET /v1/status`)."
  @spec status(Client.t(), keyword()) :: result(ServiceStatus.t())
  def status(%Client{} = client, opts \\ []) do
    Call.json(client, "GET", "/v1/status", [request_timeout: opts[:request_timeout]], &ServiceStatus.from_map/1)
  end

  @doc "Like `status/2`, but raises on failure."
  @spec status!(Client.t(), keyword()) :: ServiceStatus.t()
  def status!(client, opts \\ []), do: unwrap!(status(client, opts))

  # --- webhooks -------------------------------------------------------------------------------------------------

  @doc "Verifies a webhook delivery; see `EmailValidation.Webhooks.verify/4`."
  @spec verify_webhook(iodata(), EmailValidation.Webhooks.headers(), String.t(), keyword()) ::
          {:ok, EmailValidation.WebhookEvent.t()} | {:error, EmailValidation.WebhookVerificationError.t()}
  defdelegate verify_webhook(payload, headers, secret, opts \\ []), to: EmailValidation.Webhooks, as: :verify

  @doc "Signs a payload like the service does; see `EmailValidation.Webhooks.sign/4`."
  @spec sign_webhook(String.t(), integer() | String.t(), iodata(), String.t()) :: String.t()
  defdelegate sign_webhook(msg_id, timestamp, payload, secret), to: EmailValidation.Webhooks, as: :sign

  # --- constants ------------------------------------------------------------------------------------------------

  @doc "The SDK version, `\"1.0.0\"`."
  @spec version() :: String.t()
  defdelegate version(), to: Client

  @doc ~S'The default API address, `"https://api.email-validation.org"`.'
  @spec default_base_url() :: String.t()
  def default_base_url, do: @default_base_url

  @doc ~S'EU data residency (validated and stored in the EU): `"https://api-eu.email-validation.org"`. Pass it as `base_url:`.'
  @spec eu_base_url() :: String.t()
  def eu_base_url, do: @eu_base_url

  @doc ~S'Free test addresses: `<reason>@sandbox.email-validation.org` answers that reason and costs nothing.'
  @spec sandbox_domain() :: String.t()
  def sandbox_domain, do: @sandbox_domain

  @doc "The default webhook timestamp tolerance, in seconds (300)."
  @spec default_webhook_tolerance() :: pos_integer()
  defdelegate default_webhook_tolerance(), to: EmailValidation.Webhooks, as: :default_tolerance

  @doc ~S'A free test address that answers `reason`: `sandbox_address("catch_all")` is `"catch_all@sandbox.email-validation.org"`.'
  @spec sandbox_address(String.t() | atom()) :: String.t()
  def sandbox_address(reason) when is_binary(reason) or (is_atom(reason) and not is_nil(reason)) do
    reason = to_string(reason)
    unless reason?(reason), do: raise(ArgumentError, "unknown reason: #{inspect(reason)}")
    reason <> "@" <> @sandbox_domain
  end

  def sandbox_address(reason), do: raise(ArgumentError, "unknown reason: #{inspect(reason)}")

  defdelegate statuses(), to: Vocabulary
  defdelegate reasons(), to: Vocabulary
  defdelegate reasons_by_status(), to: Vocabulary
  defdelegate reason_info(), to: Vocabulary
  defdelegate actions(), to: Vocabulary
  defdelegate smtp_providers(), to: Vocabulary
  defdelegate bulk_job_statuses(), to: Vocabulary
  defdelegate terminal_bulk_job_statuses(), to: Vocabulary
  defdelegate bulk_job_error_codes(), to: Vocabulary
  defdelegate error_codes(), to: Vocabulary
  defdelegate client_error_codes(), to: Vocabulary
  defdelegate webhook_events(), to: Vocabulary
  defdelegate status?(value), to: Vocabulary
  defdelegate reason?(value), to: Vocabulary

  defp unwrap!({:ok, value}), do: value
  defp unwrap!({:error, error}), do: raise(error)
end
