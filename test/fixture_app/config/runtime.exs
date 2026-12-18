import Config

config :fixture_app,
  port: String.to_integer(System.get_env("PORT", "4000")),
  greeting: System.get_env("FIXTURE_GREETING", "hello-from-runtime"),
  pre_start_marker_path: System.get_env("PRE_START_MARKER_PATH", "/tmp/fixture_pre_start.marker"),
  fail_pre_start: System.get_env("FAIL_PRE_START") == "true"
