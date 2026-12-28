#!/bin/bash
set -o pipefail

# --- Config (same variables as earlier scripts) ---
MSP="kaleb" # The first part of the MSP URL
token=""            # MSP token (raw token or "Token <value>")
token="" # The MSP token
boxGID=""           # Fallback box GUID
default_box_id="$boxGID"
DATE="${DATE:-$(date -u '+%Y-%m-%d %H:%M:%S UTC')}"

usage() {
  echo "Usage: ${0##*/} [-n|--dry-run] [-m|--method PATCH|PUT] [--force-owner] <filename.js|path/to/target-list.js>" >&2
  echo "  Pass a path to the target list. A bare filename is allowed only if it is in the current directory." >&2
  exit 1
}

dry_run=0
force_owner=0
update_method="PATCH"
file=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    -n|--dry-run)
      dry_run=1
      shift
      ;;
    --force-owner)
      force_owner=1
      shift
      ;;
    -m|--method)
      shift
      [ "$#" -gt 0 ] || usage
      update_method=$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')
      case "$update_method" in
        PATCH|PUT) ;;
        *)
          echo "Error: unsupported update method '$1' (use PATCH or PUT)." >&2
          exit 1
          ;;
      esac
      shift
      ;;
    -h|--help)
      usage
      ;;
    *)
      if [ -n "$file" ]; then
        usage
      fi
      file="$1"
      shift
      ;;
  esac
done

[ -n "$file" ] || usage

# Strict path rule: bare filenames are permitted ONLY in the current working directory.
case "$file" in
  */*)
    [ -f "$file" ] || { echo "Error: file not found at specified path: $file" >&2; exit 1; }
    ;;
  *)
    [ -f "${PWD}/${file}" ] || {
      echo "Error: '$file' is not in the current directory (${PWD}). Specify a path." >&2
      exit 1
    }
    file="${PWD}/${file}"
    ;;
esac

for var in MSP token; do
  if [ -z "${!var:-}" ]; then
    echo "Error: required variable '$var' is not set." >&2
    exit 1
  fi
done

for cmd in curl jq; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "Error: required command not found: $cmd" >&2
    exit 1
  }
done

clean_token="${token#Token }"
clean_token="${clean_token#"${clean_token%%[![:space:]]*}"}"
clean_token="${clean_token%"${clean_token##*[![:space:]]}"}"
auth_header="Token ${clean_token}"

# Parse local .js (JSON) backup, supporting wrapped or top-level objects
list_json=$(jq -c '
  if type == "object" then
    (.data // .targetList // .target_list // .)
  else
    empty
  end
' "$file") || {
  echo "Error: invalid JSON in $file" >&2
  exit 1
}

[ -n "$list_json" ] || {
  echo "Error: no target-list object found in $file" >&2
  exit 1
}

list_id=$(printf '%s\n' "$list_json" | jq -r '.id // empty')
list_name=$(printf '%s\n' "$list_json" | jq -r '.name // "unnamed"')

# Respect explicit owner/gid in the target list first; fall back to boxGID/default_box_id, then global
owner=$(printf '%s\n' "$list_json" | jq -r '.owner // .gid // empty')
if [ -z "$owner" ]; then
  owner="${default_box_id:-${boxGID:-global}}"
fi

# Build clean PATCH/PUT payload (strips immutable/server-managed fields including owner)
patch_payload=$(printf '%s\n' "$list_json" | jq -c '
  del(.id, .owner, .gid, .lastUpdated, .createdAt, .updatedAt)
  | .notes = (.notes // .note // "")
  | .targets = (
      if (.targets | type) == "array" then
        [.targets[] | tostring | select(length > 0)] | unique
      elif (.targetsText | type) == "string" then
        [.targetsText | split("\n")[] | gsub("^\\s+|\\s+$"; "") | select(length > 0 and (startswith("#") | not))] | unique
      else
        []
      end
    )
  | if (.targetsText | type) != "string" then
      .targetsText = (.targets | join("\n"))
    else
      .
    end
')

# Build POST payload (mutable fields + explicit box/global owner for creation)
create_payload=$(printf '%s\n' "$patch_payload" | jq -c --arg owner "$owner" '
  . + { owner: $owner }
')

base_url="https://${MSP}.firewalla.net/v2/target-lists"

exists=0
lookup_body=""
remote_owner=""
http_code="000"

if [ -n "$list_id" ]; then
  tmp_body=$(mktemp "${TMPDIR:-/tmp}/fw_lookup.XXXXXX")
  trap 'rm -f "$tmp_body"' EXIT

  http_code=$(
    curl --silent --show-error --location \
      --output "$tmp_body" \
      --write-out '%{http_code}' \
      "${base_url}/${list_id}" \
      --header "Authorization: ${auth_header}" \
      --header "Content-Type: application/json"
  ) || exit 1

  lookup_body=$(cat "$tmp_body")
  rm -f "$tmp_body"
  trap - EXIT

  if [ "$http_code" -ge 200 ] && [ "$http_code" -lt 300 ]; then
    exists=1
    remote_owner=$(printf '%s\n' "$lookup_body" | jq -r '.owner // .gid // empty' 2>/dev/null || true)
    if [ -n "$remote_owner" ] && [ "$remote_owner" != "$owner" ]; then
      if [ "$force_owner" -eq 1 ]; then
        echo "Warning: owner mismatch for id=${list_id} (remote=${remote_owner}, file=${owner}); continuing due to --force-owner." >&2
      else
        echo "Error: owner mismatch for id=${list_id} (remote=${remote_owner}, file=${owner}). Use --force-owner to override." >&2
        exit 1
      fi
    fi
  elif [ "$http_code" -eq 404 ]; then
    exists=0
  else
    echo "Error: lookup for id=${list_id} (owner=${owner}) returned HTTP ${http_code}" >&2
    [ -n "$lookup_body" ] && printf '%s\n' "$lookup_body" >&2
    exit 1
  fi
fi

if [ "$dry_run" -eq 1 ]; then
  if [ "$exists" -eq 1 ]; then
    echo "[DRY-RUN] Would ${update_method} existing target list id=${list_id} (name=${list_name}, owner=${owner}, remote_owner=${remote_owner:-unknown})"
  else
    echo "[DRY-RUN] Would POST new target list (name=${list_name}, owner=${owner})"
  fi
  exit 0
fi

if [ "$exists" -eq 1 ]; then
  curl --silent --show-error --fail --location \
    --request "$update_method" \
    "${base_url}/${list_id}" \
    --header "Authorization: ${auth_header}" \
    --header "Content-Type: application/json" \
    --data "$patch_payload" >/dev/null || exit 1

  echo "Target list is restored (id=${list_id}, name=${list_name}, owner=${remote_owner:-$owner}, method=${update_method})."
else
  curl --silent --show-error --fail --location \
    --request POST \
    "${base_url}" \
    --header "Authorization: ${auth_header}" \
    --header "Content-Type: application/json" \
    --data "$create_payload" >/dev/null || exit 1

  echo "Target list is recreated (name=${list_name}, owner=${owner})."
fi
