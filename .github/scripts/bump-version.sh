#!/usr/bin/env bash
# 自动递增版本号（同一轮发布 = 同一个版本号，全平台共享）
#
# 背景：App 内更新用 versionNewerThan() 比较 X.Y.Z 三段整数。
# 若每次构建都发布同一个 tag（如 v3.12.5），App 永远检测不到新版本。
#
# 关键设计：一次发布由 12 个 workflow 并行构建，它们跑在同一个提交上，
# 必须落到同一个 tag，否则一次发布会碎成十几个版本号，且「最新 release
# 里只有 Windows 包、没有 APK」会让 App 的更新检查直接跳过。
#
# 因此以「提交 SHA + 时间窗口」识别发布轮次：
#   1. 查最新 release。若其说明带本轮 SHA 标记、创建于窗口期内、且资产
#      未收齐，说明这一轮仍在进行，本次构建直接复用它。
#   2. 否则原子地占下一个 patch 号：创建 tag ref，GitHub 保证同一 ref 只能
#      创建一次（重复返回 422），等价于互斥锁。抢不到则退避重试，重试前先
#      复查是否已有并发构建为本轮占了号，避免版本号分裂。
#   3. 占位后创建同名 release（无资产）。空 release 因找不到 asset 会被 App
#      的更新检查跳过，不会提示用户下载空包。
#   4. 写回 pubspec.yaml，build number 随之递增（Android versionCode 需单调递增）。
#
# 输出：version（不带 v 前缀）、tag（带 v 前缀）、build_number、previous_version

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

REPO="${GITHUB_REPOSITORY:-}"
HEAD_SHA="${GITHUB_SHA:-}"
ROUND_MARKER="vx-build-round:${HEAD_SHA}"

# 轮次窗口（分钟）。一次 dispatch 触发的全部平台构建通常在此窗口内跑完；
# 超过窗口视为上一轮已结束，即使 SHA 相同也开新版本号（便于手动重跑发新包）。
WINDOW_MINUTES=180

HAS_GH=false
if command -v gh >/dev/null 2>&1 && [ -n "${GH_TOKEN:-}" ] && [ -n "$REPO" ]; then
  HAS_GH=true
fi

NOW_EPOCH=$(date -u +%s)

# 若最新 release 属于本轮（SHA 标记匹配、在窗口内、资产未收齐），设置 TARGET_TAG
try_reuse_round() {
  local latest tag body created assets draft ver mm created_epoch age_min
  latest=$(gh api "repos/$REPO/releases?per_page=1" \
    --jq '.[0] | "\(.tag_name)\t\(.created_at)\t\(.assets|length)\t\(.draft)\t\(.body // "")"' 2>/dev/null || true)
  [ -n "$latest" ] || return 1

  tag=$(printf '%s' "$latest" | cut -f1)
  created=$(printf '%s' "$latest" | cut -f2)
  assets=$(printf '%s' "$latest" | cut -f3)
  draft=$(printf '%s' "$latest" | cut -f4)
  body=$(printf '%s' "$latest" | cut -f5-)

  ver="${tag#v}"
  mm="${ver%.*}"
  created_epoch=$(date -u -d "$created" +%s 2>/dev/null || echo 0)
  age_min=$(( (NOW_EPOCH - created_epoch) / 60 ))

  [ "$draft" != "true" ] || return 1
  [ "$mm" = "$MAJOR_MINOR" ] || return 1
  [ "$age_min" -ge 0 ] && [ "$age_min" -lt "$WINDOW_MINUTES" ] || return 1
  printf '%s' "$body" | grep -qF "$ROUND_MARKER" || return 1

  TARGET_TAG="$tag"
  echo "Reusing release $tag (round ${HEAD_SHA:0:7}, ${age_min}m old, assets=$assets)"
  return 0
}

# 同 MAJOR.MINOR 下已有的最大 patch 号（以 tag ref 为准，比 release 列表更及时）
max_patch() {
  local max="$CURRENT_PATCH" refs r tv p
  refs=$(gh api "repos/$REPO/git/refs/tags?per_page=100" --paginate \
           --jq '.[].ref' 2>/dev/null || true)
  for r in $refs; do
    tv="${r#refs/tags/}"
    tv="${tv#v}"
    if [[ "$tv" =~ ^${MAJOR_MINOR//./\\.}\.([0-9]+)$ ]]; then
      p="${BASH_REMATCH[1]}"
      if [ "$p" -gt "$max" ]; then max="$p"; fi
    fi
  done
  echo "$max"
}

TARGET_TAG=""

if [ "$HAS_GH" = true ]; then
  if ! try_reuse_round; then
    for attempt in 1 2 3 4 5 6 7 8; do
      CAND_TAG="v${MAJOR_MINOR}.$(( $(max_patch) + 1 ))"

      if [ -n "$HEAD_SHA" ] && \
         gh api "repos/$REPO/git/refs" \
            -f ref="refs/tags/$CAND_TAG" -f sha="$HEAD_SHA" >/dev/null 2>&1; then
        TARGET_TAG="$CAND_TAG"
        echo "Claimed tag ref $CAND_TAG"
        gh release create "$CAND_TAG" --repo "$REPO" \
          --title "$CAND_TAG" \
          --notes "由构建自动创建，各平台产物将在构建完成后上传。

<!-- $ROUND_MARKER -->" >/dev/null 2>&1 \
          || echo "::warning::release create failed for $CAND_TAG (tag ref already claimed)"
        break
      fi

      # 抢不到：可能是并发构建刚为本轮占了号，先退避再复查
      echo "tag $CAND_TAG unavailable, rechecking round after backoff"
      sleep $(( attempt * 3 ))
      if try_reuse_round; then break; fi
    done
  fi

  if [ -z "$TARGET_TAG" ]; then
    echo "::error::unable to claim a release tag under ${MAJOR_MINOR}.x after 8 attempts"
    exit 1
  fi
else
  echo "::warning::gh or GH_TOKEN unavailable, keeping pubspec version without bumping"
fi

if [ -n "$TARGET_TAG" ]; then
  NEW_VERSION="${TARGET_TAG#v}"
  NEW_TAG="$TARGET_TAG"
  NEW_PATCH="${NEW_VERSION##*.}"
  NEW_BUILD=$((BUILD_NUMBER + NEW_PATCH - CURRENT_PATCH))
  [ "$NEW_BUILD" -lt "$BUILD_NUMBER" ] && NEW_BUILD="$BUILD_NUMBER"
  sed -i.bak "s/^version: .*/version: ${NEW_VERSION}+${NEW_BUILD}/" pubspec.yaml
  rm -f pubspec.yaml.bak
  echo "Version: ${VERSION_NAME}+${BUILD_NUMBER} -> ${NEW_VERSION}+${NEW_BUILD}"
else
  NEW_VERSION="$VERSION_NAME"
  NEW_TAG="v${VERSION_NAME}"
  NEW_BUILD="$BUILD_NUMBER"
  echo "Version unchanged: ${NEW_VERSION}+${NEW_BUILD}"
fi

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "version=${NEW_VERSION}"
    echo "tag=${NEW_TAG}"
    echo "build_number=${NEW_BUILD}"
    echo "previous_version=${VERSION_NAME}"
  } >> "$GITHUB_OUTPUT"
fi
