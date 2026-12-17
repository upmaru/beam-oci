defmodule FixtureApp.Release do
  @moduledoc """
  Release lifecycle tasks and runtime environment self-checks for the Hako
  end-to-end fixture release.
  """

  def pre_start do
    greeting = Application.fetch_env!(:fixture_app, :greeting)
    marker_path = Application.fetch_env!(:fixture_app, :pre_start_marker_path)

    if Application.get_env(:fixture_app, :fail_pre_start, false) do
      IO.puts(:stderr, "fixture_app pre_start failing on request (greeting=#{greeting})")
      System.halt(42)
    end

    File.mkdir_p!(Path.dirname(marker_path))
    File.write!(marker_path, "pre_start_ok:#{greeting}\n")
    IO.puts("fixture_app pre_start ok: #{greeting}")
  end

  def runtime_checks do
    crypto_ok =
      byte_size(:crypto.strong_rand_bytes(32)) == 32 and
        match?([{_, _, _} | _], :crypto.info_lib())

    tls_ok = :"tlsv1.3" in Keyword.get(:ssl.versions(), :supported, [])

    ssl_cert_file = System.get_env("SSL_CERT_FILE")

    cacerts_count =
      if is_binary(ssl_cert_file) and File.regular?(ssl_cert_file) do
        case :public_key.cacerts_load(ssl_cert_file) do
          :ok -> length(:public_key.cacerts_get())
          _ -> 0
        end
      else
        0
      end

    ld_paths =
      System.get_env("LD_LIBRARY_PATH", "")
      |> String.split(":", trim: true)

    libsodium_present =
      Enum.any?(ld_paths, fn dir ->
        dir
        |> Path.join("libsodium.so*")
        |> Path.wildcard()
        |> Enum.any?(&valid_elf_file?/1)
      end)

    tzdir = System.get_env("TZDIR", "")
    tzdata_present = tzdir != "" and File.regular?(Path.join(tzdir, "UTC"))

    nsswitch_present = File.regular?("/etc/nsswitch.conf")

    localhost_resolves =
      match?({:ok, _}, :inet.gethostbyname(~c"localhost")) and
        match?({:ok, host} when is_list(host), :inet.gethostname())

    %{
      crypto_ok: crypto_ok,
      tls_ok: tls_ok,
      cacerts_count: cacerts_count,
      libsodium_present: libsodium_present,
      tzdata_present: tzdata_present,
      nsswitch_present: nsswitch_present,
      localhost_resolves: localhost_resolves
    }
  end

  defp valid_elf_file?(path) do
    case File.open(path, [:read, :binary], fn io -> IO.binread(io, 4) end) do
      {:ok, <<0x7F, "ELF">>} -> true
      _ -> false
    end
  end

  def print_checks do
    checks = runtime_checks()
    greeting = Application.fetch_env!(:fixture_app, :greeting)
    IO.puts("greeting=#{greeting}")
    IO.puts("crypto_ok=#{checks.crypto_ok}")
    IO.puts("tls_ok=#{checks.tls_ok}")
    IO.puts("cacerts_count=#{checks.cacerts_count}")
    IO.puts("libsodium_present=#{checks.libsodium_present}")
    IO.puts("tzdata_present=#{checks.tzdata_present}")
    IO.puts("nsswitch_present=#{checks.nsswitch_present}")
    IO.puts("localhost_resolves=#{checks.localhost_resolves}")
  end
end
