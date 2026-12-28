defmodule EmailValidation.Transport.HTTP do
  @moduledoc """
  The default transport: HTTP/1.1 on OTP's `:ssl` and `:gen_tcp`, no dependencies.

    * TLS always verifies the server: `verify: :verify_peer` against the operating system's CA store
      (`:public_key.cacerts_get/0`), the host name checked with the HTTPS rules, SNI sent. `tls_options/2` returns
      the options it uses.
    * Redirects are never followed (a 3xx is returned as it is, so the `Authorization` header never travels to
      another host).
    * Keep-alive: an answer read to the end leaves its connection in a small pool (at most 8 idle per host, each
      reused for 15 seconds at most, checked to be still open before reuse); any other connection is closed.
    * Nothing is ever resent by the transport itself: the client's retry rules are the only place a request is
      repeated. (OTP's `:httpc` resends a request when a kept-alive connection closes before the answer, which can
      charge a validation twice; this transport is why the SDK does not use it.)
    * Bodies are sent with a `content-length` (never chunked), in 64 KiB pieces, reporting progress to the client
      so a slow but moving upload is never cut.

  Options (`transport: {EmailValidation.Transport.HTTP, opts}`):

    * `:cacerts`: a list of DER-encoded CA certificates to trust instead of the system store (e.g. a corporate
      TLS-inspecting proxy's root); `:cacertfile`: the same as a PEM file path.
    * `:pool`: `false` opens a fresh connection for every request.

  HTTP proxies are not supported by this transport; bring your own (see `EmailValidation.Transport`).
  """

  @behaviour EmailValidation.Transport

  alias EmailValidation.Internal.Attempt
  alias EmailValidation.Transport
  alias EmailValidation.Transport.{Error, Request, Response}
  alias EmailValidation.Transport.HTTP.Pool

  @slice 64 * 1024
  @max_head 64 * 1024
  @max_line 8 * 1024

  @impl true
  def request(%Request{} = request, on_head, opts) do
    uri = URI.parse(request.url)
    # the trust options are part of the key: a connection verified against one CA list never serves another
    key = {uri.scheme, uri.host, uri.port, :erlang.phash2(Keyword.take(opts, [:cacerts, :cacertfile]))}
    pool? = Keyword.get(opts, :pool, true)

    with {:ok, conn} <- open(key, uri, request, opts, pool?) do
      try do
        exchange(conn, key, uri, request, on_head, pool?)
      catch
        {__MODULE__, %Error{} = error} ->
          Pool.close(conn)
          {:error, error}
      end
    end
  end

  @doc """
  The TLS options used for `host`: peer verification against the system CA store (or the `:cacerts` /
  `:cacertfile` option), the HTTPS host name check and SNI.
  """
  @spec tls_options(String.t(), keyword()) :: keyword()
  def tls_options(host, opts \\ []) do
    trust =
      cond do
        is_list(opts[:cacerts]) -> [cacerts: opts[:cacerts]]
        is_binary(opts[:cacertfile]) -> [cacertfile: String.to_charlist(opts[:cacertfile])]
        true -> [cacerts: :public_key.cacerts_get()]
      end

    # SNI names the host; an IP address gets none, and is then checked against the certificate's IP entries.
    # (`server_name_indication: :disable` would turn the host name check off as well: never set it.)
    sni = if ip_address(host), do: [], else: [server_name_indication: String.to_charlist(host)]

    [
      verify: :verify_peer,
      depth: 10,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)],
      versions: [:"tlsv1.3", :"tlsv1.2"],
      # the SDK writes nothing to the log: a failed handshake is the error's cause instead
      log_level: :none
    ] ++ sni ++ trust
  end

  # --- connections ----------------------------------------------------------------------------------------------

  defp open(key, uri, request, opts, pool?) do
    case pool? && Pool.checkout(key) do
      {:ok, conn} ->
        if alive?(conn) do
          {:ok, conn}
        else
          Pool.close(conn)
          connect(uri, request, opts)
        end

      _ ->
        connect(uri, request, opts)
    end
  end

  # An idle connection the server closed (or that holds unread bytes) is not reused.
  defp alive?({module, socket}) do
    module.recv(socket, 0, 0) == {:error, :timeout}
  end

  defp connect(uri, request, opts) do
    address =
      case ip_address(uri.host) do
        nil -> String.to_charlist(uri.host)
        ip -> ip
      end

    family = if is_tuple(address) and tuple_size(address) == 8, do: [:inet6], else: []

    socket_opts =
      [:binary, active: false, packet: :raw, nodelay: true, send_timeout: send_timeout(request)] ++ family

    result =
      case uri.scheme do
        "https" -> tls_connect(address, uri, socket_opts, request.timeout, opts)
        "http" -> address |> :gen_tcp.connect(uri.port, socket_opts, request.timeout) |> tag(:gen_tcp)
      end

    case result do
      {:ok, _conn} = ok -> ok
      {:error, :timeout} -> {:error, Error.timeout(:connect)}
      {:error, reason} -> {:error, Error.connection(reason)}
    end
  end

  # A missing or unreadable CA store is a connection error (with its reason), never a crash.
  defp tls_connect(address, uri, socket_opts, timeout, opts) do
    tls = tls_options(uri.host, opts)
    address |> :ssl.connect(uri.port, socket_opts ++ tls, timeout) |> tag(:ssl)
  rescue
    error -> {:error, {:tls_setup, Exception.message(error)}}
  end

  defp tag({:ok, socket}, module), do: {:ok, {module, socket}}
  defp tag(error, _module), do: error

  defp ip_address(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, ip} -> ip
      _ -> nil
    end
  end

  defp send_timeout(request), do: request.timeout + Attempt.drain(body_size(request))

  defp body_size(%Request{body: body}) when is_binary(body), do: byte_size(body)
  defp body_size(_request), do: 0

  # --- one exchange ---------------------------------------------------------------------------------------------

  defp exchange({module, socket} = conn, key, uri, request, on_head, pool?) do
    _ = setopts(conn, send_timeout: send_timeout(request))
    send_request(conn, uri, request)

    # After the last byte of an upload, the kernel may still be sending it: the head wait gets the drain allowance.
    head_timeout = request.timeout + Attempt.drain(body_size(request))
    {version, status, headers, buffer} = read_head(conn, "", head_timeout)

    decision = if on_head, do: on_head.(status, headers), else: :buffer
    framing = framing(status, headers)

    case decision do
      :discard ->
        module.close(socket)
        {:ok, %Response{status: status, headers: headers, body: ""}}

      decision ->
        sink =
          case decision do
            {:stream, fun} when is_function(fun, 1) -> fun
            _ -> nil
          end

        # Streamed to a sink, the body is read ahead of the caller's demand: that read waits without a timer here
        # (the client bounds each read the caller waits for, and stops this process when it gives up), so a pause of
        # the server while the caller handles a chunk never fails the stream.
        body_timeout = if sink, do: :infinity, else: request.timeout
        {body, leftover} = read_body(conn, framing, buffer, body_timeout, sink)

        if pool? and leftover == "" and reusable?(version, headers, framing) do
          Pool.checkin(key, conn)
        else
          module.close(socket)
        end

        {:ok, %Response{status: status, headers: headers, body: body}}
    end
  end

  defp setopts({:gen_tcp, socket}, opts), do: :inet.setopts(socket, opts)
  defp setopts({:ssl, socket}, opts), do: :ssl.setopts(socket, opts)

  defp send_request(conn, uri, request) do
    target = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")

    length =
      cond do
        is_binary(request.body) -> [{"content-length", Integer.to_string(byte_size(request.body))}]
        request.method in ["POST", "PUT", "PATCH"] -> [{"content-length", "0"}]
        true -> []
      end

    head = [
      request.method,
      " ",
      target,
      " HTTP/1.1\r\nhost: ",
      host_header(uri),
      "\r\n",
      Enum.map(request.headers ++ length, fn {name, value} -> [name, ": ", value, "\r\n"] end),
      "\r\n"
    ]

    body = request.body || ""

    if byte_size(body) <= @slice do
      write!(conn, [head, body])
    else
      write!(conn, head)
      write_slices!(conn, body, 0)
    end
  end

  defp write_slices!(conn, body, offset) when offset < byte_size(body) do
    size = min(@slice, byte_size(body) - offset)
    write!(conn, :binary.part(body, offset, size))
    Transport.report_progress()
    write_slices!(conn, body, offset + size)
  end

  defp write_slices!(_conn, _body, _offset), do: :ok

  defp write!({module, socket}, data) do
    case module.send(socket, data) do
      :ok -> :ok
      {:error, :timeout} -> fail!(Error.timeout(:send))
      {:error, {:timeout, _}} -> fail!(Error.timeout(:send))
      {:error, reason} -> fail!(Error.connection(reason))
    end
  end

  defp host_header(%URI{host: host, port: port, scheme: scheme}) do
    host = if String.contains?(host, ":"), do: "[" <> host <> "]", else: host
    default = (scheme == "https" and port == 443) or (scheme == "http" and port == 80)
    if default, do: host, else: host <> ":" <> Integer.to_string(port)
  end

  # --- reading the answer ---------------------------------------------------------------------------------------

  defp read_head(conn, buffer, timeout) do
    case :erlang.decode_packet(:http_bin, buffer, line_length: @max_line) do
      {:ok, {:http_response, version, status, _reason}, rest} ->
        {headers, rest} = read_headers(conn, rest, timeout, [])

        # an informational answer (100 Continue, 103 Early Hints) is followed by the real one
        if status in 100..199 and status != 101,
          do: read_head(conn, rest, timeout),
          else: {version, status, headers, rest}

      {:more, _} ->
        if byte_size(buffer) > @max_head, do: fail!(Error.connection(:head_too_large))
        read_head(conn, buffer <> recv!(conn, timeout), timeout)

      _other ->
        fail!(Error.connection(:bad_response))
    end
  end

  defp read_headers(conn, buffer, timeout, acc) do
    case :erlang.decode_packet(:httph_bin, buffer, line_length: @max_line) do
      {:ok, {:http_header, _, name, _, value}, rest} ->
        read_headers(conn, rest, timeout, [{header_name(name), value} | acc])

      {:ok, :http_eoh, rest} ->
        {Enum.reverse(acc), rest}

      {:more, _} ->
        if byte_size(buffer) > @max_head, do: fail!(Error.connection(:head_too_large))
        read_headers(conn, buffer <> recv!(conn, timeout), timeout, acc)

      _other ->
        fail!(Error.connection(:bad_response))
    end
  end

  defp header_name(name) when is_atom(name), do: name |> Atom.to_string() |> String.downcase()
  defp header_name(name), do: String.downcase(name)

  defp framing(status, headers) do
    encoding = headers |> values("transfer-encoding") |> Enum.join(",") |> String.downcase()
    lengths = values(headers, "content-length")

    cond do
      status in 100..199 or status in [204, 304] -> {:length, 0}
      String.contains?(encoding, "chunked") -> :chunked
      lengths != [] -> {:length, content_length!(lengths)}
      true -> :close
    end
  end

  defp content_length!(lengths) do
    case lengths |> Enum.flat_map(&String.split(&1, ",")) |> Enum.map(&String.trim/1) |> Enum.uniq() do
      [value] ->
        case Integer.parse(value) do
          {length, ""} when length >= 0 -> length
          _ -> fail!(Error.connection(:bad_content_length))
        end

      _ ->
        fail!(Error.connection(:bad_content_length))
    end
  end

  defp values(headers, name), do: for({^name, value} <- headers, do: value)

  defp reusable?(version, headers, framing) do
    connection = headers |> values("connection") |> Enum.join(",") |> String.downcase()
    version == {1, 1} and framing != :close and not String.contains?(connection, "close")
  end

  # Reads the body per its framing. With a sink, each chunk goes to it and the body returned is "". Returns
  # {body, leftover}; a body cut short (the connection closed early) fails with a connection error.
  defp read_body(conn, framing, buffer, timeout, sink) do
    {acc, leftover} =
      case framing do
        {:length, length} -> read_length(conn, buffer, length, timeout, sink, [])
        :chunked -> read_chunked(conn, buffer, timeout, sink, [])
        :close -> read_until_close(conn, buffer, timeout, sink, [])
      end

    {IO.iodata_to_binary(acc), leftover}
  end

  defp emit(nil, chunk, acc), do: [acc | chunk]

  defp emit(sink, chunk, acc) do
    if chunk != "", do: sink.(chunk)
    acc
  end

  defp read_length(_conn, buffer, 0, _timeout, _sink, acc), do: {acc, buffer}

  defp read_length(conn, "", remaining, timeout, sink, acc) do
    read_length(conn, recv!(conn, timeout), remaining, timeout, sink, acc)
  end

  defp read_length(conn, buffer, remaining, timeout, sink, acc) do
    take = min(byte_size(buffer), remaining)
    chunk = :binary.part(buffer, 0, take)
    rest = :binary.part(buffer, take, byte_size(buffer) - take)
    acc = emit(sink, chunk, acc)
    read_length(conn, rest, remaining - take, timeout, sink, acc)
  end

  defp read_until_close(conn, buffer, timeout, sink, acc) do
    acc = emit(sink, buffer, acc)

    case recv(conn, timeout) do
      {:ok, data} -> read_until_close(conn, data, timeout, sink, acc)
      :closed -> {acc, ""}
    end
  end

  defp read_chunked(conn, buffer, timeout, sink, acc) do
    {line, rest} = read_line(conn, buffer, timeout)

    size =
      case line |> String.split(";", parts: 2) |> hd() |> String.trim() |> Integer.parse(16) do
        {size, ""} when size >= 0 -> size
        _ -> fail!(Error.connection(:bad_chunk))
      end

    if size == 0 do
      {acc, read_trailers(conn, rest, timeout)}
    else
      {acc, rest} = read_length(conn, rest, size, timeout, sink, acc)

      # chunk data must end with CRLF; anything else is a broken answer (never a MatchError quoting the body)
      case read_line(conn, rest, timeout) do
        {"", rest} -> read_chunked(conn, rest, timeout, sink, acc)
        {_garbage, _rest} -> fail!(Error.connection(:bad_chunk))
      end
    end
  end

  defp read_trailers(conn, buffer, timeout) do
    case read_line(conn, buffer, timeout) do
      {"", rest} -> rest
      {_trailer, rest} -> read_trailers(conn, rest, timeout)
    end
  end

  defp read_line(conn, buffer, timeout) do
    case :binary.split(buffer, "\r\n") do
      [line, rest] ->
        {line, rest}

      [_partial] ->
        if byte_size(buffer) > @max_line, do: fail!(Error.connection(:bad_chunk))
        read_line(conn, buffer <> recv!(conn, timeout), timeout)
    end
  end

  defp recv!(conn, timeout) do
    case recv(conn, timeout) do
      {:ok, data} -> data
      :closed -> fail!(Error.connection(:closed))
    end
  end

  defp recv({module, socket}, timeout) do
    case module.recv(socket, 0, timeout) do
      {:ok, data} ->
        Transport.report_progress()
        {:ok, data}

      {:error, :closed} ->
        :closed

      {:error, :timeout} ->
        fail!(Error.timeout(:recv))

      {:error, reason} ->
        fail!(Error.connection(reason))
    end
  end

  defp fail!(error), do: throw({__MODULE__, error})
end
