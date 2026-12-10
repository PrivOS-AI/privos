#!/usr/bin/env bash
# Resolves pinned image digests, signs versions.json + compose.yml with
# minisign, and publishes the self-hosted bundle to GitHub Releases — flat
# release assets, no apex domain, no Cloudflare Worker. The canonical install
# command becomes:
#
#   curl -fsSL https://github.com/PrivOS-AI/privos/releases/latest/download/install.sh | sudo bash
#
# NOT RUN as part of authoring this bundle — this task explicitly excludes
# live image pulls/builds and any push to GitHub. A human operator runs this
# with a real, offline-held minisign secret key (see SIGNING.md) at actual
# release time.
#
#   publish-self-hosted-bundle.sh --stack-version <tag> --minisign-key <path> [--yes]
#   publish-self-hosted-bundle.sh --check   # verify an already-published bundle dir, no key needed
#
# A real publish (--yes) also cosign-signs every pinned ghcr.io/privos-ai/*
# image digest and attaches a CycloneDX SBOM attestation per platform (see
# SIGNING.md, "Container image signing"). --check never needs cosign.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

REPO="PrivOS-AI/privos"
BUNDLE_DIR="$SCRIPT_DIR"
STACK_VERSION=""
MINISIGN_KEY=""
BUNDLE_VERSION=""
DRY_RUN="true"
CHECK_ONLY="false"
SKIP_SBOM="false"

# GitHub Release tag naming — install.sh's baked BUNDLE_RELEASE_TAG (and any
# --version override a user passes) must match this exactly, since
# `releases/download/<tag>/<file>` is an exact-match GitHub URL scheme.
release_tag_for() { printf 'self-hosted-%s' "$1"; }

IMAGE_REFS=(
  "hub|ghcr.io/privos-ai/privos-hub|__HUB_DIGEST__"
  "sandboxBoard|ghcr.io/privos-ai/privos-sandbox-board|__SANDBOX_BOARD_DIGEST__"
  "sandboxProxy|ghcr.io/privos-ai/privos-sandbox-proxy|__SANDBOX_PROXY_DIGEST__"
  "sandboxVm|ghcr.io/privos-ai/privos-sandbox-vm|__SANDBOX_VM_DIGEST__"
  # Third-party images are pinned by their multi-arch INDEX digest (never a
  # single-platform child): an upstream tag can move, and re-publishing a
  # release must not change an image it already shipped. Bump digest and tag
  # together.
  "mongo|mongo:7.0.14@sha256:0032d2ca20db5fa34926f196c8a43b74e34ed239a7f2453ff1505b6f12ba8ea6|__MONGO_DIGEST__"
  "redis|redis:7.2-alpine@sha256:3d2b46efa3280299fe6e117a33fccdfeb495c39098f95d076fadd12a88005b0a|__REDIS_DIGEST__"
  # rustfs / rustfsRc: the third field is the digest text compose.yml carries in
  # the source tree; the publisher replaces it with the pinned index digest, so
  # amd64 and arm64 hosts pull the same pin.
  "rustfs|ghcr.io/rustfs/rustfs:1.0.0-rc.6@sha256:97171b3d72cd47dc81000f92ea84de25608bfc35a94c965501afaeb5d99f6035|8d8bfa61f3a20cdcf644562bb8c3a314ca03c66a9827f6056f741e787bf0c804"
  "rustfsRc|docker.io/rustfs/rc:v0.1.35@sha256:adb45b56539006120f1d790bcc17ee5f9b4d93c1d7e71ed0a24f10267f9d6914|6558b9777a1e75fc92e040a7bae67af93334703b4b4ab3a28cf45ecc08ee2404"
  # weaviate: cr.weaviate.io also enforces a strict unauthenticated pull rate
  # limit that blocks digest resolution from developer machines.
  "weaviate|cr.weaviate.io/semitechnologies/weaviate:1.38.2@sha256:107e8faae40ead5477fa6e2e86cc3da5a2d578d32d4586b4e23861d90eb3601c|__WEAVIATE_DIGEST__"
  "appCluster|ghcr.io/privos-ai/privos-app-cluster|__APP_CLUSTER_DIGEST__"
  "publisher|ghcr.io/privos-ai/privos-publisher|__PUBLISHER_DIGEST__"
  # Docker Desktop only (compose.desktop.yml): privos-netguard + privos-init.
  "netguard|ghcr.io/privos-ai/privos-netguard|__NETGUARD_DIGEST__"
)

# Images built by PrivOS (ghcr.io/privos-ai/*) must carry both platforms: amd64
# from the fleet build, arm64 from the GitHub Actions arm64 workflows. The macOS
# installer runs arm64 images natively and never under Rosetta.
# --allow-amd64-only publishes a Linux/Windows-only release before arm64 exists;
# install.sh then refuses arm64 hosts from the platforms recorded below.
REQUIRED_PLATFORMS=(linux/amd64 linux/arm64)
ALLOW_AMD64_ONLY="false"

SIGNED_FILES=(compose.yml compose.desktop.yml versions.json)
# cosign.pub is hashed so the minisign-signed versions.json vouches for the
# image signing key it ships next to.
HASHED_FILES=(compose.yml compose.desktop.yml install.sh install.ps1 rustfs-init.sh docker-user-rules.sh LICENSE NOTICE OPEN-SOURCE-NOTICES rocketchat-upstream-files.txt TRADEMARK.md cosign.pub VERIFY-IMAGES.md)
# Files whose image placeholders are replaced with resolved digests.
DIGEST_FILES=(compose.yml compose.desktop.yml)

# OPEN-SOURCE-NOTICES ships with two release-time template tokens that must
# never reach a published bundle unresolved (see fill_open_source_notices_tokens
# / run_check below).
OSN_STACK_VERSION_TOKEN="__PRIVOS_STACK_VERSION__"
OSN_SBOM_TOKEN="__SBOM_LICENSE_INVENTORY__"

# Image signing (cosign). Binaries by full path: ~/.local/bin is not on a
# non-interactive PATH. The committed $BUNDLE_DIR/cosign.pub is the trust root;
# a host key that does not pair with it is refused.
COSIGN="${COSIGN:-$HOME/.local/bin/cosign}"
SYFT="${SYFT:-$(command -v syft 2>/dev/null || printf '%s' "$HOME/.local/bin/syft")}"
COSIGN_KEY="${COSIGN_KEY:-$HOME/.ssh/privos-cosign.key}"
COSIGN_PASSWORD_FILE="${COSIGN_PASSWORD_FILE:-$HOME/.ssh/privos-cosign.password}"

log()  { printf '[publish-bundle] %s\n' "$*" >&2; }
die()  { printf '[publish-bundle] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
publish-self-hosted-bundle.sh — resolve digests, sign, publish the bundle.

  --repo <owner/name>       Target GitHub repo (default: PrivOS-AI/privos)
  --stack-version <tag>     Tag family for hub/sandbox-* images (required unless --check)
  --bundle-version <ver>    versions.json bundleVersion (default: <stack-version>)
  --minisign-key <path>     Secret key for signing (required unless --check)
  --bundle-dir <path>       Directory containing the bundle source (default: this script's dir)
  --yes                     Actually push/release (default: dry-run, prints the plan only)
  --check                   Verify an already-published bundle dir: signatures valid, no
                             placeholder digests remain, files{}.sha256 matches disk, no
                             unresolved OPEN-SOURCE-NOTICES template tokens. No key
                             needed; exits non-zero on the first failure.
  --allow-amd64-only        Publish even when a PrivOS image lacks linux/arm64 (a
                             Linux/Windows-only release; macOS installs are refused)
  --skip-sbom               Publish without a syft-generated SBOM license inventory —
                             OPEN-SOURCE-NOTICES gets an explicit "not generated" note
                             instead. Without this flag, publishing requires syft.
  -h, --help                Show this help
USAGE
}

require_cmd() { command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"; }

# Single source of truth for the trust root: read it out of install.sh
# rather than hardcoding a 3rd copy here (SIGNING.md's rotation checklist
# only covers install.sh + docs/self-hosted-install.md — a separate copy in
# this script would silently drift on the next key rotation).
resolve_public_key_from_install_sh() {
  local dir="$1" install_sh="$1/install.sh" key
  [[ -f "$install_sh" ]] || die "cannot find install.sh in ${dir} to read MINISIGN_PUBLIC_KEY from"
  key="$(grep -m1 '^MINISIGN_PUBLIC_KEY=' "$install_sh" | sed -E 's/^MINISIGN_PUBLIC_KEY="([^"]*)".*/\1/')"
  [[ -n "$key" ]] || die "could not extract MINISIGN_PUBLIC_KEY from ${install_sh}"
  printf '%s' "$key"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo) REPO="${2:?}"; shift 2 ;;
      --stack-version) STACK_VERSION="${2:?}"; shift 2 ;;
      --bundle-version) BUNDLE_VERSION="${2:?}"; shift 2 ;;
      --minisign-key) MINISIGN_KEY="${2:?}"; shift 2 ;;
      --bundle-dir) BUNDLE_DIR="${2:?}"; shift 2 ;;
      --yes) DRY_RUN="false"; shift ;;
      --check) CHECK_ONLY="true"; shift ;;
      --skip-sbom) SKIP_SBOM="true"; shift ;;
      --allow-amd64-only) ALLOW_AMD64_ONLY="true"; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "unknown flag: $1 (see --help)" ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# --check mode: verify an already-published bundle directory
# ---------------------------------------------------------------------------

run_check() {
  local f name ref placeholder digest_field
  cd "$BUNDLE_DIR"

  local pubkey
  pubkey="$(resolve_public_key_from_install_sh "$BUNDLE_DIR")"
  log "Trust root: MINISIGN_PUBLIC_KEY read from ${BUNDLE_DIR}/install.sh"

  for f in "${SIGNED_FILES[@]}"; do
    [[ -f "$f" ]] || die "missing ${f}"
    [[ -f "${f}.minisig" ]] || die "missing ${f}.minisig"
    minisign -Vq -m "$f" -x "${f}.minisig" -P "$pubkey" \
      || die "signature verification failed for ${f}"
    log "OK: ${f} signature verified"
  done

  for entry in "${IMAGE_REFS[@]}"; do
    IFS='|' read -r name ref placeholder <<<"$entry"
    for f in "${DIGEST_FILES[@]}"; do
      grep -q "$placeholder" "$f" && die "${f} still has an unresolved placeholder for ${name} (${placeholder})"
    done
  done
  log "OK: no unresolved digest placeholders in ${DIGEST_FILES[*]}"

  require_cmd jq
  for entry in "${IMAGE_REFS[@]}"; do
    IFS='|' read -r name ref placeholder <<<"$entry"
    digest_field="$(jq -r ".images.${name}.digest // empty" versions.json)"
    [[ -n "$digest_field" ]] || die "versions.json is missing images.${name}.digest"
    [[ "$digest_field" == sha256:* ]] || die "versions.json images.${name}.digest is not a sha256 digest: ${digest_field}"
    jq -e ".images.${name}.platforms | index(\"linux/amd64\")" versions.json >/dev/null \
      || die "versions.json images.${name}.platforms does not list linux/amd64"
  done
  log "OK: versions.json carries a resolved sha256 digest for every image"

  for f in "${HASHED_FILES[@]}"; do
    [[ -f "$f" ]] || continue
    local recorded actual
    recorded="$(jq -r ".files[\"${f}\"].sha256 // empty" versions.json)"
    [[ -n "$recorded" ]] || die "versions.json is missing files[\"${f}\"].sha256"
    actual="$(sha256sum "$f" | awk '{print $1}')"
    [[ "$recorded" == "$actual" ]] || die "versions.json files[\"${f}\"].sha256 does not match ${f} on disk (recorded=${recorded} actual=${actual})"
  done
  log "OK: versions.json file hashes match disk"

  [[ -f OPEN-SOURCE-NOTICES ]] || die "missing OPEN-SOURCE-NOTICES"
  if grep -qF -- "$OSN_STACK_VERSION_TOKEN" OPEN-SOURCE-NOTICES; then
    die "OPEN-SOURCE-NOTICES still has the unresolved ${OSN_STACK_VERSION_TOKEN} token"
  fi
  if grep -qF -- "$OSN_SBOM_TOKEN" OPEN-SOURCE-NOTICES; then
    die "OPEN-SOURCE-NOTICES still has the unresolved ${OSN_SBOM_TOKEN} token"
  fi
  log "OK: OPEN-SOURCE-NOTICES has no unresolved template tokens"

  # TODO: optional --verify-images flag to also run `cosign verify` /
  # `verify-attestation` against the pinned ghcr.io/privos-ai/* digests (needs
  # network + cosign on the checking machine, so not part of --check).

  log "--check passed."
}

# ---------------------------------------------------------------------------
# Digest resolution (network access to the registries — not run by this task)
# ---------------------------------------------------------------------------

resolve_digest() {
  local ref="$1" digest
  # A ref already pinned by @sha256: is authoritative — return it without any
  # registry call. This also lets an image be pinned when the publishing host
  # cannot reach its upstream (e.g. a rate-limited third-party registry); the
  # digest is still verified downstream by install.sh's digest-pinned pull.
  if [[ "$ref" == *@sha256:* ]]; then printf '%s' "${ref##*@}"; return 0; fi
  require_cmd docker
  digest="$(docker buildx imagetools inspect "$ref" --format '{{json .Manifest.Digest}}' 2>/dev/null | tr -d '"')"
  if [[ -z "$digest" ]] && command -v crane >/dev/null 2>&1; then
    digest="$(crane digest "$ref" 2>/dev/null)"
  fi
  [[ -n "$digest" && "$digest" == sha256:* ]] || die "could not resolve a sha256 digest for ${ref} (need 'docker buildx' or 'crane', and registry access)"
  printf '%s' "$digest"
}

resolve_all_digests() {
  [[ -n "$STACK_VERSION" ]] || die "--stack-version is required"
  local entry name ref_template placeholder ref digest
  declare -gA RESOLVED_DIGEST=() RESOLVED_PLATFORMS=() PLATFORM_CHILD=()
  for entry in "${IMAGE_REFS[@]}"; do
    IFS='|' read -r name ref_template placeholder <<<"$entry"
    # Entries with no tag baked into ref_template (hub/sandbox-*, appCluster)
    # are versioned by --stack-version; entries that already carry a tag
    # (mongo, redis, rustfs, weaviate) are pinned independently.
    ref="$ref_template"
    [[ "$ref" == *:* ]] || ref="${ref_template}:${STACK_VERSION}"
    log "Resolving digest for ${name} (${ref})…"
    digest="$(resolve_digest "$ref")"
    RESOLVED_DIGEST["$name"]="$digest"
    RESOLVED_PLATFORMS["$name"]="$(resolve_platforms "${ref%@*}@${digest}")"
    log "  -> ${digest} (${RESOLVED_PLATFORMS[$name]})"
    if [[ "$ref_template" == ghcr.io/privos-ai/* ]]; then
      require_platforms "$name" "${RESOLVED_PLATFORMS[$name]}"
      local plat
      for plat in ${RESOLVED_PLATFORMS[$name]//,/ }; do
        PLATFORM_CHILD["$name|$plat"]="$(platform_child_digest "${ref%@*}@${digest}" "$plat")"
      done
    fi
  done
}

# Digest of the os/arch manifest inside an index (the ref itself when it is a
# plain single-platform manifest). SBOMs are attested per platform image.
platform_child_digest() {
  local ref="$1" plat="$2" raw child
  raw="$(docker buildx imagetools inspect "$ref" --raw 2>/dev/null)" || die "could not read the manifest of ${ref}"
  if jq -e '.manifests' >/dev/null 2>&1 <<<"$raw"; then
    child="$(jq -r --arg os "${plat%%/*}" --arg arch "${plat#*/}" \
      'first(.manifests[] | select(.platform.os == $os and .platform.architecture == $arch) | .digest) // empty' <<<"$raw")"
  else
    child="${ref##*@}"
  fi
  [[ "$child" == sha256:* ]] || die "no ${plat} manifest in ${ref}"
  printf '%s' "$child"
}

# Comma-separated os/arch list of a pinned ref: the children of an index, or
# the single platform of a plain manifest. Attestation manifests are skipped.
resolve_platforms() {
  local ref="$1" raw
  require_cmd docker
  raw="$(docker buildx imagetools inspect "$ref" --raw 2>/dev/null)" || die "could not read the manifest of ${ref}"
  if jq -e '.manifests' >/dev/null 2>&1 <<<"$raw"; then
    jq -r '[.manifests[] | select(.platform.os != "unknown") | "\(.platform.os)/\(.platform.architecture)"] | unique | join(",")' <<<"$raw"
  else
    docker buildx imagetools inspect "$ref" --format '{{.Image.OS}}/{{.Image.Architecture}}' 2>/dev/null \
      || die "could not read the platform of ${ref}"
  fi
}

require_platforms() {
  local name="$1" have="$2" p
  for p in "${REQUIRED_PLATFORMS[@]}"; do
    [[ ",${have}," == *",${p},"* ]] && continue
    if [[ "$p" == linux/arm64 && "$ALLOW_AMD64_ONLY" == "true" ]]; then
      log "WARNING: ${name} has no ${p} image — publishing without macOS/arm64 support (--allow-amd64-only)"
      continue
    fi
    die "${name} has no ${p} image (${have:-none}). Run the arm64 workflows and merge the tag first (docs: self-hosted-release-runbook.md), or pass --allow-amd64-only for a Linux/Windows-only release."
  done
}

# ---------------------------------------------------------------------------
# OPEN-SOURCE-NOTICES release-time token fill: __PRIVOS_STACK_VERSION__ and
# __SBOM_LICENSE_INVENTORY__ (section 4 — full dependency inventory) must
# never reach a published bundle unresolved. Done only in the publish-dir
# copy (never the source file in BUNDLE_DIR) — run_check() enforces that
# neither token survives.
# ---------------------------------------------------------------------------

# Generates "name  version  license" rows per ghcr.io/privos-ai/* image
# (grouped per image, sorted). Only images Roxane builds and conveys get an
# inventory here — third-party images (mongo, redis, rustfs, weaviate) are
# already covered by OPEN-SOURCE-NOTICES section 1, which states they are
# pulled by the deployment, not conveyed.
#
# One syft scan per platform image writes both the syft JSON (license rows,
# from ${SBOM_PLATFORM:-linux/amd64} only) and the CycloneDX SBOM that is
# attested to that image and uploaded as $work/sbom/<name>-<os>-<arch>.cdx.json.
build_sbom_inventory() {
  local work="$1"
  [[ -x "$SYFT" ]] || die "syft not found at ${SYFT} (set SYFT=<path>)"
  require_cmd jq
  mkdir -p "$work/sbom"
  local entry name ref_template placeholder digest repo plat child json_file cdx rows section="" syft_err
  for entry in "${IMAGE_REFS[@]}"; do
    IFS='|' read -r name ref_template placeholder <<<"$entry"
    [[ "$ref_template" == ghcr.io/privos-ai/* ]] || continue
    digest="${RESOLVED_DIGEST[$name]:-}"
    [[ -n "$digest" ]] || die "no resolved digest for ${name} — cannot generate its SBOM inventory"
    repo="${ref_template%%:*}"
    rows=""
    for plat in ${RESOLVED_PLATFORMS[$name]//,/ }; do
      child="${PLATFORM_CHILD[$name|$plat]:-}"
      [[ -n "$child" ]] || die "no ${plat} child digest recorded for ${name}"
      cdx="$work/sbom/${name}-${plat//\//-}.cdx.json"
      json_file="$(mktemp)"
      syft_err="$(mktemp)"
      log "Generating SBOM for ${repo}@${child} (${plat})…"
      # syft's stderr carries the real cause, so surface it instead of swallowing it.
      "$SYFT" --platform "$plat" "${repo}@${child}" -o "json=${json_file}" -o "cyclonedx-json=${cdx}" 2>"$syft_err" >/dev/null || {
        log "syft stderr: $(tail -3 "$syft_err")"
        rm -f "$syft_err" "$json_file"
        die "syft failed to generate an SBOM for ${repo}@${child}"
      }
      rm -f "$syft_err"
      if [[ "$plat" == "${SBOM_PLATFORM:-linux/amd64}" ]]; then
        rows="$(jq -r '
            [ .artifacts[]? |
              {
                name: (.name // "unknown"),
                version: (.version // "unknown"),
                license: ((.licenses // []) | map(if type == "string" then . else (.value // .spdxExpression // "unknown") end) | unique | join(", "))
              }
            ]
            | unique_by(.name, .version, .license)
            | sort_by(.name, .version)
            | .[]
            | [.name, .version, (if .license == "" then "unknown" else .license end)]
            | @tsv
          ' "$json_file" | awk -F'\t' '{printf "  %-40s %-24s %s\n", $1, $2, $3}')"
      fi
      rm -f "$json_file"
    done
    [[ -n "$rows" ]] || die "no ${SBOM_PLATFORM:-linux/amd64} SBOM for ${name} — cannot build its license inventory"
    section+="$(printf '%s (%s)\n' "$repo" "$digest")"
    section+=$'\n'
    section+="$rows"
    section+=$'\n\n'
  done
  printf '%s' "$section"
}

# Replaces a standalone-line placeholder ($2) with (possibly multi-line)
# content ($3) — used for __SBOM_LICENSE_INVENTORY__, which occupies its own
# line. awk (not sed) because the replacement text is multi-line and may
# contain sed-special characters (/, &, |). The content travels via a temp
# file: BSD awk (macOS) rejects a -v value containing a newline, and Linux caps
# a single env string at 128 KiB (the SBOM inventory exceeds it).
replace_placeholder_line() {
  local file="$1" token="$2" content="$3" content_file
  content_file="$(mktemp)"
  printf '%s\n' "$content" > "$content_file"
  awk -v token="$token" -v cf="$content_file" '
    $0 == token { while ((getline line < cf) > 0) print line; close(cf); next }
    { print }
  ' "$file" > "$file.tmp" && mv "$file.tmp" "$file"
  rm -f "$content_file"
}

fill_open_source_notices_tokens() {
  local work="$1"
  local f="$work/OPEN-SOURCE-NOTICES" sbom_text
  [[ -f "$f" ]] || die "missing OPEN-SOURCE-NOTICES in bundle source"

  sed -i.bak "s|${OSN_STACK_VERSION_TOKEN}|${STACK_VERSION}|g" "$f"
  rm -f "$f.bak"
  if grep -qF -- "$OSN_STACK_VERSION_TOKEN" "$f"; then
    die "failed to fill ${OSN_STACK_VERSION_TOKEN} in OPEN-SOURCE-NOTICES"
  fi

  if [[ "$SKIP_SBOM" == "true" ]]; then
    sbom_text="SBOM inventory not generated for this release (published with --skip-sbom)."
  elif [[ -x "$SYFT" ]]; then
    sbom_text="$(build_sbom_inventory "$work")"
  else
    die "syft is required to generate the SBOM license inventory (see https://github.com/anchore/syft#installation for install instructions), or pass --skip-sbom to publish without one."
  fi

  replace_placeholder_line "$f" "$OSN_SBOM_TOKEN" "$sbom_text"
  if grep -qF -- "$OSN_SBOM_TOKEN" "$f"; then
    die "failed to fill ${OSN_SBOM_TOKEN} in OPEN-SOURCE-NOTICES"
  fi
}

# ---------------------------------------------------------------------------
# Rewrite compose.yml / versions.json with resolved digests, then sign
# ---------------------------------------------------------------------------

apply_digests_and_sign() {
  require_cmd jq
  local work="$1" entry name ref_template placeholder digest json f sha

  cp "$BUNDLE_DIR/compose.yml" "$work/compose.yml"
  cp "$BUNDLE_DIR/compose.desktop.yml" "$work/compose.desktop.yml"
  cp "$BUNDLE_DIR/versions.json" "$work/versions.json"
  for f in install.sh install.ps1 rustfs-init.sh docker-user-rules.sh env.template SIGNING.md \
    LICENSE NOTICE OPEN-SOURCE-NOTICES rocketchat-upstream-files.txt TRADEMARK.md cosign.pub VERIFY-IMAGES.md; do
    cp "$BUNDLE_DIR/$f" "$work/$f"
  done

  # Bake this release's exact tag into install.sh so a no-arg
  # `curl .../releases/latest/download/install.sh | sudo bash` fetches the
  # REST of this same release's assets by default (see
  # resolve_bundle_base_url() in install.sh).
  local release_tag
  release_tag="$(release_tag_for "$STACK_VERSION")"
  sed -i.bak "s|^BUNDLE_RELEASE_TAG=\"unreleased\"|BUNDLE_RELEASE_TAG=\"${release_tag}\"|" "$work/install.sh"
  rm -f "$work/install.sh.bak"
  grep -q "BUNDLE_RELEASE_TAG=\"${release_tag}\"" "$work/install.sh" \
    || die "failed to bake BUNDLE_RELEASE_TAG into install.sh — placeholder line format changed?"
  sed -i.bak "s|^\$script:BundleReleaseTag = 'unreleased'|\$script:BundleReleaseTag = '${release_tag}'|" "$work/install.ps1"
  rm -f "$work/install.ps1.bak"
  grep -qF "\$script:BundleReleaseTag = '${release_tag}'" "$work/install.ps1" \
    || die "failed to bake the release tag into install.ps1 — placeholder line format changed?"

  for entry in "${IMAGE_REFS[@]}"; do
    IFS='|' read -r name _ placeholder <<<"$entry"
    digest="${RESOLVED_DIGEST[$name]}"
    for f in "${DIGEST_FILES[@]}"; do
      sed -i.bak "s|${placeholder}|${digest#sha256:}|g" "$work/$f"
      rm -f "$work/$f.bak"
    done
  done

  # OPEN-SOURCE-NOTICES token fill happens in this publish-dir copy only,
  # and before HASHED_FILES is hashed below, so the recorded sha256 covers
  # the FINAL text — never the source file's placeholders.
  fill_open_source_notices_tokens "$work"

  json="$(cat "$work/versions.json")"
  json="$(jq --arg sv "$STACK_VERSION" --arg bv "${BUNDLE_VERSION:-$STACK_VERSION}" \
    --arg publishedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '.stackVersion = $sv | .bundleVersion = $bv | .publishedAt = $publishedAt' <<<"$json")"
  for entry in "${IMAGE_REFS[@]}"; do
    IFS='|' read -r name _ _ <<<"$entry"
    digest="${RESOLVED_DIGEST[$name]}"
    json="$(jq --arg name "$name" --arg digest "$digest" --arg tag "$STACK_VERSION" \
      --arg platforms "${RESOLVED_PLATFORMS[$name]}" \
      '.images[$name].digest = $digest | .images[$name].tag = (if .images[$name].tag == "PLACEHOLDER_STACK_VERSION" then $tag else .images[$name].tag end)
       | .images[$name].platforms = ($platforms | split(","))' \
      <<<"$json")"
  done
  for f in "${HASHED_FILES[@]}"; do
    [[ -f "$work/$f" ]] || continue
    sha="$(sha256sum "$work/$f" | awk '{print $1}')"
    json="$(jq --arg f "$f" --arg sha "$sha" '.files[$f].sha256 = $sha' <<<"$json")"
  done
  printf '%s\n' "$json" | jq . > "$work/versions.json"

  [[ -n "$MINISIGN_KEY" ]] || die "--minisign-key is required to sign (see SIGNING.md)"
  # MINISIGN_PASSWORDLESS=1 passes -W so an unencrypted key signs without a
  # tty prompt (detached tmux/CI runs would otherwise hang on "Password:").
  local f2 sign_opts=()
  [[ "${MINISIGN_PASSWORDLESS:-0}" == "1" ]] && sign_opts=(-W)
  for f2 in "${SIGNED_FILES[@]}"; do
    minisign -S "${sign_opts[@]}" -s "$MINISIGN_KEY" -m "$work/$f2" -t "PrivOS self-hosted bundle ${STACK_VERSION}" \
      || die "signing failed for ${f2}"
    log "Signed ${f2}"
  done

  # Catch a mismatched-keypair release mistake immediately: the signature we
  # just produced must verify against the SAME public key install.sh trusts
  # (single-sourced — see resolve_public_key_from_install_sh above), not a
  # hardcoded copy that could silently drift from it.
  local pubkey
  pubkey="$(resolve_public_key_from_install_sh "$work")"
  for f2 in "${SIGNED_FILES[@]}"; do
    minisign -Vq -m "$work/$f2" -x "$work/${f2}.minisig" -P "$pubkey" \
      || die "just-produced signature for ${f2} does not verify against install.sh's embedded MINISIGN_PUBLIC_KEY — wrong --minisign-key for this release?"
  done
}

# ---------------------------------------------------------------------------
# cosign image signing + SBOM attestations (ghcr.io/privos-ai/* only)
# ---------------------------------------------------------------------------

# The only place the cosign password is read: a prefix assignment on a single
# cosign process. Never exported, echoed, or put in argv.
cosign_keyed() {
  COSIGN_PASSWORD="$(<"$COSIGN_PASSWORD_FILE")" "$COSIGN" "$@" --key "$COSIGN_KEY"
}

file_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

# The sign/attest flags below (--tlog-upload=false, no signing config) are
# cosign v2 flags: cosign v3 refuses --tlog-upload=false with its default
# signing config. Fail before anything runs rather than mid-publish.
require_cosign_v2() {
  local out version
  out="$("$COSIGN" version 2>&1)" || die "could not run ${COSIGN} version"
  [[ "$out" =~ GitVersion:[[:space:]]*(v[0-9][^[:space:]]*) ]] \
    || die "could not read the cosign version from ${COSIGN} version"
  version="${BASH_REMATCH[1]}"
  [[ "$version" == v2.* ]] \
    || die "cosign ${version} at ${COSIGN} is not supported: this script needs cosign major version 2 (cosign v3 rejects --tlog-upload=false)"
}

# Prerequisites for any non---check run. A dry run checks the files and the
# cosign version only and never opens the key; --yes also proves the host key
# pairs with the committed cosign.pub, before anything is pushed.
require_signing_prereqs() {
  [[ -x "$COSIGN" ]] || die "cosign not executable at ${COSIGN} (set COSIGN=<path>)"
  require_cosign_v2
  [[ -f "$COSIGN_KEY" ]] || die "cosign key not found at ${COSIGN_KEY}"
  [[ -f "$COSIGN_PASSWORD_FILE" ]] || die "cosign password file not found at ${COSIGN_PASSWORD_FILE}"
  [[ "$(file_mode "$COSIGN_PASSWORD_FILE")" == 600 ]] || die "${COSIGN_PASSWORD_FILE} must be mode 600"
  [[ -f "$BUNDLE_DIR/cosign.pub" ]] || die "missing committed ${BUNDLE_DIR}/cosign.pub"
  if [[ "$DRY_RUN" == "true" ]]; then
    log "Signing prerequisites present (dry run: key not opened, key/cosign.pub pairing checked on --yes)"
    return 0
  fi
  cmp -s <(cosign_keyed public-key 2>/dev/null) "$BUNDLE_DIR/cosign.pub" \
    || die "${COSIGN_KEY} does not pair with the committed ${BUNDLE_DIR}/cosign.pub — wrong key on this host?"
  log "Signing key pairs with the committed cosign.pub"
}

# Signs one image index (children included), attests each platform's SBOM,
# then verifies all of it with the committed public key that ships in the
# Release. Any failure aborts before the Release upload.
sign_and_attest_image() {
  local work="$1" name="$2" repo="$3" digest="$4" pub="$1/cosign.pub" plat child cdx
  cosign_keyed sign --recursive --tlog-upload=false --yes "${repo}@${digest}" >/dev/null \
    || die "cosign sign failed for ${repo}@${digest}"
  "$COSIGN" verify --key "$pub" --insecure-ignore-tlog=true "${repo}@${digest}" >/dev/null \
    || die "cosign verify failed for ${repo}@${digest}"
  for plat in ${RESOLVED_PLATFORMS[$name]//,/ }; do
    child="${PLATFORM_CHILD[$name|$plat]}"
    "$COSIGN" verify --key "$pub" --insecure-ignore-tlog=true "${repo}@${child}" >/dev/null \
      || die "cosign verify failed for ${repo}@${child} (${plat})"
    [[ "$SKIP_SBOM" == "true" ]] && continue
    cdx="$work/sbom/${name}-${plat//\//-}.cdx.json"
    [[ -s "$cdx" ]] || die "missing SBOM ${cdx}"
    cosign_keyed attest --type cyclonedx --predicate "$cdx" --replace --tlog-upload=false --yes "${repo}@${child}" >/dev/null \
      || die "cosign attest failed for ${repo}@${child} (${plat})"
    "$COSIGN" verify-attestation --key "$pub" --insecure-ignore-tlog=true --type cyclonedx "${repo}@${child}" >/dev/null \
      || die "cosign verify-attestation failed for ${repo}@${child} (${plat})"
  done
  log "Signed + verified ${repo}@${digest}"
}

sign_and_attest_images() {
  local work="$1" entry name ref_template placeholder plat n=0
  for entry in "${IMAGE_REFS[@]}"; do
    IFS='|' read -r name ref_template placeholder <<<"$entry"
    [[ "$ref_template" == ghcr.io/privos-ai/* ]] || continue
    n=$((n + 1))
    if [[ "$DRY_RUN" == "true" ]]; then
      log "DRY RUN — would cosign sign --recursive ${ref_template}@${RESOLVED_DIGEST[$name]}"
      for plat in ${RESOLVED_PLATFORMS[$name]//,/ }; do
        [[ "$SKIP_SBOM" == "true" ]] && continue
        log "DRY RUN —   would attest sbom/${name}-${plat//\//-}.cdx.json to ${ref_template}@${PLATFORM_CHILD[$name|$plat]} (${plat})"
      done
    fi
  done
  [[ "$SKIP_SBOM" == "true" ]] && log "WARNING: --skip-sbom — images are signed but carry no SBOM attestation"
  [[ "$DRY_RUN" == "true" ]] && return 0

  require_cmd gh
  # cosign pushes signatures with the docker credentials. Log in to a private,
  # throwaway docker config so the operator's own ghcr.io login (used to pull
  # private images) is never overwritten or logged out; removing the dir drops
  # the push credential, also when a step below dies.
  local prev_docker_config="${DOCKER_CONFIG-}" had_docker_config="${DOCKER_CONFIG+set}"
  SIGNING_DOCKER_CONFIG="$(mktemp -d)"
  trap 'rm -rf "$SIGNING_DOCKER_CONFIG"' EXIT
  export DOCKER_CONFIG="$SIGNING_DOCKER_CONFIG"
  gh auth token | docker login ghcr.io -u privos-ai --password-stdin >/dev/null \
    || die "docker login ghcr.io failed (gh token needs write:packages)"
  for entry in "${IMAGE_REFS[@]}"; do
    IFS='|' read -r name ref_template placeholder <<<"$entry"
    [[ "$ref_template" == ghcr.io/privos-ai/* ]] || continue
    sign_and_attest_image "$work" "$name" "$ref_template" "${RESOLVED_DIGEST[$name]}"
  done
  rm -rf "$SIGNING_DOCKER_CONFIG"
  trap - EXIT
  if [[ -n "$had_docker_config" ]]; then DOCKER_CONFIG="$prev_docker_config"; else unset DOCKER_CONFIG; fi
  log "cosign: ${n} images signed and verified against the committed cosign.pub"
}

# ---------------------------------------------------------------------------
# Publish: create-or-update a GitHub Release, upload the bundle as flat
# release assets. No apex domain, no Cloudflare Worker, no branch push —
# `releases/download/<tag>/<file>` (and `releases/latest/download/<file>`
# for the newest non-prerelease) is the entire distribution mechanism.
# ---------------------------------------------------------------------------

publish() {
  local work="$1" tag
  require_cmd gh
  tag="$(release_tag_for "$STACK_VERSION")"

  local -a assets=(
    "$work/install.sh"
    "$work/install.ps1"
    "$work/compose.yml" "$work/compose.yml.minisig"
    "$work/compose.desktop.yml" "$work/compose.desktop.yml.minisig"
    "$work/versions.json" "$work/versions.json.minisig"
    "$work/rustfs-init.sh"
    "$work/docker-user-rules.sh"
    "$work/env.template"
    "$work/SIGNING.md"
    "$work/LICENSE"
    "$work/NOTICE"
    "$work/OPEN-SOURCE-NOTICES"
    "$work/rocketchat-upstream-files.txt"
    "$work/TRADEMARK.md"
    "$work/cosign.pub"
    "$work/VERIFY-IMAGES.md"
  )
  # Per-platform CycloneDX SBOMs, flat names (Releases have no folders).
  local sbom
  for sbom in "$work"/sbom/*.cdx.json; do
    [[ -f "$sbom" ]] && assets+=("$sbom")
  done

  if [[ "$DRY_RUN" == "true" ]]; then
    local a names=()
    for a in "${assets[@]}"; do names+=("$(basename "$a")"); done
    log "DRY RUN — would create/update GitHub Release '${tag}' on ${REPO} (--latest, non-prerelease) with ${#assets[@]} assets: ${names[*]}. Pass --yes to actually publish."
    return 0
  fi

  if gh release view "$tag" --repo "$REPO" >/dev/null 2>&1; then
    log "Release ${tag} already exists on ${REPO} — updating assets"
  else
    # No --prerelease: a normal release, so `releases/latest/download/...`
    # resolves to it. --latest explicitly marks it newest regardless of
    # creation-time ordering relative to other tags in the repo.
    gh release create "$tag" \
      --repo "$REPO" \
      --title "PrivOS self-hosted ${STACK_VERSION}" \
      --notes "Self-hosted installer bundle for stack version ${STACK_VERSION}." \
      --latest
  fi
  gh release upload "$tag" --repo "$REPO" --clobber "${assets[@]}"

  log "Published ${tag} to ${REPO} (${#assets[@]} release assets)."
}

# A real publish must ship exactly what this repository holds on its remote:
# this repo is the bundle's only source, so a dirty or unpushed checkout would
# publish signed bytes nobody can find in history. Dry runs are not gated.
require_published_source() {
  [[ "$DRY_RUN" == "false" ]] || return 0
  git -C "$BUNDLE_DIR" rev-parse --git-dir >/dev/null 2>&1 \
    || die "--yes needs ${BUNDLE_DIR} to be a git checkout of the bundle repository"
  [[ -z "$(git -C "$BUNDLE_DIR" status --porcelain)" ]] \
    || die "uncommitted changes in ${BUNDLE_DIR} — commit and push before publishing"
  git -C "$BUNDLE_DIR" fetch -q origin \
    || die "could not fetch origin to confirm the checkout is pushed"
  local upstream
  upstream="$(git -C "$BUNDLE_DIR" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null)" \
    || die "current branch has no upstream — push it before publishing"
  [[ "$(git -C "$BUNDLE_DIR" rev-parse HEAD)" == "$(git -C "$BUNDLE_DIR" rev-parse "$upstream")" ]] \
    || die "HEAD differs from ${upstream} — pull or push so the published bundle matches the remote"
  log "Source check: ${BUNDLE_DIR} is clean and at ${upstream} ($(git -C "$BUNDLE_DIR" rev-parse --short HEAD))"
}

main() {
  parse_args "$@"
  require_published_source
  [[ "$CHECK_ONLY" == "true" ]] || require_signing_prereqs

  if [[ "$CHECK_ONLY" == "true" ]]; then
    run_check
    exit 0
  fi

  resolve_all_digests
  local work
  work="$(mktemp -d)"
  apply_digests_and_sign "$work"
  sign_and_attest_images "$work"
  publish "$work"
  rm -rf "$work"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
