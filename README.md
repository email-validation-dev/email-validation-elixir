# email-validation.org Elixir SDK

Official Elixir client for the [email-validation.org](https://email-validation.org) API: validate single addresses,
read credits, usage and service status, run bulk jobs and verify webhook signatures. Result structs, one error struct
with a `kind` to match on, automatic retries for answers that are never charged, and no dependencies: only Elixir and
OTP (`:ssl`, `:public_key`, `:crypto` and Elixir's built-in `JSON`). Needs Elixir 1.18 or later on Erlang/OTP 25 or
later; tested on Elixir 1.20.5 with Erlang/OTP 29.

Documentation: https://email-validation.org/docs/sdks/elixir/

## Install

Add it to the dependencies in your `mix.exs`:

```elixir
def deps do
  [
    {:email_validation_sdk, "~> 1.0"}
  ]
end
```

The application is `:email_validation_sdk`; the modules live under `EmailValidation`.

## Quick start

```elixir
client = EmailValidation.Client.new(api_key: System.fetch_env!("EV_API_KEY"))

{:ok, result} = EmailValidation.validate(client, "accepted@sandbox.email-validation.org") # free test address
IO.puts(result.status) # valid
IO.puts(result.reason) # accepted
IO.puts(result.action) # send
```

Every result has one of five statuses: `valid`, `invalid`, `catch_all`, `unknown` or `disposable`; `reason` says why
and `action` what to do. Addresses at `sandbox.email-validation.org` are free and answer the reason in their local
part (`catch_all@…`, `no_mailbox@…`, `timeout@…`); `EmailValidation.sandbox_address("catch_all")` builds one.

Every call returns `{:ok, value}` or `{:error, %EmailValidation.Error{}}`; each has a `!` variant
(`EmailValidation.validate!/3`, ...) that returns the value and raises the error. Build the client once and share it:
it is an immutable struct, safe to use from any process, and the built-in transport keeps connections alive.

## Client options

```elixir
client =
  EmailValidation.Client.new(
    api_key: System.fetch_env!("EV_API_KEY"), # required; never shown by inspect/1, in errors or logs
    base_url: EmailValidation.eu_base_url(), # default EmailValidation.default_base_url()
    timeout: 30_000, # milliseconds per attempt, default 30 seconds (see below)
    max_retries: 2, # retries after the first attempt, default 2
    max_retry_wait: 10_000 # longest single wait (milliseconds) the client accepts before giving up, default 10 s
  )

EmailValidation.credits(client, request_timeout: 5_000) # every call takes :request_timeout for that one call
```

- `api_key`: your key (`ev_live_…`). Keep it on the server.
- `base_url`: `https://api.email-validation.org` by default. EU data residency (validated and stored in the EU):
  `EmailValidation.eu_base_url()` (`https://api-eu.email-validation.org`), see
  https://email-validation.org/docs/eu-data-residency/.
- `timeout`: per attempt, in milliseconds (or anything `to_timeout/1` takes: `[second: 30]`, a `Duration`). For
  JSON calls (validate, credits, usage, status, a job's state, start, cancel, an upload of `emails:`) it bounds the
  whole attempt: connect, send and the whole answer. For transfers (a `file:` upload, `Bulk.results/3`,
  `Bulk.results_stream/3`, `Bulk.download/4`) it is an idle timeout: the attempt fails only when no byte was sent or
  received for that long, so a slow but progressing 100 MB file is never cut. Keep it a few seconds above the
  `timeout:` you pass to `validate` (the time the service may spend, up to 15 s).
- `request_timeout:` (every function of `EmailValidation` and `EmailValidation.Bulk`, also each poll of
  `Bulk.wait/3`): replaces `timeout` for that one call, with the same JSON and transfer rules.
- `max_retries`, `max_retry_wait`: see [Retries, timeouts and cancellation](#retries-timeouts-and-cancellation);
  negative values count as 0.
- `transport:`: replaces the HTTP stack (see [Bring your own HTTP client](#bring-your-own-http-client)).

A missing key, a key with anything but visible ASCII characters, a `base_url` that is not `https://` (plain `http://` only to
`localhost`, `127.0.0.1` or `[::1]`), or a `timeout` (or `request_timeout`) that is not a positive number of
milliseconds raises `ArgumentError` before any request.

## Validate an address

### `EmailValidation.validate(client, email, opts \\ [])` → `{:ok, %EmailValidation.ValidationResult{}}`

Checks one address. Costs 1 credit, except `unknown` results and local answers (malformed and sandbox addresses),
which are free (`result.credits_used` is `0` or `1`).

- `ip_address:`: where the signup came from (optional).
- `timeout:`: seconds the service may spend on the check (5–15, server default 10). This is not the client's
  per-attempt `timeout`, which should stay a few seconds above it.
- `fresh: true` checks the address again even when it was checked in the last 12 months (by default the earlier
  definite result may be returned; `processed_at` is when the answer was produced).

```elixir
{:ok, result} = EmailValidation.validate(client, "someone@example.com", ip_address: "203.0.113.7", timeout: 10)

case result.action do
  "send" -> IO.puts("safe to send")
  "send_with_caution" -> IO.puts("send carefully")
  "remove" -> IO.puts("drop it")
  "retry_later" -> IO.puts("try again later")
  _newer_action -> IO.puts("an action added after this SDK version")
end

if result.did_you_mean, do: IO.puts("Did you mean #{result.did_you_mean}?")
```

`ValidationResult` fields: `email`, `status`, `reason`, `action`, `account`, `domain`, `did_you_mean`, `free_email`,
`role_account`, `disposable`, `catch_all_domain`, `mx_found`, `mx_record`, `smtp_provider`, `domain_age_days`,
`processed_at`, `credits_used`, `request_id`.

Results are structs with the API's field names, in the API's order. `JSON.encode!/1` re-encodes one to the API's JSON
and `to_map/1` (`EmailValidation.ValidationResult.to_map(result)`) returns the API's object with string keys and `nil`
kept. Times are kept as the API's ISO 8601 UTC strings (`DateTime.from_iso8601(result.processed_at)` parses one).
Statuses, reasons and actions are plain strings: unknown fields are ignored and unknown values (a reason or provider
added after this SDK version) are kept as the raw string, so compare with the constants rather than assuming a closed
list. A job's `counts` is a map from status to count with exactly the keys the API sent.

## Credits, usage and status

```elixir
{:ok, credits} = EmailValidation.credits(client)
IO.puts("#{credits.balance} credits, #{credits.debt} debt, #{credits.pending} pending")
for lot <- credits.lots, do: IO.puts("#{lot.remaining} expire at #{lot.expires_at}") # soonest-expiring first

{:ok, usage} = EmailValidation.usage(client, from: "2026-10-01", to: ~D[2026-10-20]) # strings (UTC) or Dates
IO.puts(usage.totals.credits_used)
for day <- usage.items, do: IO.puts("#{day.date}: #{day.credits_used}") # %EmailValidation.UsageDay{}

{:ok, by_key} = EmailValidation.usage(client, group_by: "key")
for key <- by_key.items, do: IO.puts("#{key.name || "(deleted key)"}: #{key.credits_used}") # %EmailValidation.UsageByKey{}

{:ok, status} = EmailValidation.status(client)
IO.puts(status.status) # operational, degraded or outage
IO.puts(status.components.api) # also website, bulk, sign_in, payments, support
```

## Bulk jobs

A key with the `bulk` scope can validate lists of up to 100,000 addresses (JSON) or files up to 100 MB.

Each example below creates exactly one job and follows that job's id: copy one of them, not several (every `create`
is a new job, and a job that starts uses credits).

```elixir
alias EmailValidation.Bulk

# From a list (sent as JSON)
{:ok, job} = Bulk.create(client, emails: ["accepted@sandbox.email-validation.org", "no_mailbox@sandbox.email-validation.org"])

{:ok, job} =
  Bulk.wait(client, job.id,
    interval: 5_000,
    timeout: 3_600_000,
    on_progress: fn job -> IO.puts("#{job.status}: #{job.processed}/#{job.unique_emails || "?"}") end
  )

if job.status == "completed" do
  # by status: a known spam trap is valid too, so mail only the rows whose ev_action is "send"
  {:ok, csv} = Bulk.results(client, job.id, filter: ["valid", "catch_all"]) # the whole body as a binary

  client # or streamed in chunks, never whole in memory
  |> Bulk.results_stream(job.id, filter: "valid")
  |> Stream.into(File.stream!("status-valid.csv"))
  |> Stream.run()

  {:ok, part} = Bulk.results(client, job.id, range: "bytes=0-1048575") # one part (answered 206)
  {:ok, bytes} = Bulk.download(client, job.id, "results.csv") # to a file; a failed call resumes
  IO.puts("#{byte_size(csv)} + #{byte_size(part)} bytes, #{bytes} in results.csv")
else
  # failed, cancelled or expired; or still ready: it could not start, e.g. insufficient_credits
  raise "job #{job.id}: #{job.status} (#{job.error_code || "-"})"
end
```

From a file instead of a list (then fetch the results as above):

```elixir
alias EmailValidation.Bulk

# A CSV / plain-text file: its content (a binary or iodata), {:path, path}, or a stream of binaries, e.g.
# file: File.stream!("list.txt", 65_536), content_type: "text/plain"
{:ok, job} = Bulk.create(client, file: {:path, "newsletter.csv"}, column: "email", has_header: true)
{:ok, job} = Bulk.wait(client, job.id)
IO.puts("job #{job.status}")
```

This is your own list: the job starts by itself and spends credits, at most one for each address.

A job created with `start: false` is analyzed first and then waits in `ready`: call `start` once it is `ready` (a
start while it is still `analyzing` answers `409`), then `wait`.

```elixir
alias EmailValidation.Bulk

{:ok, job} = Bulk.create(client, emails: ["accepted@sandbox.email-validation.org"], start: false)

# start: false: the job is analyzed first, and a start before it is ready answers 409. Poll until it is ready.
deadline = System.monotonic_time(:second) + 600

job =
  Enum.reduce_while(Stream.repeatedly(fn -> :poll end), job, fn :poll, job ->
    if job.status == "analyzing" and System.monotonic_time(:second) < deadline do
      Process.sleep(5_000)
      {:cont, Bulk.get!(client, job.id)}
    else
      {:halt, job}
    end
  end)

if job.status == "ready" do
  IO.puts("#{job.id}: #{job.unique_emails} addresses to check")
else
  IO.puts("not ready: #{job.status}")  # still analyzing at the deadline, or failed
end
```

Stop here and look at the number: nothing has started, and nothing is charged yet. Starting a list of your own spends
credits, at most one for each address counted. To start it, use the id printed above:

```elixir
alias EmailValidation.Bulk

job_id = "job_3Fv8QpL2xM7nC1rT9kW4yB"  # the id printed above
{:ok, _} = Bulk.start(client, job_id)
{:ok, job} = Bulk.wait(client, job_id)
IO.puts("job #{job.status}")
```

| Function | Request | Returns |
|---|---|---|
| `Bulk.create(client, emails: nil, file: nil, content_type: "text/csv", column: nil, has_header: nil, start: nil, webhook_endpoint_id: nil, idempotency_key: nil)` | `POST /v1/bulk` | `{:ok, %BulkJob{}}` |
| `Bulk.get(client, job_id)` | `GET /v1/bulk/{id}` | `{:ok, %BulkJob{}}` |
| `Bulk.start(client, job_id)` | `POST /v1/bulk/{id}/start` (credits are held now) | `{:ok, %BulkJob{}}` |
| `Bulk.cancel(client, job_id)` | `DELETE /v1/bulk/{id}` (unused credits return) | `{:ok, %BulkJob{}}` |
| `Bulk.results(client, job_id, filter: nil, columns: nil, escape_formulas: nil, range: nil)` | `GET /v1/bulk/{id}/results` | `{:ok, csv}` |
| `Bulk.results_stream(client, job_id, opts)` | `GET /v1/bulk/{id}/results` | a lazy `Stream` of binaries |
| `Bulk.download(client, job_id, path, resume: true, filter: nil, columns: nil, escape_formulas: nil)` | `GET /v1/bulk/{id}/results` into a file | `{:ok, bytes_in_the_file}` |
| `Bulk.wait(client, job_id, interval: 5_000, timeout: nil, on_progress: nil)` | polls `Bulk.get` | `{:ok, %BulkJob{}}` |

Every function also takes `request_timeout:`, and each has a `!` variant.

- `create`: pass exactly one of `emails:` (a list) or `file:`. A file is sent with its length (never chunked) and
  held in memory once: a binary goes out as it is, iodata, a `{:path, path}` or a stream is read into one binary, so
  a retry resends the same bytes. A plain binary is always the file's content, never a path. `start: false` keeps
  the job in `ready` until you call `start`.
- `results`: `filter` is `"all"`, one status, or a non-empty list of statuses (strings or atoms; `"all"` cannot be
  combined; a name that is not one of the five statuses is refused; for example `["catch_all", "disposable"]` gives
  both); `columns` is `"original"` (default) or `"email_only"`; `escape_formulas` defaults to `true` on the server.
  The CSV is returned unchanged (never parsed). `range: "bytes=0-1048575"` fetches one part; only `filter: "all"` (or
  `valid`, `invalid` or `unknown` alone with `escape_formulas: false`) with `columns: "original"` can be served in
  parts, and any other shape gives an `:invalid_request` error (status = the answer's) instead of the whole file, which
  is dropped unread.
- `results_stream`: the same options; the request starts when the stream is enumerated, and a failure raises
  `EmailValidation.Error`. The timer runs only while the stream waits for data, never while your code handles a
  chunk; halting the stream early closes the connection.
- `download`: streams the CSV into a partial file beside `path`, `<path>.<job id>.<filter>-<columns>-<escaping>.part`
  (e.g. `results.csv.job_7Hq2LmX9cV4bN8tR1zK6wD.all-original-escaped.part`), moves it onto `path` once it is complete
  and returns the file's length. A file already at `path` is replaced only then; a failed or cancelled call leaves it
  as it was. The file at `path` is never read or resumed, so you can reuse one path for several jobs, and a second
  call after a success downloads the file again. With `resume: true` (default), the partial file of this job and
  shape left by a failed call is continued: only the missing end is fetched and appended. Only shapes served in parts
  (as for `range`) resume; any other shape downloads from the start, and its partial file is deleted when the call
  fails. `resume: false` starts the partial file again. An answer that does not continue the partial file gives an
  `:email_validation` error (status 206, `unexpected_response`): call again with `resume: false` to start over. Run
  one download per path at a time. A symbolic link at `path` is followed (its target is replaced) and the file
  keeps its permissions; a directory or other non-file at `path` is an `:invalid_request` error before any request.
  Nothing is written through a link at the partial file's name: a symbolic link, directory or other non-file at its
  name is an `:invalid_request` error (cause `:not_a_regular_file`) before any request, and a partial file with a
  second name (a hard link) or of another user is replaced, never continued. A new partial file is created
  exclusively and made readable only by its owner (`0600`) before any byte is written, and so is a new file at
  `path`. Each step checks it is still the same file (device and inode, one name, length); one replaced meanwhile is
  an `:invalid_request` error (cause `:replaced_during_download`). OTP opens no file with `O_NOFOLLOW`, so a
  continued partial file is opened by name right after a check of that name, and the open file is checked before any
  byte is written. A FIFO put at the name in that instant makes the call wait until something opens it for reading.
  OTP has no `fchmod` either, so a permission change is made by name: a link put at the name in that instant can have
  the change applied to its target. The open file is checked afterwards and the call fails, but only after the
  change. Download into a folder only you can write to. A replaced file at `path` gives the new file its permission
  bits only (no setuid, setgid or sticky bit). The SDK learns its user id once from a file it creates in the system
  temp folder. On Windows there are no owners or permission bits: a partial file is continued without the owner
  check, no device or inode is compared, and it keeps default permissions.
  Leftover `*.part` files of other jobs or options beside `path` can be deleted.
- `wait` returns once the job is `completed`, `failed`, `cancelled` or `expired`, or once it is `ready` with an
  `error_code` (its start was refused, e.g. `insufficient_credits`: buy credits, then call `start`). Check
  `job.status` before downloading. `interval` is at least 1 second (default 5 s, also for `nil`); when `timeout`
  would pass before the next poll, `wait` returns a `:connection` error with code `timeout`.
- A job id is checked locally before any request (`job_` followed by 22 letters and digits); a malformed one gives an
  `:invalid_request` error with status `0`.

`BulkJob` fields: `id`, `status`, `filename`, `total_rows`, `unique_emails`, `duplicates`, `syntax_invalid`,
`local_answered`, `processed`, `credits_reserved`, `credits_charged`, `counts`, `error_code`, `webhook_endpoint_id`,
`created_at`, `started_at`, `finished_at`, `expires_at`; helpers `EmailValidation.BulkJob.terminal?/1` and
`stuck?/1`.

## Handle errors

Every failure of a call is an `%EmailValidation.Error{}` (an exception: returned in `{:error, error}`, raised by the
`!` functions). Match on `kind` or on `code`, never on `message` (it is for people and may change).

```elixir
case EmailValidation.validate(client, "accepted@sandbox.email-validation.org") do
  {:ok, result} ->
    IO.puts(result.status)

  {:error, %EmailValidation.Error{kind: :insufficient_credits}} ->
    IO.puts("Out of credits: buy a pack.")

  {:error, %EmailValidation.Error{code: "key_daily_cap"}} ->
    IO.puts("The key's daily cap is used: wait until 00:00 UTC (the next day) or raise the cap.")

  {:error, %EmailValidation.Error{kind: :rate_limit, retry_after: nil} = error} ->
    IO.puts("Rate limited (#{error.code}) without Retry-After: wait a few seconds, then retry.")

  {:error, %EmailValidation.Error{kind: :rate_limit} = error} ->
    IO.puts("Rate limited (#{error.code}); retry in #{error.retry_after} seconds.")

  {:error, %EmailValidation.Error{kind: :connection} = error} ->
    IO.puts("No answer (#{error.code}).") # connection_error or timeout

  {:error, %EmailValidation.Error{} = error} ->
    IO.puts("#{EmailValidation.Error.kind_name(error)} #{error.status} #{error.code} #{error.request_id}")
end
```

Every error has `kind`, `status` (HTTP status, `0` when no answer arrived or the SDK refused the call before sending),
`code`, `message`, `request_id` (quote it to support), `retry_after` (seconds or `nil`), `headers` (the answer's
response headers, `%{}` without an answer) and `cause` (for a `:connection` error, the transport's reason, such as
`:econnrefused` or a TLS alert). `Exception.message/1` (what an uncaught error prints) shows its kind, status, code
and request id, never the key, the request body or the checked address.

| `kind` | When | Codes |
|---|---|---|
| `:invalid_request` | 400, 411, 413, other 4xx, local checks (status 0), a range answered without 206 | `invalid_request`, `length_required`, `payload_too_large` |
| `:authentication` | 401 | `unauthorized` |
| `:insufficient_credits` | 402 (nothing charged) | `insufficient_credits` |
| `:permission_denied` | 403 | `forbidden`, `forbidden_origin` |
| `:not_found` | 404 | `not_found` |
| `:conflict` | 409 | `conflict` |
| `:rate_limit` | 429 | `rate_limited`, `abuse_throttled`, `key_daily_cap` |
| `:service_unavailable` | 503 | `service_unavailable`, `upstream_capacity` |
| `:server` | 500, other 5xx, any other unexpected status (a 3xx redirect is never followed) | `internal_error` |
| `:connection` | no answer: network failure, attempt timeout, `Bulk.wait` deadline | `connection_error`, `timeout` |
| `:email_validation` (base) | a 2xx answer that is not JSON, a download answer that does not continue its partial file | `unexpected_response` |

`EmailValidation.Error.kind_name/1` gives the cross-language name (`:rate_limit` → `"RateLimitError"`). An answer
without our JSON error envelope (or with an unknown code) has code `unexpected_response`. Argument mistakes (e.g.
`emails:` and `file:` together, an unknown `filter`, a bad `request_timeout`) raise `ArgumentError` before any
request.

## Retries, timeouts and cancellation

- The API's `429` and `503` answers are never charged, so they are retried for every method, honouring `Retry-After`
  (seconds or an HTTP date), up to `max_retries` times, unless the wait would be longer than `max_retry_wait`.
  `key_daily_cap` is never retried (it resets the next day). Without `Retry-After` the wait is exponential with jitter
  (0.25–0.5 s, 0.5–1 s, 1–2 s …, at most 8 s).
- A `429` or `503` of something in between (a proxy, a gateway) does not say whether the API got the request: after it
  only a read, and a list with its `Idempotency-Key`, are sent again. A check sent twice could be charged twice.
  Starting a list again yourself is safe: a list that has begun is returned as it is and charged once, so do not cancel
  it because of such an answer.
- Results are taken only from an answer that says `text/csv`. A web page in its place (a company proxy, the sign-in page
  of a hotel network) is an error that names the status and the type, and an older results file stays as it was. If you
  put an HTTP client of your own into the SDK, it has to pass the answer's `Content-Type` on: without it, results are
  refused.
- Network failures and timeouts are retried only for `GET` requests and `Bulk.create`. A validation, bulk start or
  cancel that reached the service may already have been charged or applied, so it is never sent again, neither by the
  SDK nor by the built-in transport (it never resends anything by itself). A results download is not retried once its
  answer has started (call `Bulk.download/4` again to resume its partial file). An answer cut short (the connection
  closes before the announced `content-length` or the last chunk) is a `:connection` error `connection_error`, never a
  complete result.
- `Bulk.create` sends an `Idempotency-Key`, the same on every attempt of one call, so a list whose answer was lost is
  sent again and still makes one job, charged once. That key is random and ends with the call. **If your program may
  run twice** (a cron job, a queue, a restart), pass your own `idempotency_key`, the same for the same list, such as
  the SHA-256 of the file: within 24 hours the API answers with the first job, also when that one failed or was
  canceled. The API does not compare the content: another list of the same size under the same key gets the first job.
  The same key with another size, type or option is a `:conflict` error. A conflict with a `Retry-After` means the
  first upload is still being stored: look for its job before you send the list without that key.
- A `Bulk.create` that still ends in a `:connection` error (`timeout` or `connection_error`), or that is cancelled,
  may have created the job: the service can receive the whole list after the SDK stopped waiting, and unless you
  passed `start: false` that job runs and is charged. Call it again with the same key of your own. Without one, before
  you upload the list again, look for the job under **Bulk lists** in the dashboard (jobs created through the API are
  listed there too, as "Untitled list" with their upload time). A webhook cannot tell you: a job created through the
  API sends `bulk.completed` / `bulk.failed` only to the endpoint you passed as `webhook_endpoint_id`, and only when
  the job ends.
- Nothing else is retried (`500`, `502`, `504` and other errors are returned at once).
- `timeout` bounds each attempt, not the whole call: the whole attempt for JSON calls, an idle timeout for transfers
  (uploads of a file, results and downloads), with no cap on a transfer that keeps moving. Your code may take as long
  as it needs with each streamed chunk: the timer runs only while the SDK waits for data. `request_timeout:` changes
  the bound for one call.
- Cancellation is the Elixir way: run the call in a process and stop it (`Task.shutdown/2`, a supervisor's
  shutdown, a killed caller). Each attempt runs in a short-lived process linked to the caller, so stopping the caller
  stops the request at once (its connection closes), during a request, a retry wait or a `Bulk.wait` poll, and
  nothing more is sent. The `aborted` code is not used: a cancelled call has no caller left to return to.
- Redirects are never followed, so the `Authorization` header never travels to another host.

## Verify webhooks

Deliveries are signed with the [Standard Webhooks](https://www.standardwebhooks.com/) scheme. Pass the raw body (before
any JSON parsing), the request headers and the endpoint's secret:

```elixir
# Phoenix / Plug: read the raw body yourself (before Plug.Parsers), in full (at most 1 MB)
case Plug.Conn.read_body(conn, length: 1_048_576) do
  {:ok, payload, conn} ->
    case EmailValidation.verify_webhook(payload, conn.req_headers, System.fetch_env!("EV_WEBHOOK_SECRET")) do
      {:ok, %EmailValidation.WebhookEvent{type: type, data: data}} when type in ["bulk.completed", "bulk.failed"] ->
        IO.puts("#{data.job_id}: #{data.status}")

      {:ok, %EmailValidation.WebhookEvent{type: "credits.low", data: data}} ->
        IO.puts("Balance #{data.balance} is under #{data.threshold}")

      {:ok, %EmailValidation.WebhookEvent{type: "credits.expiring", data: data}} ->
        IO.puts("#{data.credits} credits expire at #{data.expires_at}")

      {:ok, %EmailValidation.WebhookEvent{type: "webhook.test", data: data}} ->
        IO.puts("Test from endpoint #{data.endpoint_id}")

      {:ok, _newer_event} ->
        :ok

      {:error, %EmailValidation.WebhookVerificationError{message: message}} ->
        IO.puts("Refused (answer 400): #{message}")
    end

  {:more, _partial, _conn} ->
    IO.puts("Refused (answer 413): body too large")

  {:error, reason} ->
    IO.puts("Could not read the body: #{inspect(reason)}")
end
```

- Headers: Plug's `conn.req_headers` (or the `conn` itself), any list of `{name, value}` pairs, or a map of name to
  a string or a list of strings; names match in any case, several values of one name are joined with a space, and
  signatures a proxy joined with `, ` still verify.
- Failures return `{:error, %EmailValidation.WebhookVerificationError{}}` (missing headers, a timestamp outside
  `tolerance:` seconds (default 300), an invalid secret, no matching signature or a body that is not JSON); its
  `reason` is an atom such as `:no_matching_signature`. Answer `400` then. `verify!/4` raises it instead.
- Deduplicate on the `webhook-id` header (retries reuse it) and answer `2xx` quickly; do slow work afterwards.
- `webhook.test` events come from "Send test" in the dashboard.
- `EmailValidation.sign_webhook(msg_id, timestamp, payload, secret)` returns a `v1,<base64>` signature, to test your
  endpoint locally. Both are also available as `EmailValidation.Webhooks.verify/4` and `sign/4`; `now:` is
  injectable for tests.

## Constants

```elixir
EmailValidation.statuses() # ["valid", "invalid", "catch_all", "unknown", "disposable"]
EmailValidation.reasons() # all 31 reasons, grouped by status in reasons_by_status/0
EmailValidation.reasons_by_status()["catch_all"] # ["catch_all", "role_catch_all", "forwarding_domain"]
EmailValidation.reason_info()["catch_all"] # %{status: "catch_all", action: "send_with_caution"}
EmailValidation.actions() # ["send", "send_with_caution", "remove", "retry_later"]
EmailValidation.smtp_providers() # ["google", "microsoft", ..., "other"]
EmailValidation.bulk_job_statuses() # ["analyzing", "ready", ..., "expired"]
EmailValidation.terminal_bulk_job_statuses() # ["completed", "failed", "cancelled", "expired"]
EmailValidation.bulk_job_error_codes() # %{"invalid_csv" => "failed", ..., "insufficient_credits" => "ready", ...}
EmailValidation.error_codes() # the 15 API error codes, in the API's order
EmailValidation.client_error_codes() # ["connection_error", "timeout", "unexpected_response", "aborted"]
EmailValidation.webhook_events() # ["bulk.completed", "bulk.failed", "credits.low", ...]
EmailValidation.default_base_url() # "https://api.email-validation.org"
EmailValidation.eu_base_url() # "https://api-eu.email-validation.org" (EU data residency)
EmailValidation.sandbox_domain() # "sandbox.email-validation.org"
EmailValidation.default_webhook_tolerance() # 300
EmailValidation.status?("valid") # true
EmailValidation.reason?("catch_all") # true
EmailValidation.sandbox_address("no_mailbox") # "no_mailbox@sandbox.email-validation.org"
EmailValidation.version() # "1.0.2"
```

The same lists are in `EmailValidation.Vocabulary`.

## Bring your own HTTP client

The client talks to a transport: a module implementing the `EmailValidation.Transport` behaviour, passed as
`transport: MyTransport` or `transport: {MyTransport, opts}`. Its `request(request, on_head, opts)` returns
`{:ok, %EmailValidation.Transport.Response{status:, headers:, body:}}`, or
`{:error, %EmailValidation.Transport.Error{reason: :timeout | :connection}}` when no answer arrived. `request` has
`method`, `url`, `headers` (lower-case names), `body` (a binary or `nil`; send it with a `content-length`), `timeout`
(milliseconds per attempt) and `transfer` (true for a file upload or a results download, where `timeout` is an idle
timeout). The default is `EmailValidation.Transport.HTTP` (OTP's `:ssl` and `:gen_tcp`, keep-alive, TLS verified
against the system CA store; pass `transport: {EmailValidation.Transport.HTTP, cacerts: ders}` to trust another CA).
It does not use HTTP proxies.

```elixir
defmodule MyApp.LoggingTransport do
  @behaviour EmailValidation.Transport

  @impl true
  def request(request, on_head, opts) do
    started = System.monotonic_time(:millisecond)
    result = EmailValidation.Transport.HTTP.request(request, on_head, opts)
    elapsed = System.monotonic_time(:millisecond) - started

    case result do
      {:ok, response} -> IO.puts(:stderr, "#{request.method} #{request.url} -> #{response.status} in #{elapsed} ms")
      {:error, error} -> IO.puts(:stderr, "#{request.method} #{request.url} -> #{error.reason} in #{elapsed} ms")
    end

    result
  end
end

client = EmailValidation.Client.new(api_key: System.fetch_env!("EV_API_KEY"), transport: MyApp.LoggingTransport)
```

Streaming is optional: when `on_head` is a function, call it with `(status, headers)` once the response head arrives;
it answers `:buffer` (read the body as usual), `{:stream, sink}` (pass each body chunk to `sink.(chunk)` and return a
response with an empty body) or `:discard` (close the connection without reading the body). A transport that ignores
`on_head` still works (the body is handed over in one piece). `inspect(request)` never shows the headers or the body.

The client bounds a transport you pass itself, even if it ignores `request.timeout`: each attempt runs in a
short-lived process, and when the answer (or for a transfer, the next chunk) does not arrive in time, that process is
killed and the call returns a `:connection` error `timeout`. A transport may call
`EmailValidation.Transport.report_progress/0` after each piece of an upload it sends, so a slow but moving upload is
not cut; without it, an upload gets `timeout` plus its size at 128 KiB/s.

Three rules keep a transport from returning wrong data, charging twice or cutting a transfer:

- Never reuse a connection whose answer was not read to the end (after an error, an interrupted read, or the process
  being killed): close it. A pool that lives in another process must notice when the requesting process dies and
  drop that connection (check that yours does), or the next call reads the previous call's late answer, the result
  of another address.
- Do not cap the whole exchange with a total timeout in your HTTP client: it would cut a slow but progressing 100 MB
  upload or download. The client already bounds every attempt, by `timeout` for JSON calls and as an idle timeout for
  transfers.
- Never retry a request yourself, and turn off your HTTP library's own retries (Req's `retry:` must be `false`;
  OTP's `:httpc` resends a request when a kept-alive connection closes before the answer, so do not use it for
  non-GET requests): the client's retry rules decide what may be sent again. A validation, bulk upload, start or
  cancel that reached the service may already have been charged or applied.

## Privacy

The API key is sent only in the `Authorization` header. It never appears in a URL, in an error, or in the `inspect`
output of the client or a request; the client keeps it inside a function, so even the raw term printer of a crash report (`~p`) shows no key in the client
struct. Request bodies (the checked addresses) are not shown either. The SDK writes nothing to
stdout, stderr or the log (TLS alerts included) and has no telemetry.

## Licence

MIT, see `LICENSE`.
