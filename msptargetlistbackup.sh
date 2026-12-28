#/bin/bash
set -o pipefail

MSP="" #MSP subdomain
token="" #MSP Token
default_box_id="" # Default box GUID for -j (or set boxGID below)
boxGID="${boxGID:-$default_box_id}"
default_box_name="${default_box_name:-boxname}" # change "boxname" to the default box name of the ID above.
base_target_dir="" # e.g. /Users/michael/Documents/Applications/Firewalla/target lists
global="${base_target_dir}/global"
goldplus="${base_target_dir}/${default_box_name}"

# Optional box GUID -> folder name map (Bash 3.2 compatible)
get_box_name() {
  local owner_id="$1"
  case "$owner_id" in
    "global")
      printf '%s' "global"
      ;;
    "$boxGID"|"$default_box_id")
      printf '%s' "$default_box_name"
      ;;
    "25509ec0-b512-413e-bf5a-d75b7c88f191")
      printf '%s' "woodstock"
      ;;
    "51f86711-d7a3-4745-a8e4-93627b3cb772")
      printf '%s' "gold-work"
      ;;
    *)
      printf '%s' "$owner_id"
      ;;
  esac
}

# Known box IDs to back up when no flags are passed (plus "global")
ALL_BOX_IDS=(
  "$boxGID"
)

save_target_lists_for_owner() {
  local owner="$1"
  local box_folder outdir raw tmpfile count=0
  local name safe_name item_json

  if [[ -z "$owner" ]]; then
    echo "Skipping empty owner ID." >&2
    return 0
  fi
  if [[ -z "$MSP" ]]; then
    echo "Error: MSP is not set." >&2
    return 1
  fi
  if [[ -z "$token" ]]; then
    echo "Error: token is not set." >&2
    return 1
  fi

  box_folder=$(get_box_name "$owner")
  outdir="${base_target_dir}/${box_folder}"
  mkdir -p "$outdir" || return 1

  raw=$(
    curl --silent --show-error --fail --location \
      "https://${MSP}.firewalla.net/v2/target-lists?owner=${owner}" \
      --header "Authorization: Token ${token}" \
      --header "Content-Type: application/json"
  ) || return 1

  tmpfile=$(mktemp "${TMPDIR:-/tmp}/fw_targets.XXXXXX") || return 1

  printf '%s\n' "$raw" | jq -c '
    (if type == "array" then . else (.data // .items // .results // []) end)
    | .[]
    | select(type == "object")
  ' > "$tmpfile" || {
    rm -f "$tmpfile"
    return 1
  }

  while IFS= read -r item_json; do
    [ -z "$item_json" ] && continue

    name=$(printf '%s\n' "$item_json" | jq -r '.name // "unnamed"')
    safe_name=$(printf '%s' "$name" | tr -c 'A-Za-z0-9._ -' '_' | sed -E 's/[[:space:]]+/_/g; s/_+/_/g; s/^_+|_+$//g')
    [ -z "$safe_name" ] && safe_name="unnamed"

    printf '%s\n' "$item_json" | jq '.' > "${outdir}/${safe_name}.js"
    echo "Saved: ${outdir}/${safe_name}.js"
    count=$((count + 1))
  done < "$tmpfile"

  rm -f "$tmpfile"
  echo "Done (${box_folder}): ${count} target list(s) -> ${outdir}"
}

# --- Argument Parsing ---
mode="${1:-all}"
owner_arg="${2:-}"

case "$mode" in
  -j)
    target_owner="${owner_arg:-${default_box_id:-$boxGID}}"
    save_target_lists_for_owner "$target_owner"
    ;;
  global)
    save_target_lists_for_owner "global"
    ;;
  all|"")
    for id in "${ALL_BOX_IDS[@]}"; do
      save_target_lists_for_owner "$id"
    done
    save_target_lists_for_owner "global"
    ;;
  *)
    # Allow passing a box ID/name directly as first arg
    save_target_lists_for_owner "$mode"
    ;;
esac
