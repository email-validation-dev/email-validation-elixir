defmodule EmailValidation.Internal.RetryAfter do
  @moduledoc false
  # `Retry-After`: ASCII digits are seconds; otherwise an HTTP date (IMF-fixdate, RFC 850 or asctime;
  # a date without a zone is UTC) gives max(0, ceil(date - now)); anything else is nil. Never raises.

  @months %{
    "Jan" => 1,
    "Feb" => 2,
    "Mar" => 3,
    "Apr" => 4,
    "May" => 5,
    "Jun" => 6,
    "Jul" => 7,
    "Aug" => 8,
    "Sep" => 9,
    "Oct" => 10,
    "Nov" => 11,
    "Dec" => 12
  }

  @short_days ~w(Mon Tue Wed Thu Fri Sat Sun)
  @long_days ~w(Monday Tuesday Wednesday Thursday Friday Saturday Sunday)

  # Sun, 06 Nov 1994 08:49:37 GMT
  @imf ~r/\A([A-Z][a-z]{2}), ([0-9]{2}) ([A-Z][a-z]{2}) ([0-9]{4}) ([0-9]{2}):([0-9]{2}):([0-9]{2}) GMT\z/
  # Sunday, 06-Nov-94 08:49:37 GMT
  @rfc850 ~r/\A([A-Z][a-z]+), ([0-9]{2})-([A-Z][a-z]{2})-([0-9]{2}) ([0-9]{2}):([0-9]{2}):([0-9]{2}) GMT\z/
  # Sun Nov  6 08:49:37 1994
  @asctime ~r/\A([A-Z][a-z]{2}) ([A-Z][a-z]{2}) ([ 0-9][0-9]) ([0-9]{2}):([0-9]{2}):([0-9]{2}) ([0-9]{4})\z/

  @spec parse(String.t() | nil, DateTime.t()) :: non_neg_integer() | nil
  def parse(nil, _now), do: nil

  def parse(value, now) when is_binary(value) do
    value = value |> String.trim_leading(" ") |> String.trim_trailing(" ")

    cond do
      value != "" and digits?(value) -> String.to_integer(value)
      true -> date_seconds(value, now)
    end
  rescue
    _ -> nil
  end

  def parse(_value, _now), do: nil

  defp digits?(value), do: value |> :binary.bin_to_list() |> Enum.all?(&(&1 in ?0..?9))

  defp date_seconds(value, now) do
    case http_date(value, now) do
      {:ok, at} ->
        micros = DateTime.diff(at, now, :microsecond)
        max(0, ceil_div(micros, 1_000_000))

      :error ->
        nil
    end
  end

  defp ceil_div(a, b) when a > 0, do: div(a + b - 1, b)
  defp ceil_div(a, b), do: -div(-a, b)

  defp http_date(value, now) do
    cond do
      match = Regex.run(@imf, value, capture: :all_but_first) ->
        [day_name, day, month, year, h, m, s] = match
        build(day_name in @short_days, year, month, day, h, m, s)

      match = Regex.run(@rfc850, value, capture: :all_but_first) ->
        [day_name, day, month, yy, h, m, s] = match
        build(day_name in @long_days, two_digit_year(String.to_integer(yy), now), month, day, h, m, s)

      match = Regex.run(@asctime, value, capture: :all_but_first) ->
        [day_name, month, day, h, m, s, year] = match
        build(day_name in @short_days, year, month, String.trim_leading(day), h, m, s)

      true ->
        :error
    end
  end

  # RFC 9110 §5.6.7: a two-digit year more than 50 years in the future is in the past century.
  defp two_digit_year(yy, now) do
    century = div(now.year, 100) * 100
    year = century + yy
    if year > now.year + 50, do: year - 100, else: year
  end

  defp build(false, _year, _month, _day, _h, _m, _s), do: :error

  defp build(true, year, month, day, h, m, s) do
    with {:ok, month} <- Map.fetch(@months, month),
         {:ok, date} <- Date.new(int(year), month, int(day)),
         {:ok, time} <- Time.new(int(h), int(m), int(s)) do
      DateTime.new(date, time, "Etc/UTC")
    else
      _ -> :error
    end
  end

  defp int(value) when is_integer(value), do: value
  defp int(value), do: String.to_integer(value)
end
