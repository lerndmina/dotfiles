#!/bin/bash
# Upload files to Zipline (Dolphin's "Upload to Zipline" action). All URLs are
# copied to the clipboard, one per line.

source "$HOME/Scripts/setup.sh"
# setup.sh takes the screenshot lock; a file upload shouldn't block screenshots.
$UNABLE || rm -f "$LOCKFILE"
source "$HOME/Scripts/zipline.sh"

cleanup() {
  [ -n "$TEMP_CHUNK_DIR" ] && rm -rf "$TEMP_CHUNK_DIR"
  # No-op unless the script is dying with a progress job still open.
  progress_finish fail "Upload stopped unexpectedly"
}
trap cleanup EXIT

if [ $# -eq 0 ]; then
  echo "Usage: $(basename "$0") FILE..."
  exit 1
fi

total_bytes=0
for file in "$@"; do
  [ -f "$file" ] && total_bytes=$((total_bytes + $(stat -c%s "$file")))
done

# Progress shows as a Plasma job notification once the upload has run for about
# a second. If it appeared, it also carries the final state, so the notify-send
# calls below only fire when it didn't.
progress_start "$total_bytes" "$([ $# -eq 1 ] && basename "$1" || echo "$# files")"

build_upload_headers
fetch_zipline_config

urls=()
failed=()
cancelled=false
index=0
for file in "$@"; do
  index=$((index + 1))
  if [ ! -f "$file" ]; then
    echo "Skipping $file: not a regular file"
    failed+=("$(basename "$file")")
    continue
  fi
  [ $# -gt 1 ] && PROGRESS_PREFIX="File $index/$#: "
  echo "Uploading $file..."
  zipline_upload "$file"
  status=$?
  if [ $status -eq 0 ]; then
    echo "Uploaded: $UPLOADED_URL"
    urls+=("$UPLOADED_URL")
  elif [ $status -eq "$ZIPLINE_CANCEL_STATUS" ]; then
    cancelled=true
    break
  else
    failed+=("$(basename "$file")")
  fi
done

if [ ${#urls[@]} -gt 0 ]; then
  url_list=$(printf '%s\n' "${urls[@]}")
  if ! copy_text_to_clipboard "${url_list%$'\n'}"; then
    echo "Warning: Could not copy URLs to clipboard"
  fi
fi

if $cancelled; then
  progress_finish cancelled
  echo "Upload cancelled$([ ${#urls[@]} -gt 0 ] && printf ', copied %d URL(s) uploaded before that' ${#urls[@]})"
  exit 1
fi

if [ ${#failed[@]} -gt 0 ]; then
  failure="Failed: ${failed[*]}$([ ${#urls[@]} -gt 0 ] && printf '. Copied %d URL(s) for the rest.' ${#urls[@]})"
  progress_finish fail "$failure"
  $PROGRESS_SHOWN || notify-send -u critical -i dialog-error "Zipline upload failed" "$failure"
  exit 1
fi

progress_finish done "${urls[0]}"
if ! $PROGRESS_SHOWN; then
  if [ ${#urls[@]} -eq 1 ]; then
    notify-send -i cloud-upload "File Uploaded" "URL copied to clipboard: ${urls[0]}"
  else
    notify-send -i cloud-upload "${#urls[@]} Files Uploaded" "URLs copied to clipboard:"$'\n'"$url_list"
  fi
fi

bash "$HOME/Scripts/final.sh"
