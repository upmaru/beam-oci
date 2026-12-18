defmodule Hako.ManifestTest do
  use ExUnit.Case, async: true

  alias Hako.Manifest

  defp base_release(opts \\ []) do
    %Mix.Release{
      name: :demo_app,
      version: "0.2.0",
      erts_version: ~c"15.2.7",
      path: "/tmp/demo_app",
      version_path: "/tmp/demo_app/releases/0.2.0",
      options: Keyword.merge([include_executables_for: []], opts)
    }
  end

  test "builds manifest with defaults when :hako options are omitted" do
    {manifest, flags} = Manifest.build(base_release())

    assert flags == %{strict_shellless: false, strip_executables: false}

    assert manifest == %{
             "schema_version" => 1,
             "release_name" => "demo_app",
             "release_vsn" => "0.2.0",
             "erts_vsn" => "15.2.7",
             "pre_start" => [],
             "healthcheck" => %{
               "host" => "127.0.0.1",
               "port" => 4000,
               "path" => "/",
               "timeout_ms" => 3000
             },
             "env" => %{}
           }
  end

  test "builds manifest with explicit pre_start, healthcheck, and env" do
    release =
      base_release(
        hako: [
          pre_start: ["DemoApp.Release.migrate()", "DemoApp.Release.seed(\"prod\")"],
          healthcheck: [host: "0.0.0.0", port: 8080, path: "/healthz", timeout_ms: 1500],
          env: %{"PHX_SERVER" => "true", "CUSTOM_NOTE" => "line1\nline2"},
          strict_shellless: true
        ]
      )

    {manifest, flags} = Manifest.build(release)

    assert flags == %{strict_shellless: true, strip_executables: false}

    assert manifest["pre_start"] == [
             "DemoApp.Release.migrate()",
             "DemoApp.Release.seed(\"prod\")"
           ]

    assert manifest["healthcheck"] == %{
             "host" => "0.0.0.0",
             "port" => 8080,
             "path" => "/healthz",
             "timeout_ms" => 1500
           }

    assert manifest["env"] == %{"PHX_SERVER" => "true", "CUSTOM_NOTE" => "line1\nline2"}

    json = Manifest.encode!(manifest)
    assert JSON.decode!(json) == manifest
  end

  test "rejects non-string or blank pre_start entries" do
    assert_raise Mix.Error, ~r/:pre_start/, fn ->
      Manifest.build(base_release(hako: [pre_start: [:not_a_string]]))
    end

    assert_raise Mix.Error, ~r/:pre_start/, fn ->
      Manifest.build(base_release(hako: [pre_start: ["   "]]))
    end

    assert_raise Mix.Error, ~r/:pre_start/, fn ->
      Manifest.build(base_release(hako: [pre_start: "Demo.migrate()"]))
    end
  end

  test "rejects invalid healthcheck port, path, host, and timeout_ms" do
    for bad_hc <- [
          [port: 0],
          [port: 65_536],
          [port: "4000"],
          [path: "health"],
          [path: "/bad path"],
          [path: "/bad\r\nheader"],
          [host: ""],
          [host: "127.0.0.1\r\n"],
          [timeout_ms: 0],
          [timeout_ms: -10],
          [unknown_key: true]
        ] do
      assert_raise Mix.Error, ~r/:healthcheck/, fn ->
        Manifest.build(base_release(hako: [healthcheck: bad_hc]))
      end
    end
  end

  test "rejects unknown top-level :hako options and invalid env" do
    assert_raise Mix.Error, ~r/Unknown :hako/, fn ->
      Manifest.build(base_release(hako: [prestart: []]))
    end

    assert_raise Mix.Error, ~r/:env/, fn ->
      Manifest.build(base_release(hako: [env: %{atom_key: "val"}]))
    end

    assert_raise Mix.Error, ~r/:env/, fn ->
      Manifest.build(base_release(hako: [env: %{"BAD=KEY" => "val"}]))
    end

    assert_raise Mix.Error, ~r/:env/, fn ->
      Manifest.build(base_release(hako: [env: %{"NUM" => 123}]))
    end
  end

  test "rejects nil erts_version" do
    release = %{base_release() | erts_version: nil}

    assert_raise Mix.Error, ~r/erts_version/, fn ->
      Manifest.build(release)
    end
  end
end
