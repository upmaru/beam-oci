defmodule HakoTest do
  use ExUnit.Case, async: false

  setup do
    tmp = Path.join(System.tmp_dir!(), "hako_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    %{tmp: tmp}
  end

  defp fake_release(tmp, opts) do
    rel_path = Path.join(tmp, "rel")
    vsn_path = Path.join([rel_path, "releases", "0.1.0"])
    File.mkdir_p!(vsn_path)

    %Mix.Release{
      name: :sample,
      version: "0.1.0",
      erts_version: ~c"15.2",
      path: rel_path,
      version_path: vsn_path,
      options: opts
    }
  end

  test "Hako.step/1 writes releases/<vsn>/hako.json and returns release", %{tmp: tmp} do
    release =
      fake_release(tmp,
        include_executables_for: [],
        hako: [
          pre_start: ["Sample.Release.migrate()"],
          healthcheck: [path: "/health", port: 4001]
        ]
      )

    returned = Hako.step(release)
    assert returned == release

    manifest_path = Path.join(release.version_path, "hako.json")
    assert File.regular?(manifest_path)

    decoded = manifest_path |> File.read!() |> JSON.decode!()
    assert decoded["schema_version"] == 1
    assert decoded["release_name"] == "sample"
    assert decoded["release_vsn"] == "0.1.0"
    assert decoded["erts_vsn"] == "15.2"
    assert decoded["pre_start"] == ["Sample.Release.migrate()"]
    assert decoded["healthcheck"]["path"] == "/health"
    assert decoded["healthcheck"]["port"] == 4001
    assert decoded["healthcheck"]["host"] == "127.0.0.1"
    assert decoded["healthcheck"]["timeout_ms"] == 3000
  end

  test "strict_shellless: true fails when include_executables_for is omitted or non-empty", %{
    tmp: tmp
  } do
    release_omitted = fake_release(tmp, hako: [strict_shellless: true])

    assert_raise Mix.Error, ~r/include_executables_for: \[\]/, fn ->
      Hako.step(release_omitted)
    end

    release_unix =
      fake_release(tmp, include_executables_for: [:unix], hako: [strict_shellless: true])

    assert_raise Mix.Error, ~r/include_executables_for: \[\]/, fn ->
      Hako.step(release_unix)
    end
  end

  test "warns when include_executables_for is non-empty and strips only when configured", %{
    tmp: tmp
  } do
    release = fake_release(tmp, include_executables_for: [:unix], hako: [])
    bin_script = Path.join([release.path, "bin", "sample"])
    File.mkdir_p!(Path.dirname(bin_script))
    File.write!(bin_script, "#!/bin/sh\n")

    prev_shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    try do
      Hako.step(release)
      assert_received {:mix_shell, :error, [warning]}
      assert warning =~ "include_executables_for: []"
      assert File.exists?(bin_script)

      strip_release =
        fake_release(tmp, include_executables_for: [:unix], hako: [strip_executables: true])

      Hako.step(strip_release)
      assert_received {:mix_shell, :error, [_]}
      refute File.exists?(bin_script)
    after
      Mix.shell(prev_shell)
    end
  end

  test "real mix release with {:hako, runtime: false} emits hako.json and excludes :hako at runtime",
       %{tmp: tmp} do
    app_dir = Path.join(tmp, "demo_consumer")
    File.mkdir_p!(Path.join([app_dir, "lib"]))
    File.mkdir_p!(Path.join([app_dir, "config"]))

    hako_path = Path.expand("..", __DIR__)

    File.write!(Path.join(app_dir, "mix.exs"), """
    defmodule DemoConsumer.MixProject do
      use Mix.Project

      def project do
        [
          app: :demo_consumer,
          version: "0.1.0",
          elixir: "~> 1.17",
          deps: [{:hako, path: #{inspect(hako_path)}, runtime: false}],
          releases: [
            demo_consumer: [
              include_executables_for: [],
              steps: [:assemble, &Hako.step/1],
              hako: [
                pre_start: ["DemoConsumer.Release.migrate()"],
                healthcheck: [path: "/health", port: 4000],
                strict_shellless: true
              ]
            ]
          ]
        ]
      end

      def application do
        [extra_applications: [:logger]]
      end
    end
    """)

    File.write!(Path.join([app_dir, "lib", "demo_consumer.ex"]), """
    defmodule DemoConsumer.Release do
      def migrate, do: :ok
    end
    """)

    File.write!(Path.join([app_dir, "config", "runtime.exs"]), """
    import Config
    config :demo_consumer, mode: System.get_env("DEMO_MODE", "default")
    """)

    {out, status} =
      System.cmd("mix", ["release"],
        cd: app_dir,
        env: [{"MIX_ENV", "prod"}],
        stderr_to_stdout: true
      )

    assert status == 0, "mix release failed:\n#{out}"

    rel_dir = Path.join([app_dir, "_build", "prod", "rel", "demo_consumer"])
    vsn_dir = Path.join([rel_dir, "releases", "0.1.0"])

    # Manifest written with expected fields
    manifest = Path.join(vsn_dir, "hako.json") |> File.read!() |> JSON.decode!()
    assert manifest["schema_version"] == 1
    assert manifest["release_name"] == "demo_consumer"
    assert manifest["release_vsn"] == "0.1.0"
    assert manifest["pre_start"] == ["DemoConsumer.Release.migrate()"]
    assert manifest["healthcheck"]["path"] == "/health"

    # Standard Mix release artifacts preserved
    assert File.regular?(Path.join(vsn_dir, "start.boot"))
    assert File.regular?(Path.join(vsn_dir, "start_clean.boot"))
    assert File.regular?(Path.join(vsn_dir, "sys.config"))
    assert File.regular?(Path.join(vsn_dir, "vm.args"))
    assert File.regular?(Path.join(vsn_dir, "runtime.exs"))
    assert File.dir?(Path.join(vsn_dir, "consolidated"))

    # No bin/<app> shell script generated
    refute File.exists?(Path.join([rel_dir, "bin", "demo_consumer"]))

    # Zero runtime footprint: :hako is NOT in lib/ or in the .rel application list
    assert Path.wildcard(Path.join([rel_dir, "lib", "hako-*"])) == []
    rel_term = Path.join(vsn_dir, "demo_consumer.rel") |> File.read!()
    refute rel_term =~ "{hako,"
  end
end
