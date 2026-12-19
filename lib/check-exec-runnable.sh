#!/usr/bin/env bash
set -euo pipefail

hako_bin="$1"
manifest_path="$2"
app_root="$3"
store_paths_file="$4"
cmd_invokes_start="$5"
rootfs_base="$6"
launcher_root="$7"

# 1. Run /bin/hako validate against the staged manifest.
"$hako_bin" validate --config "$manifest_path"

# 2. If OCI Cmd invokes `start`, require "command" in the manifest.
if [ "$cmd_invokes_start" = "true" ]; then
  if ! jq -e '.command != null' "$manifest_path" >/dev/null; then
    echo "ERROR: hako mkImage: OCI cmd invokes 'start', but manifest ${manifest_path} omits \"command\"" >&2
    exit 1
  fi
fi

normalize_abs_path() {
  local raw="$1"
  local IFS='/'
  local -a parts=()
  local -a stack=()
  read -r -a parts <<< "$raw"
  for part in "${parts[@]}"; do
    case "$part" in
      ""|".") ;;
      "..")
        if [ "${#stack[@]}" -gt 0 ]; then
          unset 'stack[${#stack[@]}-1]'
          stack=("${stack[@]}")
        fi
        ;;
      *)
        stack+=("$part")
        ;;
    esac
  done
  if [ "${#stack[@]}" -eq 0 ]; then
    printf '/\n'
  else
    local joined
    joined="$(IFS='/'; printf '%s' "${stack[*]}")"
    printf '/%s\n' "$joined"
  fi
}

# Resolves a container-absolute path inside the assembled image (app_root,
# launcher_root, rootfs_base, or a Nix store path present in store_paths_file),
# following symlinks cleanly up to 40 hops. Prints the real host file path.
resolve_in_image() {
  local current
  current="$(normalize_abs_path "$1")"
  local depth=0

  while [ "$depth" -lt 40 ]; do
    depth=$((depth + 1))
    local host_path=""

    case "$current" in
      /nix/store/*)
        local store_root
        store_root="$(printf '%s\n' "$current" | cut -d/ -f1-4)"
        if ! grep -qxF -- "$store_root" "$store_paths_file"; then
          return 1
        fi
        if [ -e "$current" ] || [ -L "$current" ]; then
          host_path="$current"
        else
          return 1
        fi
        ;;
      *)
        if [ -e "${app_root}${current}" ] || [ -L "${app_root}${current}" ]; then
          host_path="${app_root}${current}"
        elif [ -e "${launcher_root}${current}" ] || [ -L "${launcher_root}${current}" ]; then
          host_path="${launcher_root}${current}"
        elif [ -e "${rootfs_base}${current}" ] || [ -L "${rootfs_base}${current}" ]; then
          host_path="${rootfs_base}${current}"
        else
          return 1
        fi
        ;;
    esac

    if [ -L "$host_path" ]; then
      local target
      target="$(readlink "$host_path")"
      case "$target" in
        /*)
          current="$(normalize_abs_path "$target")"
          ;;
        *)
          local parent
          parent="$(dirname "$current")"
          current="$(normalize_abs_path "${parent}/${target}")"
          ;;
      esac
    else
      printf '%s\n' "$host_path"
      return 0
    fi
  done

  return 1
}

check_elf_interpreter() {
  local label="$1"
  local real_file="$2"
  local interp
  interp="$(readelf -lW "$real_file" 2>/dev/null | sed -nE 's/.*\[Requesting program interpreter: ([^]]+)\].*/\1/p' | head -n 1 || true)"

  if [ -z "$interp" ]; then
    # Statically linked ELF binary: no dynamic interpreter required.
    return 0
  fi

  local resolved_interp=""
  if ! resolved_interp="$(resolve_in_image "$interp")" || [ ! -f "$resolved_interp" ]; then
    echo "ERROR: hako exec runnability check failed for ${label}" >&2
    echo "  Missing ELF interpreter in image: ${interp}" >&2
    return 1
  fi
  return 0
}

check_executable() {
  local label="$1"
  local exe_path="$2"

  local real_file=""
  if ! real_file="$(resolve_in_image "$exe_path")"; then
    echo "ERROR: hako exec runnability check failed for ${label}" >&2
    echo "  Executable does not exist in image: ${exe_path}" >&2
    return 1
  fi

  if [ ! -f "$real_file" ]; then
    echo "ERROR: hako exec runnability check failed for ${label}" >&2
    echo "  Path is not a regular file: ${exe_path}" >&2
    return 1
  fi

  if [ ! -x "$real_file" ]; then
    echo "ERROR: hako exec runnability check failed for ${label}" >&2
    echo "  File is not executable: ${exe_path}" >&2
    return 1
  fi

  # Inspect first 4 bytes to distinguish ELF vs #! script.
  local magic
  magic="$(od -An -tx1 -N4 "$real_file" | tr -d ' \n')"

  case "$magic" in
    7f454c46*)
      check_elf_interpreter "${label} (${exe_path})" "$real_file"
      ;;
    2321*)
      local shebang_line
      shebang_line="$(head -n 1 "$real_file" | tr -d '\r')"
      local shebang_body="${shebang_line#\#!}"
      # Trim leading whitespace and take first token as interpreter path.
      shebang_body="${shebang_body#"${shebang_body%%[![:space:]]*}"}"
      local interp="${shebang_body%%[[:space:]]*}"
      if [ -z "$interp" ]; then
        echo "ERROR: hako exec runnability check failed for ${label} (${exe_path})" >&2
        echo "  Empty #! script interpreter" >&2
        return 1
      fi
      local interp_real=""
      if ! interp_real="$(resolve_in_image "$interp")" || [ ! -f "$interp_real" ] || [ ! -x "$interp_real" ]; then
        echo "ERROR: hako exec runnability check failed for ${label} (${exe_path})" >&2
        echo "  Missing or non-executable script interpreter in image: ${interp}" >&2
        return 1
      fi
      local interp_magic
      interp_magic="$(od -An -tx1 -N4 "$interp_real" | tr -d ' \n')"
      case "$interp_magic" in
        7f454c46*)
          check_elf_interpreter "${label} (${exe_path}) script interpreter (${interp})" "$interp_real"
          ;;
      esac
      ;;
    *)
      echo "ERROR: hako exec runnability check failed for ${label} (${exe_path})" >&2
      echo "  File is neither an ELF binary nor a #! script (magic: ${magic})" >&2
      return 1
      ;;
  esac
}

failures=0

cmd_bin="$(jq -r 'if .command != null then .command[0] else empty end' "$manifest_path")"
if [ -n "$cmd_bin" ]; then
  if ! check_executable "command[0]" "$cmd_bin"; then
    failures=$((failures + 1))
  fi
fi

pre_count="$(jq -r '(.pre_start // []) | length' "$manifest_path")"
idx=0
while [ "$idx" -lt "$pre_count" ]; do
  pre_bin="$(jq -r --argjson i "$idx" '.pre_start[$i][0]' "$manifest_path")"
  if ! check_executable "pre_start[${idx}][0]" "$pre_bin"; then
    failures=$((failures + 1))
  fi
  idx=$((idx + 1))
done

if [ "$failures" -gt 0 ]; then
  echo "ERROR: hako exec runnability check failed with ${failures} error(s)." >&2
  exit 1
fi
