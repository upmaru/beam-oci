#!/usr/bin/env bash
set -euo pipefail

IMAGE="${1:-hako-fixture:test}"
CONTAINER_NAME="hako-ci-test-$$"

cleanup() {
  docker rm -f "${CONTAINER_NAME}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "==> 1. Verify OCI metadata (non-root user, entrypoint, cmd)"
user="$(docker inspect --format '{{.Config.User}}' "${IMAGE}")"
[[ "${user}" == "1001:1001" ]] || { echo "FAIL: expected User 1001:1001, got ${user}" >&2; exit 1; }

echo "==> 2. Verify /bin/sh does not exist and cannot be executed"
if docker run --rm --entrypoint /bin/sh "${IMAGE}" -c 'echo should-not-run' >/dev/null 2>&1; then
  echo "FAIL: /bin/sh executed inside shell-less image!" >&2
  exit 1
fi

echo "==> 3. Verify built-in /tmp is writable by non-root user (without --tmpfs)"
docker run --rm "${IMAGE}" eval 'File.write!("/tmp/builtin_tmp_check", "ok") && IO.puts("builtin_tmp_writable=true")' | grep -q '^builtin_tmp_writable=true$'

echo "==> 4. Verify standalone eval loads runtime.exs, OpenSSL crypto, cacert, libsodium, tzdata, and DNS"
eval_out="$(docker run --rm --read-only --tmpfs /tmp:rw,nosuid,nodev,mode=1777 -e FIXTURE_GREETING=from-eval "${IMAGE}" eval 'FixtureApp.Release.print_checks()')"
echo "${eval_out}"
grep -q '^greeting=from-eval$' <<< "${eval_out}"
grep -q '^crypto_ok=true$' <<< "${eval_out}"
grep -q '^tls_ok=true$' <<< "${eval_out}"
grep -q '^libsodium_present=true$' <<< "${eval_out}"
grep -q '^tzdata_present=true$' <<< "${eval_out}"
grep -q '^nsswitch_present=true$' <<< "${eval_out}"
grep -q '^localhost_resolves=true$' <<< "${eval_out}"
cacerts_count="$(sed -n 's/^cacerts_count=//p' <<< "${eval_out}")"
(( cacerts_count >= 50 )) || { echo "FAIL: expected >= 50 CA certs, got ${cacerts_count}" >&2; exit 1; }

echo "==> 5. Verify failing pre_start aborts boot with its non-zero exit code (42)"
set +e
docker run --rm --read-only --tmpfs /tmp:rw,nosuid,nodev,mode=1777 -e FAIL_PRE_START=true "${IMAGE}"
fail_rc=$?
set -e
[[ "${fail_rc}" -eq 42 ]] || { echo "FAIL: expected exit code 42 from failing pre_start, got ${fail_rc}" >&2; exit 1; }

echo "==> 6. Start container with --read-only rootfs, --tmpfs /tmp, custom PORT and runtime.exs env"
docker run -d \
  --name "${CONTAINER_NAME}" \
  --read-only \
  --tmpfs /tmp:rw,nosuid,nodev,mode=1777 \
  -e FIXTURE_GREETING=ro-container-ok \
  -e PORT=4010 \
  -p 127.0.0.1::4010 \
  "${IMAGE}" >/dev/null

echo "==> 7. Wait for built-in /bin/hako healthcheck (inherits hako.json path + PORT env)"
healthy=0
for _ in $(seq 1 50); do
  if docker exec "${CONTAINER_NAME}" /bin/hako healthcheck; then
    healthy=1
    break
  fi
  sleep 0.2
done
if [[ "${healthy}" -ne 1 ]]; then
  echo "FAIL: /bin/hako healthcheck never succeeded" >&2
  docker logs "${CONTAINER_NAME}" >&2 || true
  exit 1
fi

echo "==> 8. Verify /bin/hako healthcheck returns non-zero on HTTP 500"
if docker exec "${CONTAINER_NAME}" /bin/hako healthcheck --path /unhealthy >/dev/null 2>&1; then
  echo "FAIL: /bin/hako healthcheck --path /unhealthy unexpectedly succeeded" >&2
  exit 1
fi

echo "==> 9. Verify HTTP /health response reflects pre_start, runtime.exs, and native libs"
mapped_port="$(docker port "${CONTAINER_NAME}" 4010/tcp | head -n1 | awk -F: '{print $NF}')"
body="$(curl -fsS "http://127.0.0.1:${mapped_port}/health")"
echo "GET /health -> ${body}"
jq -e '
  .status == "ok"
  and .greeting == "ro-container-ok"
  and .pre_start_marker == "pre_start_ok:ro-container-ok"
  and .crypto_ok == true
  and .tls_ok == true
  and .cacerts_count >= 50
  and .libsodium_present == true
  and .tzdata_present == true
  and .nsswitch_present == true
  and .localhost_resolves == true
' <<< "${body}" >/dev/null

echo "==> 10. Verify SIGTERM triggers graceful BEAM shutdown with exit code 0"
docker kill --signal=SIGTERM "${CONTAINER_NAME}" >/dev/null
exit_code="$(docker wait "${CONTAINER_NAME}")"
logs="$(docker logs "${CONTAINER_NAME}" 2>&1 || true)"
echo "--- container logs ---"
echo "${logs}"
echo "----------------------"
[[ "${exit_code}" -eq 0 ]] || { echo "FAIL: expected graceful SIGTERM exit code 0, got ${exit_code}" >&2; exit 1; }
grep -q 'FixtureApp shutting down gracefully' <<< "${logs}"

echo "ALL CONTAINER INTEGRATION CHECKS PASSED (${IMAGE})"
