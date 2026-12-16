#!/usr/bin/env bash
# The SCA action's logic. action.yml runs this file, so the job log shows one line for it, not
# the whole script.
set -uo pipefail

# ── Outputs written on every path ──
out() { echo "$1=$2" >> "$GITHUB_OUTPUT"; }
failed_outputs() { out status failed; out delivery-status failed; }

# shellcheck disable=SC2034  # read by scripts/common.sh
VBZ_NAME=visiblaze-sca
# shellcheck source=common.sh
. "$(dirname "${BASH_SOURCE[0]}")/common.sh" || { echo "::error::visiblaze-sca: scripts/common.sh is missing from the action"; failed_outputs; exit 1; }
# One pull-request annotation budget for every writer in this step (the scanner binaries read it),
# started empty on every run.
vbz_annotation_budget_reset sca

# ── Booleans, validated ──
# Anything not clearly true or false is refused rather than guessed: `dry-run: True` must
# never fall through to a real upload.
DRY_RUN="$(vbz_norm_bool dry-run "${IN_DRY_RUN:-}")"
FAIL_CLOSED="$(vbz_norm_bool fail-on-error "${IN_FAIL_ON_ERROR:-}")"
if [ "$DRY_RUN" = "invalid" ] || [ "$FAIL_CLOSED" = "invalid" ]; then
  failed_outputs
  exit 1
fi

# bail() is for AVAILABILITY: a download that will not download, an endpoint that is down,
# an architecture we do not publish for. It honours fail-on-error, with one exception: when
# this step was asked to gate (`fail-on` in scanner or both mode), a run that cannot reach
# the gate fails, because a gate that switches itself off on an outage is no gate.
GATE_WANTED=""
bail() {
  local level="$1"; shift
  vbz_endgroup
  vbz_operational "${level}" Visiblaze "visiblaze-sca: $*"
  failed_outputs
  if [ -n "${GATE_WANTED}" ]; then
    out policy not-evaluated
    vbz_verdict error Visiblaze "visiblaze-sca: fail-on '${IN_FAIL_ON}' could not be evaluated, so this step fails rather than pass unchecked"
    exit 1
  fi
  if [ "${FAIL_CLOSED}" = "true" ]; then exit 1; fi
  exit 0
}

# fatal() is for INTEGRITY and bad input, and ignores fail-on-error: a tampered download, a
# signature that does not verify, a pin that cannot be verified, an api-url we do not
# permit, a path outside the checkout, or an input we cannot read.
fatal() {
  vbz_endgroup
  vbz_operational error Visiblaze "visiblaze-sca: $*"
  failed_outputs
  exit 1
}

case "${IN_MODE:-}" in
  inventory|scanner|both) ;;
  *) fatal "mode must be inventory, scanner or both; got '${IN_MODE:-}'" ;;
esac
case "$(printf '%s' "${IN_FAIL_ON:-}" | tr 'A-Z' 'a-z')" in
  ""|critical|high|medium|low) IN_FAIL_ON="$(printf '%s' "${IN_FAIL_ON:-}" | tr 'A-Z' 'a-z')" ;;
  *) fatal "fail-on must be critical, high, medium, low or empty; got '${IN_FAIL_ON}'" ;;
esac
if [ -n "${IN_FAIL_ON}" ] && [ "${IN_MODE}" != "inventory" ]; then GATE_WANTED="yes"; fi

# Inputs that end up in a request header, a URL or a command line are held to their shape.
case "${VISIBLAZE_TENANT:-}" in
  ''|*[!A-Za-z0-9._-]*) fatal "tenant must be your Visiblaze tenant id (letters, digits, '.', '_', '-'); got '${VISIBLAZE_TENANT:-}'" ;;
esac
[ "${#VISIBLAZE_TENANT}" -le 128 ] || fatal "tenant is too long"
case "${IN_REPO_KEY:-}" in
  '') ;;
  *[!A-Za-z0-9._#/-]*|*'#'*'#'*) fatal "repo-key must look like github#<numeric id>; got '${IN_REPO_KEY}'" ;;
  *'#'*) ;;
  *) fatal "repo-key must look like github#<numeric id>; got '${IN_REPO_KEY}'" ;;
esac
case "${VISIBLAZE_API:-}" in
  *[[:space:][:cntrl:]\"\'\`]*) fatal "api-url contains characters a URL cannot have" ;;
esac

# The scanner subcommands this wrapper calls. The scanner is checked for every one of them (from
# its own help) before anything runs, so a scanner without one (any release before they were all
# added, including ones that also exit 1 rather than 2 on a policy failure) is refused with a clear
# message. This list, not a version number, is the guard: a release number says nothing about what
# a build contains. The release scripts read this same line.
SCA_SUBCOMMANDS="inventory normalize count gate annotate compare not-assessed"

# ── The pins, and the refusal to run without them ──
PINS="${ACTION_DIR}/pins.env"
[ -f "$PINS" ] || fatal "pins.env is missing from the action directory — refusing to download anything unpinned"
set -a
# shellcheck disable=SC1090
. "$PINS"
set +a

# ── Where this may send data ──
# Checked before anything is downloaded (see vbz_resolve_api). api-url may be the bare origin
# or a full Visiblaze route; this action appends its own routes.
vbz_resolve_api "${VISIBLAZE_API:-}" "${DRY_RUN}" || fatal "${VBZ_API_ERROR}"

case "$(uname -m)" in
  x86_64|amd64) ARCH=amd64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) bail error "unsupported runner architecture $(uname -m); Visiblaze SCA publishes linux/amd64 and linux/arm64" ;;
esac
if [ "$(uname -s)" != "Linux" ]; then
  bail error "unsupported runner OS $(uname -s); Visiblaze SCA publishes Linux builds only"
fi

case "$ARCH" in
  amd64) SCANNER_SHA="${SCANNER_SHA256_LINUX_AMD64:-}"; COSIGN_URL="${COSIGN_URL_LINUX_AMD64:-}"; COSIGN_SHA="${COSIGN_SHA256_LINUX_AMD64:-}" ;;
  arm64) SCANNER_SHA="${SCANNER_SHA256_LINUX_ARM64:-}"; COSIGN_URL="${COSIGN_URL_LINUX_ARM64:-}"; COSIGN_SHA="${COSIGN_SHA256_LINUX_ARM64:-}" ;;
esac
# Signature verification is not optional: every pin it needs must be present, and there is
# no switch that skips it.
for pair in "SCANNER_BASE_URL=${SCANNER_BASE_URL:-}" "SCANNER_VERSION=${SCANNER_VERSION:-}" \
            "SCANNER_SHA256=${SCANNER_SHA}" \
            "SCANNER_CERT_IDENTITY_REGEXP=${SCANNER_CERT_IDENTITY_REGEXP:-}" \
            "SCANNER_CERT_OIDC_ISSUER=${SCANNER_CERT_OIDC_ISSUER:-}" \
            "COSIGN_URL=${COSIGN_URL}" "COSIGN_SHA256=${COSIGN_SHA}"; do
  case "${pair#*=}" in
    ''|UNSET) fatal "${pair%%=*} is not pinned in pins.env. This action refuses to download or run anything it cannot verify." ;;
  esac
done

# RUNNER_TEMP is wiped by the runner after every job, so nothing written here (the header
# files that carry tokens included) can outlive the job even if this step is killed.
WORK="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/visiblaze-sca.XXXXXX")" || bail error "could not create a work directory"
chmod 700 "$WORK"
cleanup() {
  # The step's one "N more findings" notice, for every writer (scanner and script), last.
  vbz_annotation_finish "the job summary"
  if [ -n "${BASE_WT:-}" ] && [ -n "${WS:-}" ]; then
    git -C "${WS}" worktree remove --force "${BASE_WT}" >/dev/null 2>&1 || true
    git -C "${WS}" worktree prune >/dev/null 2>&1 || true
    git -C "${WS}" update-ref -d refs/visiblaze/scabase >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

verify_sha256() {
  local file="$1" expected="$2" actual=""
  if command -v sha256sum >/dev/null 2>&1; then
    actual="$(sha256sum "$file" | awk '{print $1}')"
  elif command -v shasum >/dev/null 2>&1; then
    actual="$(shasum -a 256 "$file" | awk '{print $1}')"
  else
    fatal "no sha256sum or shasum on this runner — cannot verify a download, so nothing will be executed"
  fi
  if [ "$(printf '%s' "$actual" | tr 'A-Z' 'a-z')" != "$(printf '%s' "$expected" | tr 'A-Z' 'a-z')" ]; then
    fatal "checksum mismatch for $(basename "$file") — expected ${expected}, got ${actual}. Nothing was executed."
  fi
}

fetch() { curl -fsSL --proto '=https,file' --retry 3 --retry-connrefused -o "$1" "$2"; }

# ── cosign, used to check both signatures below ──
vbz_group "download and verify the scanner"
fetch "${WORK}/cosign" "${COSIGN_URL}" || bail error "could not download cosign from ${COSIGN_URL} — signatures cannot be checked, so nothing will be executed"
verify_sha256 "${WORK}/cosign" "${COSIGN_SHA}"
chmod +x "${WORK}/cosign"

# ── The Visiblaze scanner ──
SCANNER_TGZ="visiblaze-sca_${SCANNER_VERSION}_linux_${ARCH}.tar.gz"
BASE="${SCANNER_BASE_URL%/}/${SCANNER_VERSION}"
echo "visiblaze-sca: fetching scanner ${SCANNER_VERSION} (${ARCH})"
fetch "${WORK}/${SCANNER_TGZ}" "${BASE}/${SCANNER_TGZ}" || bail error "could not download ${SCANNER_TGZ} from ${BASE}"
# The digest comes from pins.env, never from the release: whoever can replace an asset can
# replace a checksum file beside it.
verify_sha256 "${WORK}/${SCANNER_TGZ}" "${SCANNER_SHA}"
fetch "${WORK}/${SCANNER_TGZ}.sigstore.json" "${BASE}/${SCANNER_TGZ}.sigstore.json" \
  || bail error "could not download the signature bundle for ${SCANNER_TGZ} — refusing to run an unverified scanner"
if ! "${WORK}/cosign" verify-blob \
      --bundle "${WORK}/${SCANNER_TGZ}.sigstore.json" \
      --certificate-identity-regexp "${SCANNER_CERT_IDENTITY_REGEXP}" \
      --certificate-oidc-issuer "${SCANNER_CERT_OIDC_ISSUER}" \
      "${WORK}/${SCANNER_TGZ}" >/dev/null 2>&1; then
  fatal "visiblaze-sca signature verification FAILED: the digest matched but the archive was not signed by the Visiblaze release workflow (${SCANNER_CERT_IDENTITY_REGEXP}). Do not proceed by relaxing this check."
fi
echo "visiblaze-sca: scanner signature verified (Visiblaze release workflow)"
tar -xzf "${WORK}/${SCANNER_TGZ}" -C "${WORK}" visiblaze-sca || bail error "could not extract ${SCANNER_TGZ}"
[ -f "${WORK}/visiblaze-sca" ] || fatal "${SCANNER_TGZ} did not contain visiblaze-sca"
chmod +x "${WORK}/visiblaze-sca"
# Ask the verified binary itself for every subcommand this wrapper calls (SCA_SUBCOMMANDS).
SCA_HELP="$("${WORK}/visiblaze-sca" help 2>&1 || true)"
for sub in ${SCA_SUBCOMMANDS}; do
  printf '%s\n' "$SCA_HELP" | grep -Eq "^  ${sub} " \
    || fatal "the pinned scanner ${SCANNER_VERSION} is too old for this action: it has no '${sub}' subcommand. Update this action to a newer commit; its pins.env names a scanner that has it."
done
out scanner-version "${SCANNER_VERSION}"
vbz_endgroup

# ── What to scan: inside the checkout, after symlinks are resolved ──
WS="${GH_WORKSPACE:-${GITHUB_WORKSPACE:-}}"
WORKSPACE_REAL="$(cd "${WS}" 2>/dev/null && pwd -P)" || bail error "could not resolve the workspace"
SCAN_DIR="${WS}/${IN_PATH#./}"
[ -d "$SCAN_DIR" ] || bail error "path '${IN_PATH}' does not exist in the checkout — did an earlier step forget actions/checkout?"
SCAN_REAL="$(cd "${SCAN_DIR}" 2>/dev/null && pwd -P)" || bail error "could not resolve path '${IN_PATH}'"
case "${SCAN_REAL}" in
  "${WORKSPACE_REAL}"|"${WORKSPACE_REAL}"/*) ;;
  *) fatal "path '${IN_PATH}' resolves to ${SCAN_REAL}, outside the checkout — refusing to read files this workflow did not check out" ;;
esac

vbz_warn_if_not_pr_head "${WS}" "${PR_HEAD_SHA:-}"
REPO_KEY="${IN_REPO_KEY}"
if [ -z "$REPO_KEY" ]; then
  [ -n "${GH_REPO_ID}" ] || bail error "could not determine this repository's numeric id; set repo-key explicitly"
  REPO_KEY="github#${GH_REPO_ID}"
fi

# ── No token: a fork pull request scans locally; anywhere else it is a missing permission ──
LOCAL_ONLY=""
if [ "${DRY_RUN}" != "true" ] && [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ]; then
  if [ "${GH_EVENT:-}" = "pull_request" ] && [ -n "${PR_HEAD_REPO:-}" ] && [ "${PR_HEAD_REPO}" != "${GH_REPOSITORY:-}" ]; then
    LOCAL_ONLY="yes"
    vbz_operational warning Visiblaze "visiblaze-sca: this pull request comes from a fork (${PR_HEAD_REPO}), and GitHub issues no OIDC token to fork pull requests. Scanned on this runner and fail-on enforced; nothing was sent to Visiblaze."
  else
    bail error "no OIDC token available — add 'permissions: { id-token: write }' to this job"
  fi
fi

# ── OIDC, minted per upload, never on a command line ──
# Both credentials go to curl through header files inside the 0700 work directory, so
# neither appears in the process list or in a trace of this script.
mint_token() {
  local audience="$1" hdr="${WORK}/oidc-request.hdr"
  ( umask 077; printf 'Authorization: bearer %s\n' "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" > "$hdr" )
  curl -fsS --proto '=https' -H "@${hdr}" "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=${audience}" \
    | sed -n 's/.*"value":"\([^"]*\)".*/\1/p'
  rm -f "$hdr"
}

upload() {
  local route="$1" audience="$2" payload="$3" what="$4"
  if [ "${DRY_RUN}" = "true" ]; then
    echo "── ${what}: this is exactly what would be sent to ${route} ──"
    cat "$payload"
    echo
    return 0
  fi
  if [ -n "${LOCAL_ONLY}" ]; then
    return 1
  fi
  local token hdr="${WORK}/upload.hdr" code
  token="$(mint_token "$audience")" || true
  [ -n "$token" ] || { vbz_operational error Visiblaze "visiblaze-sca: no OIDC token was issued for ${audience}"; return 1; }
  ( umask 077; printf 'Authorization: Bearer %s\nx-visiblaze-tenant: %s\n' "$token" "$VISIBLAZE_TENANT" > "$hdr" )
  token=""
  # vbz_post retries a 429 (honouring Retry-After), 502/503/504 and no response, a few times.
  code="$(vbz_post "${WORK}/resp.json" --proto '=https' \
    -X POST "${API_BASE}${route}" \
    -H "@${hdr}" \
    -H 'Content-Type: application/json' \
    --data-binary "@${payload}")"
  rm -f "$hdr"
  case "$code" in
    2*) echo "visiblaze-sca: ${what} accepted (HTTP ${code})"
        # A server that grades the scanner's version says so in its reply; older servers do not.
        if command -v jq >/dev/null 2>&1; then
          local notice
          notice="$(jq -r 'select(.scanner_notice.status == "outdated" or .scanner_notice.status == "unsupported") | .scanner_notice.message // empty' "${WORK}/resp.json" 2>/dev/null | head -1)"
          [ -z "$notice" ] || vbz_operational warning "Visiblaze: update the scanner" "${notice}"
        fi
        return 0 ;;
    401) vbz_operational error Visiblaze "visiblaze-sca: ${what} rejected (401) — the token was not accepted for this tenant. Check the tenant id, and that your Visiblaze admin has bound this repository or organisation to it."; return 1 ;;
    403) vbz_operational error Visiblaze "visiblaze-sca: ${what} refused (403) — your organisation is not authorised for this route yet. Ask your Visiblaze admin."; return 1 ;;
    429) vbz_operational error Visiblaze "visiblaze-sca: ${what} was not accepted: Visiblaze is limiting uploads for this workspace right now (HTTP 429, still refused after retrying). Re-run the job later."; return 1 ;;
    000) vbz_operational error Visiblaze "visiblaze-sca: ${what} was not sent: no response from ${API_BASE} after retrying"; return 1 ;;
    *)  vbz_operational error Visiblaze "visiblaze-sca: ${what} failed (HTTP ${code}): $(head -c 400 "${WORK}/resp.json" 2>/dev/null)"; return 1 ;;
  esac
}

PACKAGES=0
FINDINGS=0
DB_AGE_DAYS=""
SENT_ANY=false
FAILED_ANY=false

# ── Inventory ──
if [ "${IN_MODE}" = "inventory" ] || [ "${IN_MODE}" = "both" ]; then
  "${WORK}/visiblaze-sca" inventory \
    --path "${SCAN_REAL}" \
    --repo-key "${REPO_KEY}" \
    --repo-name "${GH_REPOSITORY}" \
    --ref "${GH_REF_NAME}" \
    --commit "${GH_SHA}" \
    --out "${WORK}/inventory.json" \
    || bail error "inventory collection failed"
  PACKAGES="$("${WORK}/visiblaze-sca" count --field packages --in "${WORK}/inventory.json" 2>/dev/null || echo 0)"
  echo "visiblaze-sca: resolved ${PACKAGES} packages from your manifests"
  if [ "${PACKAGES}" = "0" ]; then
    vbz_operational warning Visiblaze "visiblaze-sca: no packages were resolved under '${IN_PATH}'. If this project has dependencies, the log above names any manifest this scanner could not read."
  fi
  if upload "/v1/code/sca/inventory" "visiblaze-sca-inventory" "${WORK}/inventory.json" "inventory"; then
    SENT_ANY=true
  else
    FAILED_ANY=true
  fi
fi

# ── Third-party scanner ──
if [ "${IN_MODE}" = "scanner" ] || [ "${IN_MODE}" = "both" ]; then
  case "$ARCH" in
    amd64) TRIVY_URL="${TRIVY_URL_LINUX_AMD64:-}"; TRIVY_SHA="${TRIVY_SHA256_LINUX_AMD64:-}" ;;
    arm64) TRIVY_URL="${TRIVY_URL_LINUX_ARM64:-}"; TRIVY_SHA="${TRIVY_SHA256_LINUX_ARM64:-}" ;;
  esac
  for pair in "TRIVY_VERSION=${TRIVY_VERSION:-}" "TRIVY_URL=${TRIVY_URL}" "TRIVY_SHA256=${TRIVY_SHA}" \
              "TRIVY_CERT_IDENTITY=${TRIVY_CERT_IDENTITY:-}" "TRIVY_CERT_OIDC_ISSUER=${TRIVY_CERT_OIDC_ISSUER:-}"; do
    case "${pair#*=}" in
      ''|UNSET) fatal "${pair%%=*} is not pinned in pins.env — scanner mode has no verifiable scanner to run" ;;
    esac
  done
  vbz_group "download and verify Trivy"
  fetch "${WORK}/trivy.tar.gz" "$TRIVY_URL" || bail error "could not download the scanner from ${TRIVY_URL}"
  verify_sha256 "${WORK}/trivy.tar.gz" "$TRIVY_SHA"
  fetch "${WORK}/trivy.tar.gz.sigstore.json" "${TRIVY_URL}.sigstore.json" \
    || bail error "could not download the scanner's signature bundle — refusing to run an unverified scanner"
  if ! "${WORK}/cosign" verify-blob \
        --bundle "${WORK}/trivy.tar.gz.sigstore.json" \
        --certificate-identity "${TRIVY_CERT_IDENTITY}" \
        --certificate-oidc-issuer "${TRIVY_CERT_OIDC_ISSUER}" \
        "${WORK}/trivy.tar.gz" >/dev/null 2>&1; then
    fatal "Trivy signature verification FAILED against ${TRIVY_CERT_IDENTITY}. Do not proceed by relaxing this check."
  fi
  tar -xzf "${WORK}/trivy.tar.gz" -C "${WORK}" trivy || bail error "could not extract the scanner archive"
  chmod +x "${WORK}/trivy"
  vbz_endgroup

  # The database is downloaded here, on your runner. It is not pinned, and cannot be.
  "${WORK}/trivy" fs --scanners vuln --format json --quiet \
    -o "${WORK}/scanner-raw.json" "${SCAN_REAL}" \
    || bail error "the scanner failed"

  # An expired database scans successfully and reports nothing, so its age travels with
  # the result; an empty value means it could not be established, which withdraws the
  # upload's claim to completeness.
  DB_AGE_DAYS="$("${WORK}/visiblaze-sca" db-age --cache-dir "${HOME}/.cache/trivy" 2>/dev/null || echo "")"
  if [ -n "$DB_AGE_DAYS" ]; then
    echo "visiblaze-sca: the scanner's vulnerability database is ${DB_AGE_DAYS} day(s) old"
    if [ "$DB_AGE_DAYS" -gt 7 ] 2>/dev/null; then
      vbz_operational warning Visiblaze "visiblaze-sca: the scanner's vulnerability database is ${DB_AGE_DAYS} days old, so this upload is marked INCOMPLETE and Visiblaze will not close existing findings from it."
    fi
  else
    vbz_operational warning Visiblaze "visiblaze-sca: could not establish the scanner's database age, so this upload is marked INCOMPLETE and Visiblaze will not close existing findings from it."
  fi

  "${WORK}/visiblaze-sca" normalize \
    --in "${WORK}/scanner-raw.json" \
    --path "${SCAN_REAL}" \
    --repo-key "${REPO_KEY}" \
    --repo-name "${GH_REPOSITORY}" \
    --ref "${GH_REF_NAME}" \
    --commit "${GH_SHA}" \
    --scanner "trivy" \
    --scanner-version "${TRIVY_VERSION}" \
    --db-age-days "${DB_AGE_DAYS}" \
    --out "${WORK}/findings.json" \
    || bail error "could not normalise the scanner's output"
  FINDINGS="$("${WORK}/visiblaze-sca" count --field findings --in "${WORK}/findings.json" 2>/dev/null || echo 0)"
  echo "visiblaze-sca: the scanner reported ${FINDINGS} findings"
  # On the pull request's files, worst first (malicious releases before anything else), capped
  # at GitHub's 10 per level with one notice for the rest. Head findings only.
  "${WORK}/visiblaze-sca" annotate --in "${WORK}/findings.json" || true
  # Inventory mode reports manifests it could not assess itself; scanner mode asks for it here.
  if [ "${IN_MODE}" = "scanner" ]; then
    "${WORK}/visiblaze-sca" not-assessed --path "${SCAN_REAL}" || true
  fi

  # On a pull request the merge base is scanned the same way, here on the runner, so the log can
  # say which findings this change introduced. Nothing from the merge base is sent. Every failure
  # below only means that comparison is missing.
  if [ -n "${BASE_SHA:-}" ] && git -C "${WS}" rev-parse --git-dir >/dev/null 2>&1; then
    git -C "${WS}" fetch --no-tags --quiet --depth=200 origin "+${BASE_SHA}:refs/visiblaze/scabase" 2>/dev/null \
      || git -C "${WS}" fetch --no-tags --quiet --depth=200 origin "${BASE_REF:-}" 2>/dev/null || true
    git -C "${WS}" fetch --no-tags --quiet --deepen=200 2>/dev/null || true
    MERGE_BASE="$(git -C "${WS}" merge-base "${PR_HEAD_SHA:-HEAD}" "${BASE_SHA}" 2>/dev/null || true)"
    BASE_WT="${WORK}/base"
    if [ -n "${MERGE_BASE}" ] && git -C "${WS}" worktree add --detach --quiet "${BASE_WT}" "${MERGE_BASE}" 2>/dev/null; then
      BASE_SCAN="${BASE_WT}${SCAN_REAL#"${WORKSPACE_REAL}"}"
      if [ ! -d "${BASE_SCAN}" ]; then
        echo "visiblaze-sca: '${IN_PATH}' does not exist at the merge base, so every finding here is new in this change"
      elif "${WORK}/trivy" fs --scanners vuln --format json --quiet -o "${WORK}/base-raw.json" "${BASE_SCAN}" \
           && "${WORK}/visiblaze-sca" normalize --in "${WORK}/base-raw.json" --path "${BASE_SCAN}" \
                --repo-key "${REPO_KEY}" --repo-name "${GH_REPOSITORY}" --ref "${BASE_REF:-}" --commit "${MERGE_BASE}" \
                --scanner "trivy" --scanner-version "${TRIVY_VERSION}" --db-age-days "${DB_AGE_DAYS}" \
                --out "${WORK}/base-findings.json"; then
        "${WORK}/visiblaze-sca" compare --in "${WORK}/findings.json" --base "${WORK}/base-findings.json" >/dev/null || true
      else
        echo "visiblaze-sca: the merge base could not be scanned, so this run cannot say which findings are new"
      fi
    else
      echo "visiblaze-sca: could not check out the merge base, so this run cannot say which findings are new"
    fi
  fi
  if upload "/v1/code/sca/findings" "visiblaze-sca-findings" "${WORK}/findings.json" "findings"; then
    SENT_ANY=true
  else
    FAILED_ANY=true
  fi
fi

out packages "${PACKAGES}"
out findings "${FINDINGS}"
out database_age_days "${DB_AGE_DAYS}"

# ── Delivery ──
if [ "${DRY_RUN}" = "true" ]; then
  DELIVERY="dry-run"
elif [ -n "${LOCAL_ONLY}" ]; then
  DELIVERY="failed"
elif [ "$FAILED_ANY" = "true" ] && [ "$SENT_ANY" = "true" ]; then
  DELIVERY="partial"
elif [ "$FAILED_ANY" = "true" ]; then
  DELIVERY="failed"
else
  DELIVERY="sent"
fi
out status "${DELIVERY}"
out delivery-status "${DELIVERY}"

# ── fail-on: exit 2 is your result, exit 1 is ours ──
# Evaluated only against findings this runner produced. Reported whatever the delivery
# outcome, so a failed upload cannot hide a policy failure.
if [ -z "${IN_FAIL_ON}" ]; then
  out policy not-applied
elif [ "${IN_MODE}" = "inventory" ]; then
  vbz_operational warning Visiblaze "visiblaze-sca: fail-on is set but mode is 'inventory', where the verdict is reached after this job ends. No gate was applied. Use mode 'scanner' or 'both' to gate a build."
  out policy not-applied
else
  "${WORK}/visiblaze-sca" gate --in "${WORK}/findings.json" --at-or-above "${IN_FAIL_ON}"
  GATE_RC=$?
  case "$GATE_RC" in
    0) out policy pass ;;
    2) out policy fail
       vbz_verdict error Visiblaze "visiblaze-sca: findings at or above '${IN_FAIL_ON}' are present"
       exit 2 ;;
    *) out policy not-evaluated
       vbz_verdict error Visiblaze "visiblaze-sca: the fail-on gate failed to run (exit ${GATE_RC}); this is a tool error, not a policy verdict, and the step fails rather than pass unchecked"
       exit 1 ;;
  esac
fi

if [ "$DELIVERY" = "failed" ] && [ -z "${LOCAL_ONLY}" ] && [ "${FAIL_CLOSED}" = "true" ]; then
  exit 1
fi
exit 0

