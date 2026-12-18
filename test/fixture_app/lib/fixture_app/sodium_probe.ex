defmodule FixtureApp.SodiumProbe do
  @moduledoc """
  Minimal NIF that dynamically loads `libsodium.so` via `dlopen(3)` and invokes
  `sodium_version_string()` to prove `extraLibs` shared libraries load and run
  under Nix `glibc` inside the shell-less container.
  """

  @on_load :load_nif

  def load_nif do
    path =
      :fixture_app
      |> :code.priv_dir()
      |> Path.join("sodium_probe")
      |> String.to_charlist()

    case :erlang.load_nif(path, 0) do
      :ok -> :ok
      {:error, {:reload, _}} -> :ok
      {:error, _reason} -> :ok
    end
  end

  def load_libsodium_version do
    {:error, ~c"sodium_probe NIF not loaded"}
  end
end
