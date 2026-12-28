defmodule EmailValidation.MixProject do
  use Mix.Project

  @version "1.0.0"

  def project do
    [
      app: :email_validation_sdk,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: false,
      deps: [],
      elixirc_paths: elixirc_paths(Mix.env()),
      description:
        "Official Elixir client for the email-validation.org API: validate addresses, bulk jobs, credits, usage, " <>
          "service status and webhook verification.",
      package: package(),
      docs: [main: "readme", extras: ["README.md", "CHANGELOG.md"]]
    ]
  end

  # Standard library only: OTP's ssl (TLS), public_key (the system CA store, host name checks) and crypto (HMAC).
  def application do
    [
      mod: {EmailValidation.Application, []},
      extra_applications: [:ssl, :public_key, :crypto]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp package do
    [
      licenses: ["MIT"],
      maintainers: ["email-validation.org <support@email-validation.org>"],
      links: %{
        "Documentation" => "https://email-validation.org/docs/sdks/elixir/",
        "Source" => "https://github.com/email-validation-dev/email-validation-elixir"
      },
      files: ~w(lib mix.exs README.md CHANGELOG.md LICENSE .formatter.exs)
    ]
  end
end
