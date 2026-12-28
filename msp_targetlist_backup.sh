#/bin/bash
set -o pipefail

MSP="" #MSP subdomain
token="" #MSP Token
default_box_id="" # Default box GUID for -j (or set boxGID below)
boxGID="${boxGID:-$default_box_id}"
default_box_name="${default_box_name:-default}" # change "boxname" to the default box name of the ID above.
base_target_dir="" # e.g. /Users/michael/Documents/Firewalla/target lists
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

write_target_list_txt() {
  local item_json="$1"
  local outfile="$2"

  printf '%s\n' "$item_json" | jq -r '
    . as $item

    | def clean_comment:
        tostring
        | gsub("[\r\n]+"; " ")
        | gsub("^\\s+|\\s+$"; "");

    def format_entry($entry):
      if ($entry | type) == "string" then
        $entry
      elif ($entry | type) == "object" then
        (.target // .value // .domain // .ip // .entry // .host // "") as $val
        | (.comment // .note // .description // "") as $cmt
        | if ($val | length) > 0 then
            if ($cmt | clean_comment | length) > 0 then
              "\($val) # \($cmt | clean_comment)"
            else
              $val
            end
          else
            empty
          end
      else
        empty
      end;

    (
      if ($item | type) == "object" then
        (($item.comments // $item.notes // null) as $c
          | if $c == null then ""
            elif ($c | type) == "array" then ($c | map(clean_comment) | join(" | "))
            else ($c | clean_comment)
            end)
      else
        ""
      end
    ) as $list_comment

    | (
        ($item.targets // $item.entries // $item.items // $item.list // $item.values // []) as $raw_targets
        | if ($raw_targets | type) == "array" and ($raw_targets | length) > 0 then
            [ $raw_targets[] | format_entry(.) ]
          elif (($item.content // $item.raw // $item.text // "") | tostring | length) > 0 then
            [ (($item.content // $item.raw // $item.text) | tostring) ]
          else
            []
          end
      ) as $lines

    | (if ($list_comment | length) > 0 then ["# \($list_comment)"] else [] end) + $lines
    | .[]
  ' > "$outfile"
}

save_target_lists_for_owner() {
  local owner="$1"
  local save_json="${2:-1}"
  local save_txt="${3:-0}"
  local box_folder outdir raw tmpfile count=0
  local name safe_name item_json outfile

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

    if [[ "$save_json" -eq 1 ]]; then
      outfile="${outdir}/${safe_name}.js"
      printf '%s\n' "$item_json" | jq '.' > "$outfile"
      echo "Saved: ${outfile}"
    fi

    if [[ "$save_txt" -eq 1 ]]; then
      outfile="${outdir}/${safe_name}.txt"
      write_target_list_txt "$item_json" "$outfile" || {
        rm -f "$tmpfile"
        return 1
      }
      echo "Saved: ${outfile}"
    fi

    count=$((count + 1))
  done < "$tmpfile"

  rm -f "$tmpfile"
  echo "Done (${box_folder}): ${count} target list(s) -> ${outdir}"
}

# --- Argument Parsing ---
save_json=0
save_txt=0
args=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    -j)
      save_json=1
      shift
      ;;
    -t)
      save_txt=1
      shift
      ;;
    *)
      args+=("$1")
      shift
      ;;
  esac
done

# Default to JSON when neither -j nor -t is passed
if [[ "$save_json" -eq 0 && "$save_txt" -eq 0 ]]; then
  save_json=1
fi

mode="${args[0]:-all}"
owner_arg="${args[1]:-}"

case "$mode" in
  global)
    save_target_lists_for_owner "global" "$save_json" "$save_txt"
    ;;
  all|"")
    for id in "${ALL_BOX_IDS[@]}"; do
      save_target_lists_for_owner "$id" "$save_json" "$save_txt"
    done
    save_target_lists_for_owner "global" "$save_json" "$save_txt"
    ;;
  *)
    # Allow passing a box ID/name directly as first arg
    save_target_lists_for_owner "$mode" "$save_json" "$save_txt"
    ;;
esac
