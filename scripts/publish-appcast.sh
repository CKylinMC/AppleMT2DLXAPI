#!/usr/bin/env bash
# 从当前可信 checkout 发布 feed；release 分支只作为数据读取，不切换到它。
set -euo pipefail

cd "$(dirname "$0")/.."
TAG="${1:?需要发布 tag}"
shift
[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?$ ]] || { echo "发布 tag 格式无效" >&2; exit 1; }

TEMP_DIR="$(mktemp -d)"
trap 'rm -rf -- "$TEMP_DIR"' EXIT
FEED="$TEMP_DIR/appcast.xml"
REF=refs/heads/release

for attempt in 1 2 3; do
    PARENT=""
    if git ls-remote --exit-code origin "$REF" >/dev/null; then
        git fetch --no-tags origin "$REF"
        PARENT="$(git rev-parse FETCH_HEAD)"
        ENTRY="$(git ls-tree "$PARENT" -- appcast.xml)"
        if [[ "$ENTRY" != 100644\ blob\ *$'\t'appcast.xml || "$ENTRY" != "$(git ls-tree "$PARENT")" ]]; then
            echo "release 分支应仅包含普通文件 appcast.xml，停止更新" >&2
            exit 1
        fi
        git show "$PARENT:appcast.xml" > "$FEED"
    else
        STATUS=$?
        # ls-remote 返回 2 表示分支不存在；鉴权或网络错误保留原状。
        if [[ "$STATUS" != 2 ]]; then exit "$STATUS"; fi
        cp appcast.xml "$FEED"
    fi

    bash scripts/update-appcast.sh "$@" --version "${TAG#v}" --appcast "$FEED"
    xmllint --nonet --noout "$FEED"
    BLOB="$(git hash-object -w -- "$FEED")"
    TREE="$(printf '100644 blob %s\tappcast.xml\n' "$BLOB" | git mktree)"
    ARGS=(-m "chore(release): publish appcast for $TAG")
    if [[ -n "$PARENT" ]]; then
        if [[ "$TREE" == "$(git rev-parse "$PARENT^{tree}")" ]]; then
            echo "appcast 已是最新"
            exit 0
        fi
        ARGS+=(-p "$PARENT")
    fi
    COMMIT="$(git -c user.name='github-actions[bot]' \
        -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
        commit-tree "$TREE" "${ARGS[@]}")"
    if git push origin "$COMMIT:$REF"; then exit 0; fi
    if [[ "$attempt" != 3 ]]; then sleep 3; fi
done

echo "appcast 推送失败，请检查 release 分支的当前状态" >&2
exit 1
