#!/usr/bin/env bash
# 发布脚本回归：只使用临时测试仓库与本地 bare remote。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIR="$(mktemp -d)"
trap 'rm -rf -- "$TEMP_DIR"' EXIT
REMOTE="$TEMP_DIR/remote.git"
git init -q --bare "$REMOTE"
mkdir -p "$TEMP_DIR/work/scripts"
cp "$ROOT"/scripts/{bump,release-notes,update-appcast,publish-appcast}.sh "$TEMP_DIR/work/scripts/"
cp "$ROOT/appcast.xml" "$TEMP_DIR/work/"
cd "$TEMP_DIR/work"

fail() { echo "发布脚本回归失败：$*" >&2; exit 1; }

cat > project.yml <<'YAML'
settings:
  base:
    MARKETING_VERSION: "1.2.08"
    CURRENT_PROJECT_VERSION: "08"
YAML
PATH=/usr/bin:/bin bash scripts/bump.sh patch --no-commit --no-tag
[[ "$(bash scripts/bump.sh --dump)" == 1.2.9 ]] || fail "版本应按十进制递增"
grep -Fq 'CURRENT_PROJECT_VERSION: "9"' project.yml || fail "构建号应按十进制递增"

printf '    CURRENT_PROJECT_VERSION: "10"\n' >> project.yml
cp project.yml "$TEMP_DIR/duplicate-build.yml"
if bash scripts/bump.sh patch --no-commit --no-tag 2>/dev/null; then fail "接受了重复构建号"; fi
cmp -s project.yml "$TEMP_DIR/duplicate-build.yml" || fail "校验失败时改写了 project.yml"

git init -q
git -c user.name=Test -c user.email=test@example.test commit --allow-empty -qm 'feat: 1 < 2 & 3'
git remote add origin "$REMOTE"
HEAD_BEFORE="$(git rev-parse HEAD)"

NOTES="$TEMP_DIR/notes.html"
bash scripts/release-notes.sh --html > "$NOTES"
grep -Fq '1 &lt; 2 &amp; 3' "$NOTES" || fail "更新日志未转义提交主题"
printf '示例：]]> 原文\n' >> "$NOTES"

SIG="$(printf '%086d==' 0)"
ARGS=(--build 11 --length 120 --signature "$SIG" --notes-file "$NOTES"
      --url 'https://example.test/update.zip?channel=beta&os=macos')

# 同一版本重跑应替换条目，其余文件和当前 checkout 保持原样。
bash scripts/publish-appcast.sh v1.2.0-beta.1 "${ARGS[@]}" --channel beta
bash scripts/publish-appcast.sh v1.2.0-beta.1 "${ARGS[@]}" --channel beta
[[ "$(git rev-parse HEAD)" == "$HEAD_BEFORE" ]] || fail "发布脚本切换了当前 checkout"
cmp -s appcast.xml "$ROOT/appcast.xml" || fail "发布脚本改写了仓库模板"
git --git-dir="$REMOTE" show release:appcast.xml > "$TEMP_DIR/feed.xml"
xmllint --nonet --noout "$TEMP_DIR/feed.xml"
[[ "$(xmllint --nonet --xpath 'count(/rss/channel/item)' "$TEMP_DIR/feed.xml")" == 1 ]] || fail "同版本条目重复"
grep -Fq 'channel=beta&amp;os=macos' "$TEMP_DIR/feed.xml" || fail "URL 属性未转义"
grep -Fq ']]]]><![CDATA[>' "$TEMP_DIR/feed.xml" || fail "CDATA 结束符未处理"
grep -Fq '<sparkle:channel>beta</sparkle:channel>' "$TEMP_DIR/feed.xml" || fail "beta 通道丢失"

# 发布分支只允许 appcast.xml：额外文件出现时保留远端现状。
PARENT="$(git --git-dir="$REMOTE" rev-parse release)"
EXTRA="$(printf 'fixture\n' | git --git-dir="$REMOTE" hash-object -w --stdin)"
TREE="$(
    { git --git-dir="$REMOTE" ls-tree "$PARENT"; printf '100644 blob %s\tfixture.txt\n' "$EXTRA"; } \
        | git --git-dir="$REMOTE" mktree
)"
POLLUTED="$(git --git-dir="$REMOTE" -c user.name=Test -c user.email=test@example.test \
    commit-tree "$TREE" -p "$PARENT" -m 'fixture: unexpected file')"
git --git-dir="$REMOTE" update-ref refs/heads/release "$POLLUTED" "$PARENT"
if bash scripts/publish-appcast.sh v1.2.0 "${ARGS[@]}" 2>/dev/null; then fail "接受了带额外文件的发布分支"; fi
[[ "$(git --git-dir="$REMOTE" rev-parse release)" == "$POLLUTED" ]] || fail "发布检查失败时改写了分支"

echo "发布脚本回归通过"
