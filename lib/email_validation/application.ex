defmodule EmailValidation.Application do
  @moduledoc false
  # Starts the built-in transport's keep-alive pool. Without it (the application not started), the transport opens a
  # fresh connection per request and closes it after the answer.

  use Application

  @impl true
  def start(_type, _args) do
    children = [EmailValidation.Transport.HTTP.Pool]
    Supervisor.start_link(children, strategy: :one_for_one, name: EmailValidation.Supervisor)
  end
end
