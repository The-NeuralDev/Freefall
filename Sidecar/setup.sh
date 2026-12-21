#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENV_DIR="${SCRIPT_DIR}/.venv"

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

if command -v python3.12 >/dev/null 2>&1; then
  PY_BIN="$(command -v python3.12)"
elif [ -x /opt/homebrew/bin/python3.12 ]; then
  PY_BIN="/opt/homebrew/bin/python3.12"
elif command -v python3 >/dev/null 2>&1; then
  PY_BIN="$(command -v python3)"
else
  echo "ERROR: Python 3.12 not found. Install with: brew install python@3.12"
  exit 1
fi

echo "Using Python: ${PY_BIN} ($("${PY_BIN}" --version))"

if [ ! -d "${VENV_DIR}" ]; then
  echo "Creating virtual environment at ${VENV_DIR}..."
  "${PY_BIN}" -m venv "${VENV_DIR}"
fi

# shellcheck disable=SC1091
source "${VENV_DIR}/bin/activate"
echo "STAGE:Upgrading package installer..."
python -m pip install --no-input --disable-pip-version-check --upgrade pip wheel
echo "STAGE:Installing MLX & audio runtime..."
python -m pip install --no-input --disable-pip-version-check -r "${SCRIPT_DIR}/requirements.txt"

echo ""
echo "Freefall Sidecar environment is ready at ${VENV_DIR}"
echo "Models will download locally into your Hugging Face cache on first load."
