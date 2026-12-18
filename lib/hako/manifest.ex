defmodule Hako.Manifest do
  @moduledoc """
  Validation and serialization for `releases/<vsn>/hako.json`.

  The manifest schema (`schema_version: 1`) defines the contract between the
  `Hako.step/1` Mix release hook and the `/bin/hako` PID 1 launcher.
  """

  alias Hako.JSON

  @schema_version 1

  @allowed_keys [:pre_start, :healthcheck, :env, :strict_shellless, :strip_executables]
  @allowed_healthcheck_keys [:host, :port, :path, :timeout_ms]

  @default_healthcheck %{
    "host" => "127.0.0.1",
    "port" => 4000,
    "path" => "/",
    "timeout_ms" => 3000
  }

  @type healthcheck :: %{
          required(String.t()) => String.t() | pos_integer()
        }

  @type t :: %{
          required(String.t()) =>
            pos_integer()
            | String.t()
            | [String.t()]
            | healthcheck()
            | %{optional(String.t()) => String.t()}
        }

  @doc """
  Returns the manifest schema version emitted by this package.
  """
  @spec schema_version() :: pos_integer()
  def schema_version, do: @schema_version

  @doc """
  Validates `hako:` release options and returns normalized options plus the
  manifest map ready for serialization.
  """
  @spec build(Mix.Release.t()) ::
          {t(), %{strict_shellless: boolean(), strip_executables: boolean()}}
  def build(%Mix.Release{} = release) do
    opts = Keyword.get(release.options || [], :hako, [])
    validate_options_shape!(opts)

    strict_shellless = validate_boolean!(opts, :strict_shellless, false)
    strip_executables = validate_boolean!(opts, :strip_executables, false)
    pre_start = validate_pre_start!(Keyword.get(opts, :pre_start, []))
    healthcheck = validate_healthcheck!(Keyword.get(opts, :healthcheck, []))
    env = validate_env!(Keyword.get(opts, :env, %{}))

    manifest = %{
      "schema_version" => @schema_version,
      "release_name" => to_string(release.name),
      "release_vsn" => to_string(release.version),
      "erts_vsn" => normalize_erts_vsn!(release.erts_version),
      "pre_start" => pre_start,
      "healthcheck" => healthcheck,
      "env" => env
    }

    {manifest, %{strict_shellless: strict_shellless, strip_executables: strip_executables}}
  end

  @doc """
  Encodes a manifest map as formatted, deterministic JSON.
  """
  @spec encode!(t()) :: binary()
  def encode!(manifest) when is_map(manifest) do
    manifest
    |> JSON.encode!()
    |> IO.iodata_to_binary()
  end

  @doc """
  Returns the path to `hako.json` inside an assembled release.
  """
  @spec path(Mix.Release.t()) :: Path.t()
  def path(%Mix.Release{version_path: version_path}) when is_binary(version_path) do
    Path.join(version_path, "hako.json")
  end

  defp validate_options_shape!(opts) do
    unless Keyword.keyword?(opts) do
      Mix.raise(
        "Invalid :hako release configuration: expected a keyword list, got: #{inspect(opts)}"
      )
    end

    unknown = Keyword.keys(opts) -- @allowed_keys

    if unknown != [] do
      Mix.raise(
        "Unknown :hako release option(s): #{inspect(unknown)}. " <>
          "Allowed options are: #{inspect(@allowed_keys)}"
      )
    end
  end

  defp validate_boolean!(opts, key, default) do
    case Keyword.get(opts, key, default) do
      val when is_boolean(val) ->
        val

      other ->
        Mix.raise(
          "Invalid :hako option #{inspect(key)}: expected a boolean, got: #{inspect(other)}"
        )
    end
  end

  defp validate_pre_start!(pre_start) when is_list(pre_start) do
    Enum.with_index(pre_start)
    |> Enum.map(fn
      {expr, _idx} when is_binary(expr) ->
        if String.trim(expr) == "" do
          Mix.raise(
            "Invalid :hako :pre_start entry: expected a non-empty Elixir expression string, got empty/blank string"
          )
        else
          expr
        end

      {other, idx} ->
        Mix.raise(
          "Invalid :hako :pre_start entry at index #{idx}: expected a non-empty string, got: #{inspect(other)}"
        )
    end)
  end

  defp validate_pre_start!(other) do
    Mix.raise(
      "Invalid :hako :pre_start option: expected a list of strings, got: #{inspect(other)}"
    )
  end

  defp validate_healthcheck!(nil), do: @default_healthcheck

  defp validate_healthcheck!(hc) when is_list(hc) do
    unless Keyword.keyword?(hc) do
      Mix.raise(
        "Invalid :hako :healthcheck option: expected a keyword list or map, got: #{inspect(hc)}"
      )
    end

    unknown = Keyword.keys(hc) -- @allowed_healthcheck_keys

    if unknown != [] do
      Mix.raise(
        "Unknown :hako :healthcheck option(s): #{inspect(unknown)}. " <>
          "Allowed options are: #{inspect(@allowed_healthcheck_keys)}"
      )
    end

    validate_healthcheck_fields(
      Keyword.get(hc, :host, @default_healthcheck["host"]),
      Keyword.get(hc, :port, @default_healthcheck["port"]),
      Keyword.get(hc, :path, @default_healthcheck["path"]),
      Keyword.get(hc, :timeout_ms, @default_healthcheck["timeout_ms"])
    )
  end

  defp validate_healthcheck!(hc) when is_map(hc) do
    hc_kw =
      Enum.map(hc, fn
        {k, v} when is_atom(k) ->
          {k, v}

        {k, v} when k in ["host", "port", "path", "timeout_ms"] ->
          {String.to_existing_atom(k), v}

        {k, _v} ->
          Mix.raise(
            "Unknown :hako :healthcheck option: #{inspect(k)}. " <>
              "Allowed options are: #{inspect(@allowed_healthcheck_keys)}"
          )
      end)

    validate_healthcheck!(hc_kw)
  end

  defp validate_healthcheck!(other) do
    Mix.raise(
      "Invalid :hako :healthcheck option: expected a keyword list or map, got: #{inspect(other)}"
    )
  end

  defp validate_healthcheck_fields(host, port, path, timeout_ms) do
    unless is_binary(host) and String.trim(host) != "" and
             not String.contains?(host, ["\r", "\n", " "]) do
      Mix.raise(
        "Invalid :hako :healthcheck :host: expected a non-empty hostname or IP without whitespace, got: #{inspect(host)}"
      )
    end

    unless is_integer(port) and port >= 1 and port <= 65_535 do
      Mix.raise(
        "Invalid :hako :healthcheck :port: expected an integer in 1..65535, got: #{inspect(port)}"
      )
    end

    unless is_binary(path) and String.starts_with?(path, "/") and
             not String.contains?(path, ["\r", "\n", " "]) do
      Mix.raise(
        "Invalid :hako :healthcheck :path: expected a path starting with \"/\" without whitespace, got: #{inspect(path)}"
      )
    end

    unless is_integer(timeout_ms) and timeout_ms > 0 do
      Mix.raise(
        "Invalid :hako :healthcheck :timeout_ms: expected a positive integer, got: #{inspect(timeout_ms)}"
      )
    end

    %{
      "host" => host,
      "port" => port,
      "path" => path,
      "timeout_ms" => timeout_ms
    }
  end

  defp validate_env!(env) when is_map(env) do
    env
    |> Enum.map(&validate_env_entry!/1)
    |> Map.new()
  end

  defp validate_env!(env) when is_list(env) do
    env
    |> Enum.map(fn
      {k, v} ->
        validate_env_entry!({k, v})

      other ->
        Mix.raise(
          "Invalid :hako :env entry: expected a {key, value} string tuple, got: #{inspect(other)}"
        )
    end)
    |> Map.new()
  end

  defp validate_env!(other) do
    Mix.raise(
      "Invalid :hako :env option: expected a map or list of {key, value} string tuples, got: #{inspect(other)}"
    )
  end

  defp validate_env_entry!({k, v}) when is_binary(k) and is_binary(v) do
    if k == "" or String.contains?(k, ["=", "\0"]) do
      Mix.raise(
        "Invalid :hako :env key: expected a non-empty environment variable name without '=' or NUL, got: #{inspect(k)}"
      )
    end

    if String.contains?(v, "\0") do
      Mix.raise("Invalid :hako :env value for #{inspect(k)}: cannot contain NUL bytes")
    end

    {k, v}
  end

  defp validate_env_entry!({k, v}) do
    Mix.raise("Invalid :hako :env entry #{inspect({k, v})}: both key and value must be strings")
  end

  defp normalize_erts_vsn!(nil) do
    Mix.raise(
      "Cannot emit hako.json: Mix.Release.erts_version is nil. " <>
        "Ensure ERTS is included in the release (include_erts: true or a valid ERTS path)."
    )
  end

  defp normalize_erts_vsn!(vsn) when is_binary(vsn) and vsn != "", do: vsn
  defp normalize_erts_vsn!(vsn) when is_list(vsn) and vsn != [], do: List.to_string(vsn)

  defp normalize_erts_vsn!(other) do
    Mix.raise("Invalid Mix.Release.erts_version: #{inspect(other)}")
  end
end
