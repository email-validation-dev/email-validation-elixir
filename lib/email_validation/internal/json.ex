defmodule EmailValidation.Internal.Json do
  @moduledoc false
  # `JSON.decode/1` with `{:error, reason}` for every body it cannot read, on every supported runtime.

  def decode(body, reader \\ &JSON.decode/1) do
    reader.(body)
  rescue
    error in [ArgumentError, SystemLimitError] -> {:error, error.__struct__}
  end
end
