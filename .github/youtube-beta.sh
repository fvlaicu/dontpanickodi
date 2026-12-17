#!/usr/bin/env bash
# Publishes upstream's newest YouTube prerelease (anxdpanic/plugin.video.youtube) to the
# youtube-beta branch, which repository.dontpanic2 reads as a third <dir>.
# Run by .github/workflows/youtube-beta.yml; locally the same way, from a checkout of master
# whose origin is the repo to publish to (needs gh logged in, jq, unzip, python3).
# The branch is one parentless commit, replaced on every new version:
#   omega/zips/addons.xml, addons.xml.md5
#   omega/zips/plugin.video.youtube/plugin.video.youtube-<version>.zip  (upstream's asset, unchanged)
#   omega/zips/plugin.video.youtube/addon.xml + the icon, fanart and screenshots it names
set -euo pipefail
die() { echo "youtube-beta: $*" >&2; exit 1; }
upstream=anxdpanic/plugin.video.youtube
id=plugin.video.youtube
branch=youtube-beta
top=$(git rev-parse --show-toplevel)
gd=$(git rev-parse --absolute-git-dir)
gen=$top/_repo_generator.py
[ -f "$gen" ] || die "no _repo_generator.py in $top"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# prints the version addons.xml (stdin) lists for $id, nothing if none
addons_version() { python3 -I -c 'import sys, xml.etree.ElementTree as ET
for a in ET.parse(sys.stdin).getroot().iter("addon"):
    if a.get("id") == sys.argv[1]: print(a.get("version"))' "$id"; }

# 1. upstream's newest prerelease (the API lists newest first), with exactly one zip
rel=$(gh api "repos/$upstream/releases?per_page=30" --jq '[.[] | select(.prerelease and (.draft | not))][0]')
[ -n "$rel" ] && [ "$rel" != null ] || die "no prerelease among $upstream's last 30 releases"
tag=$(jq -r .tag_name <<<"$rel")
mapfile -t assets < <(jq -r '.assets[] | select(.name | endswith(".zip")) | [.name, .browser_download_url, (.digest // "")] | @tsv' <<<"$rel")
[ ${#assets[@]} -eq 1 ] || die "$tag has ${#assets[@]} zip assets, expected 1"
IFS=$'\t' read -r name url digest <<<"${assets[0]}"
[[ $digest == sha256:* ]] || die "$tag: the API gives no sha256 digest for $name"

# 2. download and check it: digest, one top folder, the add-on id; the version comes from addon.xml
zip=$tmp/upstream.zip
curl -fsSL --retry 3 -o "$zip" "$url"
[ "sha256:$(sha256sum "$zip" | cut -d' ' -f1)" = "$digest" ] || die "$name: sha256 differs from the API's digest"
unzip -Z1 "$zip" > "$tmp/list"
grep -qx "$id/addon.xml" "$tmp/list" || die "$name has no $id/addon.xml"
! grep -v "^$id/" "$tmp/list" > "$tmp/bad" || die "$name has entries outside $id/: $(head -3 "$tmp/bad" | tr '\n' ' ')"
! grep -E '(^|/)\.\.(/|$)' "$tmp/list" > "$tmp/bad" || die "$name has .. entries: $(head -3 "$tmp/bad" | tr '\n' ' ')"
meta=$(unzip -p "$zip" "$id/addon.xml" | python3 -I -c 'import sys, xml.etree.ElementTree as ET
r = ET.parse(sys.stdin).getroot(); print(r.get("id"), r.get("version"))')
read -r xid version <<<"$meta"
[ "$xid" = "$id" ] || die "$name: addon.xml id is $xid, expected $id"
[[ $version =~ ^[0-9A-Za-z.~+_-]+$ ]] || die "$name: unexpected version '$version'"

# 3. what the branch serves now; ls-remote exits 2 when the branch doesn't exist yet
old=
published=none
if git ls-remote --exit-code origin "refs/heads/$branch" > "$tmp/ref"; then
    old=$(cut -f1 "$tmp/ref")
    git fetch -q origin "refs/heads/$branch"
    published=$(git show "$old:omega/zips/addons.xml" | addons_version)
else
    rc=$?
    [ $rc -eq 2 ] || die "git ls-remote origin failed ($rc)"
fi
if [ "$published" = "$version" ]; then
    echo "up to date: $id $version ($tag)"
    exit 0
fi
# shortcut: if upstream deletes its newest prerelease, this republishes the one before it; Kodi
# doesn't downgrade an installed add-on, so that only matters if it happens.

# 4. build the branch: the generator zips only when the zip is missing, so upstream's is served
W=$tmp/w
mkdir -p "$W/omega/zips/$id"
unzip -q "$zip" -d "$W/omega"
cp "$zip" "$W/omega/zips/$id/$id-$version.zip"
(cd "$W" && python3 -I "$gen" > "$tmp/gen.log" 2>&1) || { cat "$tmp/gen.log" >&2; die "_repo_generator.py failed"; }
rm -r "${W:?}/omega/$id"
got=$(addons_version < "$W/omega/zips/addons.xml")
[ "$got" = "$version" ] || { cat "$tmp/gen.log" >&2; die "the generator listed $id '${got}' in addons.xml, expected $version"; }
cmp -s "$zip" "$W/omega/zips/$id/$id-$version.zip" || die "the served zip is not upstream's"

# 5. one parentless commit, pushed over the branch (lease: the branch as read in step 3)
export GIT_DIR=$gd GIT_WORK_TREE=$W GIT_INDEX_FILE=$tmp/index
export GIT_AUTHOR_NAME='github-actions[bot]' GIT_AUTHOR_EMAIL='41898282+github-actions[bot]@users.noreply.github.com'
export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
(cd "$W" && git add -A -f)
commit=$(git commit-tree --no-gpg-sign "$(git write-tree)" -m "$id $version ($tag)")
git push -q --force-with-lease="refs/heads/$branch:$old" origin "$commit:refs/heads/$branch"
echo "published: $id $version ($tag) as ${commit:0:7}, replacing ${published}"
