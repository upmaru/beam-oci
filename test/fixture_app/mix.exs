defmodule FixtureApp.MixProject do
  use Mix.Project

  def project do
    [
      app: :fixture_app,
      version: "0.1.0",
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: releases()
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto, :public_key, :ssl],
      mod: {FixtureApp.Application, []}
    ]
  end

  defp deps do
    [
      {:hako, path: "../..", runtime: false}
    ]
  end

  defp releases do
    [
      fixture_app: [
        include_executables_for: [],
        steps: [:assemble, &Hako.step/1],
        hako: [
          pre_start: ["FixtureApp.Release.pre_start()"],
          healthcheck: [
            host: "127.0.0.1",
            port: 4000,
            path: "/health",
            timeout_ms: 3000
          ],
          strict_shellless: true
        ]
      ]
    ]
  end
end
