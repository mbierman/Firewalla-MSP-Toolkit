# !/bin/bash
version="2.1.0"
set -o pipefail
  
 MSP="" # The first part of your MSP URL
 token="" # Your MSP API token
 owner="" # The owner ID for fetching lists
 backuppath="" # The base path to save the rules e.g. /Users/michael/Documents/Firewalla
 default_gid="" # Box ID for your Firewalla

# --- Assumes MSP, token, backuppath, version and default_gid are defined above ---
# Global variables to hold the fetched JSON data
json=""
boxes_json=""
version="${version:-1.0}"

# jq helper: flatten target.value (string, array or object) to a comma-separated string
target_value_parser='def parse_target_value: .target.value as $val | if $val == null then "" elif ($val | type) == "array" then ([$val[] | tostring] | join(", ")) elif ($val | type) == "object" then ([$val[] | tostring] | join(", ")) else ($val | tostring) end;'

# Call the MSP API; extra curl args (e.g. a query) are passed through
api_get() {
    local path="$1"
    shift
    curl -sfS --get "https://${MSP}.firewalla.net${path}" \
        -H "Authorization: Token ${token}" \
        -H "Content-Type: application/json" "$@"
}

require_env() {
    if [[ -z "$MSP" ]]; then
        echo "Error: You need an MSP!"
        exit 1
    elif [[ -z "$token" ]]; then
        echo "Error: You need your MSP token"
        exit 1
    fi
}

fetch_boxes() {
    require_env
    echo "Fetching boxes from https://${MSP}.firewalla.net/v2/boxes..."
    if ! boxes_json=$(api_get /v2/boxes); then
        echo "Error: Failed to fetch boxes. Check connectivity or token."
        exit 1
    fi
}

# Fetch rules. Optional $1 = box GID to filter rules server-side.
fetch_rules() {
    local gid="${1:-}"
    require_env

    echo "Fetching rules from https://${MSP}.firewalla.net/v2/rules${gid:+ (box $gid)}..."
    if [[ -n "$gid" ]]; then
        json=$(api_get /v2/rules --data-urlencode "query=box.id:${gid}") || { echo "Error: Failed to fetch rules."; exit 1; }
    else
        json=$(api_get /v2/rules) || { echo "Error: Failed to fetch rules."; exit 1; }
    fi

    local err_msg
    if ! err_msg=$(printf '%s' "$json" | jq -e 'type == "object" and (.results | type == "array")' 2>&1 >/dev/null); then
        echo "Error: Unexpected response format ($err_msg)." >&2
        printf 'Response preview: %.300s\n' "$json" >&2
        exit 1
    fi

    # No pagination is documented for /v2/rules: warn if fewer results than count
    printf '%s\n' "$json" | jq -r 'if (.count // (.results|length)) > (.results|length)
        then "Warning: got \(.results|length) of \(.count) rules; some may be missing" else empty end' >&2
}

# Fetch target lists for one owner (box GID or "global").
# Returns 0 if at least 1 non-empty result is found, 1 if empty (ignored), 2 on API/jq error.
fetch_target_lists_owner() {
    local owner="$1"
    local outfile="${2:-}"
    local raw filtered

    raw=$(api_get /v2/target-lists --data-urlencode "owner=${owner}") || return 2

    if ! printf '%s\n' "$raw" | jq -e 'type == "array"' > /dev/null 2>&1; then
        echo "Warning: Unexpected target-lists format for owner '$owner'; skipping." >&2
        return 2
    fi

    if [[ -n "${filter_query:-}" ]]; then
        filtered=$(printf '%s\n' "$raw" | jq -r ".[] | ${filter_query}" 2>/dev/null | sed '/^[[:space:]]*$/d') || return 2
        if [[ -z "$filtered" ]]; then
            return 1
        fi
        if [[ -n "$outfile" ]]; then
            printf '%s\n' "$filtered" | tee "$outfile"
            echo "Success"
        fi
        return 0
    fi

    # Default JSON mode: require at least 1 item in the array
    if ! printf '%s\n' "$raw" | jq -e 'length > 0' > /dev/null 2>&1; then
        return 1
    fi

    if [[ -n "$outfile" ]]; then
        printf '%s\n' "$raw" | jq '.' > "$outfile"
        echo "Success"
    fi
    return 0
}

# Backup target lists for a list of owners, ignoring empty global/box responses
backup_target_lists() {
    local owner folder_name target_dir outfile rc

    for owner in "$@"; do
        folder_name=$(get_box_folder_name "$owner")
        target_dir="$backuppath/target-lists/$folder_name"
        outfile="$target_dir/target-lists.json"

        if fetch_target_lists_owner "$owner" ""; then
            check_dir "$target_dir"
            fetch_target_lists_owner "$owner" "$outfile" > /dev/null
            echo "Backed up target lists for owner '$owner' -> $outfile"
        else
            rc=$?
            if [[ "$rc" -eq 1 ]]; then
                echo "Skipping empty target lists for owner '$owner'"
            else
                echo "Warning: Failed to fetch target lists for owner '$owner'; skipping." >&2
            fi
        fi
    done
}

# Resolve a GID to a filesystem-safe folder name (falls back to the GID)
get_box_folder_name() {
    local gid="$1"

    if [[ -z "$gid" || "$gid" == "global" ]]; then
        echo "global"
        return
    fi

    local box_name
    box_name=$(printf '%s\n' "$boxes_json" | jq -r --arg gid "$gid" '
        (if type == "array" then .[] elif type == "object" and .results then .results[] else empty end)
        | select(.gid == $gid) | .name' 2>/dev/null | head -n 1)

    if [[ -z "$box_name" || "$box_name" == "null" ]]; then
        echo "$gid"
    else
        # trim, collapse whitespace to "_", keep only safe characters (quote-safe, unlike xargs)
        printf '%s\n' "$box_name" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/[[:space:]]\{1,\}/_/g' | tr -cd '[:alnum:]_-'
    fi
}

# Create a directory if needed
check_dir() {
    local target_dir="$1"
    if [[ -z "$target_dir" ]]; then
        echo "Error: Directory path is empty."
        exit 1
    fi
    if [ ! -d "$target_dir" ]; then
        mkdir -p "$target_dir" && echo "Directory created: $target_dir"
    fi
}

# --- Main Command Handling ---

if [ "$1" = "-j" ]; then
    if [[ -z "$backuppath" ]]; then
        echo "Error: backuppath is not set"
        exit 1
    fi

    fetch_boxes

    if [ "$2" = "--all" ]; then
        fetch_rules
        echo "Starting JSON backup of rules for ALL boxes..."

        old_ifs="$IFS"
        IFS=$'\n'
        rule_rows=$(printf '%s\n' "$json" | jq -r -c '.results[] | [(.gid // .group // "global"), .id, (@json | @base64)] | @tsv')
        set -f
        for row in $rule_rows; do
            set +f
            IFS=$'\t' read -r rule_box_gid current_id b64_json <<EOF
$row
EOF
            folder_name=$(get_box_folder_name "$rule_box_gid")
            target_dir="$backuppath/$folder_name"
            check_dir "$target_dir"

            echo "Backing up Rule: $current_id to folder: $folder_name"
            printf '%s' "$b64_json" | base64 -D 2>/dev/null | jq '.' > "$target_dir/$current_id.json" \
                || printf '%s' "$b64_json" | base64 --decode | jq '.' > "$target_dir/$current_id.json"
        done
        set +f
        IFS="$old_ifs"
    else
        if [[ -z "$default_gid" || "$default_gid" == "YOUR_DEFAULT_BOX_GID_HERE" ]]; then
            echo "Error: Default GID is not configured. Please define 'default_gid' or pass '--all'."
            exit 1
        fi

        fetch_rules "$default_gid"

        folder_name=$(get_box_folder_name "$default_gid")
        target_dir="$backuppath/$folder_name"
        check_dir "$target_dir"

        echo "Starting JSON backup of rules for default box: $folder_name ($default_gid)"

        old_ifs="$IFS"
        IFS=$'\n'
        rule_rows=$(printf '%s\n' "$json" | jq -r -c --arg def_gid "$default_gid" '.results[] | select(.gid == $def_gid) | [.id, (@json | @base64)] | @tsv')
        set -f
        for row in $rule_rows; do
            set +f
            IFS=$'\t' read -r current_id b64_json <<EOF
$row
EOF
            echo "Backing up default box JSON: $current_id"
            printf '%s' "$b64_json" | base64 -D 2>/dev/null | jq '.' > "$target_dir/$current_id.json" \
                || printf '%s' "$b64_json" | base64 --decode | jq '.' > "$target_dir/$current_id.json"
        done
        set +f
        IFS="$old_ifs"
    fi

    echo "JSON backup complete!"

elif [ "$1" = "-t" ]; then
    if [[ -z "$backuppath" ]]; then
        echo "Error: backuppath is not set"
        exit 1
    fi

    fetch_boxes

    if [ "$2" = "--all" ]; then
        old_ifs="$IFS"
        IFS=$'\n'
        gid_list=$(printf '%s\n' "$boxes_json" | jq -r '
            (if type == "array" then .[] elif type == "object" and .results then .results[] else empty end)
            | .gid // empty')
        set -f
        box_gids=()
        for gid in $gid_list; do
            [[ -n "$gid" ]] && box_gids+=("$gid")
        done
        set +f
        IFS="$old_ifs"

        if [ "${#box_gids[@]}" -gt 0 ]; then
            backup_target_lists "global" "${box_gids[@]}"
        else
            backup_target_lists "global"
        fi
    else
        if [[ -z "$default_gid" || "$default_gid" == "YOUR_DEFAULT_BOX_GID_HERE" ]]; then
            echo "Error: Default GID is not configured. Please define 'default_gid' or pass '--all'."
            exit 1
        fi
        backup_target_lists "global" "$default_gid"
    fi

    echo "Target lists backup complete!"

elif [ "$1" = "-s" ]; then
    fetch_rules

    if [ -n "$2" ] && [ "$2" != "--all" ]; then
        rule_id="$2"

        result=$(printf '%s\n' "$json" | jq -r --arg rule_id "$rule_id" "$target_value_parser"'
            .results[] | select(.id == $rule_id) |
            [.action, (.direction // "bidirection"), (.status // "active"), (.target.type // ""), parse_target_value] | @tsv')

        if [ -z "$result" ]; then
            echo "Error: No rule found for ID: $rule_id"
        else
            IFS=$'\t' read -r rule_action rule_direction rule_status target_type target_value <<EOF
$result
EOF
            target_value=${target_value:-NONE}

            echo "Rule ID: $rule_id"
            echo "---"
            echo "Action: $rule_action"
            echo "Direction: $rule_direction"
            echo "Status: $rule_status"
            echo "Target Type: $target_type"
            echo "Target Value(s): $target_value"
        fi
    else
        echo "Listing all Rules (ID | Action | Status | Target Type | Target Value(s)):"
        echo "---"
        printf '%s\n' "$json" | jq -r "$target_value_parser"'
            .results[] |
            parse_target_value as $target_val |
            "\(.id) | \(.action) | \(.status // "active") | \(.target.type // "") | \(if $target_val == "" then "NONE" else $target_val end)"'
    fi

else
    echo "MSP Rule Backup Tool (Version $version)"
    echo "Usage:"
    echo "    $0 -j              # Backup rules only for the configured default box GID ($default_gid)"
    echo "    $0 -j --all        # Backup all rules, sorted into folders named by box (or group / global)."
    echo "    $0 -t              # Backup target lists for global and default box GID (skips empty)."
    echo "    $0 -t --all        # Backup target lists for global and all boxes (skips empty)."
    echo "    $0 -s <id>         # Search: Show rule details for a specific ID."
    echo "    $0 -s              # Search: List all rule IDs and key details."
fi
