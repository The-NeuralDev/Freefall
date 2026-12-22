#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENV_DIR="${SCRIPT_DIR}/.venv"
TOOLS_DIR="${SCRIPT_DIR}/.tools"
READY_MARKER="${VENV_DIR}/.freefall_ready"

export PATH="/opt/homebrew/bin:/usr/local/bin:${HOME}/.local/bin:${HOME}/.cargo/bin:${TOOLS_DIR}:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

ARCH="$(uname -m)"
if [ "${ARCH}" != "arm64" ]; then
  echo "ERROR: Freefall requires an Apple Silicon Mac (M1, M2, M3, or M4). Detected architecture: ${ARCH}."
  exit 1
fi

python_version_ok() {
  local bin="$1"
  [ -x "${bin}" ] || return 1
  "${bin}" -c 'import sys; raise SystemExit(0 if (3, 10) <= sys.version_info[:2] <= (3, 13) else 1)' >/dev/null 2>&1
}

find_python() {
  local candidates=(
    "$(command -v python3.12 2>/dev/null || true)"
    "/opt/homebrew/bin/python3.12"
    "/usr/local/bin/python3.12"
    "/Library/Frameworks/Python.framework/Versions/3.12/bin/python3.12"
    "$(command -v python3.13 2>/dev/null || true)"
    "/opt/homebrew/bin/python3.13"
    "/usr/local/bin/python3.13"
    "/Library/Frameworks/Python.framework/Versions/3.13/bin/python3.13"
    "$(command -v python3.11 2>/dev/null || true)"
    "/opt/homebrew/bin/python3.11"
    "/usr/local/bin/python3.11"
    "/Library/Frameworks/Python.framework/Versions/3.11/bin/python3.11"
    "$(command -v python3 2>/dev/null || true)"
  )
  for c in "${candidates[@]}"; do
    if [ -n "${c}" ] && python_version_ok "${c}"; then
      echo "${c}"
      return 0
    fi
  done
  return 1
}

find_uv() {
  local candidates=(
    "${TOOLS_DIR}/uv"
    "$(command -v uv 2>/dev/null || true)"
    "/opt/homebrew/bin/uv"
    "/usr/local/bin/uv"
    "${HOME}/.local/bin/uv"
    "${HOME}/.cargo/bin/uv"
  )
  for c in "${candidates[@]}"; do
    if [ -n "${c}" ] && [ -x "${c}" ]; then
      echo "${c}"
      return 0
    fi
  done
  return 1
}

bootstrap_uv() {
  local arch target_triple url tmp_dir tarball
  arch="$(uname -m)"
  case "${arch}" in
    arm64) target_triple="aarch64-apple-darwin" ;;
    x86_64)
      echo "ERROR: Freefall requires an Apple Silicon Mac (M1, M2, M3, or M4)."
      exit 1
      ;;
    *)
      echo "ERROR: Unsupported CPU architecture: ${arch}"
      exit 1
      ;;
  esac

  url="https://github.com/astral-sh/uv/releases/latest/download/uv-${target_triple}.tar.gz"
  mkdir -p "${TOOLS_DIR}"
  tmp_dir="$(mktemp -d)"
  tarball="${tmp_dir}/uv.tar.gz"

  echo "STAGE:Downloading standalone Python 3.12 installer (uv)..."
  if ! curl -fsSL --retry 3 --retry-delay 2 "${url}" -o "${tarball}"; then
    rm -rf "${tmp_dir}"
    echo "ERROR: Failed to download uv from ${url}. Check your internet connection."
    exit 1
  fi

  if ! tar -xzf "${tarball}" -C "${TOOLS_DIR}" --strip-components=1; then
    rm -rf "${tmp_dir}"
    echo "ERROR: Failed to extract uv into ${TOOLS_DIR}."
    exit 1
  fi
  rm -rf "${tmp_dir}"

  if [ ! -x "${TOOLS_DIR}/uv" ]; then
    echo "ERROR: Failed to locate extracted uv binary in ${TOOLS_DIR}."
    exit 1
  fi
}

# Remove stale/incomplete venv created with an incompatible Python (e.g. macOS 3.9).
if [ -d "${VENV_DIR}" ]; then
  if ! python_version_ok "${VENV_DIR}/bin/python3"; then
    echo "Removing incompatible virtual environment at ${VENV_DIR}..."
    rm -rf "${VENV_DIR}"
  fi
fi

rm -f "${READY_MARKER}"

PY_BIN=""
UV_BIN=""
if PY_BIN="$(find_python)"; then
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
else
  if ! UV_BIN="$(find_uv)"; then
    bootstrap_uv
    UV_BIN="${TOOLS_DIR}/uv"
  fi
  echo "Using uv: ${UV_BIN} ($("${UV_BIN}" --version))"
  export UV_PYTHON_INSTALL_DIR="${TOOLS_DIR}/python"
  export UV_LINK_MODE="copy"
  mkdir -p "${UV_PYTHON_INSTALL_DIR}"

  if [ ! -d "${VENV_DIR}" ]; then
    echo "STAGE:Downloading Python 3.12 runtime..."
    "${UV_BIN}" venv --python 3.12 --seed "${VENV_DIR}"
  fi
  echo "STAGE:Installing MLX & audio runtime..."
  "${UV_BIN}" pip install --python "${VENV_DIR}/bin/python3" -r "${SCRIPT_DIR}/requirements.txt"
fi

echo "STAGE:Verifying MLX runtime..."
"${VENV_DIR}/bin/python3" -c "import uvicorn, fastapi, mlx, mlx_lm, mlx_audio, huggingface_hub"
touch "${READY_MARKER}"

echo ""
echo "Freefall Sidecar environment is ready at ${VENV_DIR}"
echo "Models will download locally into Freefall/models/."
