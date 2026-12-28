defmodule EmailValidation.Vocabulary do
  @moduledoc """
  The public vocabulary of the email-validation.org API.

  Every value is a plain string: results keep the raw string even when a newer API version sends a value this SDK
  does not list yet (forward compatibility), so compare with these lists rather than assuming a closed set. The same
  values are available from the `EmailValidation` module (`EmailValidation.statuses/0` and so on).
  """

  @statuses ~w(valid invalid catch_all unknown disposable)

  @reasons_by_status %{
    "valid" => ~w(accepted alias normalized low_engagement high_engagement trusted_catch_all ai_agent role_account
                  abuse_linked suppressed trap_pattern spamtrap complainer),
    "invalid" => ~w(no_mailbox no_inbound_mail invalid_syntax likely_typo no_dns mailbox_full unroutable
         unspecified),
    "catch_all" => ~w(catch_all role_catch_all forwarding_domain),
    "unknown" => ~w(server_unavailable temporary_error greylisted anti_spam_block timeout internal_error),
    "disposable" => ~w(disposable)
  }

  # Catalogue order: by status, unknown last.
  @reasons Enum.flat_map(~w(valid invalid catch_all disposable unknown), &Map.fetch!(@reasons_by_status, &1))

  @actions ~w(send send_with_caution remove retry_later)

  @reason_info %{
    "accepted" => {"valid", "send"},
    "alias" => {"valid", "send"},
    "normalized" => {"valid", "send"},
    "low_engagement" => {"valid", "send_with_caution"},
    "high_engagement" => {"valid", "send"},
    "trusted_catch_all" => {"valid", "send"},
    "ai_agent" => {"valid", "send_with_caution"},
    "role_account" => {"valid", "send_with_caution"},
    "abuse_linked" => {"valid", "remove"},
    "suppressed" => {"valid", "remove"},
    "trap_pattern" => {"valid", "remove"},
    "spamtrap" => {"valid", "remove"},
    "complainer" => {"valid", "remove"},
    "no_mailbox" => {"invalid", "remove"},
    "no_inbound_mail" => {"invalid", "remove"},
    "invalid_syntax" => {"invalid", "remove"},
    "likely_typo" => {"invalid", "remove"},
    "no_dns" => {"invalid", "remove"},
    "mailbox_full" => {"invalid", "remove"},
    "unroutable" => {"invalid", "remove"},
    "unspecified" => {"invalid", "remove"},
    "catch_all" => {"catch_all", "send_with_caution"},
    "role_catch_all" => {"catch_all", "send_with_caution"},
    "forwarding_domain" => {"catch_all", "send_with_caution"},
    "disposable" => {"disposable", "remove"},
    "server_unavailable" => {"unknown", "retry_later"},
    "temporary_error" => {"unknown", "retry_later"},
    "greylisted" => {"unknown", "retry_later"},
    "anti_spam_block" => {"unknown", "retry_later"},
    "timeout" => {"unknown", "retry_later"},
    "internal_error" => {"unknown", "retry_later"}
  }

  @smtp_providers ~w(google microsoft yahoo apple zoho proton fastmail gmx yandex mailru amazon mimecast proofpoint
                     barracuda other)

  @bulk_job_statuses ~w(analyzing ready queued running cancelling finalizing completed failed cancelled expired)

  @terminal_bulk_job_statuses ~w(completed failed cancelled expired)

  @bulk_job_error_codes %{
    "invalid_csv" => "failed",
    "too_many_rows" => "failed",
    "empty_file" => "failed",
    "email_column_not_found" => "failed",
    "upload_missing" => "failed",
    "pipeline_mismatch" => "failed",
    "missing_results" => "failed",
    "internal_error" => "failed",
    "insufficient_credits" => "ready",
    "upstream_capacity" => "ready",
    "account_suspended" => "ready",
    "billing_hold" => "ready",
    "invalid_key" => "ready",
    "forbidden_scope" => "ready",
    "key_daily_cap" => "ready",
    "upload_expired" => "ready"
  }

  @error_codes ~w(invalid_request unauthorized insufficient_credits forbidden forbidden_origin not_found conflict
                  length_required payload_too_large rate_limited abuse_throttled key_daily_cap internal_error
                  service_unavailable upstream_capacity)

  @client_error_codes ~w(connection_error timeout unexpected_response aborted)

  @webhook_events ~w(bulk.completed bulk.failed credits.low credits.expiring webhook.test)

  @doc "The five result statuses, in the API's order."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @doc "Every reason, grouped by status (valid, invalid, catch_all, disposable, then unknown)."
  @spec reasons() :: [String.t()]
  def reasons, do: @reasons

  @doc "The reasons of each status, as a map from status to its reasons in catalogue order."
  @spec reasons_by_status() :: %{String.t() => [String.t()]}
  def reasons_by_status, do: @reasons_by_status

  @doc ~S'The fixed status and action of every reason: `%{"catch_all" => %{status: "catch_all", action: "send_with_caution"}, ...}`.'
  @spec reason_info() :: %{String.t() => %{status: String.t(), action: String.t()}}
  def reason_info,
    do: Map.new(@reason_info, fn {reason, {status, action}} -> {reason, %{status: status, action: action}} end)

  @doc "The four actions: what to do with an address."
  @spec actions() :: [String.t()]
  def actions, do: @actions

  @doc "The mailbox providers `smtp_provider` can name (`other` for the rest)."
  @spec smtp_providers() :: [String.t()]
  def smtp_providers, do: @smtp_providers

  @doc "Every bulk job status, in lifecycle order."
  @spec bulk_job_statuses() :: [String.t()]
  def bulk_job_statuses, do: @bulk_job_statuses

  @doc "The bulk job statuses a job never leaves."
  @spec terminal_bulk_job_statuses() :: [String.t()]
  def terminal_bulk_job_statuses, do: @terminal_bulk_job_statuses

  @doc "Why a bulk job `failed` or waits in `ready` (its `error_code`), mapped to the job status it comes with."
  @spec bulk_job_error_codes() :: %{String.t() => String.t()}
  def bulk_job_error_codes, do: @bulk_job_error_codes

  @doc "The 15 API error codes, in the API's order. Branch on these (or on the error kind), never on messages."
  @spec error_codes() :: [String.t()]
  def error_codes, do: @error_codes

  @doc "The codes the client itself uses when it got no usable answer."
  @spec client_error_codes() :: [String.t()]
  def client_error_codes, do: @client_error_codes

  @doc "Every `type` a webhook delivery can carry; `webhook.test` is sent only by \"Send test\" in the dashboard."
  @spec webhook_events() :: [String.t()]
  def webhook_events, do: @webhook_events

  @doc "True when `value` is one of the five result statuses."
  @spec status?(term()) :: boolean()
  def status?(value), do: value in @statuses

  @doc "True when `value` is a known reason."
  @spec reason?(term()) :: boolean()
  def reason?(value), do: value in @reasons
end
