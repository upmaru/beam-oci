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

  def tls_echo_server(port, certfile, keyfile) do
    {:ok, _} = Application.ensure_all_started(:ssl)

    {:ok, listen} =
      :ssl.listen(port, [
        :binary,
        active: false,
        reuseaddr: true,
        certfile: String.to_charlist(certfile),
        keyfile: String.to_charlist(keyfile)
      ])

    IO.puts("tls_echo_server listening on #{port}")
    tls_accept_loop(listen)
  end

  defp tls_accept_loop(listen) do
    case :ssl.transport_accept(listen) do
      {:ok, tls_socket} ->
        spawn(fn ->
          case :ssl.handshake(tls_socket, 5000) do
            {:ok, sock} ->
              case :ssl.recv(sock, 0, 5000) do
                {:ok, "ping\n"} -> :ssl.send(sock, "pong\n")
                _ -> :ok
              end

              :ssl.close(sock)

            _ ->
              :ssl.close(tls_socket)
          end
        end)

        tls_accept_loop(listen)

      {:error, _} ->
        :ok
    end
  end

  def runtime_checks do
    crypto_ok =
      byte_size(:crypto.strong_rand_bytes(32)) == 32 and
        match?([{_, _, _} | _], :crypto.info_lib())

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

    {libsodium_loaded, libsodium_version} =
      case FixtureApp.SodiumProbe.load_libsodium_version() do
        {:ok, vsn} when is_binary(vsn) and byte_size(vsn) > 0 -> {true, vsn}
        _ -> {false, ""}
      end

    tzdir = System.get_env("TZDIR", "")
    tzdata_present = tzdir != "" and File.regular?(Path.join(tzdir, "UTC"))
    nsswitch_present = File.regular?("/etc/nsswitch.conf")

    {dns_ok, tls_ok} = check_controlled_dns_and_tls()

    %{
      crypto_ok: crypto_ok,
      cacerts_count: cacerts_count,
      libsodium_loaded: libsodium_loaded,
      libsodium_version: libsodium_version,
      tzdata_present: tzdata_present,
      nsswitch_present: nsswitch_present,
      dns_ok: dns_ok,
      tls_ok: tls_ok
    }
  end

  defp check_controlled_dns_and_tls do
    host = System.get_env("FIXTURE_TLS_HOST")
    port_str = System.get_env("FIXTURE_TLS_PORT")
    ca_path = System.get_env("FIXTURE_TLS_CA")

    if is_binary(host) and host != "" and is_binary(port_str) and is_binary(ca_path) do
      host_charlist = String.to_charlist(host)
      port = String.to_integer(port_str)

      dns_ok =
        case :inet.gethostbyname(host_charlist) do
          {:ok, {:hostent, _, _, :inet, 4, addrs}} ->
            Enum.any?(addrs, fn ip -> ip != {127, 0, 0, 1} end)

          _ ->
            false
        end

      tls_ok =
        with {:ok, _} <- Application.ensure_all_started(:ssl),
             {:ok, sock} <-
               :ssl.connect(
                 host_charlist,
                 port,
                 [
                   :binary,
                   active: false,
                   verify: :verify_peer,
                   cacertfile: String.to_charlist(ca_path),
                   server_name_indication: host_charlist,
                   customize_hostname_check: [
                     match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
                   ]
                 ],
                 5000
               ),
             :ok <- :ssl.send(sock, "ping\n"),
             {:ok, "pong\n"} <- :ssl.recv(sock, 0, 5000) do
          :ssl.close(sock)
          true
        else
          _ -> false
        end

      {dns_ok, tls_ok}
    else
      {false, false}
    end
  end

  def print_checks do
    checks = runtime_checks()
    greeting = Application.fetch_env!(:fixture_app, :greeting)
    IO.puts("greeting=#{greeting}")
    IO.puts("crypto_ok=#{checks.crypto_ok}")
    IO.puts("cacerts_count=#{checks.cacerts_count}")
    IO.puts("libsodium_loaded=#{checks.libsodium_loaded}")
    IO.puts("libsodium_version=#{checks.libsodium_version}")
    IO.puts("tzdata_present=#{checks.tzdata_present}")
    IO.puts("nsswitch_present=#{checks.nsswitch_present}")
    IO.puts("dns_ok=#{checks.dns_ok}")
    IO.puts("tls_ok=#{checks.tls_ok}")
  end
end
