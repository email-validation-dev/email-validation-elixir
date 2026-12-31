# Changelog

All notable changes to the Elixir SDK. The format follows [Keep a Changelog](https://keepachangelog.com/) and the
package uses [Semantic Versioning](https://semver.org/).

## [1.0.2] - 2026-12-31

### Security

- Security fixes. Please update to 1.0.2.

## [1.0.1] - 2026-12-31

### Fixed

- The README's bulk example raises an error when the job did not complete; before, it ended without a word. Only the
  version number changes in the code.

## [1.0.0] - 2026-12-28

First release, with the same behaviour as the other official SDKs for retries, timeouts, errors, bulk transfers and
webhooks.

### Added

- `EmailValidation.Client.new/1` with `api_key`, `base_url` (`EmailValidation.eu_base_url/0` for EU data residency),
  `timeout` (per attempt, milliseconds or a `Duration`), `max_retries`, `max_retry_wait` and `transport`; every call
  takes `request_timeout:`.
- `EmailValidation.validate/3`, `credits/2`, `usage/2`, `status/2`, each returning `{:ok, value}` or
  `{:error, %EmailValidation.Error{}}`, with `!` variants.
- `EmailValidation.Bulk`: `create/2` (a list, or a file as content, iodata, `{:path, path}` or a stream), `get/3`,
  `start/3`, `cancel/3`, `results/3`, `results_stream/3` (a lazy stream with a per-read idle bound), `download/4` (to a
  file, resumable) and `wait/3`.
- `EmailValidation.Webhooks.verify/4` and `sign/4` (Standard Webhooks, constant-time compare, strict base64; Plug
  headers, pair lists and maps).
- Result structs in the API's field order (`JSON.encode!/1` gives back the API's JSON); unknown values kept as raw
  strings, `counts` kept with every key received.
- One error struct with a `kind`; retries for our 429 and 503 on every method (never `key_daily_cap`), network failures
  retried for GET only; `Retry-After` seconds and HTTP dates.
- `Bulk.create/2` sends an `Idempotency-Key`, the same on every attempt of one call, so a list sent again after a lost
  answer makes one job and is charged once. It is retried after a network failure or a timeout, and after a `409`
  with `Retry-After` (the first upload is still being stored). `:idempotency_key` sets your own key, for a program
  that may run twice.
- A built-in transport on OTP's `:ssl` and `:gen_tcp`: TLS verified against the system CA store with the host name
  checked, redirects never followed, keep-alive, nothing resent by the transport itself, uploads sent with their length.
  Every attempt runs in a linked process the SDK bounds and stops, with any transport.
- No dependencies.

### Fixed

- `Bulk.download/4` no longer appends to, or returns, a file of another job at `path`. It downloads into the partial
  file `<path>.<job id>.<shape>.part` (`<shape>` names the filter, the columns and the formula escaping of the request)
  and moves it onto `path` when complete.
  - A file at `path` is replaced only then, and a second call downloads again.
  - `resume: true` continues only that partial file.
  - A partial file of a shape that cannot be resumed starts over instead of raising `ArgumentError`.
  - A resume that the API answered with the whole file (`200`) writes it.
  - The replaced file keeps its permission bits. A symbolic link at `path` is followed (its target is replaced).
  - A directory, FIFO or device at `path` is an `:invalid_request` error before any request.
- A `base_url` that names no host (`"https://"`, `"https:///v1"`), a port past 65535, or a query or fragment raises
  `ArgumentError` when the client is created, instead of every call failing later (`FunctionClauseError`, or a request
  path inside the query).
- Besides the forms above, these raise `ArgumentError` when the client is created: a `base_url` whose host is `[::]`,
  only dots, a backslash right after `://` (`https://\v1`), a bad percent escape (`%`, `%2`, `%zz`), or a
  percent-encoded dot or space. So does a host that holds an ASCII space or control character (a tab, NUL, a trailing
  newline). The error never quotes the key.
