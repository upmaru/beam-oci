mod healthcheck;
mod manifest;
mod release;
mod supervisor;

use healthcheck::HealthcheckParams;
use manifest::{
    DEFAULT_HEALTHCHECK_HOST, DEFAULT_HEALTHCHECK_PATH, DEFAULT_HEALTHCHECK_PORT,
    DEFAULT_HEALTHCHECK_TIMEOUT_MS,
};
use release::ReleaseLayout;
use std::env;
use std::path::PathBuf;
use std::process::ExitCode;

const VERSION: &str = env!("CARGO_PKG_VERSION");

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    match run_cli(&args) {
        Ok(code) => ExitCode::from((code & 0xff) as u8),
        Err(err) => {
            eprintln!("hako: {}", err);
            ExitCode::from(1)
        }
    }
}

fn run_cli(args: &[String]) -> Result<i32, String> {
    if args.is_empty() {
        print_usage();
        return Err("missing subcommand (expected: start, eval, healthcheck)".to_string());
    }

    // Allow global flags before the subcommand.
    let mut release_root: Option<PathBuf> = None;
    let mut idx = 0;
    while idx < args.len() {
        match args[idx].as_str() {
            "-h" | "--help" => {
                print_usage();
                return Ok(0);
            }
            "-V" | "--version" => {
                println!("hako {}", VERSION);
                return Ok(0);
            }
            "--release-root" => {
                idx += 1;
                let val = args
                    .get(idx)
                    .ok_or_else(|| "--release-root requires a path argument".to_string())?;
                release_root = Some(PathBuf::from(val));
                idx += 1;
            }
            _ => break,
        }
    }

    let subcmd = args
        .get(idx)
        .map(String::as_str)
        .ok_or_else(|| "missing subcommand (expected: start, eval, healthcheck)".to_string())?;
    let rest = &args[idx + 1..];

    match subcmd {
        "start" => cmd_start(release_root, rest),
        "eval" => cmd_eval(release_root, rest),
        "healthcheck" => cmd_healthcheck(release_root, rest),
        "help" => {
            print_usage();
            Ok(0)
        }
        other => {
            print_usage();
            Err(format!("unknown subcommand {:?}", other))
        }
    }
}

fn cmd_start(mut release_root: Option<PathBuf>, args: &[String]) -> Result<i32, String> {
    let mut cli_pre_start: Vec<String> = Vec::new();
    let mut append_pre_start: Vec<String> = Vec::new();
    let mut skip_pre_start = false;

    let mut idx = 0;
    while idx < args.len() {
        match args[idx].as_str() {
            "-h" | "--help" => {
                print_usage();
                return Ok(0);
            }
            "--release-root" => {
                idx += 1;
                let val = args
                    .get(idx)
                    .ok_or_else(|| "--release-root requires a path argument".to_string())?;
                release_root = Some(PathBuf::from(val));
            }
            "--pre-start" => {
                idx += 1;
                let expr = args
                    .get(idx)
                    .ok_or_else(|| "--pre-start requires an Elixir expression".to_string())?;
                if expr.trim().is_empty() {
                    return Err("--pre-start expression must be non-empty".to_string());
                }
                cli_pre_start.push(expr.clone());
            }
            "--append-pre-start" => {
                idx += 1;
                let expr = args
                    .get(idx)
                    .ok_or_else(|| "--append-pre-start requires an Elixir expression".to_string())?;
                if expr.trim().is_empty() {
                    return Err("--append-pre-start expression must be non-empty".to_string());
                }
                append_pre_start.push(expr.clone());
            }
            "--skip-pre-start" => {
                skip_pre_start = true;
            }
            other => {
                return Err(format!("unknown flag for `start`: {:?}", other));
            }
        }
        idx += 1;
    }

    let layout = ReleaseLayout::load(release_root.as_deref())?;

    let mut pre_start_tasks: Vec<String> = if skip_pre_start {
        Vec::new()
    } else if !cli_pre_start.is_empty() {
        cli_pre_start
    } else {
        layout
            .manifest
            .as_ref()
            .map(|m| m.pre_start.clone())
            .unwrap_or_default()
    };
    if !skip_pre_start {
        pre_start_tasks.extend(append_pre_start);
    }

    let session = supervisor::SupervisorSession::start()?;

    for (task_idx, expr) in pre_start_tasks.iter().enumerate() {
        if let Some(sig) = session.shutdown_signal() {
            eprintln!(
                "hako: received shutdown signal {} before pre_start[{}]; aborting start",
                sig, task_idx
            );
            return Ok(128 + sig);
        }
        let inv = layout.build_eval_invocation(expr, &[])?;
        let mut cmd = inv.to_command();
        let outcome = session.run(&mut cmd)?;
        drop(inv);
        if let Some(sig) = outcome.shutdown_signal.or_else(|| session.shutdown_signal()) {
            eprintln!(
                "hako: received shutdown signal {} during pre_start[{}]; aborting start",
                sig, task_idx
            );
            return Ok(if outcome.exit_code != 0 {
                outcome.exit_code
            } else {
                128 + sig
            });
        }
        if outcome.exit_code != 0 {
            eprintln!(
                "hako: pre_start[{}] ({:?}) failed with exit code {}; aborting start",
                task_idx, expr, outcome.exit_code
            );
            return Ok(outcome.exit_code);
        }
    }

    if let Some(sig) = session.shutdown_signal() {
        eprintln!(
            "hako: received shutdown signal {} before starting main release; aborting start",
            sig
        );
        return Ok(128 + sig);
    }

    let inv = layout.build_start_invocation()?;
    inv.ensure_epmd()?;
    let mut cmd = inv.to_command();
    let exit_code = session.run(&mut cmd)?.exit_code;
    drop(inv);
    Ok(exit_code)
}

fn cmd_eval(mut release_root: Option<PathBuf>, args: &[String]) -> Result<i32, String> {
    let mut expr: Option<String> = None;
    let mut extra_args: Vec<String> = Vec::new();

    let mut idx = 0;
    while idx < args.len() {
        let arg = &args[idx];
        if arg == "--" {
            extra_args.extend(args[idx + 1..].iter().cloned());
            break;
        }
        if expr.is_none() {
            match arg.as_str() {
                "-h" | "--help" => {
                    print_usage();
                    return Ok(0);
                }
                "--release-root" => {
                    idx += 1;
                    let val = args
                        .get(idx)
                        .ok_or_else(|| "--release-root requires a path argument".to_string())?;
                    release_root = Some(PathBuf::from(val));
                }
                other if other.starts_with('-') => {
                    return Err(format!("unknown flag for `eval`: {:?}", other));
                }
                other => {
                    expr = Some(other.to_string());
                }
            }
        } else {
            extra_args.push(arg.clone());
        }
        idx += 1;
    }

    let expr = expr.ok_or_else(|| "eval requires an Elixir expression argument".to_string())?;
    let layout = ReleaseLayout::load(release_root.as_deref())?;
    let inv = layout.build_eval_invocation(&expr, &extra_args)?;
    let mut cmd = inv.to_command();
    let exit_code = supervisor::run_supervised(&mut cmd)?.exit_code;
    drop(inv);
    Ok(exit_code)
}

fn cmd_healthcheck(mut release_root: Option<PathBuf>, args: &[String]) -> Result<i32, String> {
    let mut cli_host: Option<String> = None;
    let mut cli_port: Option<u16> = None;
    let mut cli_path: Option<String> = None;
    let mut cli_timeout_ms: Option<u64> = None;

    let mut idx = 0;
    while idx < args.len() {
        match args[idx].as_str() {
            "-h" | "--help" => {
                print_usage();
                return Ok(0);
            }
            "--release-root" => {
                idx += 1;
                let val = args
                    .get(idx)
                    .ok_or_else(|| "--release-root requires a path argument".to_string())?;
                release_root = Some(PathBuf::from(val));
            }
            "--host" => {
                idx += 1;
                let val = args
                    .get(idx)
                    .ok_or_else(|| "--host requires a value".to_string())?;
                cli_host = Some(val.clone());
            }
            "--port" => {
                idx += 1;
                let val = args
                    .get(idx)
                    .ok_or_else(|| "--port requires a port number".to_string())?;
                let port = val
                    .parse::<u16>()
                    .map_err(|_| format!("invalid --port {:?}: expected 1..=65535", val))?;
                if port == 0 {
                    return Err("invalid --port 0: expected 1..=65535".to_string());
                }
                cli_port = Some(port);
            }
            "--path" => {
                idx += 1;
                let val = args
                    .get(idx)
                    .ok_or_else(|| "--path requires a request path".to_string())?;
                cli_path = Some(val.clone());
            }
            "--timeout-ms" => {
                idx += 1;
                let val = args
                    .get(idx)
                    .ok_or_else(|| "--timeout-ms requires a positive integer".to_string())?;
                let ms = val
                    .parse::<u64>()
                    .map_err(|_| format!("invalid --timeout-ms {:?}: expected positive integer", val))?;
                if ms == 0 {
                    return Err("invalid --timeout-ms 0: must be > 0".to_string());
                }
                cli_timeout_ms = Some(ms);
            }
            other => {
                return Err(format!("unknown flag for `healthcheck`: {:?}", other));
            }
        }
        idx += 1;
    }

    let manifest = ReleaseLayout::load_optional_manifest(release_root.as_deref())?;
    let params = resolve_healthcheck_params(
        manifest.as_ref(),
        cli_host,
        cli_port,
        cli_path,
        cli_timeout_ms,
    )?;

    healthcheck::run(&params)?;
    Ok(0)
}

fn resolve_healthcheck_params(
    manifest: Option<&manifest::Manifest>,
    cli_host: Option<String>,
    cli_port: Option<u16>,
    cli_path: Option<String>,
    cli_timeout_ms: Option<u64>,
) -> Result<HealthcheckParams, String> {
    let manifest_hc = manifest.map(|m| &m.healthcheck);
    let env_or_manifest = |key: &str| -> Option<String> {
        non_empty_env(key).or_else(|| {
            manifest
                .and_then(|m| m.env.get(key))
                .filter(|v| !v.is_empty())
                .cloned()
        })
    };

    let host = cli_host
        .or_else(|| env_or_manifest("HAKO_HEALTHCHECK_HOST"))
        .or_else(|| manifest_hc.map(|hc| hc.host.clone()))
        .unwrap_or_else(|| DEFAULT_HEALTHCHECK_HOST.to_string());

    let port = match cli_port {
        Some(p) => p,
        None => {
            if let Some(raw) = non_empty_env("HAKO_HEALTHCHECK_PORT") {
                parse_port_env("HAKO_HEALTHCHECK_PORT", &raw)?
            } else if let Some(raw) = non_empty_env("PORT") {
                parse_port_env("PORT", &raw)?
            } else if let Some(raw) = manifest
                .and_then(|m| m.env.get("HAKO_HEALTHCHECK_PORT"))
                .filter(|v| !v.is_empty())
            {
                parse_port_env("HAKO_HEALTHCHECK_PORT", raw)?
            } else if let Some(raw) = manifest
                .and_then(|m| m.env.get("PORT"))
                .filter(|v| !v.is_empty())
            {
                parse_port_env("PORT", raw)?
            } else if let Some(hc) = manifest_hc {
                hc.port
            } else {
                DEFAULT_HEALTHCHECK_PORT
            }
        }
    };

    let path = cli_path
        .or_else(|| env_or_manifest("HAKO_HEALTHCHECK_PATH"))
        .or_else(|| manifest_hc.map(|hc| hc.path.clone()))
        .unwrap_or_else(|| DEFAULT_HEALTHCHECK_PATH.to_string());

    let timeout_ms = match cli_timeout_ms {
        Some(ms) => ms,
        None => {
            if let Some(raw) = env_or_manifest("HAKO_HEALTHCHECK_TIMEOUT_MS") {
                let ms = raw.parse::<u64>().map_err(|_| {
                    format!(
                        "invalid HAKO_HEALTHCHECK_TIMEOUT_MS {:?}: expected positive integer",
                        raw
                    )
                })?;
                if ms == 0 {
                    return Err("HAKO_HEALTHCHECK_TIMEOUT_MS must be > 0".to_string());
                }
                ms
            } else if let Some(hc) = manifest_hc {
                hc.timeout_ms
            } else {
                DEFAULT_HEALTHCHECK_TIMEOUT_MS
            }
        }
    };

    Ok(HealthcheckParams {
        host,
        port,
        path,
        timeout_ms,
    })
}

fn parse_port_env(name: &str, raw: &str) -> Result<u16, String> {
    let port = raw
        .parse::<u16>()
        .map_err(|_| format!("invalid {} {:?}: expected 1..=65535", name, raw))?;
    if port == 0 {
        return Err(format!("invalid {} 0: expected 1..=65535", name));
    }
    Ok(port)
}

fn non_empty_env(key: &str) -> Option<String> {
    env::var(key).ok().filter(|v| !v.is_empty())
}

fn print_usage() {
    eprintln!(
        "\
hako {} - Shell-less PID 1 launcher and HTTP healthcheck runner for Elixir Mix releases

USAGE:
  hako [--release-root <PATH>] start [--pre-start <EXPR>]... [--append-pre-start <EXPR>]... [--skip-pre-start]
  hako [--release-root <PATH>] eval <EXPR> [-- <ARGS>...]
  hako [--release-root <PATH>] healthcheck [--host <HOST>] [--port <PORT>] [--path <PATH>] [--timeout-ms <MS>]
  hako --version | --help",
        VERSION
    );
}
