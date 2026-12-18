use std::env;
use std::fs;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

fn hako_bin() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_hako"))
}

fn unique_tmp_dir(name: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let dir = env::temp_dir().join(format!(
        "hako_int_{}_{}_{}",
        name,
        std::process::id(),
        nanos
    ));
    fs::create_dir_all(&dir).unwrap();
    dir
}

fn spawn_one_shot_http(expected_path: &'static str, status_line: &'static str) -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    thread::spawn(move || {
        if let Ok((mut stream, _)) = listener.accept() {
            let mut buf = [0u8; 1024];
            let n = stream.read(&mut buf).unwrap_or(0);
            let req = String::from_utf8_lossy(&buf[..n]);
            let resp = if req.starts_with(&format!("GET {} HTTP/1.1", expected_path)) {
                format!("{}\r\nContent-Length: 2\r\n\r\nok", status_line)
            } else {
                format!(
                    "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n"
                )
            };
            let _ = stream.write_all(resp.as_bytes());
            let _ = stream.flush();
        }
    });
    port
}

fn free_port() -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.local_addr().unwrap().port()
}

#[test]
fn reports_diagnostics_on_missing_or_malformed_release() {
    let dir = unique_tmp_dir("bad_release");

    // 1. Missing start_erl.data
    let out = Command::new(hako_bin())
        .args(["start", "--release-root", dir.to_str().unwrap()])
        .output()
        .unwrap();
    assert!(!out.status.success());
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains("start_erl.data"), "stderr: {}", stderr);

    // 2. Malformed hako.json
    let vsn_dir = dir.join("releases/0.1.0");
    fs::create_dir_all(&vsn_dir).unwrap();
    fs::write(dir.join("releases/start_erl.data"), "15.2 0.1.0\n").unwrap();
    fs::write(vsn_dir.join("hako.json"), "{broken").unwrap();

    let out = Command::new(hako_bin())
        .args(["start", "--release-root", dir.to_str().unwrap()])
        .output()
        .unwrap();
    assert!(!out.status.success());
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains("invalid manifest"), "stderr: {}", stderr);

    // 3. Unsupported schema_version
    fs::write(
        vsn_dir.join("hako.json"),
        r#"{"schema_version": 2, "release_name": "app", "release_vsn": "0.1.0", "erts_vsn": "15.2"}"#,
    )
    .unwrap();
    let out = Command::new(hako_bin())
        .args(["start", "--release-root", dir.to_str().unwrap()])
        .output()
        .unwrap();
    assert!(!out.status.success());
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains("schema_version 2"), "stderr: {}", stderr);

    // 4. Valid manifest but missing erlexec
    fs::write(
        vsn_dir.join("hako.json"),
        r#"{"schema_version": 1, "release_name": "app", "release_vsn": "0.1.0", "erts_vsn": "15.2"}"#,
    )
    .unwrap();
    let out = Command::new(hako_bin())
        .args(["start", "--release-root", dir.to_str().unwrap()])
        .output()
        .unwrap();
    assert!(!out.status.success());
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains("erlexec"), "stderr: {}", stderr);

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn healthcheck_respects_manifest_env_and_cli_precedence() {
    let dir = unique_tmp_dir("hc_precedence");
    let vsn_dir = dir.join("releases/0.1.0");
    fs::create_dir_all(&vsn_dir).unwrap();
    fs::write(dir.join("releases/start_erl.data"), "15.2 0.1.0\n").unwrap();

    // 1. Uses hako.json port and path when no env/CLI overrides are set.
    let manifest_port = spawn_one_shot_http("/ready", "HTTP/1.1 200 OK");
    fs::write(
        vsn_dir.join("hako.json"),
        format!(
            r#"{{
                "schema_version": 1,
                "release_name": "hc_app",
                "release_vsn": "0.1.0",
                "erts_vsn": "15.2",
                "healthcheck": {{ "host": "127.0.0.1", "port": {}, "path": "/ready", "timeout_ms": 1500 }}
            }}"#,
            manifest_port
        ),
    )
    .unwrap();

    let status = Command::new(hako_bin())
        .args(["healthcheck", "--release-root", dir.to_str().unwrap()])
        .env_remove("PORT")
        .env_remove("HAKO_HEALTHCHECK_PORT")
        .env_remove("HAKO_HEALTHCHECK_PATH")
        .status()
        .unwrap();
    assert!(status.success(), "manifest healthcheck should succeed");

    // 2. PORT env overrides hako.json port while preserving hako.json path.
    let env_port = spawn_one_shot_http("/ready", "HTTP/1.1 200 OK");
    let status = Command::new(hako_bin())
        .args(["healthcheck", "--release-root", dir.to_str().unwrap()])
        .env("PORT", env_port.to_string())
        .env_remove("HAKO_HEALTHCHECK_PORT")
        .env_remove("HAKO_HEALTHCHECK_PATH")
        .status()
        .unwrap();
    assert!(status.success(), "PORT override healthcheck should succeed");

    // 2b. Manifest env PORT is respected when process env PORT is unset.
    let manifest_env_port = spawn_one_shot_http("/ready", "HTTP/1.1 200 OK");
    fs::write(
        vsn_dir.join("hako.json"),
        format!(
            r#"{{
                "schema_version": 1,
                "release_name": "hc_app",
                "release_vsn": "0.1.0",
                "erts_vsn": "15.2",
                "healthcheck": {{ "host": "127.0.0.1", "port": 1, "path": "/ready", "timeout_ms": 1500 }},
                "env": {{ "PORT": "{}" }}
            }}"#,
            manifest_env_port
        ),
    )
    .unwrap();
    let status = Command::new(hako_bin())
        .args(["healthcheck", "--release-root", dir.to_str().unwrap()])
        .env_remove("PORT")
        .env_remove("HAKO_HEALTHCHECK_PORT")
        .env_remove("HAKO_HEALTHCHECK_PATH")
        .status()
        .unwrap();
    assert!(status.success(), "manifest env PORT healthcheck should succeed");

    // 3. CLI --port and --path override both env and hako.json.
    let cli_port = spawn_one_shot_http("/custom", "HTTP/1.1 200 OK");
    let status = Command::new(hako_bin())
        .args([
            "healthcheck",
            "--release-root",
            dir.to_str().unwrap(),
            "--port",
            &cli_port.to_string(),
            "--path",
            "/custom",
        ])
        .env("PORT", "1")
        .status()
        .unwrap();
    assert!(status.success(), "CLI override healthcheck should succeed");

    // 4. HTTP 500 returns non-zero.
    let err_port = spawn_one_shot_http("/fail", "HTTP/1.1 500 Internal Server Error");
    let status = Command::new(hako_bin())
        .args([
            "healthcheck",
            "--host",
            "127.0.0.1",
            "--port",
            &err_port.to_string(),
            "--path",
            "/fail",
            "--timeout-ms",
            "1000",
        ])
        .status()
        .unwrap();
    assert!(!status.success(), "HTTP 500 must exit non-zero");

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn real_mix_release_eval_pre_start_healthcheck_and_sigterm() {
    let mix_available = Command::new("mix")
        .arg("--version")
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false);

    if !mix_available {
        if env::var("HAKO_REQUIRE_MIX_TESTS").as_deref() == Ok("1") {
            panic!("mix is required when HAKO_REQUIRE_MIX_TESTS=1");
        }
        eprintln!("skipping real_mix_release test because `mix` is not on PATH");
        return;
    }

    let tmp = unique_tmp_dir("mix_rel");
    let app_dir = tmp.join("mini_app");
    fs::create_dir_all(app_dir.join("lib")).unwrap();
    fs::create_dir_all(app_dir.join("config")).unwrap();

    let repo_root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .expect("repo root")
        .canonicalize()
        .unwrap();

    fs::write(
        app_dir.join("mix.exs"),
        format!(
            r#"defmodule MiniApp.MixProject do
  use Mix.Project

  def project do
    [
      app: :mini_app,
      version: "0.1.0",
      elixir: "~> 1.17",
      deps: [{{:hako, path: {:?}, runtime: false}}],
      releases: [
        mini_app: [
          include_executables_for: [],
          steps: [:assemble, &Hako.step/1],
          hako: [
            pre_start: ["MiniApp.Release.pre_start()"],
            healthcheck: [host: "127.0.0.1", port: 4000, path: "/health", timeout_ms: 2000],
            strict_shellless: true
          ]
        ]
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {{MiniApp.Application, []}}
    ]
  end
end
"#,
            repo_root.to_str().unwrap()
        ),
    )
    .unwrap();

    fs::write(
        app_dir.join("config/runtime.exs"),
        r#"import Config

config :mini_app,
  runtime_marker: System.get_env("RUNTIME_MARKER", "unset"),
  pre_start_file: System.get_env("PRE_START_FILE"),
  fail_pre_start: System.get_env("FAIL_PRE_START") == "true",
  port: String.to_integer(System.get_env("PORT", "4000"))
"#,
    )
    .unwrap();

    fs::write(
        app_dir.join("lib/mini_app.ex"),
        r#"defmodule MiniApp.Release do
  def pre_start do
    marker = Application.fetch_env!(:mini_app, :runtime_marker)
    if Application.get_env(:mini_app, :fail_pre_start) do
      IO.puts(:stderr, "intentional pre_start failure marker=#{marker}")
      System.halt(42)
    end
    if path = Application.get_env(:mini_app, :pre_start_file) do
      File.write!(path, "pre_start:#{marker}")
    end
    IO.puts("pre_start_ok:#{marker}")
  end

  def print_marker do
    IO.puts("eval_marker:" <> Application.fetch_env!(:mini_app, :runtime_marker))
  end
end

defmodule MiniApp.Application do
  use Application

  @impl true
  def start(_type, _args) do
    port = Application.fetch_env!(:mini_app, :port)
    marker = Application.fetch_env!(:mini_app, :runtime_marker)
    children = [
      {MiniApp.Server, {port, marker}}
    ]
    Supervisor.start_link(children, strategy: :one_for_one, name: MiniApp.Supervisor)
  end
end

defmodule MiniApp.Server do
  use GenServer

  def start_link(arg), do: GenServer.start_link(__MODULE__, arg, name: __MODULE__)

  @impl true
  def init({port, marker}) do
    {:ok, listen} = :gen_tcp.listen(port, [:binary, packet: :http_bin, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    spawn_link(fn -> accept_loop(listen, marker) end)
    {:ok, listen}
  end

  defp accept_loop(listen, marker) do
    case :gen_tcp.accept(listen) do
      {:ok, sock} ->
        spawn(fn -> handle_client(sock, marker) end)
        accept_loop(listen, marker)
      {:error, _} ->
        :ok
    end
  end

  defp handle_client(sock, marker) do
    case :gen_tcp.recv(sock, 0, 1000) do
      {:ok, {:http_request, :GET, {:abs_path, "/health"}, _}} ->
        body = "ok:" <> marker
        resp = "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n#{body}"
        :gen_tcp.send(sock, resp)
      _ ->
        :gen_tcp.send(sock, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
    end
    :gen_tcp.close(sock)
  end
end
"#,
    )
    .unwrap();

    let build = Command::new("mix")
        .arg("release")
        .current_dir(&app_dir)
        .env("MIX_ENV", "prod")
        .output()
        .unwrap();
    assert!(
        build.status.success(),
        "mix release failed:\nstdout: {}\nstderr: {}",
        String::from_utf8_lossy(&build.stdout),
        String::from_utf8_lossy(&build.stderr)
    );

    let rel_root = app_dir.join("_build/prod/rel/mini_app");
    assert!(!rel_root.join("bin/mini_app").exists());

    // 1. Standalone `eval` loads config/runtime.exs
    let eval_out = Command::new(hako_bin())
        .args(["eval", "--release-root", rel_root.to_str().unwrap(), "MiniApp.Release.print_marker()"])
        .env("RUNTIME_MARKER", "from-eval-env")
        .env("RELEASE_DISTRIBUTION", "none")
        .output()
        .unwrap();
    assert!(
        eval_out.status.success(),
        "hako eval failed: {}",
        String::from_utf8_lossy(&eval_out.stderr)
    );
    assert!(
        String::from_utf8_lossy(&eval_out.stdout).contains("eval_marker:from-eval-env"),
        "stdout: {}",
        String::from_utf8_lossy(&eval_out.stdout)
    );

    // 2. Failing pre_start aborts start with the failing exit code (42)
    let fail_out = Command::new(hako_bin())
        .args(["start", "--release-root", rel_root.to_str().unwrap()])
        .env("RUNTIME_MARKER", "fail-case")
        .env("FAIL_PRE_START", "true")
        .env("RELEASE_DISTRIBUTION", "none")
        .output()
        .unwrap();
    assert_eq!(
        fail_out.status.code(),
        Some(42),
        "expected failing pre_start exit 42, got {:?}\nstderr: {}",
        fail_out.status.code(),
        String::from_utf8_lossy(&fail_out.stderr)
    );

    // 2b. CLI --pre-start overrides hako.json pre_start (even when FAIL_PRE_START=true)
    let cli_override_file = tmp.join("cli_override.txt");
    let override_expr = format!(
        "File.write!({:?}, \"cli-override\") && System.halt(9)",
        cli_override_file.to_str().unwrap()
    );
    let override_out = Command::new(hako_bin())
        .args([
            "start",
            "--release-root",
            rel_root.to_str().unwrap(),
            "--pre-start",
            &override_expr,
        ])
        .env("FAIL_PRE_START", "true")
        .env("RELEASE_DISTRIBUTION", "none")
        .output()
        .unwrap();
    assert_eq!(override_out.status.code(), Some(9));
    assert_eq!(
        fs::read_to_string(&cli_override_file).unwrap(),
        "cli-override"
    );

    // 2c. SIGTERM during a long pre_start aborts startup and does NOT boot the main server
    let sigterm_port = free_port();
    let mut sigterm_child = Command::new(hako_bin())
        .args([
            "start",
            "--release-root",
            rel_root.to_str().unwrap(),
            "--pre-start",
            "Process.sleep(10_000)",
        ])
        .env("PORT", sigterm_port.to_string())
        .env("RELEASE_DISTRIBUTION", "none")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();

    // Give pre_start BEAM time to start before sending SIGTERM.
    thread::sleep(Duration::from_millis(600));
    let sigterm_pid = sigterm_child.id() as libc::pid_t;
    unsafe {
        libc::kill(sigterm_pid, libc::SIGTERM);
    }

    let sigterm_deadline = Instant::now() + Duration::from_secs(10);
    let sigterm_status = loop {
        if let Some(status) = sigterm_child.try_wait().unwrap() {
            break status;
        }
        if Instant::now() >= sigterm_deadline {
            let _ = sigterm_child.kill();
            panic!("hako did not abort pre_start on SIGTERM within 10s");
        }
        thread::sleep(Duration::from_millis(50));
    };
    assert!(
        !sigterm_status.success(),
        "SIGTERM during pre_start must abort startup with non-zero exit code, got {:?}",
        sigterm_status
    );

    // 3. Succeeding pre_start + main release start + healthcheck + SIGTERM graceful exit
    let port = free_port();
    let pre_start_file = tmp.join("pre_start_ran.txt");
    let mut child = Command::new(hako_bin())
        .args(["start", "--release-root", rel_root.to_str().unwrap()])
        .env("RUNTIME_MARKER", "from-start-env")
        .env("PRE_START_FILE", &pre_start_file)
        .env("PORT", port.to_string())
        .env("RELEASE_DISTRIBUTION", "none")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();

    // Poll healthcheck until server is ready (up to 10s).
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut healthy = false;
    while Instant::now() < deadline {
        let hc = Command::new(hako_bin())
            .args(["healthcheck", "--release-root", rel_root.to_str().unwrap()])
            .env("PORT", port.to_string())
            .status()
            .unwrap();
        if hc.success() {
            healthy = true;
            break;
        }
        thread::sleep(Duration::from_millis(100));
    }
    assert!(healthy, "hako healthcheck never succeeded against started Mix release");

    // Verify pre_start ran with runtime.exs before server booted.
    let marker_contents = fs::read_to_string(&pre_start_file).expect("pre_start file should exist");
    assert_eq!(marker_contents, "pre_start:from-start-env");

    // Send SIGTERM to hako and verify graceful shutdown (exit code 0).
    let child_pid = child.id() as libc::pid_t;
    unsafe {
        libc::kill(child_pid, libc::SIGTERM);
    }

    let term_deadline = Instant::now() + Duration::from_secs(10);
    let exit_status = loop {
        if let Some(status) = child.try_wait().unwrap() {
            break status;
        }
        if Instant::now() >= term_deadline {
            let _ = child.kill();
            panic!("hako did not exit gracefully within 10s of SIGTERM");
        }
        thread::sleep(Duration::from_millis(50));
    };

    assert_eq!(
        exit_status.code(),
        Some(0),
        "expected graceful SIGTERM exit code 0, got {:?}",
        exit_status
    );

    let _ = fs::remove_dir_all(&tmp);
}
