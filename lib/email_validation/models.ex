defmodule EmailValidation.Model do
  @moduledoc """
  Shared behaviour of the response models (structs with the API's field names, in the API's order).

    * `from_map/1` decodes the API's JSON object (a map with string keys, as `JSON.decode/1` gives). Unknown fields
      are ignored and unknown enum values are kept as the raw string, so a newer API never breaks decoding.
    * `to_map/1` returns the API's JSON object again (string keys, nested models converted, `nil` kept), and
      `JSON.encode!/1` re-encodes a model to the API's JSON, fields in the API's order.

  Times are kept as the API's ISO 8601 UTC strings (`DateTime.from_iso8601/1` parses one). `counts` and `by_status`
  are maps from status to count, exactly the keys the API sent (a status this SDK version does not know is kept too).
  """

  @doc "The API's JSON object for a model (string keys, `nil` kept)."
  @spec to_map(struct() | map() | list() | term()) :: term()
  def to_map(%_{} = model) do
    model
    |> Map.from_struct()
    |> Map.new(fn {key, value} -> {Atom.to_string(key), to_map(value)} end)
  end

  def to_map(list) when is_list(list), do: Enum.map(list, &to_map/1)
  def to_map(map) when is_map(map), do: Map.new(map, fn {key, value} -> {key, to_map(value)} end)
  def to_map(value), do: value

  @doc false
  # Decodes the fields of `module` from `map`; `nested` maps a field to a decoder of its raw value.
  def decode(module, map, nested \\ %{})

  def decode(module, map, nested) when is_map(map) do
    fields =
      for key <- fields(module) do
        raw = Map.get(map, Atom.to_string(key))
        decoder = Map.get(nested, key)
        {key, if(decoder && not is_nil(raw), do: decoder.(raw), else: raw)}
      end

    struct!(module, fields)
  end

  def decode(module, other, _nested) do
    raise ArgumentError, "#{inspect(module)}.from_map/1 expects a map, got: #{type_name(other)}"
  end

  @doc false
  def fields(module), do: module.__fields__()

  defp type_name(value) when is_list(value), do: "a list"
  defp type_name(value) when is_binary(value), do: "a string"
  defp type_name(_value), do: "another type"

  @doc false
  def list_of(decoder), do: fn raw -> if is_list(raw), do: Enum.map(raw, decoder), else: raw end

  @doc false
  def map_of(decoder), do: fn raw -> if is_map(raw), do: decoder.(raw), else: raw end

  @doc false
  defmacro defmodel(fields, nested \\ quote(do: %{})) do
    quote do
      @derive {JSON.Encoder, only: unquote(fields)}
      defstruct unquote(fields)

      @doc false
      def __fields__, do: unquote(fields)

      @doc "Decodes the API's JSON object (string keys). Unknown fields are ignored."
      @spec from_map(map()) :: t()
      def from_map(map), do: EmailValidation.Model.decode(__MODULE__, map, unquote(nested))

      @doc "The API's JSON object again (string keys, `nil` kept)."
      @spec to_map(t()) :: map()
      def to_map(%__MODULE__{} = model), do: EmailValidation.Model.to_map(model)
    end
  end
end

defmodule EmailValidation.ValidationResult do
  @moduledoc """
  The result of one check (`EmailValidation.validate/3`). Fields in the API's order:

  `email`, `status`, `reason`, `action`, `account`, `domain`, `did_you_mean`, `free_email`, `role_account`,
  `disposable`, `catch_all_domain`, `mx_found`, `mx_record`, `smtp_provider`, `domain_age_days`, `processed_at`,
  `credits_used`, `request_id`.

  `status` is one of the five statuses (`valid`, `invalid`, `catch_all`, `unknown`, `disposable`), `reason` says why
  and `action` what to do (`send`, `send_with_caution`, `remove`, `retry_later`); all are strings, kept raw when a
  newer API sends a value this version does not list.
  """
  import EmailValidation.Model, only: [defmodel: 1]

  @type t :: %__MODULE__{
          email: String.t(),
          status: String.t(),
          reason: String.t(),
          action: String.t(),
          account: String.t() | nil,
          domain: String.t() | nil,
          did_you_mean: String.t() | nil,
          free_email: boolean() | nil,
          role_account: boolean() | nil,
          disposable: boolean() | nil,
          catch_all_domain: boolean() | nil,
          mx_found: boolean() | nil,
          mx_record: String.t() | nil,
          smtp_provider: String.t() | nil,
          domain_age_days: integer() | nil,
          processed_at: String.t(),
          credits_used: integer(),
          request_id: String.t()
        }

  defmodel([
    :email,
    :status,
    :reason,
    :action,
    :account,
    :domain,
    :did_you_mean,
    :free_email,
    :role_account,
    :disposable,
    :catch_all_domain,
    :mx_found,
    :mx_record,
    :smtp_provider,
    :domain_age_days,
    :processed_at,
    :credits_used,
    :request_id
  ])
end

defmodule EmailValidation.CreditLot do
  @moduledoc "One lot of purchased credits: `remaining` and `expires_at` (ISO 8601 UTC)."
  import EmailValidation.Model, only: [defmodel: 1]

  @type t :: %__MODULE__{remaining: integer(), expires_at: String.t()}

  defmodel([:remaining, :expires_at])
end

defmodule EmailValidation.Credits do
  @moduledoc "`GET /v1/credits`: `balance`, `debt`, `pending` and `lots` (`EmailValidation.CreditLot`, soonest-expiring first)."
  import EmailValidation.Model, only: [defmodel: 2]

  @type t :: %__MODULE__{
          balance: integer(),
          debt: integer(),
          pending: integer(),
          lots: [EmailValidation.CreditLot.t()]
        }

  defmodel([:balance, :debt, :pending, :lots], %{
    lots:
      EmailValidation.Model.list_of(fn raw ->
        if is_map(raw), do: EmailValidation.CreditLot.from_map(raw), else: raw
      end)
  })
end

defmodule EmailValidation.UsageTotals do
  @moduledoc "Usage totals for the period: `credits_used` and `by_status` (a map from status to count)."
  import EmailValidation.Model, only: [defmodel: 1]

  @type t :: %__MODULE__{credits_used: integer(), by_status: %{String.t() => integer()}}

  defmodel([:credits_used, :by_status])
end

defmodule EmailValidation.UsageDay do
  @moduledoc "One day of usage (`group_by: \"day\"`): `date`, `credits_used`, `by_status` (approximate)."
  import EmailValidation.Model, only: [defmodel: 1]

  @type t :: %__MODULE__{date: String.t(), credits_used: integer(), by_status: %{String.t() => integer()}}

  defmodel([:date, :credits_used, :by_status])
end

defmodule EmailValidation.UsageByKey do
  @moduledoc "Usage of one API key (`group_by: \"key\"`). `name` and `last4` are `nil` for a deleted key."
  import EmailValidation.Model, only: [defmodel: 1]

  @type t :: %__MODULE__{key_id: String.t(), name: String.t() | nil, last4: String.t() | nil, credits_used: integer()}

  defmodel([:key_id, :name, :last4, :credits_used])
end

defmodule EmailValidation.UsageResponse do
  @moduledoc """
  `GET /v1/usage`: `from`, `to`, `group_by`, `totals` and `items`: `EmailValidation.UsageDay` values when `group_by`
  is `"day"`, `EmailValidation.UsageByKey` values when it is `"key"` (plain maps for a grouping this version does not
  know).
  """

  @type t :: %__MODULE__{
          from: String.t(),
          to: String.t(),
          group_by: String.t(),
          totals: EmailValidation.UsageTotals.t(),
          items: [EmailValidation.UsageDay.t() | EmailValidation.UsageByKey.t() | map()]
        }

  @fields [:from, :to, :group_by, :totals, :items]
  @derive {JSON.Encoder, only: @fields}
  defstruct @fields

  @doc false
  def __fields__, do: @fields

  @doc "Decodes the API's JSON object (string keys). Unknown fields are ignored."
  @spec from_map(map()) :: t()
  def from_map(map) do
    item =
      case is_map(map) && map["group_by"] do
        "day" -> &EmailValidation.UsageDay.from_map/1
        "key" -> &EmailValidation.UsageByKey.from_map/1
        _ -> & &1
      end

    EmailValidation.Model.decode(__MODULE__, map, %{
      totals: EmailValidation.Model.map_of(&EmailValidation.UsageTotals.from_map/1),
      items: EmailValidation.Model.list_of(fn raw -> if is_map(raw), do: item.(raw), else: raw end)
    })
  end

  @doc "The API's JSON object again (string keys, `nil` kept)."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = model), do: EmailValidation.Model.to_map(model)
end

defmodule EmailValidation.BulkJob do
  @moduledoc """
  A bulk job. Fields in the API's order:

  `id`, `status`, `filename`, `total_rows`, `unique_emails`, `duplicates`, `syntax_invalid`, `local_answered`,
  `processed`, `credits_reserved`, `credits_charged`, `counts`, `error_code`, `webhook_endpoint_id`, `created_at`,
  `started_at`, `finished_at`, `expires_at`.

  The counters from `total_rows` to `local_answered` are `nil` while the job is `analyzing`. `counts` is a map from
  status to count with exactly the keys the API sent (it can be `%{}`).
  """
  import EmailValidation.Model, only: [defmodel: 1]

  @type t :: %__MODULE__{
          id: String.t(),
          status: String.t(),
          filename: String.t() | nil,
          total_rows: integer() | nil,
          unique_emails: integer() | nil,
          duplicates: integer() | nil,
          syntax_invalid: integer() | nil,
          local_answered: integer() | nil,
          processed: integer(),
          credits_reserved: integer(),
          credits_charged: integer(),
          counts: %{String.t() => integer()},
          error_code: String.t() | nil,
          webhook_endpoint_id: String.t() | nil,
          created_at: String.t(),
          started_at: String.t() | nil,
          finished_at: String.t() | nil,
          expires_at: String.t()
        }

  defmodel([
    :id,
    :status,
    :filename,
    :total_rows,
    :unique_emails,
    :duplicates,
    :syntax_invalid,
    :local_answered,
    :processed,
    :credits_reserved,
    :credits_charged,
    :counts,
    :error_code,
    :webhook_endpoint_id,
    :created_at,
    :started_at,
    :finished_at,
    :expires_at
  ])

  @doc "Completed, failed, cancelled or expired: the job will not change any more."
  @spec terminal?(t()) :: boolean()
  def terminal?(%__MODULE__{status: status}), do: status in EmailValidation.Vocabulary.terminal_bulk_job_statuses()

  @doc "In `ready` with an `error_code`: its start was refused (e.g. `insufficient_credits`) and it never moves on."
  @spec stuck?(t()) :: boolean()
  def stuck?(%__MODULE__{status: "ready", error_code: code}) when is_binary(code) and code != "", do: true
  def stuck?(%__MODULE__{}), do: false
end

defmodule EmailValidation.ServiceComponents do
  @moduledoc "The state of each public component: `website`, `api`, `bulk`, `sign_in`, `payments`, `support`."
  import EmailValidation.Model, only: [defmodel: 1]

  @type t :: %__MODULE__{
          website: String.t(),
          api: String.t(),
          bulk: String.t(),
          sign_in: String.t(),
          payments: String.t(),
          support: String.t()
        }

  defmodel([:website, :api, :bulk, :sign_in, :payments, :support])
end

defmodule EmailValidation.ServiceStatus do
  @moduledoc "`GET /v1/status`: `status`, `components` and `updated_at`. Each state is `operational`, `degraded` or `outage`."
  import EmailValidation.Model, only: [defmodel: 2]

  @type t :: %__MODULE__{
          status: String.t(),
          components: EmailValidation.ServiceComponents.t(),
          updated_at: String.t()
        }

  defmodel([:status, :components, :updated_at], %{
    components: EmailValidation.Model.map_of(&EmailValidation.ServiceComponents.from_map/1)
  })
end

defmodule EmailValidation.BulkEventData do
  @moduledoc "`data` of `bulk.completed` and `bulk.failed` events."
  import EmailValidation.Model, only: [defmodel: 1]

  @type t :: %__MODULE__{
          job_id: String.t(),
          status: String.t(),
          total_rows: integer() | nil,
          unique_emails: integer() | nil,
          processed: integer(),
          credits_charged: integer(),
          counts: %{String.t() => integer()},
          error_code: String.t() | nil
        }

  defmodel([:job_id, :status, :total_rows, :unique_emails, :processed, :credits_charged, :counts, :error_code])
end

defmodule EmailValidation.CreditsLowData do
  @moduledoc "`data` of `credits.low` events: `balance` and `threshold`."
  import EmailValidation.Model, only: [defmodel: 1]

  @type t :: %__MODULE__{balance: integer(), threshold: integer()}

  defmodel([:balance, :threshold])
end

defmodule EmailValidation.CreditsExpiringData do
  @moduledoc "`data` of `credits.expiring` events: `credits` and `expires_at`."
  import EmailValidation.Model, only: [defmodel: 1]

  @type t :: %__MODULE__{credits: integer(), expires_at: String.t()}

  defmodel([:credits, :expires_at])
end

defmodule EmailValidation.WebhookTestData do
  @moduledoc "`data` of `webhook.test` events (sent by \"Send test\" in the dashboard): `endpoint_id`."
  import EmailValidation.Model, only: [defmodel: 1]

  @type t :: %__MODULE__{endpoint_id: String.t()}

  defmodel([:endpoint_id])
end

defmodule EmailValidation.WebhookEvent do
  @moduledoc """
  A verified webhook delivery: `type`, `timestamp` and `data`. `data` is a typed struct for the known event types
  (`EmailValidation.BulkEventData`, `EmailValidation.CreditsLowData`, `EmailValidation.CreditsExpiringData`,
  `EmailValidation.WebhookTestData`) and the raw map (string keys) for a type this SDK does not know yet.
  """

  @type t :: %__MODULE__{type: String.t() | nil, timestamp: String.t() | nil, data: struct() | map() | nil}

  @fields [:type, :timestamp, :data]
  @derive {JSON.Encoder, only: @fields}
  defstruct @fields

  @data %{
    "bulk.completed" => EmailValidation.BulkEventData,
    "bulk.failed" => EmailValidation.BulkEventData,
    "credits.low" => EmailValidation.CreditsLowData,
    "credits.expiring" => EmailValidation.CreditsExpiringData,
    "webhook.test" => EmailValidation.WebhookTestData
  }

  @doc false
  def __fields__, do: @fields

  @doc "Decodes the delivery's JSON object (string keys)."
  @spec from_map(map()) :: t()
  def from_map(map) do
    data_module = is_map(map) && Map.get(@data, map["type"])

    EmailValidation.Model.decode(__MODULE__, map, %{
      data: fn raw -> if data_module && is_map(raw), do: data_module.from_map(raw), else: raw end
    })
  end

  @doc "The API's JSON object again (string keys, `nil` kept)."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = model), do: EmailValidation.Model.to_map(model)
end
