#!/usr/bin/env bash
# update-appcast.sh —— 向 appcast.xml 插入/替换一个发布条目（按 sparkle:shortVersionString 去重，可重复执行）。
# 用法: update-appcast.sh --version V --build B --url U --signature S --length L [--channel C] [--notes-file F] [--appcast F]
# 注: Sparkle 用 sparkle:version（对应 CFBundleVersion 构建号）判断更新新旧，
#     必须传单调递增的构建号；sparkle:shortVersionString 仅用于展示。
set -euo pipefail

cd "$(dirname "$0")/.."

APPCAST="appcast.xml"
VERSION="" BUILD="" URL="" SIG="" LEN="" CHANNEL="" NOTES_FILE=""

die() { echo "错误：$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) VERSION="$2"; shift 2 ;;
        --build) BUILD="$2"; shift 2 ;;
        --url) URL="$2"; shift 2 ;;
        --signature) SIG="$2"; shift 2 ;;
        --length) LEN="$2"; shift 2 ;;
        --channel) CHANNEL="$2"; shift 2 ;;
        --notes-file) NOTES_FILE="$2"; shift 2 ;;
        --appcast) APPCAST="$2"; shift 2 ;;
        *) die "未知参数：$1" ;;
    esac
done

[[ -n "$VERSION" && -n "$BUILD" && -n "$URL" && -n "$SIG" && -n "$LEN" ]] || die "缺少必需参数（--version/--build/--url/--signature/--length）"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?$ ]] || die "--version 格式无效"
[[ "$BUILD" =~ ^[0-9]+$ && "$LEN" =~ ^[0-9]+$ ]] || die "--build 和 --length 必须为纯数字"
[[ "$SIG" =~ ^[A-Za-z0-9+/]{86}==$ ]] || die "--signature 必须为 Base64 编码的 EdDSA 签名"
[[ -z "$CHANNEL" || "$CHANNEL" =~ ^[A-Za-z0-9._-]+$ ]] || die "--channel 格式无效"
[[ -f "$APPCAST" && ! -L "$APPCAST" ]] || die "appcast 必须是普通文件"

PUB_DATE="$(date -R)"
XML_URL="$(printf '%s' "$URL" | sed -e 's/&/\&amp;/g' -e 's/"/\&quot;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g')"

# ---------- 组装新 item ----------
TEMP_DIR="$(mktemp -d "$(dirname "$APPCAST")/.appcast.XXXXXX")"
trap 'rm -rf -- "$TEMP_DIR"' EXIT
ITEM_FILE="$TEMP_DIR/item.xml"
{
    echo "    <item>"
    echo "      <title>Version $VERSION</title>"
    echo "      <pubDate>$PUB_DATE</pubDate>"
    if [[ -n "$NOTES_FILE" ]]; then
        echo "      <description><![CDATA["
        sed 's/]]>/]]]]><![CDATA[>/g' "$NOTES_FILE"
        echo "]]></description>"
    fi
    if [[ -n "$CHANNEL" ]]; then
        echo "      <sparkle:channel>$CHANNEL</sparkle:channel>"
    fi
    echo "      <enclosure url=\"$XML_URL\""
    echo "                 sparkle:version=\"$BUILD\""
    echo "                 sparkle:shortVersionString=\"$VERSION\""
    echo "                 sparkle:edSignature=\"$SIG\""
    echo "                 length=\"$LEN\""
    echo "                 type=\"application/octet-stream\" />"
    echo "    </item>"
} > "$ITEM_FILE"

# ---------- 移除同版本旧 item 后在 </channel> 前插入 ----------
TMP="$TEMP_DIR/appcast.xml"
awk -v ver="$VERSION" -v itemfile="$ITEM_FILE" '
BEGIN { skip = 0; buf = ""; inserted = 0 }
/^[[:space:]]*<item>[[:space:]]*$/ && !skip { skip = 1; buf = "    <item>\n"; next }
/^[[:space:]]*<\/item>[[:space:]]*$/ && skip {
    buf = buf "    </item>\n"
    # 去重：同版本旧条目丢弃，由新条目替换（匹配 enclosure 的 sparkle:shortVersionString 属性）
    if (index(buf, "sparkle:shortVersionString=\"" ver "\"") == 0) printf "%s", buf
    skip = 0; buf = ""; next
}
skip { buf = buf $0 "\n"; next }
/^[[:space:]]*<\/channel>[[:space:]]*$/ {
    while ((getline line < itemfile) > 0) print line
    close(itemfile)
    inserted++
}
{ print }
END { if (skip || inserted != 1) exit 1 }
' "$APPCAST" > "$TMP"

mv "$TMP" "$APPCAST"
echo "appcast.xml 已更新：v${VERSION}${CHANNEL:+（通道 ${CHANNEL}）}"
