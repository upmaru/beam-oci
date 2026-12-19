#!/usr/bin/env bash
set -euo pipefail

app_root="$1"
store_paths_file="$2"
config_refs_path="$3"

is_forbidden_name() {
  case "$1" in
    sh|bash|dash|ash|zsh|ksh|mksh|fish|busybox|toybox|apk|apt|apt-get|dpkg|curl|nix)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

failures=0

report_forbidden() {
  local kind="$1"
  local file_path="$2"
  local store_path="$3"
  echo "ERROR: hako mkImage forbids shells, shell shims, package managers, curl, and musl in runtime images." >&2
  echo "  Reason: ${kind}" >&2
  echo "  Forbidden file: ${file_path}" >&2
  echo "  Store path: ${store_path}" >&2
  failures=$((failures + 1))
}

# 1. Inspect the entire staged application tree ($app_root).
while IFS= read -r -d '' entry; do
  rel="${entry#"$app_root"}"
  base="$(basename "$entry")"

  # Check musl libraries/loaders in the application tree.
  case "$rel" in
    */lib/*musl*|*/lib64/*musl*|*/ld-musl-*)
      report_forbidden "musl library/loader in application tree" "$rel" "$app_root"
      ;;
  esac

  if is_forbidden_name "$base"; then
    # Reject any symlink (including dangling symlinks such as bin/sh -> /bin/hako),
    # any executable file, or any file under bin/, sbin/, or libexec/.
    if [ -L "$entry" ] || [ -x "$entry" ]; then
      report_forbidden "forbidden executable or symlink in application tree" "$rel" "$app_root"
    else
      case "$rel" in
        */bin/*|*/sbin/*|*/libexec/*)
          report_forbidden "forbidden file in bin/sbin/libexec of application tree" "$rel" "$app_root"
          ;;
      esac
    fi
  fi
done < <(find "$app_root" \( -type f -o -type l \) -print0)

# 2. Inspect every Nix store path in the full runtime closure.
while IFS= read -r store_path; do
  [ -z "$store_path" ] && continue

  # Skip the build-time config-refs helper file itself; its referenced store paths are scanned.
  if [ "$store_path" = "$config_refs_path" ]; then
    continue
  fi

  # The application tree was already scanned recursively above.
  if [ "$store_path" = "$app_root" ]; then
    continue
  fi

  store_base="$(basename "$store_path")"
  # Strip the 32-char Nix hash + '-' prefix so hash characters never cause false positives.
  store_name="${store_base#*-}"

  case "$store_name" in
    *musl*)
      report_forbidden "musl store path in runtime closure" "$store_path" "$store_path"
      ;;
  esac

  if [ -d "$store_path" ]; then
    for subdir in bin sbin libexec usr/bin usr/sbin usr/libexec; do
      if [ -d "$store_path/$subdir" ]; then
        while IFS= read -r -d '' entry; do
          base="$(basename "$entry")"
          if is_forbidden_name "$base"; then
            report_forbidden "forbidden executable or symlink in Nix store closure" "$entry" "$store_path"
          fi
        done < <(find "$store_path/$subdir/" \( -type f -o -type l \) -print0)
      fi
    done

    for libdir in lib lib64 usr/lib usr/lib64; do
      if [ -d "$store_path/$libdir" ]; then
        while IFS= read -r -d '' entry; do
          report_forbidden "musl library/loader in Nix store closure" "$entry" "$store_path"
        done < <(find "$store_path/$libdir/" \( -type f -o -type l \) -name '*musl*' -print0)
      fi
    done
  elif [ -L "$store_path" ] || [ -x "$store_path" ]; then
    if is_forbidden_name "$store_name"; then
      report_forbidden "forbidden executable store path in runtime closure" "$store_path" "$store_path"
    fi
  fi
done < "$store_paths_file"

if [ "$failures" -gt 0 ]; then
  echo "ERROR: hako content check failed with ${failures} violation(s)." >&2
  echo "Hint: trace why a dependency entered the image closure with: nix why-depends <input-store-path> <forbidden-store-path>" >&2
  exit 1
fi
