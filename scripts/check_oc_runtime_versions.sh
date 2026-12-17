#!/usr/bin/env bash
#
# check_oc_runtime_versions.sh
#
# Uses the OpenShift CLI (`oc`) to switch into a single OpenShift environment
# (d7abee-dev, d7abee-test, or d7abee-prod), exec into each deployment's
# container, extract its Python or Go runtime version, and output a Markdown
# table to stdout.
#
# Usage:
#   ./check_oc_runtime_versions.sh <environment> [-c <container-name>]
#   ./check_oc_runtime_versions.sh d7abee-dev > dev_versions.md
#
# Prerequisites:
#   - OpenShift CLI (`oc`) installed and authenticated (`oc login`)
#   - Optional: local `go` toolchain (improves Go binary version detection when
#     containers do not include the `go` CLI)

set -uo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

VALID_ENVIRONMENTS=(
  "d106d6-dev"
  "d106d6-test"
  "d106d6-prod"
)

# Format: "<deployment-name>:<language>" where language is "python" or "golang"
DEPLOYMENTS=(
  "reviewer-compression:golang"
  "reviewer-dedupe:python"
  "reviewer-documentservice:python"
  "reviewer-ocr:golang"
  "reviewer-pdfstitch:python"
  "reviewer-pagecountcalculator:python"
  "reviewer-zippingservice:python"
)

# ---------------------------------------------------------------------------
# Argument Parsing
# ---------------------------------------------------------------------------

ENVIRONMENT=""
CONTAINER_NAME=""

usage() {
  cat <<EOF
Usage: $(basename "$0") <environment> [OPTIONS]

Arguments:
  environment           Target OpenShift environment: ${VALID_ENVIRONMENTS[*]}

Options:
  -c, --container NAME  Specify container name for multi-container pods
  -h, --help            Show this help message

Examples:
  $(basename "$0") d7abee-dev
  $(basename "$0") d7abee-prod > prod_versions.md
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -c|--container)
      if [[ -z "${2:-}" ]]; then
        echo "Error: --container requires a value." >&2
        exit 1
      fi
      CONTAINER_NAME="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "Error: Unknown option '$1'" >&2
      usage >&2
      exit 1
      ;;
    *)
      if [[ -n "$ENVIRONMENT" ]]; then
        echo "Error: Only one environment may be provided (got '$ENVIRONMENT' and '$1')." >&2
        usage >&2
        exit 1
      fi
      ENVIRONMENT="$1"
      shift
      ;;
  esac
done

if [[ -z "$ENVIRONMENT" ]]; then
  echo "Error: Missing required <environment> parameter." >&2
  usage >&2
  exit 1
fi

is_valid_env=false
for valid_env in "${VALID_ENVIRONMENTS[@]}"; do
  if [[ "$ENVIRONMENT" == "$valid_env" ]]; then
    is_valid_env=true
    break
  fi
done

if [[ "$is_valid_env" != true ]]; then
  echo "Error: Invalid environment '$ENVIRONMENT'. Valid options: ${VALID_ENVIRONMENTS[*]}" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Preflight Checks
# ---------------------------------------------------------------------------

if ! command -v oc >/dev/null 2>&1; then
  echo "Error: 'oc' CLI not found in PATH." >&2
  exit 1
fi

if ! oc whoami >/dev/null 2>&1; then
  echo "Error: Not logged in to OpenShift. Run 'oc login' first." >&2
  exit 1
fi

HAS_LOCAL_GO=false
if command -v go >/dev/null 2>&1; then
  HAS_LOCAL_GO=true
fi

# Remember the user's current OpenShift project so we can restore it on exit
ORIGINAL_PROJECT="$(oc project -q 2>/dev/null || true)"
restore_project() {
  if [[ -n "$ORIGINAL_PROJECT" ]]; then
    oc project "$ORIGINAL_PROJECT" >/dev/null 2>&1 || true
  fi
}
trap restore_project EXIT

# ---------------------------------------------------------------------------
# Helper Functions
# ---------------------------------------------------------------------------

# Resolves whether the workload in the current project is a Deployment or
# legacy DeploymentConfig, and checks that it has at least one ready replica.
resolve_target() {
  local name="$1"
  local ready=""

  if oc get deployment "$name" >/dev/null 2>&1; then
    ready="$(oc get deployment "$name" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
    if [[ -z "$ready" || "$ready" == "0" ]]; then
      echo "No ready pods"
      return 1
    fi
    echo "deployment/$name"
    return 0
  fi

  if oc get deploymentconfig "$name" >/dev/null 2>&1; then
    ready="$(oc get deploymentconfig "$name" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
    if [[ -z "$ready" || "$ready" == "0" ]]; then
      echo "No ready pods"
      return 1
    fi
    echo "dc/$name"
    return 0
  fi

  echo "Not found"
  return 1
}

# Wrapper around `oc exec` that injects `-c <container>` when specified.
oc_exec() {
  local target="$1"
  shift

  if [[ -n "$CONTAINER_NAME" ]]; then
    oc exec "$target" -c "$CONTAINER_NAME" -- "$@"
  else
    oc exec "$target" -- "$@"
  fi
}

# Detects Python version inside the running container.
detect_python_version() {
  local target="$1"
  local out=""

  out="$(oc_exec "$target" python3 --version 2>/dev/null || true)"
  if [[ "$out" =~ Python[[:space:]]+[0-9]+\.[0-9]+(\.[0-9]+)? ]]; then
    echo "${BASH_REMATCH[0]}"
    return 0
  fi

  out="$(oc_exec "$target" python --version 2>&1 || true)"
  if [[ "$out" =~ Python[[:space:]]+[0-9]+\.[0-9]+(\.[0-9]+)? ]]; then
    echo "${BASH_REMATCH[0]}"
    return 0
  fi

  echo "Unknown (python not found)"
  return 1
}

# Detects Go version inside the running container.
# Production Go containers often omit the `go` CLI, so this falls back to
# reading the embedded Go build info from the compiled binary (/proc/1/exe).
detect_go_version() {
  local target="$1"
  local out=""
  local tmp_bin=""

  # 1. Try `go version` directly if the Go toolchain is present in the image
  out="$(oc_exec "$target" go version 2>/dev/null || true)"
  if [[ "$out" =~ go[0-9]+\.[0-9]+(\.[0-9]+)? ]]; then
    echo "${BASH_REMATCH[0]}"
    return 0
  fi

  # 2. Stream /proc/1/exe to a local temp file and inspect with local `go version`
  #    or `strings` (works for minimal images that still have `cat`)
  tmp_bin="$(mktemp "${TMPDIR:-/tmp}/oc_go_bin.XXXXXX")"
  if oc_exec "$target" cat /proc/1/exe >"$tmp_bin" 2>/dev/null && [[ -s "$tmp_bin" ]]; then
    if [[ "$HAS_LOCAL_GO" == true ]]; then
      out="$(go version "$tmp_bin" 2>/dev/null || true)"
      if [[ "$out" =~ go[0-9]+\.[0-9]+(\.[0-9]+)? ]]; then
        rm -f "$tmp_bin"
        echo "${BASH_REMATCH[0]}"
        return 0
      fi
    fi

    if command -v strings >/dev/null 2>&1; then
      out="$(strings "$tmp_bin" | grep -m1 -oE 'go1\.[0-9]+(\.[0-9]+)?' || true)"
    else
      out="$(grep -aoE 'go1\.[0-9]+(\.[0-9]+)?' "$tmp_bin" 2>/dev/null | head -n 1 || true)"
    fi
    rm -f "$tmp_bin"

    if [[ -n "$out" ]]; then
      echo "$out"
      return 0
    fi
  else
    rm -f "$tmp_bin"
  fi

  # 3. Fallback: inspect /proc/1/exe directly inside the container using grep
  out="$(oc_exec "$target" sh -c "grep -aoE 'go1\.[0-9]+(\.[0-9]+)?' /proc/1/exe 2>/dev/null | head -n 1" 2>/dev/null || true)"
  if [[ -n "$out" ]]; then
    echo "$out"
    return 0
  fi

  echo "Unknown (no go CLI/shell)"
  return 1
}

# ---------------------------------------------------------------------------
# Main Execution: Switch Environment & Collect Versions
# ---------------------------------------------------------------------------

echo "Switching to environment: $ENVIRONMENT..." >&2
if ! oc project "$ENVIRONMENT" >/dev/null 2>&1; then
  echo "Error: Could not switch to OpenShift project '$ENVIRONMENT'." >&2
  exit 1
fi

ENV_VERSIONS=()
NUM_DEPLOYS="${#DEPLOYMENTS[@]}"

for (( i = 0; i < NUM_DEPLOYS; i++ )); do
  entry="${DEPLOYMENTS[$i]}"
  deploy="${entry%%:*}"
  lang="${entry#*:}"

  echo "  Checking $deploy ($lang)..." >&2

  if ! target="$(resolve_target "$deploy")"; then
    ENV_VERSIONS+=("$target")
    continue
  fi

  case "$lang" in
    python)
      version="$(detect_python_version "$target" || true)"
      ;;
    golang|go)
      version="$(detect_go_version "$target" || true)"
      ;;
    *)
      version="Unsupported ($lang)"
      ;;
  esac

  ENV_VERSIONS+=("$version")
done

# ---------------------------------------------------------------------------
# Output Markdown Table
# ---------------------------------------------------------------------------

echo "| Deployment | $ENVIRONMENT |"
echo "| --- | --- |"

for (( i = 0; i < NUM_DEPLOYS; i++ )); do
  entry="${DEPLOYMENTS[$i]}"
  deploy="${entry%%:*}"
  echo "| $deploy | ${ENV_VERSIONS[$i]} |"
done
