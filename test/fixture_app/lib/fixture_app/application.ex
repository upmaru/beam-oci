defmodule FixtureApp.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    port = Application.fetch_env!(:fixture_app, :port)

    children = [
      {FixtureApp.Server, port}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: FixtureApp.Supervisor)
  end
end
