#!/usr/bin/env bash
# Unit tests for publish-self-hosted-bundle.sh's cosign prerequisites guard:
# a non---check run refuses a missing cosign, key, password file, a password
# file that is not mode 600, a missing committed cosign.pub, and (on --yes) a
# host key that does not pair with the committed cosign.pub. The password must
# reach cosign only through its environment, never argv. Any cosign major
# version other than 2 is refused, also in a dry run. The signing step keeps
# the operator docker config untouched and replaces SBOM attestations on a
# re-run. No real key, docker, gh or cosign is used.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SELF_DIR/helpers.sh"
# shellcheck source=/dev/null
source "$SELF_DIR/../publish-self-hosted-bundle.sh"
set +e

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Fake cosign: `public-key` prints $FAKE_PUB; every call logs its argv and
# whether COSIGN_PASSWORD was set to the expected value.
cat > "$WORK/cosign" <<'FAKE'
#!/usr/bin/env bash
printf 'argv:%s\n' "$*" >> "$FAKE_LOG"
[[ "${COSIGN_PASSWORD:-}" == "fake-pass" ]] && echo "env:password-set" >> "$FAKE_LOG"
[[ "$1" == public-key ]] && cat "$FAKE_PUB"
[[ "$1" == version ]] && printf 'GitVersion:    %s\n' "${FAKE_COSIGN_VERSION:-v2.6.5}"
[[ "$1" == "${FAKE_COSIGN_FAIL:-}" ]] && exit 1
exit 0
FAKE
chmod +x "$WORK/cosign"
mkdir -p "$WORK/bundle"
printf 'PUB-A\n' > "$WORK/bundle/cosign.pub"
printf 'PUB-A\n' > "$WORK/host.pub"
printf 'fake-key\n' > "$WORK/cosign.key"
printf 'fake-pass\n' > "$WORK/cosign.password"
chmod 600 "$WORK/cosign.password"
export FAKE_LOG="$WORK/fake.log" FAKE_PUB="$WORK/host.pub"

# shellcheck disable=SC2034  # globals read by the sourced require_signing_prereqs
guard() {  # run require_signing_prereqs in a subshell; print exit code + stderr
  local out
  out="$( (COSIGN="$WORK/cosign"; COSIGN_KEY="$WORK/cosign.key"; COSIGN_PASSWORD_FILE="$WORK/cosign.password"
           BUNDLE_DIR="$WORK/bundle"; DRY_RUN="$1"; require_signing_prereqs) 2>&1)"
  printf '%s|%s' "$?" "$out"
}

r="$(guard false)"; assert_eq "0" "${r%%|*}" "--yes: matching key pair passes"
assert_contains "$r" "pairs with the committed cosign.pub" "--yes: pairing is checked"
assert_contains "$(cat "$FAKE_LOG")" "env:password-set" "password reaches cosign via its environment"
assert_not_contains "$(cat "$FAKE_LOG")" "fake-pass" "password never appears in cosign argv"

: > "$FAKE_LOG"
r="$(guard true)"; assert_eq "0" "${r%%|*}" "dry run: prerequisites present passes"
assert_eq "argv:version" "$(cat "$FAKE_LOG")" "dry run: cosign runs only 'version', the key is never opened"

printf 'PUB-B\n' > "$WORK/host.pub"
r="$(guard false)"; assert_eq "1" "${r%%|*}" "--yes: key not pairing with committed cosign.pub is refused"
assert_contains "$r" "does not pair" "--yes: mismatch message"
printf 'PUB-A\n' > "$WORK/host.pub"

chmod 644 "$WORK/cosign.password"
r="$(guard true)"; assert_eq "1" "${r%%|*}" "password file mode 644 is refused"
assert_contains "$r" "must be mode 600" "mode message"
chmod 600 "$WORK/cosign.password"

mv "$WORK/bundle/cosign.pub" "$WORK/pub.bak"
r="$(guard true)"; assert_eq "1" "${r%%|*}" "missing committed cosign.pub is refused"
mv "$WORK/pub.bak" "$WORK/bundle/cosign.pub"

mv "$WORK/cosign.key" "$WORK/key.bak"
r="$(guard true)"; assert_eq "1" "${r%%|*}" "missing cosign key is refused"
mv "$WORK/key.bak" "$WORK/cosign.key"

mv "$WORK/cosign.password" "$WORK/pw.bak"
r="$(guard true)"; assert_eq "1" "${r%%|*}" "missing password file is refused"
mv "$WORK/pw.bak" "$WORK/cosign.password"

chmod -x "$WORK/cosign"
r="$(guard true)"; assert_eq "1" "${r%%|*}" "non-executable cosign is refused"
chmod +x "$WORK/cosign"

# The committed key the bundle ships is hashed into the signed versions.json.
found=0
for f in "${HASHED_FILES[@]}"; do [[ "$f" == cosign.pub ]] && found=1; done
assert_eq "1" "$found" "cosign.pub is in HASHED_FILES (vouched for by versions.json)"

# Every image PrivOS does not build is pinned by digest, so re-publishing a
# release cannot pick up an upstream tag that moved.
for entry in "${IMAGE_REFS[@]}"; do
  IFS='|' read -r name ref _ <<<"$entry"
  [[ "$ref" == ghcr.io/privos-ai/* ]] && continue
  pinned=0; [[ "$ref" =~ @sha256:[0-9a-f]{64}$ ]] && pinned=1
  assert_eq "1" "$pinned" "third-party image ${name} is pinned by @sha256 digest"
done

# cosign v3 rejects --tlog-upload=false with its default signing config, so
# any other major version must stop the run early, in a dry run as well.
: > "$FAKE_LOG"
export FAKE_COSIGN_VERSION=v3.1.4
r="$(guard true)"; assert_eq "1" "${r%%|*}" "dry run: cosign v3 is refused"
assert_contains "$r" "cosign v3.1.4" "dry run: the message names the version found"
assert_contains "$r" "major version 2" "dry run: the message names the version required"
r="$(guard false)"; assert_eq "1" "${r%%|*}" "--yes: cosign v3 is refused"
assert_contains "$r" "major version 2" "--yes: the message names the version required"
assert_not_contains "$(cat "$FAKE_LOG")" "argv:public-key" "--yes: cosign v3 is refused before the key is opened"
unset FAKE_COSIGN_VERSION

# Real signing step against fakes only: docker and gh come from $WORK/bin
# (first on PATH), cosign from $COSIGN. The fake docker records the
# DOCKER_CONFIG it was given and, on login, writes a config.json there the
# way the real CLI does.
mkdir -p "$WORK/bin" "$WORK/operator-docker" "$WORK/sign-work/sbom"
cat > "$WORK/bin/docker" <<'FAKE'
#!/usr/bin/env bash
printf 'docker:%s\n' "$1" >> "$FAKE_DOCKER_LOG"
[[ "$1" == login ]] && printf '%s\n' "${DOCKER_CONFIG:-unset}" >> "$FAKE_DOCKER_LOG.config"
if [[ "$1" == login ]]; then
  cat >/dev/null
  printf '{"auths":{"ghcr.io":{"auth":"fake-login"}}}\n' > "${DOCKER_CONFIG:-$HOME/.docker}/config.json"
fi
exit 0
FAKE
printf '#!/usr/bin/env bash\necho fake-gh-token\n' > "$WORK/bin/gh"
chmod +x "$WORK/bin/docker" "$WORK/bin/gh"
printf '{"auths":{"ghcr.io":{"auth":"operator-fixture"}}}\n' > "$WORK/operator-docker/config.json"
cp "$WORK/operator-docker/config.json" "$WORK/operator-config.orig"
printf '{"bomFormat":"CycloneDX"}\n' > "$WORK/sign-work/sbom/hub-linux-amd64.cdx.json"
printf '{"bomFormat":"CycloneDX"}\n' > "$WORK/sign-work/sbom/hub-linux-arm64.cdx.json"
export FAKE_DOCKER_LOG="$WORK/docker.log"

# shellcheck disable=SC2034  # globals read by the sourced sign_and_attest_images
sign_step() {  # run the real (--yes) signing step for one image; print exit code + stderr
  local out
  out="$( (PATH="$WORK/bin:$PATH"; DOCKER_CONFIG="$WORK/operator-docker"; export DOCKER_CONFIG
           COSIGN="$WORK/cosign"; COSIGN_KEY="$WORK/cosign.key"; COSIGN_PASSWORD_FILE="$WORK/cosign.password"
           DRY_RUN=false; SKIP_SBOM=false
           IMAGE_REFS=("hub|ghcr.io/privos-ai/privos-hub|__HUB_DIGEST__")
           declare -A RESOLVED_DIGEST=([hub]="sha256:aaaa") RESOLVED_PLATFORMS=([hub]="linux/amd64,linux/arm64")
           declare -A PLATFORM_CHILD=([hub|linux/amd64]="sha256:bbbb" [hub|linux/arm64]="sha256:cccc")
           sign_and_attest_images "$WORK/sign-work") 2>&1)"
  printf '%s|%s' "$?" "$out"
}
operator_config_intact() { cmp -s "$WORK/operator-config.orig" "$WORK/operator-docker/config.json" && echo yes || echo no; }
# yes when the docker config dir docker login was given still exists.
login_config_left() { local c; c="$(tail -1 "$FAKE_DOCKER_LOG.config" 2>/dev/null)"; [[ -n "$c" && -e "$c" ]] && echo yes || echo no; }

: > "$FAKE_LOG"; : > "$FAKE_DOCKER_LOG"; : > "$FAKE_DOCKER_LOG.config"
r="$(sign_step)"; assert_eq "0" "${r%%|*}" "signing step with fakes succeeds"
assert_eq "yes" "$(operator_config_intact)" "operator docker config.json is byte-identical after signing"
assert_not_contains "$(cat "$FAKE_DOCKER_LOG")" "logout" "docker is never asked to log out"
assert_eq "1" "$(grep -c . "$FAKE_DOCKER_LOG.config")" "docker login ran once"
assert_not_contains "$(cat "$FAKE_DOCKER_LOG.config")" "$WORK/operator-docker" "docker login never uses the operator docker config"
assert_eq "no" "$(login_config_left)" "temporary docker config dir is removed after signing"

# Re-running the same release replaces the SBOM attestation instead of adding one.
r="$(sign_step)"; assert_eq "0" "${r%%|*}" "second signing run of the same release succeeds"
attests="$(grep '^argv:attest ' "$FAKE_LOG")"
assert_eq "4" "$(grep -c . <<<"$attests")" "two runs attest both platforms each"
assert_eq "4" "$(grep -c -- ' --replace ' <<<"$attests")" "every attest call passes --replace"

# Error path: cosign sign fails, the script dies, the temporary config still goes.
: > "$FAKE_DOCKER_LOG"; : > "$FAKE_DOCKER_LOG.config"
r="$(FAKE_COSIGN_FAIL=sign sign_step)"; assert_eq "1" "${r%%|*}" "a failing cosign sign aborts the signing step"
assert_eq "no" "$(login_config_left)" "temporary docker config dir is removed on the error path"
assert_eq "yes" "$(operator_config_intact)" "operator docker config.json is byte-identical after a failed signing run"
assert_not_contains "$(cat "$FAKE_DOCKER_LOG")" "logout" "error path: docker is never asked to log out"

report_and_exit
