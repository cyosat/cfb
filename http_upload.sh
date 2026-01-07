#!/usr/bin/env bash
set -euo pipefail

if ! command -v curl >/dev/null 2>&1; then
  echo "curl is required."
  exit 1
fi

PYTHON_BIN=""
if command -v python3 >/dev/null 2>&1; then
  PYTHON_BIN="python3"
elif command -v python >/dev/null 2>&1; then
  PYTHON_BIN="python"
fi

if [ -z "$PYTHON_BIN" ]; then
  echo "python is required for JSON parsing (python3 or python)."
  exit 1
fi

json_get() {
  local expr="$1"
  "$PYTHON_BIN" - "$expr" <<'PY'
import json
import sys

expr = sys.argv[1]
data = json.load(sys.stdin)
cur = data
for part in expr.split("."):
    if isinstance(cur, dict):
        cur = cur.get(part)
    else:
        cur = None
    if cur is None:
        break
if cur is None:
    print("")
elif isinstance(cur, bool):
    print("true" if cur else "false")
else:
    print(cur)
PY
}

json_find_child_dir_id() {
  local name="$1"
  "$PYTHON_BIN" - "$name" <<'PY'
import json
import sys

name = sys.argv[1]
data = json.load(sys.stdin)
dir_obj = data.get("data") or {}
for f in dir_obj.get("files", []):
    if f.get("dir") and f.get("name") == name:
        print(f.get("id", ""))
        break
PY
}

json_get_dir_id() {
  "$PYTHON_BIN" - <<'PY'
import json
import sys

data = json.load(sys.stdin)
dir_obj = data.get("data") or {}
print(dir_obj.get("id", ""))
PY
}

json_get_session_id() {
  "$PYTHON_BIN" - <<'PY'
import json
import sys

data = json.load(sys.stdin)
print(data.get("session_id") or (data.get("data") or {}).get("session_id", ""))
PY
}

json_get_upload_size() {
  "$PYTHON_BIN" - <<'PY'
import json
import sys

data = json.load(sys.stdin)
print((data.get("size") or data.get("data") or {}).get("size", ""))
PY
}

json_escape() {
  "$PYTHON_BIN" - <<'PY'
import json
import sys

print(json.dumps(sys.stdin.read()))
PY
}

urlencode() {
  "$PYTHON_BIN" - "$1" <<'PY'
import sys
import urllib.parse

print(urllib.parse.quote(sys.argv[1], safe=""))
PY
}

mktemp_file() {
  local tmp=""
  if tmp="$(mktemp 2>/dev/null)"; then
    printf '%s' "$tmp"
    return 0
  fi
  mktemp "${TMPDIR:-/tmp}/ddrv.upload.XXXXXX"
}

file_size() {
  if stat --version >/dev/null 2>&1; then
    stat -c%s "$1"
  elif stat -f%z "$1" >/dev/null 2>&1; then
    stat -f%z "$1"
  else
    wc -c <"$1" | tr -d ' '
  fi
}

trim_slashes() {
  local p="$1"
  p="${p#/}"
  p="${p%/}"
  printf '%s' "$p"
}

join_path() {
  local a="$1"
  local b="$2"
  if [ -z "$a" ]; then
    printf '%s' "$b"
  elif [ -z "$b" ]; then
    printf '%s' "$a"
  else
    printf '%s/%s' "$a" "$b"
  fi
}

api_get() {
  local path="$1"
  curl -sS "${AUTH_HEADER[@]}" "$BASE_URL$path"
}

api_post() {
  local path="$1"
  local data="$2"
  curl -sS "${AUTH_HEADER[@]}" -H "Content-Type: application/json" -d "$data" "$BASE_URL$path"
}

echo "Base URL (e.g., https://host):"
read -r BASE_URL
BASE_URL="${BASE_URL%/}"
if [ -z "$BASE_URL" ]; then
  echo "Base URL is required."
  exit 1
fi

AUTH_HEADER=()
CONFIG_JSON="$(curl -sS "$BASE_URL/api/config" || true)"
LOGIN_REQUIRED="false"
CHUNK_SIZE=""
if [ -n "$CONFIG_JSON" ]; then
  LOGIN_REQUIRED="$(printf '%s' "$CONFIG_JSON" | json_get "data.login")"
  CHUNK_SIZE="$(printf '%s' "$CONFIG_JSON" | json_get "data.chunk_size")"
fi

if [ "$LOGIN_REQUIRED" = "true" ]; then
  echo "Username:"
  read -r USERNAME
  if [ -z "$USERNAME" ]; then
    echo "Username required for this server."
    exit 1
  fi
  printf "Password: "
  stty -echo
  read -r PASSWORD
  stty echo
  echo

  USER_JSON=$(printf '%s' "$USERNAME" | json_escape)
  PASS_JSON=$(printf '%s' "$PASSWORD" | json_escape)
  LOGIN_PAYLOAD="{\"username\": $USER_JSON, \"password\": $PASS_JSON}"
  LOGIN_RESP="$(api_post "/api/user/login" "$LOGIN_PAYLOAD")"
  TOKEN="$(printf '%s' "$LOGIN_RESP" | json_get "data")"
  if [ -z "$TOKEN" ]; then
    echo "Login failed."
    exit 1
  fi
  AUTH_HEADER=(-H "Authorization: Bearer $TOKEN")
else
  echo "Username (leave blank if not needed):"
  read -r USERNAME
  if [ -n "$USERNAME" ]; then
    printf "Password: "
    stty -echo
    read -r PASSWORD
    stty echo
    echo
    USER_JSON=$(printf '%s' "$USERNAME" | json_escape)
    PASS_JSON=$(printf '%s' "$PASSWORD" | json_escape)
    LOGIN_PAYLOAD="{\"username\": $USER_JSON, \"password\": $PASS_JSON}"
    LOGIN_RESP="$(api_post "/api/user/login" "$LOGIN_PAYLOAD")"
    TOKEN="$(printf '%s' "$LOGIN_RESP" | json_get "data")"
    if [ -z "$TOKEN" ]; then
      echo "Login failed."
      exit 1
    fi
    AUTH_HEADER=(-H "Authorization: Bearer $TOKEN")
  fi
fi

echo "Local file or folder to upload:"
read -r LOCAL_PATH
if [ ! -e "$LOCAL_PATH" ]; then
  echo "Path not found: $LOCAL_PATH"
  exit 1
fi

echo "Remote directory path (e.g., / or /photos/2024):"
read -r REMOTE_PATH
REMOTE_PATH="$(trim_slashes "$REMOTE_PATH")"

if [ -z "$CHUNK_SIZE" ]; then
  CHUNK_SIZE=$((10 * 1024 * 1024))
fi

CF_LIMIT=$((99 * 1024 * 1024))
SAFE_LIMIT=$((95 * 1024 * 1024))
if [ "$CHUNK_SIZE" -gt "$SAFE_LIMIT" ]; then
  CHUNK_SIZE="$SAFE_LIMIT"
fi

ROOT_JSON="$(api_get "/api/directories")"
ROOT_ID="$(printf '%s' "$ROOT_JSON" | json_get_dir_id)"
if [ -z "$ROOT_ID" ]; then
  echo "Failed to fetch root directory."
  exit 1
fi

CACHED_PATHS=()
CACHED_IDS=()

cache_get() {
  local key="$1"
  local i
  for i in "${!CACHED_PATHS[@]}"; do
    if [ "${CACHED_PATHS[$i]}" = "$key" ]; then
      printf '%s' "${CACHED_IDS[$i]}"
      return 0
    fi
  done
  return 1
}

cache_set() {
  local key="$1"
  local value="$2"
  CACHED_PATHS+=("$key")
  CACHED_IDS+=("$value")
}

ensure_remote_dir() {
  local path="$1"
  if [ -z "$path" ]; then
    printf '%s' "$ROOT_ID"
    return 0
  fi

  local cached
  cached="$(cache_get "$path" || true)"
  if [ -n "$cached" ]; then
    printf '%s' "$cached"
    return 0
  fi

  local current_id="$ROOT_ID"
  local current_path=""
  local IFS="/"
  for seg in $path; do
    current_path="$(join_path "$current_path" "$seg")"
    cached="$(cache_get "$current_path" || true)"
    if [ -n "$cached" ]; then
      current_id="$cached"
      continue
    fi

    local dir_json
    local current_id_enc
    current_id_enc="$(urlencode "$current_id")"
    dir_json="$(api_get "/api/directories/$current_id_enc")"
    local child_id
    child_id="$(printf '%s' "$dir_json" | json_find_child_dir_id "$seg")"
    if [ -z "$child_id" ]; then
      local name_json
      name_json=$(printf '%s' "$seg" | json_escape)
      local parent_json
      parent_json=$(printf '%s' "$current_id" | json_escape)
      local payload
      payload="{\"name\": $name_json, \"parent\": $parent_json}"
      local create_resp
      create_resp="$(api_post "/api/directories/" "$payload")"
      child_id="$(printf '%s' "$create_resp" | json_get_dir_id)"
      if [ -z "$child_id" ]; then
        echo "Failed to create directory: $current_path"
        exit 1
      fi
    fi

    cache_set "$current_path" "$child_id"
    current_id="$child_id"
  done

  printf '%s' "$current_id"
}

upload_file() {
  local file="$1"
  local dir_id="$2"
  local filename
  filename="$(basename "$file")"

  local name_json
  name_json=$(printf '%s' "$filename" | json_escape)
  local dir_json
  dir_json=$(printf '%s' "$dir_id" | json_escape)
  local init_payload
  init_payload="{\"target_dir_id\": $dir_json, \"name\": $name_json}"

  local init_resp
  init_resp="$(api_post "/api/upload/init" "$init_payload")"
  local session_id
  session_id="$(printf '%s' "$init_resp" | json_get_session_id)"
  if [ -z "$session_id" ]; then
    echo "Failed to init upload for $filename"
    exit 1
  fi
  local session_id_enc
  session_id_enc="$(urlencode "$session_id")"

  local size
  size="$(file_size "$file")"
  local offset=0
  local chunk_idx=0

  echo "Uploading: $file ($size bytes)"
  while [ "$offset" -lt "$size" ]; do
    local remain=$((size - offset))
    local part_size="$CHUNK_SIZE"
    if [ "$remain" -lt "$CHUNK_SIZE" ]; then
      part_size="$remain"
    fi
    local end=$((offset + part_size - 1))

    local tmp
    tmp="$(mktemp_file)"
    dd if="$file" of="$tmp" bs=1 skip="$offset" count="$part_size" status=none

    local attempt=1
    local success=0
    while [ "$attempt" -le 3 ]; do
      echo "Chunk $((chunk_idx + 1)) offset $offset-$end"
      local resp_file
      resp_file="$(mktemp_file)"
      local code
      code="$(curl --progress-bar -o "$resp_file" -w "%{http_code}" \
        "${AUTH_HEADER[@]}" \
        -H "Content-Range: bytes $offset-$end/$size" \
        -H "Content-Type: application/octet-stream" \
        --data-binary "@$tmp" \
        "$BASE_URL/api/upload/$session_id_enc" || true)"
      if [ "$code" = "200" ]; then
        local new_size
        new_size="$(printf '%s' "$(<"$resp_file")" | json_get_upload_size)"
        if [ -n "$new_size" ] && [ "$new_size" -gt "$offset" ]; then
          offset="$new_size"
        else
          offset=$((offset + part_size))
        fi
        success=1
        rm -f "$resp_file"
        break
      fi
      rm -f "$resp_file"
      echo "Chunk failed (attempt $attempt). Retrying..."
      attempt=$((attempt + 1))
      sleep $((attempt * 2))
    done

    rm -f "$tmp"
    if [ "$success" -ne 1 ]; then
      echo "Upload failed for $file"
      exit 1
    fi
    chunk_idx=$((chunk_idx + 1))
    local pct=$((offset * 100 / size))
    echo "Progress: $pct% ($offset/$size)"
  done

  api_post "/api/upload/$session_id_enc/complete" "{}" >/dev/null
  echo "Completed: $file"
}

BASE_REAL="$(cd "$(dirname "$LOCAL_PATH")" && pwd)/$(basename "$LOCAL_PATH")"

if [ -d "$LOCAL_PATH" ]; then
  BASE_REAL="$(cd "$LOCAL_PATH" && pwd)"
  while IFS= read -r -d '' file; do
    rel="${file#$BASE_REAL/}"
    rel_dir="$(dirname "$rel")"
    if [ "$rel_dir" = "." ]; then
      rel_dir=""
    fi
    remote_dir="$(join_path "$REMOTE_PATH" "$rel_dir")"
    dir_id="$(ensure_remote_dir "$remote_dir")"
    upload_file "$file" "$dir_id"
  done < <(find "$LOCAL_PATH" -type f -print0)
else
  dir_id="$(ensure_remote_dir "$REMOTE_PATH")"
  upload_file "$BASE_REAL" "$dir_id"
fi

echo "All uploads completed."
