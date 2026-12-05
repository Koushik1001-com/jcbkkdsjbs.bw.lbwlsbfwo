#!/usr/bin/env bash
set -euo pipefail

# Automated Vercel build script for VIDYASAGAR ATTENDANCE APP (Flutter Web).
# Executes inside flutter_app/ (or via root vercel.json `cd flutter_app && bash scripts/vercel_build.sh`).

export CI=true
export FLUTTER_SUPPRESS_ANALYTICS=true
export PUB_ENVIRONMENT="${PUB_ENVIRONMENT:-vercel_ci}"

echo "==> Checking container environment..."
for tool in git curl tar python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "ERROR: Required build tool '$tool' is missing from PATH." >&2
    exit 1
  fi
done

LOCAL_BIN="/tmp/vercel-flutter-bin"
mkdir -p "$LOCAL_BIN"

# Ensure `which` exists on minimal Linux build images (handles -s / -a flags and multiple args)
if ! command -v which >/dev/null 2>&1; then
  cat <<'EOF' > "$LOCAL_BIN/which"
#!/usr/bin/env bash
silent=false
args=()
for a in "$@"; do
  case "$a" in
    -s) silent=true ;;
    -*) ;;
    *) args+=("$a") ;;
  esac
done
status=0
for cmd in "${args[@]}"; do
  if resolved=$(command -v "$cmd" 2>/dev/null); then
    if [ "$silent" = false ]; then
      printf '%s\n' "$resolved"
    fi
  else
    status=1
  fi
done
exit "$status"
EOF
  chmod +x "$LOCAL_BIN/which"
fi

# Ensure `xz` exists (minimal Vercel AL2023 containers may omit xz-utils)
if ! command -v xz >/dev/null 2>&1; then
  cat <<'EOF' > "$LOCAL_BIN/xz"
#!/usr/bin/env python3
import lzma
import sys

decompress = False
to_stdout = False
files = []
for a in sys.argv[1:]:
    if a in ("-d", "--decompress", "--uncompress"):
        decompress = True
    elif a in ("-c", "--stdout", "--to-stdout"):
        to_stdout = True
    elif a.startswith("-"):
        if "d" in a:
            decompress = True
        if "c" in a:
            to_stdout = True
    else:
        files.append(a)

if not files:
    data = sys.stdin.buffer.read()
    out = lzma.decompress(data) if decompress else lzma.compress(data)
    sys.stdout.buffer.write(out)
else:
    for path in files:
        with open(path, "rb") as f:
            data = f.read()
        out = lzma.decompress(data) if decompress else lzma.compress(data)
        if to_stdout:
            sys.stdout.buffer.write(out)
        else:
            out_path = path[:-3] if (decompress and path.endswith(".xz")) else f"{path}.xz"
            with open(out_path, "wb") as wf:
                wf.write(out)
EOF
  chmod +x "$LOCAL_BIN/xz"
fi

# Ensure `unzip` exists (minimal Vercel AL2023 containers may omit unzip; Flutter Dart SDK setup requires it)
if ! command -v unzip >/dev/null 2>&1; then
  cat <<'EOF' > "$LOCAL_BIN/unzip"
#!/usr/bin/env python3
import os
import stat
import sys
import zipfile

args = sys.argv[1:]
dest = "."
zip_path = None
i = 0
while i < len(args):
    a = args[i]
    if a == "-d" and i + 1 < len(args):
        dest = args[i + 1]
        i += 2
    elif a.startswith("-"):
        i += 1
    else:
        if zip_path is None:
            zip_path = a
        i += 1

if not zip_path:
    sys.stderr.write("unzip shim: missing zip archive path\n")
    sys.exit(1)

dest = os.path.abspath(dest)
os.makedirs(dest, exist_ok=True)

with zipfile.ZipFile(zip_path, "r") as zf:
    for member in zf.infolist():
        rel_name = member.filename.lstrip("/")
        if not rel_name:
            continue
        target = os.path.abspath(os.path.join(dest, rel_name))
        if not (target == dest or target.startswith(dest + os.sep)):
            raise RuntimeError(f"Unsafe zip path: {member.filename}")

        mode = member.external_attr >> 16
        if member.is_dir():
            os.makedirs(target, exist_ok=True)
            continue

        parent = os.path.dirname(target)
        if parent:
            os.makedirs(parent, exist_ok=True)

        if os.path.lexists(target):
            if os.path.isdir(target) and not os.path.islink(target):
                continue
            try:
                os.chmod(target, 0o700)
            except OSError:
                pass
            os.unlink(target)

        if stat.S_ISLNK(mode):
            link_target = zf.read(member).decode("utf-8")
            os.symlink(link_target, target)
            continue

        with zf.open(member, "r") as src, open(target, "wb") as dst:
            while True:
                chunk = src.read(65536)
                if not chunk:
                    break
                dst.write(chunk)

        perm = mode & 0o777
        if perm:
            os.chmod(target, perm)
EOF
  chmod +x "$LOCAL_BIN/unzip"
fi

export PATH="$LOCAL_BIN:$PATH"

FLUTTER_HOME="${FLUTTER_HOME:-/tmp/flutter}"
git config --global --add safe.directory '*' >/dev/null 2>&1 || true

if ! command -v flutter >/dev/null 2>&1; then
  if [ ! -x "$FLUTTER_HOME/bin/flutter" ]; then
    echo "==> Installing Flutter stable SDK into $FLUTTER_HOME..."
    rm -rf "$FLUTTER_HOME"
    if ! git clone --depth 1 --branch stable https://github.com/flutter/flutter.git "$FLUTTER_HOME"; then
      echo "==> Retrying Flutter SDK clone..."
      rm -rf "$FLUTTER_HOME"
      git clone --depth 1 --branch stable https://github.com/flutter/flutter.git "$FLUTTER_HOME"
    fi
  fi
  export PATH="$FLUTTER_HOME/bin:$PATH"
fi

git config --global --add safe.directory "$FLUTTER_HOME" >/dev/null 2>&1 || true

echo "==> Verifying Flutter SDK..."
flutter --version
flutter config --enable-web --no-analytics

echo "==> Pre-caching Flutter Web artifacts..."
flutter precache --web

echo "==> Fetching Dart/Flutter dependencies..."
flutter pub get

BUILD_ARGS=(build web --release)
WEB_HELP="$(flutter build web -h 2>/dev/null || true)"
if printf '%s' "$WEB_HELP" | grep -q -- '--no-wasm-dry-run'; then
  BUILD_ARGS+=(--no-wasm-dry-run)
fi
if [ -n "${WEB_FIREBASE_APP_ID:-}" ]; then
  BUILD_ARGS+=("--dart-define=WEB_FIREBASE_APP_ID=${WEB_FIREBASE_APP_ID}")
fi
if [ -n "${WEB_FIREBASE_API_KEY:-}" ]; then
  BUILD_ARGS+=("--dart-define=WEB_FIREBASE_API_KEY=${WEB_FIREBASE_API_KEY}")
fi

echo "==> Building Flutter Web production bundle..."
flutter "${BUILD_ARGS[@]}"

echo "==> Verifying build/web output artifacts..."
for req in "build/web/index.html" "build/web/main.dart.js" "build/web/manifest.json" "build/web/flutter_bootstrap.js"; do
  if [ ! -s "$req" ]; then
    echo "ERROR: Expected Flutter Web artifact missing or empty: $req" >&2
    exit 1
  fi
done

if [ ! -d "build/web/assets" ]; then
  echo "ERROR: Expected build/web/assets directory is missing." >&2
  exit 1
fi

echo "==> Flutter Web build ready at $(pwd)/build/web"
ls -la build/web
