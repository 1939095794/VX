#!/usr/bin/env bash
# 自动递增版本号
#
# 背景：App 内更新用 versionNewerThan() 比较 X.Y.Z 三段整数，
# 若每次构建都发布同一个 tag（如 v3.12.5），App 永远检测不到新版本。
#
# 逻辑：
#   1. 保留 pubspec.yaml 的 MAJOR.MINOR，查询仓库已有 release tag，
#      取同 MAJOR.MINOR 下最大的 patch 号，+1。
#   2. 用 GitHub API 原子地创建该 tag 的 release 占位（draft=false,
#      prerelease=false，无资产）。若被其它并发构建抢先，则顺延下一个号重试。
#      占位 release 没有资产，App 的更新检查会因找不到对应 asset 而跳过，
#      因此不会提示用户下载空包。
#   3. 写回 pubspec.yaml，同时递增 build number（Android versionCode 需单调递增）。
#
# 输出：version（不带 v 前缀）、tag（带 v 前缀）、build_number

set -euo pipefail

if [ ! -f pubspec.yaml ]; then
  echo "::error::pubspec.yaml not found in $(pwd)"
  exit 1
fi

CURRENT=$(grep -m1 '^version:' pubspec.yaml | sed 's/^version:[[:space:]]*//' | tr -d '\r')
if [ -z "$CURRENT" ]; then
  echo "::error::cannot read version from pubspec.yaml"
  exit 1
fi

VERSION_NAME="${CURRENT%%+*}"
if [ "$VERSION_NAME" = "$CURRENT" ]; then
  BUILD_NUMBER=0
else
  BUILD_NUMBER="${CURRENT##*+}"
fi

MAJOR_MINOR="${VERSION_NAME%.*}"
CURRENT_PATCH="${VERSION_NAME##*.}"

case "$CURRENT_PATCH" in
  ''|*[!0-9]*) echo "::error::version '$VERSION_NAME' is not numeric X.Y.Z"; exit 1 ;;
esac

MAX_PATCH="$CURRENT_PATCH"
REPO="${GITHUB_REPOSITORY:-}"
HAS_GH=false
if command -v gh >/dev/null 2>&1 && [ -n "${GH_TOKEN:-}" ] && [ -n "$REPO" ]; then
  HAS_GH=true
fi

# 查询已有 release tag，找出同 MAJOR.MINOR 下最大的 patch
if [ "$HAS_GH" = true ]; then
  TAGS=$(gh release list --limit 500 --repo "$REPO" --json tagName --jq '.[].tagName' 2>/dev/null || true)
  for t in $TAGS; do
    tv="${t#v}"
    if [[ "$tv" =~ ^${MAJOR_MINOR//./\\.}\.([0-9]+)$ ]]; then
      p="${BASH_REMATCH[1]}"
      if [ "$p" -gt "$MAX_PATCH" ]; then
        MAX_PATCH="$p"
      fi
    fi
  done
else
  echo "::warning::gh or GH_TOKEN unavailable, falling back to pubspec version without querying releases"
fi

# 原子占位：创建 release 成功即表示本次构建独占该版本号
NEW_PATCH=$((MAX_PATCH + 1))
CLAIMED=false
for _ in 1 2 3 4 5 6 7 8 9 10; do
  NEW_VERSION="${MAJOR_MINOR}.${NEW_PATCH}"
  NEW_TAG="v${NEW_VERSION}"
  if [ "$HAS_GH" != true ]; then
    CLAIMED=true
    break
  fi
  if gh release view "$NEW_TAG" --repo "$REPO" >/dev/null 2>&1; then
    # 已被占用，顺延
    NEW_PATCH=$((NEW_PATCH + 1))
    continue
  fi
  if gh release create "$NEW_TAG" --repo "$REPO" \
       --title "$NEW_TAG" \
       --notes "由构建自动创建，资产将在构建完成后上传。" >/dev/null 2>&1; then
    echo "Claimed release $NEW_TAG"
    CLAIMED=true
    break
  fi
  # 创建失败：可能是并发抢占，顺延重试
  NEW_PATCH=$((NEW_PATCH + 1))
done

if [ "$CLAIMED" != true ]; then
  echo "::error::unable to claim a release tag under ${MAJOR_MINOR}.x after 10 attempts"
  exit 1
fi

NEW_BUILD=$((BUILD_NUMBER + NEW_PATCH - CURRENT_PATCH))

sed -i.bak "s/^version: .*/version: ${NEW_VERSION}+${NEW_BUILD}/" pubspec.yaml
rm -f pubspec.yaml.bak

echo "Bumped version: ${VERSION_NAME}+${BUILD_NUMBER} -> ${NEW_VERSION}+${NEW_BUILD}"

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "version=${NEW_VERSION}"
    echo "tag=${NEW_TAG}"
    echo "build_number=${NEW_BUILD}"
    echo "previous_version=${VERSION_NAME}"
  } >> "$GITHUB_OUTPUT"
fi
