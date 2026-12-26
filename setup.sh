#!/bin/bash
# Prepares a fresh copy: the backend's Python packages, an empty .env and the app itself. Safe to run again.
set -e -o pipefail
cd "$(dirname "$0")"
if ! xcodebuild -version >/dev/null 2>&1 && [ ! -d /Applications/Xcode.app ]; then
  echo "Install Xcode from the App Store and open it once, then run this again."; exit 1
fi
python="${PYTHON:-/usr/bin/python3}"
"$python" -c 'import sys; sys.exit(sys.version_info < (3, 9))' || { echo "Python 3.9 or newer is needed."; exit 1; }

echo "1/3 Installing the backend's packages. The first time takes a few minutes."
[ -x backend-python/.venv/bin/python ] || "$python" -m venv backend-python/.venv
backend-python/.venv/bin/python -m pip install --quiet --upgrade pip
known=()
if backend-python/.venv/bin/python -c 'import sys; sys.exit(sys.version_info[:2] != (3, 9))'; then known=(-c backend-python/constraints.txt); fi
backend-python/.venv/bin/python -m pip install --quiet --prefer-binary -r backend-python/requirements.txt ${known[@]+"${known[@]}"}

echo "2/3 Preparing backend-python/.env"
[ -e backend-python/.env ] || install -m 600 backend-python/.env.example backend-python/.env

echo "3/3 Building the app"
app="$(./build.sh | tail -1)"
[ -d "$app" ] || { echo "The build failed. Run ./build.sh to see why."; exit 1; }
echo
echo "Done. Open it with:"
echo "  open \"$app\""
echo "Then paste your keys under Settings > Environment. Keep this folder where it is: the app uses the backend in it."
