#!/bin/bash
# Shared Zipline upload helpers. Source after setup.sh (needs $api_key, $BASE_URL
# and the UPLOAD_* settings from upload_config).
#
# Progress: call progress_start before zipline_upload and progress_finish after
# it to show a Plasma job notification (Scripts/upload-progress.py). Both are
# optional; without them, or if the helper can't run, uploads behave the same
# minus the progress bar.

CURL_RESPONSE=""
CURL_HTTP_CODE=""
UPLOADED_URL=""
TEMP_CHUNK_DIR=""
ZIPLINE_CONFIG_FETCHED=false
ZIPLINE_MAX_FILE_SIZE_BYTES=0
ZIPLINE_CHUNKS_ENABLED=true
ZIPLINE_CHUNK_SIZE_BYTES=$((25 * 1024 * 1024))
ZIPLINE_PARTIAL_THRESHOLD_BYTES=$((50 * 1024 * 1024))

# zipline_upload returns this when the user cancelled from the notification.
ZIPLINE_CANCEL_STATUS=130
ZIPLINE_CANCELLED=false
CURL_PID=""
PROGRESS_FD=""
PROGRESS_PID=""
PROGRESS_FIFO=""
PROGRESS_SHOWN=false    # set by progress_finish: did a job notification appear?
PROGRESS_DONE_BYTES=0   # bytes from files already fully uploaded in this run
PROGRESS_PREFIX=""      # e.g. "File 2/3: ", set by the caller for multi-file runs

size_to_bytes() {
  python3 - "$1" <<'PY'
import re
import sys

value = (sys.argv[1] or '').strip().lower()
if not value:
    print(0)
    raise SystemExit(0)

match = re.fullmatch(r'([0-9]+(?:\.[0-9]+)?)\s*([a-z]+)?', value)
if not match:
    raise SystemExit(1)

number = float(match.group(1))
unit = match.group(2) or 'b'

units = {
    'b': 1,
    'byte': 1,
    'bytes': 1,
    'k': 1024,
    'kb': 1024,
    'kib': 1024,
    'm': 1024 ** 2,
    'mb': 1024 ** 2,
    'mib': 1024 ** 2,
    'g': 1024 ** 3,
    'gb': 1024 ** 3,
    'gib': 1024 ** 3,
    't': 1024 ** 4,
    'tb': 1024 ** 4,
    'tib': 1024 ** 4,
}

if unit not in units:
    raise SystemExit(1)

print(int(number * units[unit]))
PY
}

mime_type_for_file() {
  python3 - "$1" <<'PY'
import mimetypes
import sys

mime, _ = mimetypes.guess_type(sys.argv[1])
print(mime or 'application/octet-stream')
PY
}

copy_text_to_clipboard() {
  if command -v xsel >/dev/null 2>&1; then
    printf '%s' "$1" | xsel -ib
    return $?
  fi

  if command -v wl-copy >/dev/null 2>&1; then
    printf '%s' "$1" | wl-copy
    return $?
  fi

  return 1
}

run_curl() {
  local response_file
  response_file=$(mktemp)
  CURL_HTTP_CODE=$(curl -sS -o "$response_file" -w "%{http_code}" "$@")
  local curl_status=$?
  CURL_RESPONSE=$(<"$response_file")
  rm -f "$response_file"
  return $curl_status
}

progress_emit() {
  [ -n "$PROGRESS_FD" ] || return 0
  printf '%s\n' "$*" >&"$PROGRESS_FD" 2>/dev/null
  return 0
}

zipline_cancel() {
  ZIPLINE_CANCELLED=true
  [ -n "$CURL_PID" ] && kill "$CURL_PID" 2>/dev/null
  return 0
}

# progress_start TOTAL_BYTES LABEL
# Starts the notification helper. It signals this shell with USR1 on cancel.
progress_start() {
  local total=$1 label=$2 helper="$HOME/Scripts/upload-progress.py"
  PROGRESS_DONE_BYTES=0
  PROGRESS_SHOWN=false
  ZIPLINE_CANCELLED=false
  [ -z "$PROGRESS_FD" ] || return 0
  [ -f "$helper" ] && command -v python3 >/dev/null 2>&1 || return 0

  PROGRESS_FIFO=$(mktemp -u "${XDG_RUNTIME_DIR:-/tmp}/zipline-progress.XXXXXX")
  if ! mkfifo -m 600 "$PROGRESS_FIFO" 2>/dev/null; then
    PROGRESS_FIFO=""
    return 0
  fi

  # A helper that dies early must not kill the upload with SIGPIPE.
  trap '' PIPE
  trap zipline_cancel USR1

  python3 "$helper" "$$" <"$PROGRESS_FIFO" 2>/dev/null &
  PROGRESS_PID=$!
  exec {PROGRESS_FD}>"$PROGRESS_FIFO"

  progress_emit "start $total $label"
  progress_emit "state Sending request"
}

# progress_finish done URL | fail MESSAGE | cancelled
# Ends the job and sets PROGRESS_SHOWN. Safe to call when nothing was started.
progress_finish() {
  PROGRESS_SHOWN=false
  [ -n "$PROGRESS_FD" ] || return 0
  progress_emit "$*"
  exec {PROGRESS_FD}>&-
  PROGRESS_FD=""
  wait "$PROGRESS_PID" 2>/dev/null && PROGRESS_SHOWN=true
  rm -f "$PROGRESS_FIFO"
  PROGRESS_PID=""
  PROGRESS_FIFO=""
  return 0
}

# Turns curl's --progress-bar output (stdin) into byte events. Anything that
# isn't a percentage is a curl error message and goes to stderr untouched.
progress_parse() {
  local base=$1 length=$2 label=$3 final=$4
  local seg tenths last=-1 started=false
  while IFS= read -r -d $'\r' seg || [ -n "$seg" ]; do
    if [[ $seg =~ ([0-9]+)[.,]([0-9])%[[:space:]]*$ ]]; then
      tenths=$((10#${BASH_REMATCH[1]} * 10 + BASH_REMATCH[2]))
      [ "$tenths" -eq "$last" ] && continue
      last=$tenths
      if ! $started && [ "$tenths" -gt 0 ]; then
        started=true
        progress_emit "state $label"
      fi
      progress_emit "bytes $((base + length * tenths / 1000))"
      if $final && [ "$tenths" -ge 1000 ]; then
        progress_emit "state Processing"
      fi
    else
      seg=${seg//$'\n'/}
      [ -n "${seg// /}" ] && printf '%s\n' "$seg" >&2
    fi
  done
}

# run_upload_curl BASE_BYTES LENGTH LABEL FINAL curl-args...
# run_curl for the request that carries file data: reports bytes sent to the
# progress helper and can be interrupted by zipline_cancel. BASE_BYTES is what
# was already sent before this request, LENGTH the size of this request's data,
# FINAL whether the server finishes the file after it.
run_upload_curl() {
  local base=$1 length=$2 label=$3 final=$4
  shift 4

  if [ -z "$PROGRESS_FD" ]; then
    run_curl "$@"
    return $?
  fi

  local response_file code_file err_fifo parser_pid curl_status
  response_file=$(mktemp)
  code_file=$(mktemp)
  err_fifo=$(mktemp -u "${XDG_RUNTIME_DIR:-/tmp}/zipline-curl.XXXXXX")
  mkfifo -m 600 "$err_fifo"

  progress_parse "$base" "$length" "$label" "$final" <"$err_fifo" &
  parser_pid=$!
  curl --progress-bar -o "$response_file" -w "%{http_code}" "$@" >"$code_file" 2>"$err_fifo" &
  CURL_PID=$!

  wait "$CURL_PID"
  curl_status=$?
  if $ZIPLINE_CANCELLED; then
    # wait was interrupted by USR1; reap the killed curl.
    wait "$CURL_PID" 2>/dev/null
    curl_status=$ZIPLINE_CANCEL_STATUS
  fi
  CURL_PID=""
  wait "$parser_pid" 2>/dev/null

  CURL_HTTP_CODE=$(<"$code_file")
  CURL_RESPONSE=$(<"$response_file")
  rm -f "$response_file" "$code_file" "$err_fifo"
  return $curl_status
}

build_upload_headers() {
  UPLOAD_HEADERS=(-H "x-zipline-format: ${UPLOAD_FORMAT:-random}")
  [ -n "$UPLOAD_DOMAIN" ] && UPLOAD_HEADERS+=(-H "x-zipline-domain: $UPLOAD_DOMAIN")
  [ -n "$UPLOAD_FOLDER_ID" ] && UPLOAD_HEADERS+=(-H "x-zipline-folder: $UPLOAD_FOLDER_ID")
  [ -n "$UPLOAD_COMPRESSION" ] && UPLOAD_HEADERS+=(-H "x-zipline-image-compression-percent: $UPLOAD_COMPRESSION")
}

fetch_zipline_config() {
  local public_response
  public_response=$(curl -fsS "$BASE_URL/api/server/public" 2>/dev/null) || {
    echo "Warning: Could not fetch Zipline public config, using fallback partial-upload defaults"
    return 0
  }

  if ! jq . >/dev/null 2>&1 <<<"$public_response"; then
    echo "Warning: Could not fetch Zipline public config, using fallback partial-upload defaults"
    return 0
  fi

  ZIPLINE_CONFIG_FETCHED=true

  local max_file_size_raw chunk_size_raw partial_threshold_raw
  max_file_size_raw=$(jq -r '.files.maxFileSize // empty' <<<"$public_response")
  chunk_size_raw=$(jq -r '.chunks.size // empty' <<<"$public_response")
  partial_threshold_raw=$(jq -r '.chunks.max // empty' <<<"$public_response")
  ZIPLINE_CHUNKS_ENABLED=$(jq -r '.chunks.enabled // false' <<<"$public_response")

  if [ -n "$max_file_size_raw" ]; then
    ZIPLINE_MAX_FILE_SIZE_BYTES=$(size_to_bytes "$max_file_size_raw") || ZIPLINE_MAX_FILE_SIZE_BYTES=0
  fi

  if [ -n "$chunk_size_raw" ]; then
    ZIPLINE_CHUNK_SIZE_BYTES=$(size_to_bytes "$chunk_size_raw") || ZIPLINE_CHUNK_SIZE_BYTES=$((25 * 1024 * 1024))
  fi

  if [ -n "$partial_threshold_raw" ]; then
    ZIPLINE_PARTIAL_THRESHOLD_BYTES=$(size_to_bytes "$partial_threshold_raw") || ZIPLINE_PARTIAL_THRESHOLD_BYTES=$((50 * 1024 * 1024))
  fi
}

extract_url_from_response() {
  jq -r '.files[0].url // empty' <<<"$1"
}

upload_direct() {
  local file=$1 mime_type file_size
  mime_type=$(mime_type_for_file "$file")
  file_size=$(stat -c%s "$file")

  if ! run_upload_curl "$PROGRESS_DONE_BYTES" "$file_size" "${PROGRESS_PREFIX}Uploading" true \
    -H "authorization: $api_key" \
    "${UPLOAD_HEADERS[@]}" \
    -F "file=@${file};type=${mime_type};filename=$(basename "$file")" \
    "$BASE_URL/api/upload"; then
    if $ZIPLINE_CANCELLED; then
      echo "Upload cancelled"
      return $ZIPLINE_CANCEL_STATUS
    fi
    echo "Error: Upload request failed"
    [ -n "$CURL_RESPONSE" ] && echo "Response: $CURL_RESPONSE"
    return 1
  fi

  if [ "$CURL_HTTP_CODE" -lt 200 ] || [ "$CURL_HTTP_CODE" -ge 300 ]; then
    echo "Error: Upload failed with HTTP $CURL_HTTP_CODE"
    echo "Response: $CURL_RESPONSE"
    return 1
  fi

  if ! jq . >/dev/null 2>&1 <<<"$CURL_RESPONSE"; then
    echo "Error: Invalid response from server"
    echo "Response: $CURL_RESPONSE"
    return 1
  fi

  UPLOADED_URL=$(extract_url_from_response "$CURL_RESPONSE")
}

upload_partial() {
  local file=$1 file_size chunk_size total_chunks mime_type base_name
  file_size=$(stat -c%s "$file")
  chunk_size=$ZIPLINE_CHUNK_SIZE_BYTES
  total_chunks=$(((file_size + chunk_size - 1) / chunk_size))
  mime_type=$(mime_type_for_file "$file")
  base_name=$(basename "$file")
  TEMP_CHUNK_DIR=$(mktemp -d "/tmp/zipline-partial.XXXXXX")

  # Current Zipline returns a single-use partialToken with each non-final chunk
  # and wants it back as x-zipline-p-token on the next one. Older servers used
  # one partialIdentifier for the whole upload. Send whichever the server gave.
  local identifier=""
  local token=""
  local url=""
  local offset=0
  local chunk_number=1

  while [ "$offset" -lt "$file_size" ]; do
    if $ZIPLINE_CANCELLED; then
      echo "Upload cancelled"
      rm -rf "$TEMP_CHUNK_DIR"
      TEMP_CHUNK_DIR=""
      return $ZIPLINE_CANCEL_STATUS
    fi

    local end=$((offset + chunk_size))
    if [ "$end" -gt "$file_size" ]; then
      end=$file_size
    fi

    local chunk_file="$TEMP_CHUNK_DIR/chunk_${chunk_number}"
    dd if="$file" of="$chunk_file" iflag=skip_bytes,count_bytes skip="$offset" count="$((end - offset))" status=none

    echo "Uploading chunk ${chunk_number}/${total_chunks}..." >&2

    # Zipline wants an inclusive range end and rejects anything else (E1002).
    local chunk_headers=(
      -H "authorization: $api_key"
      "${UPLOAD_HEADERS[@]}"
      -H "x-zipline-p-filename: $base_name"
      -H "x-zipline-p-content-type: $mime_type"
      -H "x-zipline-p-content-length: $file_size"
      -H "x-zipline-p-lastchunk: $([ "$end" -eq "$file_size" ] && echo true || echo false)"
      -H "content-range: bytes ${offset}-$((end - 1))/${file_size}"
    )

    if [ -n "$identifier" ]; then
      chunk_headers+=(-H "x-zipline-p-identifier: $identifier")
    fi
    if [ -n "$token" ]; then
      chunk_headers+=(-H "x-zipline-p-token: $token")
    fi

    local last_chunk=false
    [ "$end" -eq "$file_size" ] && last_chunk=true

    if ! run_upload_curl "$((PROGRESS_DONE_BYTES + offset))" "$((end - offset))" \
      "${PROGRESS_PREFIX}Uploading chunk ${chunk_number}/${total_chunks}" "$last_chunk" \
      "${chunk_headers[@]}" \
      -F "file=@${chunk_file};type=${mime_type};filename=${base_name}" \
      "$BASE_URL/api/upload/partial"; then
      if $ZIPLINE_CANCELLED; then
        echo "Upload cancelled"
        rm -rf "$TEMP_CHUNK_DIR"
        TEMP_CHUNK_DIR=""
        return $ZIPLINE_CANCEL_STATUS
      fi
      echo "Error: Partial upload request failed"
      [ -n "$CURL_RESPONSE" ] && echo "Response: $CURL_RESPONSE"
      return 1
    fi

    rm -f "$chunk_file"

    if [ "$CURL_HTTP_CODE" -lt 200 ] || [ "$CURL_HTTP_CODE" -ge 300 ]; then
      echo "Error: Partial upload failed with HTTP $CURL_HTTP_CODE"
      echo "Response: $CURL_RESPONSE"
      return 1
    fi

    if ! jq . >/dev/null 2>&1 <<<"$CURL_RESPONSE"; then
      echo "Error: Invalid response from partial upload"
      echo "Response: $CURL_RESPONSE"
      return 1
    fi

    if [ -z "$identifier" ]; then
      identifier=$(jq -r '.partialIdentifier // empty' <<<"$CURL_RESPONSE")
    fi
    token=$(jq -r '.partialToken // empty' <<<"$CURL_RESPONSE")

    if [ "$end" -eq "$file_size" ]; then
      url=$(extract_url_from_response "$CURL_RESPONSE")
    fi

    offset=$end
    chunk_number=$((chunk_number + 1))
  done

  rm -rf "$TEMP_CHUNK_DIR"
  TEMP_CHUNK_DIR=""

  if [ -z "$url" ]; then
    echo "Error: Could not extract URL from partial upload response"
    echo "Response: $CURL_RESPONSE"
    return 1
  fi

  UPLOADED_URL="$url"
}

# Upload one file, picking direct or chunked upload from the server's limits.
# Call build_upload_headers and fetch_zipline_config first. Sets UPLOADED_URL.
# Returns ZIPLINE_CANCEL_STATUS if cancelled from the progress notification.
zipline_upload() {
  local file=$1 file_size
  UPLOADED_URL=""
  file_size=$(stat -c%s "$file") || return 1

  if [ "$ZIPLINE_MAX_FILE_SIZE_BYTES" -gt 0 ] && [ "$file_size" -gt "$ZIPLINE_MAX_FILE_SIZE_BYTES" ]; then
    echo "Error: $(basename "$file") exceeds the server's max file size"
    echo "File size: $file_size bytes"
    echo "Server max: $ZIPLINE_MAX_FILE_SIZE_BYTES bytes"
    return 1
  fi

  progress_emit "file $(basename "$file")"
  progress_emit "state ${PROGRESS_PREFIX}Sending request"

  if $ZIPLINE_CHUNKS_ENABLED && [ "$file_size" -ge "$ZIPLINE_PARTIAL_THRESHOLD_BYTES" ]; then
    upload_partial "$file" || return $?
  else
    upload_direct "$file" || return $?
  fi

  PROGRESS_DONE_BYTES=$((PROGRESS_DONE_BYTES + file_size))
  progress_emit "bytes $PROGRESS_DONE_BYTES"

  if [ -z "$UPLOADED_URL" ] || [ "$UPLOADED_URL" = "null" ]; then
    echo "Error: Could not extract URL from response"
    echo "Response: $CURL_RESPONSE"
    return 1
  fi
}
