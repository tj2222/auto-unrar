#!/bin/bash

# Environment variables and their defaults
source_directory="${SOURCE_DIRECTORY:-/data}"
sleep_time="${SLEEP_TIME:-3600}" # Default to 3600 seconds (1 hour)

do_not_use_markers="${DO_NOT_USE_MARKERS:-false}"
do_not_use_markers="${do_not_use_markers,,}"

overwrite_files="${OVERWRITE_FILES:-false}"
overwrite_files="${overwrite_files,,}"

extract_to_directory="${EXTRACT_TO_DIRECTORY:-}"

if [ -n "${DELETE_ARCHIVES_AFTER_EXTRACTION:-}" ]; then
    delete_after_extraction="${DELETE_ARCHIVES_AFTER_EXTRACTION,,}"
elif [ -n "${DELETE_RAR_AFTER_EXTRACTION:-}" ]; then
    delete_after_extraction="${DELETE_RAR_AFTER_EXTRACTION,,}"
else
    delete_after_extraction="false"
fi

# Track background sleep PID for graceful shutdown
sleep_pid=""
cleanup() {
    echo "Received shutdown signal. Exiting gracefully..."
    if [ -n "$sleep_pid" ]; then
        kill "$sleep_pid" 2>/dev/null || true
    fi
    exit 0
}
trap cleanup SIGTERM SIGINT

# Detect 7-Zip command (Debian 12 bookworm uses '7zz'; others may use '7z')
sevenzip_cmd=""
if command -v 7zz &> /dev/null; then
    sevenzip_cmd="7zz"
elif command -v 7z &> /dev/null; then
    sevenzip_cmd="7z"
fi

# Check extraction tool availability
core_tool_available=false
for tool in unrar unzip tar; do
    if command -v "$tool" &> /dev/null; then
        core_tool_available=true
    else
        echo "Warning: '$tool' is not installed. Archives requiring '$tool' cannot be extracted."
    fi
done

if [ -n "$sevenzip_cmd" ]; then
    core_tool_available=true
else
    echo "Warning: neither '7zz' nor '7z' is installed. 7z, split zip, zipx, and cab archives cannot be extracted."
fi

for tool in gzip bzip2 xz zstd lz4 lzip; do
    if ! command -v "$tool" &> /dev/null; then
        echo "Warning: '$tool' is not installed. Archives compressed with '$tool' cannot be extracted."
    fi
done

if [ "$core_tool_available" != "true" ]; then
    echo "Error: No core extraction tools (unrar, unzip, 7zz/7z, tar) are installed. Exiting script."
    exit 1
fi

# Create the output directory if it doesn't exist
if [ -n "$extract_to_directory" ] && [ ! -d "$extract_to_directory" ]; then
    echo "Output directory $extract_to_directory does not exist. Attempting to create..."
    mkdir -p "$extract_to_directory"
    if [ $? -ne 0 ]; then
        echo "Critical Error: Failed to create directory $extract_to_directory. Exiting script."
        exit 1
    fi
fi

# Determine archive type case-insensitively (compound extensions matched before single-file ones)
detect_archive_type() {
    local archive_file="$1"
    local lower_name
    lower_name=$(basename -- "$archive_file")
    lower_name="${lower_name,,}"

    if [[ "$lower_name" =~ \.part0*1\.rar$ ]]; then
        echo "rar_multipart"
        return 0
    fi
    if [[ "$lower_name" =~ \.part[0-9]+\.rar$ ]]; then
        echo "unsupported"
        return 0
    fi

    case "$lower_name" in
        *.rar)
            echo "rar"
            ;;
        *.tar.gz|*.tgz)
            echo "tar_gz"
            ;;
        *.tar.bz2|*.tbz2|*.tbz)
            echo "tar_bz2"
            ;;
        *.tar.xz|*.txz)
            echo "tar_xz"
            ;;
        *.tar.zst|*.tzst)
            echo "tar_zst"
            ;;
        *.tar.lzma|*.tlz)
            echo "tar_lzma"
            ;;
        *.tar.lz4)
            echo "tar_lz4"
            ;;
        *.tar.lz)
            echo "tar_lz"
            ;;
        *.tar.z|*.taz)
            echo "tar_Z"
            ;;
        *.tar)
            echo "tar"
            ;;
        *.zip.001)
            echo "zip_split_001"
            ;;
        *.zip)
            echo "zip"
            ;;
        *.zipx)
            echo "zipx"
            ;;
        *.7z.001)
            echo "7z_split_001"
            ;;
        *.7z)
            echo "7z"
            ;;
        *.cab)
            echo "cab"
            ;;
        *.gz)
            echo "gz"
            ;;
        *.bz2)
            echo "bz2"
            ;;
        *.xz)
            echo "xz"
            ;;
        *.zst)
            echo "zst"
            ;;
        *.lzma)
            echo "lzma"
            ;;
        *.lz4)
            echo "lz4"
            ;;
        *.lz)
            echo "lz"
            ;;
        *)
            echo "unsupported"
            ;;
    esac
}

# Find companion split zip first part (.z01/.Z01/.z001/.z1) in the same directory and print its path
find_split_zip_first_part() {
    local zip_file="$1"
    local dir
    dir=$(dirname -- "$zip_file")
    local base
    base=$(basename -- "$zip_file")
    local stem="${base%.*}"

    local cand cand_base suffix
    while IFS= read -r -d $'\0' cand; do
        cand_base=$(basename -- "$cand")
        if [[ "$cand_base" == "$stem"* ]]; then
            suffix="${cand_base#"$stem"}"
            if [[ "$suffix" =~ ^\.[zZ]0*1$ ]]; then
                echo "$cand"
                return 0
            fi
        fi
    done < <(find "$dir" -maxdepth 1 -type f -print0)

    return 1
}

# Global output buffer populated by extraction functions
extract_output=""

# Decompress standalone single-file compressed archives (.gz, .bz2, .xz, .zst, .lzma, .lz4, .lz)
extract_single_file_compressed() {
    local tool_cmd="$1"
    local archive_file="$2"
    local output_dir="$3"

    if ! command -v "$tool_cmd" &> /dev/null; then
        extract_output="Error: '$tool_cmd' is not installed."
        return 1
    fi

    local base_filename
    base_filename=$(basename -- "$archive_file")
    local out_name="${base_filename%.*}"

    if [ -z "$out_name" ] || [ "$out_name" = "$base_filename" ]; then
        extract_output="Error: Cannot determine output filename for '$archive_file'."
        return 1
    fi

    local out_path="$output_dir/$out_name"
    if [ "$overwrite_files" != "true" ] && [ -e "$out_path" ]; then
        extract_output="Skipped: '$out_path' already exists."
        return 2
    fi

    local tmp_out="$output_dir/.${out_name}.auto-unrar.tmp.$$"
    extract_output=$("$tool_cmd" -dc < "$archive_file" 2>&1 > "$tmp_out")
    local res=$?

    if [ $res -eq 0 ]; then
        if mv -f -- "$tmp_out" "$out_path"; then
            return 0
        else
            rm -f -- "$tmp_out"
            extract_output="Error: Failed to move decompressed output to '$out_path'."
            return 1
        fi
    else
        rm -f -- "$tmp_out"
        return 1
    fi
}

# Extract a single archive; returns 0 (success), 2 (completed with file skips), or 1 (error)
extract_archive() {
    local archive_file="$1"
    local output_dir="$2"
    local archive_type="$3"
    local is_split_zip="$4"
    local split_zip_first_part="${5:-}"

    extract_output=""
    local res=1

    local sz_overwrite="-aos"
    local unzip_overwrite="-n"
    local tar_overwrite="--skip-old-files"
    local rar_overwrite="-o-"
    if [ "$overwrite_files" = "true" ]; then
        sz_overwrite="-aoa"
        unzip_overwrite="-o"
        tar_overwrite="--overwrite"
        rar_overwrite="-o+"
    fi

    case "$archive_type" in
        rar|rar_multipart)
            if ! command -v unrar &> /dev/null; then
                extract_output="Error: 'unrar' is not installed."
                return 1
            fi
            extract_output=$(unrar x -p- "$rar_overwrite" "$archive_file" "$output_dir/" < /dev/null 2>&1)
            res=$?
            if [ $res -eq 0 ]; then
                return 0
            elif [ "$overwrite_files" != "true" ] && { [ $res -eq 10 ] || { echo "$extract_output" | grep -qiE 'already exists|All OK|no files to extract' && ! echo "$extract_output" | grep -qiE 'CRC failed|corrupt|Unexpected end|password|cannot open|failed'; }; }; then
                return 2
            else
                return 1
            fi
            ;;

        zip)
            if [ "$is_split_zip" = "true" ]; then
                if [ -z "$sevenzip_cmd" ]; then
                    extract_output="Error: neither '7zz' nor '7z' is installed for split zip extraction."
                    return 1
                fi
                extract_output=$("$sevenzip_cmd" x -y -p- "$sz_overwrite" -o"$output_dir" -- "$archive_file" < /dev/null 2>&1)
                res=$?
                if [ $res -ne 0 ] && [ -n "$split_zip_first_part" ]; then
                    local sz_split_output
                    sz_split_output=$("$sevenzip_cmd" x -y -p- "$sz_overwrite" -o"$output_dir" -- "$split_zip_first_part" < /dev/null 2>&1)
                    res=$?
                    if [ $res -eq 0 ]; then
                        extract_output="$sz_split_output"
                    else
                        extract_output="${extract_output}"$'\n'"7-Zip (.z01 fallback): ${sz_split_output}"
                    fi
                fi
                [ $res -eq 0 ] && return 0 || return 1
            else
                if command -v unzip &> /dev/null; then
                    extract_output=$(unzip -P "" "$unzip_overwrite" "$archive_file" -d "$output_dir" < /dev/null 2>&1)
                    res=$?
                    if [ $res -eq 0 ]; then
                        return 0
                    fi
                    if [ -n "$sevenzip_cmd" ]; then
                        local sz_output
                        sz_output=$("$sevenzip_cmd" x -y -p- "$sz_overwrite" -o"$output_dir" -- "$archive_file" < /dev/null 2>&1)
                        res=$?
                        if [ $res -eq 0 ]; then
                            extract_output="$sz_output"
                            return 0
                        fi
                        extract_output="${extract_output}"$'\n'"7-Zip fallback: ${sz_output}"
                        return 1
                    fi
                    return 1
                elif [ -n "$sevenzip_cmd" ]; then
                    extract_output=$("$sevenzip_cmd" x -y -p- "$sz_overwrite" -o"$output_dir" -- "$archive_file" < /dev/null 2>&1)
                    res=$?
                    [ $res -eq 0 ] && return 0 || return 1
                else
                    extract_output="Error: neither 'unzip' nor '7zz/7z' is installed."
                    return 1
                fi
            fi
            ;;

        7z|7z_split_001|zip_split_001|zipx|cab)
            if [ -z "$sevenzip_cmd" ]; then
                extract_output="Error: neither '7zz' nor '7z' is installed."
                return 1
            fi
            extract_output=$("$sevenzip_cmd" x -y -p- "$sz_overwrite" -o"$output_dir" -- "$archive_file" < /dev/null 2>&1)
            res=$?
            [ $res -eq 0 ] && return 0 || return 1
            ;;

        tar)
            if ! command -v tar &> /dev/null; then
                extract_output="Error: 'tar' is not installed."
                return 1
            fi
            extract_output=$(tar --no-same-owner "$tar_overwrite" -xf "$archive_file" -C "$output_dir" < /dev/null 2>&1)
            res=$?
            [ $res -eq 0 ] && return 0 || return 1
            ;;

        tar_gz)
            if ! command -v tar &> /dev/null || ! command -v gzip &> /dev/null; then
                extract_output="Error: 'tar' and 'gzip' are required to extract '$archive_file'."
                return 1
            fi
            extract_output=$(tar --no-same-owner "$tar_overwrite" -xzf "$archive_file" -C "$output_dir" < /dev/null 2>&1)
            res=$?
            [ $res -eq 0 ] && return 0 || return 1
            ;;

        tar_bz2)
            if ! command -v tar &> /dev/null || ! command -v bzip2 &> /dev/null; then
                extract_output="Error: 'tar' and 'bzip2' are required to extract '$archive_file'."
                return 1
            fi
            extract_output=$(tar --no-same-owner "$tar_overwrite" -xjf "$archive_file" -C "$output_dir" < /dev/null 2>&1)
            res=$?
            [ $res -eq 0 ] && return 0 || return 1
            ;;

        tar_xz)
            if ! command -v tar &> /dev/null || ! command -v xz &> /dev/null; then
                extract_output="Error: 'tar' and 'xz' are required to extract '$archive_file'."
                return 1
            fi
            extract_output=$(tar --no-same-owner "$tar_overwrite" -xJf "$archive_file" -C "$output_dir" < /dev/null 2>&1)
            res=$?
            [ $res -eq 0 ] && return 0 || return 1
            ;;

        tar_zst)
            if ! command -v tar &> /dev/null || ! command -v zstd &> /dev/null; then
                extract_output="Error: 'tar' and 'zstd' are required to extract '$archive_file'."
                return 1
            fi
            extract_output=$(tar --no-same-owner "$tar_overwrite" --zstd -xf "$archive_file" -C "$output_dir" < /dev/null 2>&1)
            res=$?
            [ $res -eq 0 ] && return 0 || return 1
            ;;

        tar_lzma)
            if ! command -v tar &> /dev/null || ! command -v xz &> /dev/null; then
                extract_output="Error: 'tar' and 'xz' are required to extract '$archive_file'."
                return 1
            fi
            extract_output=$(tar --no-same-owner "$tar_overwrite" --lzma -xf "$archive_file" -C "$output_dir" < /dev/null 2>&1)
            res=$?
            [ $res -eq 0 ] && return 0 || return 1
            ;;

        tar_lz4)
            if ! command -v tar &> /dev/null || ! command -v lz4 &> /dev/null; then
                extract_output="Error: 'tar' and 'lz4' are required to extract '$archive_file'."
                return 1
            fi
            extract_output=$( (set -o pipefail; lz4 -dc < "$archive_file" | tar --no-same-owner "$tar_overwrite" -xf - -C "$output_dir") 2>&1 )
            res=$?
            [ $res -eq 0 ] && return 0 || return 1
            ;;

        tar_lz)
            if ! command -v tar &> /dev/null || ! command -v lzip &> /dev/null; then
                extract_output="Error: 'tar' and 'lzip' are required to extract '$archive_file'."
                return 1
            fi
            extract_output=$(tar --no-same-owner "$tar_overwrite" --lzip -xf "$archive_file" -C "$output_dir" < /dev/null 2>&1)
            res=$?
            [ $res -eq 0 ] && return 0 || return 1
            ;;

        tar_Z)
            if ! command -v tar &> /dev/null || ! command -v gzip &> /dev/null; then
                extract_output="Error: 'tar' and 'gzip' are required to extract '$archive_file'."
                return 1
            fi
            extract_output=$( (set -o pipefail; gzip -dc < "$archive_file" | tar --no-same-owner "$tar_overwrite" -xf - -C "$output_dir") 2>&1 )
            res=$?
            [ $res -eq 0 ] && return 0 || return 1
            ;;

        gz)
            extract_single_file_compressed "gzip" "$archive_file" "$output_dir"
            return $?
            ;;
        bz2)
            extract_single_file_compressed "bzip2" "$archive_file" "$output_dir"
            return $?
            ;;
        xz)
            extract_single_file_compressed "xz" "$archive_file" "$output_dir"
            return $?
            ;;
        zst)
            extract_single_file_compressed "zstd" "$archive_file" "$output_dir"
            return $?
            ;;
        lzma)
            extract_single_file_compressed "xz" "$archive_file" "$output_dir"
            return $?
            ;;
        lz4)
            extract_single_file_compressed "lz4" "$archive_file" "$output_dir"
            return $?
            ;;
        lz)
            extract_single_file_compressed "lzip" "$archive_file" "$output_dir"
            return $?
            ;;

        *)
            extract_output="Error: Unsupported archive type '$archive_type' for '$archive_file'."
            return 1
            ;;
    esac
}

# Delete the processed archive and any direct multi-part sibling files in the same directory
delete_archive_files() {
    local archive_file="$1"
    local archive_type="$2"
    local is_split_zip="$3"

    local base_dir
    base_dir=$(dirname -- "$archive_file")
    local base_filename
    base_filename=$(basename -- "$archive_file")

    rm -f -- "$archive_file"

    local stem=""
    local suffix_regex=""

    case "$archive_type" in
        rar_multipart)
            if [[ "$base_filename" =~ ^(.*)\.[pP][aA][rR][tT][0-9]+\.[rR][aA][rR]$ ]]; then
                stem="${BASH_REMATCH[1]}"
                suffix_regex='^\.[pP][aA][rR][tT][0-9]+\.[rR][aA][rR]$'
            fi
            ;;
        rar)
            stem="${base_filename%.*}"
            suffix_regex='^\.[r-yR-Y][0-9][0-9]$'
            ;;
        zip)
            if [ "$is_split_zip" = "true" ]; then
                stem="${base_filename%.*}"
                suffix_regex='^\.[zZ][0-9][0-9]+$'
            fi
            ;;
        7z_split_001|zip_split_001)
            stem="${base_filename%.*}"
            suffix_regex='^\.[0-9]{3,}$'
            ;;
    esac

    if [ -n "$stem" ] && [ -n "$suffix_regex" ]; then
        local cand cand_base suffix
        while IFS= read -r -d $'\0' cand; do
            cand_base=$(basename -- "$cand")
            if [[ "$cand_base" == "$stem"* ]]; then
                suffix="${cand_base#"$stem"}"
                if [[ "$suffix" =~ $suffix_regex ]]; then
                    rm -f -- "$cand"
                fi
            fi
        done < <(find "$base_dir" -maxdepth 1 -type f -print0)
    fi
}

# Scan source_directory and extract supported archive files
extract_archives() {
    if [ ! -d "$source_directory" ]; then
        echo "Warning: Source directory '$source_directory' does not exist. Skipping scan."
        return 0
    fi

    local archive_file
    while IFS= read -r -u 3 -d $'\0' archive_file; do
        local base_dir
        base_dir=$(dirname -- "$archive_file")
        local base_filename
        base_filename=$(basename -- "$archive_file")
        local output_dir="${extract_to_directory:-$base_dir}"

        local archive_type
        archive_type=$(detect_archive_type "$archive_file")
        if [ "$archive_type" = "unsupported" ]; then
            continue
        fi

        local is_split_zip="false"
        local split_zip_first_part=""
        if [ "$archive_type" = "zip" ]; then
            split_zip_first_part=$(find_split_zip_first_part "$archive_file")
            if [ -n "$split_zip_first_part" ]; then
                is_split_zip="true"
            fi
        fi

        # Construct unique marker files for each archive file
        local marker_file="$base_dir/$base_filename.extracted.marker"
        local errormarker_file="$base_dir/$base_filename.extracted.error"
        local errorskipmarker_file="$base_dir/$base_filename.extracted.errorskip"

        if [ "$do_not_use_markers" = "false" ] && { [ -f "$marker_file" ] || [ -f "$errorskipmarker_file" ]; }; then
            continue
        fi

        echo
        echo -e "\n\nAttempting to extract: $archive_file to $output_dir"
        extract_archive "$archive_file" "$output_dir" "$archive_type" "$is_split_zip" "$split_zip_first_part"
        local extract_status=$?

        local extracted_ok="false"
        if [ $extract_status -eq 0 ]; then
            echo "Extraction successful: $archive_file"
            extracted_ok="true"
        elif [ $extract_status -eq 2 ]; then
            echo "Completed with file skips (existing files not overwritten): $archive_file"
            extracted_ok="true"
        else
            echo "Error extracting $archive_file"
            if [ -n "$extract_output" ]; then
                echo "$extract_output"
            fi
        fi

        if [ "$extracted_ok" = "true" ]; then
            if [ "$do_not_use_markers" = "false" ]; then
                touch "$marker_file"
                rm -f "$errormarker_file"
            fi
            if [ "$delete_after_extraction" = "true" ]; then
                delete_archive_files "$archive_file" "$archive_type" "$is_split_zip"
            fi
        else
            if [ "$do_not_use_markers" = "false" ]; then
                local error_count=0
                if [ -f "$errormarker_file" ]; then
                    error_count=$(<"$errormarker_file")
                    if ! [[ "$error_count" =~ ^[0-9]+$ ]]; then
                        error_count=0
                    fi
                fi
                error_count=$((error_count + 1))
                echo "$error_count" > "$errormarker_file"

                if [ "$error_count" -ge 5 ]; then
                    touch "$errorskipmarker_file"
                fi
            fi
        fi
    done 3< <(find "$source_directory" -regextype posix-extended -type f \( \
        \( -iname "*.rar" -and -not -iregex '.*\.part[0-9]+\.rar' \) \
        -or -iregex '.*\.part0*1\.rar' \
        -or -iname "*.zip" \
        -or -iname "*.zip.001" \
        -or -iname "*.zipx" \
        -or -iname "*.7z" \
        -or -iname "*.7z.001" \
        -or -iname "*.tar" \
        -or -iname "*.tgz" \
        -or -iname "*.tbz2" \
        -or -iname "*.tbz" \
        -or -iname "*.txz" \
        -or -iname "*.tzst" \
        -or -iname "*.tlz" \
        -or -iname "*.taz" \
        -or -iname "*.tar.z" \
        -or -iname "*.gz" \
        -or -iname "*.bz2" \
        -or -iname "*.xz" \
        -or -iname "*.zst" \
        -or -iname "*.lzma" \
        -or -iname "*.lz4" \
        -or -iname "*.lz" \
        -or -iname "*.cab" \
    \) -print0)
}

# Display ASCII art and welcome message
cat << "EOF"
   _____          __                    ____ ___     __________    _____ __________ 
  /  _  \  __ ___/  |_  ____           |    |   \____\______   \  /  _  \\______   \
 /  /_\  \|  |  \   __\/  _ \   ______ |    |   /    \|       _/ /  /_\  \|       _/
/    |    \  |  /|  | (  <_> ) /_____/ |    |  /   |  \    |   \/    |    \    |   \
\____|__  /____/ |__|  \____/          |______/|___|  /____|_  /\____|__  /____|_  /
        \/                                          \/       \/         \/       \/ 
Auto-UnRAR by nicxx2
Thank you for using my tool.
EOF

echo # Adds an extra line after the welcome message

# Calculate hours and minutes from sleep_time for the welcome message
hours=$((sleep_time / 3600))
minutes=$(((sleep_time % 3600) / 60))

echo # Adds an extra line before the check frequency message

# Show initial message about check frequency
echo "Checks will be done every $hours hour(s) and $minutes minute(s)."

echo # Adds an extra line after the check frequency message

# Message about the log behavior
echo "Below it will show the extraction of the archive files when the checking process is running."
echo "If nothing is shown below, it's because nothing was extracted yet, or files were already marked in the past using this tool and thus are skipped."

echo # Adds an extra line before starting the infinite loop

# Infinite loop to run extraction based on user-defined frequency
while true; do
    extract_archives

    sleep "$sleep_time" &
    sleep_pid=$!
    wait "$sleep_pid" 2>/dev/null || true
    sleep_pid=""
done
