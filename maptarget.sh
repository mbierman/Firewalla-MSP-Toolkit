#!/bin/bash
set -euo pipefail

version="3.10"

# --- Configuration Variables ---
MSP=""         # the first part of the MSP URL (exclude the "firewalla.net" portion)
token="Token " # your MSP Token
backuppath=""  # The path you want to save to
# --- End Configuration Variables ---

# Explicitly declare global variables used in the main script body
declare json=""
declare owner=""
declare active_owner=""
declare display_owner=""
declare owner_override_value=""
declare owner_override_friendly_name=""
declare input_name=""
declare resolved_id=""
declare display_for_confirmation=""

# --- Friendly Name Mappings (BASH 3.2 CASE STATEMENT - COMBINED) ---
# Use https://<MSP>.firewalla.net/api/docs/api-reference/box/ to get the IDs
get_owner_map_id() {
    local friendly_name="$1"

    case "$friendly_name" in
        # Replace placeholders below with real box GUIDs before running against the API.
        # "default" should only be used once.
        "Gold Plus Home" | "default")
            printf '%s' "REPLACE_WITH_GOLD_PLUS_HOME_GUID"
            return 0
            ;;
        "Gold Work")
            printf '%s' "REPLACE_WITH_GOLD_WORK_GUID"
            return 0
            ;;
        "Support Purple")
            printf '%s' "REPLACE_WITH_SUPPORT_PURPLE_GUID"
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# --- Hardcoded list of names for error/help messages ---
AVAILABLE_NAMES="Gold Plus Home, Gold Work, Support Purple, default"
# --- End Mappings ---

# --- Function to Resolve and Validate Owner ID ---
resolve_owner() {
    local input_owner="$1"
    local lower_owner
    lower_owner=$(printf '%s' "$input_owner" | tr '[:upper:]' '[:lower:]')

    if [[ "$lower_owner" == "global" ]]; then
        printf '%s' "global"
        return 0
    fi

    local mapped_id
    if mapped_id=$(get_owner_map_id "$input_owner") && [[ -n "$mapped_id" ]]; then
        printf '%s' "$mapped_id"
        return 0
    fi

    if [[ "$input_owner" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
        printf '%s' "$input_owner"
        return 0
    fi

    return 1
}

# --- Function to Map GUID back to Friendly Name (used for all output) ---
get_display_name() {
    local guid="$1"

    if [[ "$guid" == "global" ]]; then
        printf '%s' "global"
        return
    fi

    local gold_plus_guid
    gold_plus_guid=$(get_owner_map_id "Gold Plus Home" || true)
    if [[ -n "$gold_plus_guid" && "$guid" == "$gold_plus_guid" ]]; then
        printf '%s' "Gold Plus Home"
        return
    fi

    local names_to_check="Gold Work Support Purple"
    local name
    for name in $names_to_check; do
        local mapped_guid
        mapped_guid=$(get_owner_map_id "$name" || true)
        if [[ -n "$mapped_guid" && "$mapped_guid" == "$guid" ]]; then
            printf '%s' "$name"
            return
        fi
    done

    printf '%s' "$guid"
}

# --- Argument Pre-Processing: Handle Owner Override (-o) ---
arg_list=("$@")
temp_arg_list=("$@")
owner_index=-1

for (( i=0; i < ${#temp_arg_list[@]}; i++ )); do
    if [[ "${temp_arg_list[i]}" == "-o" ]]; then
        owner_index=$i
        break
    fi
done

if (( owner_index >= 0 )); then
    if (( owner_index + 1 < ${#temp_arg_list[@]} )); then
        input_name="${temp_arg_list[owner_index+1]}"
        if resolved_id=$(resolve_owner "$input_name"); then
            owner_override_value="$resolved_id"
            owner_override_friendly_name=$(get_display_name "$owner_override_value")

            unset 'arg_list[owner_index]'
            unset 'arg_list[owner_index+1]'
            arg_list=("${arg_list[@]}")
        else
            echo "Error: Unrecognized owner name or ID: '$input_name'" >&2
            echo "Available names: $AVAILABLE_NAMES, global" >&2
            exit 1
        fi
    fi
fi

# --- ROBUST OWNER SETTING & CONFIRMATION ---
if [[ -n "$owner_override_value" ]]; then
    display_for_confirmation="$input_name"
    if [[ "$input_name" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
        display_for_confirmation="$owner_override_friendly_name"
    fi

    echo "Owner override detected: '$display_for_confirmation' (GUID: $owner_override_value)"
    owner="$owner_override_value"
fi

# Function to handle API connection and data validation
fetch_data() {
    if [[ -z "$MSP" ]]; then
        echo "Error: You need an MSP!" >&2
        exit 1
    elif [[ -z "$token" || "$token" == "Token " ]]; then
        echo "Error: You need your MSP token" >&2
        exit 1
    fi

    if [[ -z "$owner" ]]; then
        default_id=$(get_owner_map_id "default" || true)
        if [[ -n "$default_id" ]]; then
            active_owner="$default_id"
        else
            active_owner="global"
        fi
    else
        active_owner="$owner"
    fi

    local temp_display_owner
    temp_display_owner=$(get_display_name "$active_owner")
    display_owner="${temp_display_owner:-$active_owner}"

    echo "Fetching target lists for Active Owner: $display_owner from https://${MSP}.firewalla.net..."
    json=$(curl -sS --fail "https://${MSP}.firewalla.net/v2/target-lists?owner=${active_owner}" \
        -H "Authorization: ${token}" \
        -H "Content-Type: application/json")

    if [[ -z "$json" ]]; then
        echo "Error: API call returned empty or failed. Check connectivity or token format." >&2
        exit 1
    fi

    if ! printf '%s\n' "$json" | jq -e 'type == "array"' >/dev/null 2>&1; then
        echo "Error: Unexpected response format. The API may have changed or failed." >&2
        printf '%s\n' "$json" | jq . 2>/dev/null || printf '%s\n' "$json"
        exit 1
    fi
}

# Function to check and create the backup directory
check_dir() {
    if [[ -z "$backuppath" ]]; then
        echo "Error: You need to define the backuppath." >&2
        exit 1
    fi

    if [[ ! -d "$backuppath" ]]; then
        read -r -p "Directory '$backuppath' does not exist. Create it? (y/n): " -n 1 response
        echo
        if [[ "$response" =~ ^[Yy]$ ]]; then
            mkdir -p "$backuppath"
            echo "Directory created."
        else
            echo "Directory not created. Exiting." >&2
            exit 1
        fi
    fi
}

# --- Main Command Handling ---
cmd="${arg_list[0]:-}"

case "$cmd" in
    "-b")
        fetch_data
        check_dir

        echo "Starting text backup of target lists for $display_owner to: $backuppath"

        while IFS= read -r item; do
            list_id=$(printf '%s' "$item" | jq -r '.id // ""')
            list_name=$(printf '%s' "$item" | jq -r '.name // "unnamed"')
            targets_text=$(printf '%s' "$item" | jq -r '(.targets // []) | map(tostring) | join("\n")')

            filename=$(printf '%s' "$list_name" | tr ' /' '_-')
            filepath="$backuppath/$filename.txt"

            echo "Backing up TXT: $list_name"
            {
                printf '#ID:%s\n' "$list_id"
                if [[ -n "$targets_text" ]]; then
                    printf '%s\n' "$targets_text"
                fi
            } > "$filepath"
        done < <(printf '%s\n' "$json" | jq -c '.[] | {id: .id, name: .name, targets: (.targets // [])}')

        echo "Text backup complete!"
        ;;

    "-j")
        fetch_data
        check_dir

        echo "Starting JSON backup of target lists for $display_owner to: $backuppath"

        current_name=""
        while IFS= read -r line; do
            if [[ -z "$current_name" ]]; then
                current_name="$line"
            else
                filename=$(printf '%s' "$current_name" | tr ' /' '_-')
                filepath="$backuppath/$filename.json"

                echo "Backing up JSON: $current_name"
                printf '%s\n' "$line" | jq '.' > "$filepath"
                current_name=""
            fi
        done < <(printf '%s\n' "$json" | jq -r -c '.[] | .name, @json')

        echo "JSON backup complete!"
        ;;

    "-s")
        fetch_data
        echo "---"

        list_id_arg="${arg_list[1]:-}"

        if [[ -n "$list_id_arg" ]]; then
            result=$(printf '%s\n' "$json" | jq -r --arg id "$list_id_arg" '
                [.[] | select(.id == $id) | {name: (.name // "NONE"), targets: ((.targets // []) | join("\n"))}]
                | first // empty
                | [.name, .targets] | @tsv
            ')

            if [[ -z "$result" ]]; then
                echo "Error: No target list found for ID: $list_id_arg"
            else
                IFS=$'\t' read -r list_name targets <<< "$result"
                echo "Name: ${list_name:-NONE}"
                echo "Contents:"
                if [[ -n "${targets:-}" ]]; then
                    printf '%s\n' "$targets"
                fi
            fi
        else
            echo "Listing all Target Lists (Name | ID):"
            echo "---"
            printf '%s\n' "$json" | jq -r '.[] | "\(.name) | \(.id)"'
        fi
        ;;

    "-o")
        if [[ -n "$owner_override_value" ]]; then
            echo "Owner ID set to: '$display_for_confirmation' ($owner_override_value)"
        else
            echo "Error: The -o option requires an owner name or ID to be provided." >&2
            echo "Example: $0 -o 'Gold Plus Home'" >&2
            exit 1
        fi
        ;;

    *)
        echo "MSP Target List Tool (Version $version)"
        echo "Usage:"
        echo "  ${0##*/} -b [-o <owner_name|id>]      # Backup: Save targets to .txt files."
        echo "  ${0##*/} -j [-o <owner_name|id>]      # JSON: Save complete list JSON objects to .json files."
        echo "  ${0##*/} -s <id> [-o <owner_name|id>] # Show the Name and Contents of a specific list."
        echo "  ${0##*/} -s [-o <owner_name|id>]      # Show/list all target list IDs and Names (Name | ID)."
        echo "  Names available: $AVAILABLE_NAMES, global"
        ;;
esac
