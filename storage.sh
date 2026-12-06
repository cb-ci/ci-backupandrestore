#! /bin/bash

# Storage helpers for the backup archives: Amazon S3 (default, original behaviour) or Azure Blob Storage.
# Sourced (after .env) by listControllersWithBackups.sh and restoreControllerfromS3.sh.
#
# Select the backend with STORAGE_PROVIDER in .env:
#   s3    (default) uses S3BUCKET, S3BUCKET_FOLDER and the AWS_* variables
#   azure           uses AZ_STORAGE_ACCOUNT, AZ_CONTAINER, AZ_FOLDER and AZ_SAS_TOKEN
#                   (without AZ_SAS_TOKEN the az CLI uses '--auth-mode login', i.e. your 'az login' identity;
#                   the restore always needs AZ_SAS_TOKEN because the rescue pod downloads with it)
#
# Archive names are always handled relative to the backup folder, so the rest of the scripts
# (file name parsing, controller mapping) works the same for both backends.
# Compatible with bash 3.2 (macOS): no mapfile, no empty arrays.

STORAGE_PROVIDER="${STORAGE_PROVIDER:-s3}"

# Folder prefix inside the Azure container, with exactly one trailing "/" (empty if AZ_FOLDER is unset).
_az_prefix() {
    local folder="${AZ_FOLDER:-}"
    folder="${folder#/}"
    folder="${folder%/}"
    if [ -n "$folder" ]; then printf '%s/' "$folder"; fi
}

# SAS token without a leading "?".
_az_sas() {
    local sas="${AZ_SAS_TOKEN:-}"
    printf '%s' "${sas#\?}"
}

# Fails with a message if the CLI needed for the selected backend is missing or the config is incomplete.
storage_require_tools() {
    case "$STORAGE_PROVIDER" in
        s3)
            if ! command -v aws &> /dev/null; then
                echo "Error: aws command not found (STORAGE_PROVIDER=s3)." >&2
                return 1
            fi
            : "${S3BUCKET:?Set S3BUCKET in .env}"
            ;;
        azure)
            if ! command -v az &> /dev/null; then
                echo "Error: az command not found (STORAGE_PROVIDER=azure). Install the Azure CLI." >&2
                return 1
            fi
            : "${AZ_STORAGE_ACCOUNT:?Set AZ_STORAGE_ACCOUNT in .env}"
            : "${AZ_CONTAINER:?Set AZ_CONTAINER in .env}"
            ;;
        *)
            echo "Error: unknown STORAGE_PROVIDER '$STORAGE_PROVIDER' (use s3 or azure)." >&2
            return 1
            ;;
    esac
}

# Location of the backup folder, ending with "/". Append an archive name to get the archive's location.
storage_location() {
    case "$STORAGE_PROVIDER" in
        azure) echo "https://${AZ_STORAGE_ACCOUNT}.blob.core.windows.net/${AZ_CONTAINER}/$(_az_prefix)" ;;
        *)     echo "s3://$S3BUCKET/$S3BUCKET_FOLDER/" ;;
    esac
}

# Lists the *.tar.gz archives directly in the backup folder (not in sub folders), one per line,
# in the same format as 'aws s3 ls':   <YYYY-MM-DD> <HH:MM:SS> <size> <archive name>
# The date is the archive's last-modified time (UTC for Azure).
storage_list() {
    case "$STORAGE_PROVIDER" in
        azure)
            local prefix auth
            prefix="$(_az_prefix)"
            auth=(--auth-mode login)
            if [ -n "$(_az_sas)" ]; then auth=(--sas-token "$(_az_sas)"); fi
            az storage blob list \
                --account-name "$AZ_STORAGE_ACCOUNT" \
                --container-name "$AZ_CONTAINER" \
                --prefix "$prefix" \
                --num-results "*" \
                "${auth[@]}" \
                --only-show-errors -o json \
            | jq -r --arg p "$prefix" '
                .[]
                | (.name | ltrimstr($p)) as $file
                | select(($file | endswith(".tar.gz")) and ($file | contains("/") | not))
                | "\(.properties.lastModified[0:10]) \(.properties.lastModified[11:19]) \(.properties.contentLength // 0) \($file)"'
            ;;
        *)
            # grep exits 1 when nothing matches, so tolerate that (original behaviour).
            aws s3 ls "s3://$S3BUCKET/$S3BUCKET_FOLDER/" | grep -E '\.tar\.gz$' || true
            ;;
    esac
}

# Returns 0 if the archive exists in the backup folder. Error output goes to stderr.
# Azure: with AZ_SAS_TOKEN a plain HTTPS HEAD request is used (curl, no az CLI needed),
# otherwise 'az storage blob exists' with your 'az login' identity.
storage_archive_exists() {
    local archive="$1"
    case "$STORAGE_PROVIDER" in
        azure)
            if [ -n "$(_az_sas)" ]; then
                curl -fsSI -o /dev/null "$(storage_location)${archive}?$(_az_sas)"
            else
                local result
                result=$(az storage blob exists \
                    --account-name "$AZ_STORAGE_ACCOUNT" \
                    --container-name "$AZ_CONTAINER" \
                    --name "$(_az_prefix)$archive" \
                    --auth-mode login \
                    --only-show-errors --query exists -o tsv) || return 1
                [ "$result" = "true" ]
            fi
            ;;
        *)
            aws s3api head-object --bucket "$S3BUCKET" --key "$S3BUCKET_FOLDER/$archive" > /dev/null
            ;;
    esac
}
