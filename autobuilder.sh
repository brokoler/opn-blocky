#!/bin/sh
#
# autobuilder.sh — OPNsense Blocky DNS plugin autobuilder
#
# SECURITY: this file is tracked in git with GITHUB_TOKEN left empty.
# Fill the token in only on the copy deployed to your router — never
# commit a filled-in copy. See the CONFIGURATION section below.
#
# Runs entirely on the OPNsense router. On every run it:
#   1. Checks the latest Blocky DNS release on GitHub
#   2. Downloads + checksum-verifies the FreeBSD binary for this router's arch
#   3. Pulls the plugin's GUI/service source files straight from the "main"
#      branch of THIS repo
#   4. Builds a real FreeBSD pkg(8) package with pkg-create
#   5. Rebuilds the pkg repo catalog with `pkg repo` (this repo carries only Blocky)
#   6. Force-pushes a fresh, parentless (orphan) commit containing the catalog
#      to a dedicated "pkg-repo" branch, via the Git Data API (curl + PAT).
#      Using an orphan commit each time — instead of building on top of the
#      previous one — means the binary .pkg files from old runs never pile up
#      in git history; the branch's size stays roughly constant instead of
#      growing forever. Source code (autobuilder.sh, source/) lives on the
#      separate, normal-history "main" branch and is never touched by this step.
#   7. Deletes every local temp file it created, whether it succeeded or failed
#
# One-time setup (create the GitHub repo, run this script once, then enable
# Pages against the pkg-repo branch it creates) is described in SETUP.md.
# After that, this is the only script you run — by hand over SSH, or from a
# cron job under System > Settings > Cron.
#
# Usage:
#   sh autobuilder.sh            # build + push only if a newer Blocky exists
#   sh autobuilder.sh --force    # rebuild + push even if already up to date
#
set -eu

# ============================================================
# CONFIGURATION — edit these four lines for your repo
# ============================================================
GITHUB_OWNER="your-github-username"
GITHUB_REPO="your-repo-name"
GITHUB_SOURCE_BRANCH="main"        # autobuilder.sh + source/ live here, normal history
GITHUB_ARTIFACT_BRANCH="pkg-repo"  # compiled catalog lives here, force-pushed as an
                                    # orphan commit each run — created automatically
                                    # on first run, keep Pages pointed at it (see SETUP.md)
MAINTAINER="you@example.com"

# ------------------------------------------------------------
# GITHUB_TOKEN — a classic personal access token with the `repo` scope.
#
# THIS FILE IS COMMITTED TO THE REPO WITH THIS VALUE LEFT EMPTY.
# Fill it in ONLY on the one deployed copy that lives on your router —
# never commit a filled-in copy back to git. This script only ever
# pushes the pkg-repo catalog branch; it never pushes itself, so as
# long as you don't `git add`/commit your edited router copy by hand,
# the real token never reaches GitHub. If it ever does leak into a
# commit, revoke it immediately at
# https://github.com/settings/tokens and issue a new one.
# ------------------------------------------------------------
GITHUB_TOKEN=""

PKG_NAME="os-blocky"
PKG_ORIGIN="dns/blocky"
PKG_WWW="https://github.com/0xERR0R/blocky"

FORCE=0
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
  esac
done

# ============================================================
# 0. Bootstrap: make sure we have the tools we need
# ============================================================
need_pkg=""
command -v curl    >/dev/null 2>&1 || need_pkg="$need_pkg curl"
command -v jq      >/dev/null 2>&1 || need_pkg="$need_pkg jq"
command -v openssl >/dev/null 2>&1 || need_pkg="$need_pkg openssl"
if [ -n "$need_pkg" ]; then
  echo "==> Installing missing tools:$need_pkg"
  pkg install -y $need_pkg
fi

if [ -z "$GITHUB_TOKEN" ]; then
  echo "ERROR: GITHUB_TOKEN is empty. Edit this file on the router and set it" >&2
  echo "       to a classic PAT with the 'repo' scope. Do NOT commit that edit." >&2
  echo "       See SETUP.md for how to create the token." >&2
  exit 1
fi

API="https://api.github.com"
RAW_SOURCE="https://raw.githubusercontent.com/${GITHUB_OWNER}/${GITHUB_REPO}/${GITHUB_SOURCE_BRANCH}"
RAW_ARTIFACT="https://raw.githubusercontent.com/${GITHUB_OWNER}/${GITHUB_REPO}/${GITHUB_ARTIFACT_BRANCH}"
AUTH_HEADER="Authorization: Bearer ${GITHUB_TOKEN}"

gh_api() {
  # gh_api METHOD PATH [JSON_BODY]  -> prints response body
  method="$1"; path="$2"; body="${3:-}"
  if [ -n "$body" ]; then
    curl -sS -X "$method" \
      -H "$AUTH_HEADER" \
      -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      -H "Content-Type: application/json" \
      --data "$body" \
      "${API}${path}"
  else
    curl -sS -X "$method" \
      -H "$AUTH_HEADER" \
      -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      "${API}${path}"
  fi
}

WORKDIR="$(mktemp -d /tmp/blocky-autobuilder.XXXXXX)"
cleanup() { rm -rf "$WORKDIR"; }
trap cleanup EXIT INT TERM
echo "==> Work directory: $WORKDIR (removed automatically on exit)"

# ============================================================
# 1. Figure out this router's ABI / architecture
# ============================================================
ABI="$(pkg config ABI)"          # e.g. FreeBSD:14:amd64
FREEBSD_ARCH="${ABI##*:}"        # amd64 / aarch64
case "$FREEBSD_ARCH" in
  amd64)   BLOCKY_ARCH="x86_64" ;;
  aarch64) BLOCKY_ARCH="arm64"  ;;
  *) echo "ERROR: unsupported architecture $FREEBSD_ARCH" >&2; exit 1 ;;
esac
echo "==> Router ABI: $ABI (Blocky asset arch: $BLOCKY_ARCH)"

# ============================================================
# 2. Find the latest Blocky release
# ============================================================
echo "==> Checking latest Blocky release..."
RELEASE_JSON="$(curl -sS "https://api.github.com/repos/0xERR0R/blocky/releases/latest")"
BLOCKY_TAG="$(echo "$RELEASE_JSON" | jq -r '.tag_name')"
if [ -z "$BLOCKY_TAG" ] || [ "$BLOCKY_TAG" = "null" ]; then
  echo "ERROR: could not read latest Blocky release from GitHub" >&2
  exit 1
fi
BLOCKY_VERSION="${BLOCKY_TAG#v}"
ASSET_NAME="blocky_${BLOCKY_TAG}_Freebsd_${BLOCKY_ARCH}.tar.gz"
ASSET_URL="$(echo "$RELEASE_JSON" | jq -r --arg n "$ASSET_NAME" '.assets[] | select(.name==$n) | .browser_download_url')"
CHECKSUMS_URL="$(echo "$RELEASE_JSON" | jq -r '.assets[] | select(.name=="blocky_checksums.txt") | .browser_download_url')"

if [ -z "$ASSET_URL" ] || [ "$ASSET_URL" = "null" ]; then
  echo "ERROR: could not find asset $ASSET_NAME in the latest Blocky release" >&2
  exit 1
fi
echo "==> Latest Blocky version: $BLOCKY_VERSION ($ASSET_NAME)"

PKG_FILENAME="${PKG_NAME}-${BLOCKY_VERSION}.pkg"

# ============================================================
# 3. Skip if this version is already published (unless --force)
# ============================================================
if [ "$FORCE" -ne 1 ] && curl -sSfI "${RAW_ARTIFACT}/${ABI}/${PKG_FILENAME}" >/dev/null 2>&1; then
  echo "==> ${PKG_FILENAME} is already published — nothing to do (use --force to rebuild anyway)."
  exit 0
fi

# ============================================================
# 4. Download + verify the Blocky release
# ============================================================
echo "==> Downloading $ASSET_NAME..."
curl -sSL -o "$WORKDIR/$ASSET_NAME" "$ASSET_URL"
curl -sSL -o "$WORKDIR/blocky_checksums.txt" "$CHECKSUMS_URL"

echo "==> Verifying checksum..."
EXPECTED_SHA="$(grep "  ${ASSET_NAME}\$" "$WORKDIR/blocky_checksums.txt" | awk '{print $1}')"
ACTUAL_SHA="$(sha256 -q "$WORKDIR/$ASSET_NAME" 2>/dev/null || sha256sum "$WORKDIR/$ASSET_NAME" | awk '{print $1}')"
if [ -z "$EXPECTED_SHA" ] || [ "$EXPECTED_SHA" != "$ACTUAL_SHA" ]; then
  echo "ERROR: checksum mismatch for $ASSET_NAME" >&2
  echo "  expected: $EXPECTED_SHA" >&2
  echo "  actual:   $ACTUAL_SHA" >&2
  exit 1
fi
echo "==> Checksum OK."

tar -xzf "$WORKDIR/$ASSET_NAME" -C "$WORKDIR" blocky

# ============================================================
# 5. Pull the plugin GUI/service source files straight from this repo
#    (so editing source/blocky/* in Git is all it takes to change the GUI)
# ============================================================
echo "==> Fetching plugin source from repo..."
SRC="$WORKDIR/source"
mkdir -p "$SRC"
fetch_src() {
  rel="$1"
  mkdir -p "$SRC/$(dirname "$rel")"
  curl -sSfL -o "$SRC/$rel" "${RAW_SOURCE}/source/blocky/${rel}"
}
for rel in \
  "src/etc/blocky/blocky-config.yml.sample" \
  "src/etc/inc/plugins.inc.d/blocky.inc" \
  "src/etc/rc.d/blocky" \
  "src/opnsense/mvc/app/controllers/OPNsense/Blocky/GeneralController.php" \
  "src/opnsense/mvc/app/controllers/OPNsense/Blocky/Api/GeneralController.php" \
  "src/opnsense/mvc/app/controllers/OPNsense/Blocky/Api/ServiceController.php" \
  "src/opnsense/mvc/app/controllers/OPNsense/Blocky/forms/general.xml" \
  "src/opnsense/mvc/app/models/OPNsense/Blocky/General.php" \
  "src/opnsense/mvc/app/models/OPNsense/Blocky/General.xml" \
  "src/opnsense/mvc/app/models/OPNsense/Blocky/ACL/ACL.xml" \
  "src/opnsense/mvc/app/models/OPNsense/Blocky/Menu/Menu.xml" \
  "src/opnsense/mvc/app/views/OPNsense/Blocky/general.volt" \
  "src/opnsense/service/conf/actions.d/actions_blocky.conf" \
  "src/opnsense/service/templates/OPNsense/Blocky/+TARGETS" \
  "src/opnsense/service/templates/OPNsense/Blocky/blocky" \
  "pkg-descr" \
; do
  fetch_src "$rel"
done
chmod 755 "$SRC/src/etc/rc.d/blocky"

# ============================================================
# 6. Stage the package's filesystem tree
# ============================================================
STAGE="$WORKDIR/stage"
mkdir -p "$STAGE/usr/local/bin"
mkdir -p "$STAGE/usr/local/etc/blocky"
mkdir -p "$STAGE/usr/local/etc/rc.d"
mkdir -p "$STAGE/usr/local/etc/inc/plugins.inc.d"
mkdir -p "$STAGE/usr/local/opnsense/mvc/app/controllers/OPNsense/Blocky/Api"
mkdir -p "$STAGE/usr/local/opnsense/mvc/app/controllers/OPNsense/Blocky/forms"
mkdir -p "$STAGE/usr/local/opnsense/mvc/app/models/OPNsense/Blocky/ACL"
mkdir -p "$STAGE/usr/local/opnsense/mvc/app/models/OPNsense/Blocky/Menu"
mkdir -p "$STAGE/usr/local/opnsense/mvc/app/views/OPNsense/Blocky"
mkdir -p "$STAGE/usr/local/opnsense/service/conf/actions.d"
mkdir -p "$STAGE/usr/local/opnsense/service/templates/OPNsense/Blocky"

install -m 0755 "$WORKDIR/blocky" "$STAGE/usr/local/bin/blocky"
install -m 0644 "$SRC/src/etc/blocky/blocky-config.yml.sample" "$STAGE/usr/local/etc/blocky/"
install -m 0755 "$SRC/src/etc/rc.d/blocky" "$STAGE/usr/local/etc/rc.d/blocky"
install -m 0644 "$SRC/src/etc/inc/plugins.inc.d/blocky.inc" "$STAGE/usr/local/etc/inc/plugins.inc.d/"

install -m 0644 "$SRC/src/opnsense/mvc/app/controllers/OPNsense/Blocky/GeneralController.php" \
  "$STAGE/usr/local/opnsense/mvc/app/controllers/OPNsense/Blocky/"
install -m 0644 "$SRC/src/opnsense/mvc/app/controllers/OPNsense/Blocky/Api/GeneralController.php" \
  "$STAGE/usr/local/opnsense/mvc/app/controllers/OPNsense/Blocky/Api/"
install -m 0644 "$SRC/src/opnsense/mvc/app/controllers/OPNsense/Blocky/Api/ServiceController.php" \
  "$STAGE/usr/local/opnsense/mvc/app/controllers/OPNsense/Blocky/Api/"
install -m 0644 "$SRC/src/opnsense/mvc/app/controllers/OPNsense/Blocky/forms/general.xml" \
  "$STAGE/usr/local/opnsense/mvc/app/controllers/OPNsense/Blocky/forms/"

install -m 0644 "$SRC/src/opnsense/mvc/app/models/OPNsense/Blocky/General.php" \
  "$STAGE/usr/local/opnsense/mvc/app/models/OPNsense/Blocky/"
install -m 0644 "$SRC/src/opnsense/mvc/app/models/OPNsense/Blocky/General.xml" \
  "$STAGE/usr/local/opnsense/mvc/app/models/OPNsense/Blocky/"
install -m 0644 "$SRC/src/opnsense/mvc/app/models/OPNsense/Blocky/ACL/ACL.xml" \
  "$STAGE/usr/local/opnsense/mvc/app/models/OPNsense/Blocky/ACL/"
install -m 0644 "$SRC/src/opnsense/mvc/app/models/OPNsense/Blocky/Menu/Menu.xml" \
  "$STAGE/usr/local/opnsense/mvc/app/models/OPNsense/Blocky/Menu/"

install -m 0644 "$SRC/src/opnsense/mvc/app/views/OPNsense/Blocky/general.volt" \
  "$STAGE/usr/local/opnsense/mvc/app/views/OPNsense/Blocky/"

install -m 0644 "$SRC/src/opnsense/service/conf/actions.d/actions_blocky.conf" \
  "$STAGE/usr/local/opnsense/service/conf/actions.d/"
install -m 0644 "$SRC/src/opnsense/service/templates/OPNsense/Blocky/+TARGETS" \
  "$STAGE/usr/local/opnsense/service/templates/OPNsense/Blocky/"
install -m 0644 "$SRC/src/opnsense/service/templates/OPNsense/Blocky/blocky" \
  "$STAGE/usr/local/opnsense/service/templates/OPNsense/Blocky/"

# ============================================================
# 7. Build the pkg manifest and create the package with pkg(8)
# ============================================================
META="$WORKDIR/metadata"
mkdir -p "$META"
jq -n \
  --arg name "$PKG_NAME" \
  --arg version "$BLOCKY_VERSION" \
  --arg origin "$PKG_ORIGIN" \
  --arg comment "Blocky DNS plugin for OPNsense (auto-built)" \
  --arg maintainer "$MAINTAINER" \
  --arg www "$PKG_WWW" \
  --arg arch "$ABI" \
  --rawfile desc "$SRC/pkg-descr" \
  --arg stop "/usr/local/etc/rc.d/blocky stop 2>/dev/null || true" \
  '{
    name: $name, version: $version, origin: $origin, comment: $comment,
    maintainer: $maintainer, www: $www, arch: $arch, prefix: "/",
    desc: $desc, licenselogic: "single", categories: ["dns"],
    scripts: { "pre-deinstall": $stop }
  }' > "$META/+MANIFEST"

OUT="$WORKDIR/repo/${ABI}"
mkdir -p "$OUT"
pkg create -f tzst -m "$META" -r "$STAGE" -o "$OUT" "$PKG_NAME"
BUILT_PKG="$(find "$OUT" -maxdepth 1 -name "${PKG_NAME}-${BLOCKY_VERSION}.*" | head -1)"
mv "$BUILT_PKG" "$OUT/$PKG_FILENAME"
echo "==> Built $PKG_FILENAME"

# ============================================================
# 8. Rebuild the repo catalog — this repo carries ONLY Blocky
# ============================================================
pkg repo "$OUT"
echo "==> Repo catalog rebuilt."

cat > "$OUT/../BUILD_STATUS.md" <<EOF
# Last autobuild

- Blocky version: ${BLOCKY_VERSION}
- Architecture: ${ABI}
- Built: $(date -u +"%Y-%m-%dT%H:%M:%SZ")
EOF
mv "$OUT/../BUILD_STATUS.md" "$WORKDIR/BUILD_STATUS.md"

# ============================================================
# 9. Push the catalog to GitHub as a fresh orphan commit on the
#    dedicated artifact branch (no history growth from old binaries)
# ============================================================
echo "==> Pushing to github.com/${GITHUB_OWNER}/${GITHUB_REPO} (${GITHUB_ARTIFACT_BRANCH})..."

TREE_ITEMS="$WORKDIR/tree_items.json"
echo "[]" > "$TREE_ITEMS"

add_item() {
  # add_item PATH MODE TYPE SHA  -- reuses an existing blob/tree sha, no upload
  tmp="$WORKDIR/tree_items.tmp"
  jq --arg p "$1" --arg m "$2" --arg t "$3" --arg s "$4" \
    '. += [{path:$p, mode:$m, type:$t, sha:$s}]' \
    "$TREE_ITEMS" > "$tmp" && mv "$tmp" "$TREE_ITEMS"
}

add_blob() {
  # add_blob LOCAL_FILE REPO_PATH -- uploads a new blob and adds it to the tree
  local_file="$1"; repo_path="$2"
  b64="$(openssl base64 -A -in "$local_file")"
  body="$(jq -n --arg c "$b64" '{content:$c, encoding:"base64"}')"
  resp="$(gh_api POST "/repos/${GITHUB_OWNER}/${GITHUB_REPO}/git/blobs" "$body")"
  blob_sha="$(echo "$resp" | jq -r '.sha')"
  if [ -z "$blob_sha" ] || [ "$blob_sha" = "null" ]; then
    echo "ERROR: failed to create blob for $repo_path" >&2
    echo "$resp" >&2
    exit 1
  fi
  add_item "$repo_path" "100644" "blob" "$blob_sha"
}

# Does the artifact branch exist yet?
OLD_REF_JSON="$(gh_api GET "/repos/${GITHUB_OWNER}/${GITHUB_REPO}/git/ref/heads/${GITHUB_ARTIFACT_BRANCH}")"
OLD_COMMIT_SHA="$(echo "$OLD_REF_JSON" | jq -r '.object.sha // empty')"

if [ -n "$OLD_COMMIT_SHA" ]; then
  # Branch exists: carry forward every path NOT under this run's ABI folder
  # (i.e. keep other architectures' packages untouched) by reusing their
  # existing blob shas — no re-upload needed.
  OLD_TREE_SHA="$(gh_api GET "/repos/${GITHUB_OWNER}/${GITHUB_REPO}/git/commits/${OLD_COMMIT_SHA}" | jq -r '.tree.sha')"
  gh_api GET "/repos/${GITHUB_OWNER}/${GITHUB_REPO}/git/trees/${OLD_TREE_SHA}?recursive=1" \
    | jq -c --arg d "${ABI}/" '.tree[] | select(.type=="blob") | select(.path | startswith($d) | not) | select(.path != "BUILD_STATUS.md")' \
    > "$WORKDIR/carry_forward.jsonl"
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    p="$(echo "$line" | jq -r '.path')"
    m="$(echo "$line" | jq -r '.mode')"
    s="$(echo "$line" | jq -r '.sha')"
    add_item "$p" "$m" "blob" "$s"
  done < "$WORKDIR/carry_forward.jsonl"
fi

# Add this run's freshly generated catalog files
find "$OUT" -maxdepth 1 -type f | while read -r f; do
  fname="$(basename "$f")"
  add_blob "$f" "${ABI}/${fname}"
done

# Add the build status file
add_blob "$WORKDIR/BUILD_STATUS.md" "BUILD_STATUS.md"

# Build a brand-new tree from this explicit file list (no base_tree — this
# tree is the complete, final state of the branch, not a diff against history)
TREE_BODY="$(jq -n --slurpfile items "$TREE_ITEMS" '{tree:$items[0]}')"
TREE_RESP="$(gh_api POST "/repos/${GITHUB_OWNER}/${GITHUB_REPO}/git/trees" "$TREE_BODY")"
TREE_SHA="$(echo "$TREE_RESP" | jq -r '.sha')"
if [ -z "$TREE_SHA" ] || [ "$TREE_SHA" = "null" ]; then
  echo "ERROR: failed to create git tree" >&2
  echo "$TREE_RESP" >&2
  exit 1
fi

# Orphan commit: no parents. This is what keeps the branch from growing
# forever — each run's binaries replace the previous run's outright instead
# of piling up in history.
COMMIT_MSG="autobuilder: Blocky DNS v${BLOCKY_VERSION} (${ABI})"
COMMIT_BODY="$(jq -n --arg msg "$COMMIT_MSG" --arg tree "$TREE_SHA" '{message:$msg, tree:$tree, parents:[]}')"
COMMIT_RESP="$(gh_api POST "/repos/${GITHUB_OWNER}/${GITHUB_REPO}/git/commits" "$COMMIT_BODY")"
NEW_COMMIT_SHA="$(echo "$COMMIT_RESP" | jq -r '.sha')"
if [ -z "$NEW_COMMIT_SHA" ] || [ "$NEW_COMMIT_SHA" = "null" ]; then
  echo "ERROR: failed to create git commit" >&2
  echo "$COMMIT_RESP" >&2
  exit 1
fi

if [ -n "$OLD_COMMIT_SHA" ]; then
  # Branch exists — force-update it. This is a deliberate non-fast-forward
  # rewrite (the new commit has no parent), not a mistake: the artifact
  # branch is a build output, not something anyone needs history for.
  UPDATE_BODY="$(jq -n --arg sha "$NEW_COMMIT_SHA" '{sha:$sha, force:true}')"
  UPDATE_RESP="$(gh_api PATCH "/repos/${GITHUB_OWNER}/${GITHUB_REPO}/git/refs/heads/${GITHUB_ARTIFACT_BRANCH}" "$UPDATE_BODY")"
  if ! echo "$UPDATE_RESP" | jq -e '.object.sha' >/dev/null 2>&1; then
    echo "ERROR: failed to update ref ${GITHUB_ARTIFACT_BRANCH}" >&2
    echo "$UPDATE_RESP" >&2
    exit 1
  fi
else
  # First-ever run: the artifact branch doesn't exist, create it.
  CREATE_BODY="$(jq -n --arg ref "refs/heads/${GITHUB_ARTIFACT_BRANCH}" --arg sha "$NEW_COMMIT_SHA" '{ref:$ref, sha:$sha}')"
  CREATE_RESP="$(gh_api POST "/repos/${GITHUB_OWNER}/${GITHUB_REPO}/git/refs" "$CREATE_BODY")"
  if ! echo "$CREATE_RESP" | jq -e '.object.sha' >/dev/null 2>&1; then
    echo "ERROR: failed to create branch ${GITHUB_ARTIFACT_BRANCH}" >&2
    echo "$CREATE_RESP" >&2
    exit 1
  fi
  echo "==> Created branch ${GITHUB_ARTIFACT_BRANCH} — now go enable GitHub Pages against it (see SETUP.md)."
fi

echo "==> Pushed commit $NEW_COMMIT_SHA to ${GITHUB_ARTIFACT_BRANCH}."
echo "==> Done. Blocky DNS v${BLOCKY_VERSION} is now live at:"
echo "    https://${GITHUB_OWNER}.github.io/${GITHUB_REPO}/${ABI}/${PKG_FILENAME}"
# WORKDIR is removed automatically by the trap on exit — nothing left behind.
