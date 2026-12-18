defmodule FixtureApp.Server do
  @moduledoc false
  use GenServer
  require Logger

  def start_link(port) do
    GenServer.start_link(__MODULE__, port, name: __MODULE__)
  end

  @impl true
  def init(port) do
    Process.flag(:trap_exit, true)

    {:ok, listen} =
      :gen_tcp.listen(port, [
        :binary,
        packet: :http_bin,
        active: false,
        reuseaddr: true
      ])

    Logger.info("FixtureApp listening on port #{port}")
    spawn_link(fn -> accept_loop(listen) end)
    {:ok, %{listen: listen, port: port}}
  end

  @impl true
  def terminate(_reason, %{listen: listen}) do
    Logger.info("FixtureApp shutting down gracefully")
    :gen_tcp.close(listen)
    :ok
  end

  defp accept_loop(listen) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        spawn(fn -> handle_client(socket) end)
        accept_loop(listen)

      {:error, :closed} ->
        :ok

      {:error, _reason} ->
        accept_loop(listen)
    end
  end

  defp handle_client(socket) do
    case :gen_tcp.recv(socket, 0, 2000) do
      {:ok, {:http_request, :GET, {:abs_path, "/health"}, _version}} ->
        body = health_payload()
        send_response(socket, "200 OK", "application/json", body)

      {:ok, {:http_request, :GET, {:abs_path, "/unhealthy"}, _version}} ->
        send_response(socket, "500 Internal Server Error", "text/plain", "unhealthy\n")

      _ ->
        send_response(socket, "404 Not Found", "text/plain", "not found\n")
    end

    :gen_tcp.close(socket)
  end

  defp health_payload do
    greeting = Application.fetch_env!(:fixture_app, :greeting)
    marker_path = Application.fetch_env!(:fixture_app, :pre_start_marker_path)

    marker =
      case File.read(marker_path) do
        {:ok, content} -> String.trim(content)
        {:error, _} -> "missing"
      end

    checks = FixtureApp.Release.runtime_checks()

    """
    {"status":"ok","greeting":#{json_str(greeting)},"pre_start_marker":#{json_str(marker)},"crypto_ok":#{checks.crypto_ok},"cacerts_count":#{checks.cacerts_count},"libsodium_loaded":#{checks.libsodium_loaded},"libsodium_version":#{json_str(checks.libsodium_version)},"tzdata_present":#{checks.tzdata_present},"nsswitch_present":#{checks.nsswitch_present},"dns_ok":#{checks.dns_ok},"tls_ok":#{checks.tls_ok}}
    """
    |> String.trim()
  end

  defp json_str(val) do
    escaped =
      val
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")

    "\"#{escaped}\""
  end

  defp send_response(socket, status, content_type, body) do
    response =
      "HTTP/1.1 #{status}\r\n" <>
        "Content-Type: #{content_type}\r\n" <>
        "Content-Length: #{byte_size(body)}\r\n" <>
        "Connection: close\r\n\r\n" <>
        body

    :gen_tcp.send(socket, response)
  end
end
