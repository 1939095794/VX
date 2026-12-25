#!/usr/bin/env bash
# 自动递增版本号（同一轮发布 = 同一个版本号，全平台共享）
#
# 背景：App 内更新用 versionNewerThan() 比较 X.Y.Z 三段整数。
# 若每次构建都发布同一个 tag（如 v3.12.5），App 永远检测不到新版本。
#
# 难点：一次发布由 10 多个 workflow 并行构建，它们跑在同一个提交上，必须
# 落到同一个 tag；否则一次发布会碎成十几个版本号，而「最新 release 里只有
# Windows 包、没有 APK」会让 App 的更新检查直接跳过。
#
# 互斥方式：GitHub 保证同一个 tag ref 只能创建一次（重复返回 422），
# 所以「创建 refs/tags/<candidate>」本身就是一把锁。
#   1. 先看本轮是否已经有 tag —— 即存在指向当前提交的 tag。有就直接复用，
#      并发构建因此收敛到同一个版本号。
#   2. 没有则取同 MAJOR.MINOR 下最大 patch + 1 作为候选，创建 tag ref。
#      抢不到时先精确验证候选 tag 是否已指向本提交（单点查 ref 无最终一致性
#      延迟），是则直接复用；否则退避后回到第 1 步复查。绝不盲目 +1 抢新号。
#   3. 抢到后创建同名 release（无资产）。空 release 因找不到 asset 会被 App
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

# 只认最近这么多分钟内创建的 release 属于本轮，避免上一次构建的 tag 被误复用
WINDOW_MINUTES=240

HAS_GH=false
if command -v gh >/dev/null 2>&1 && [ -n "${GH_TOKEN:-}" ] && [ -n "$REPO" ]; then
  HAS_GH=true
fi

NOW_EPOCH=$(date -u +%s)

# 找本轮已存在的 tag：指向当前提交、MAJOR.MINOR 匹配，取最小 patch
# 注意：把 sha 过滤交给 jq 做（只回传 ref），不要自己拼 tab 分隔再用 read 拆，
# 否则不同 gh/jq 实现对 "\t" 的处理差异会让 sha 比对永远失败，
# 表现为同一提交的每个 workflow 都去抢新号（一次发布碎成十几个版本）。
find_round_tag() {
  local refs r tv best=""
  [ -n "$HEAD_SHA" ] || { echo ""; return; }
  refs=$(gh api "repos/$REPO/git/matching-refs/tags/v${MAJOR_MINOR}." --paginate \
           --jq ".[] | select(.object.sha == \"$HEAD_SHA\") | .ref" 2>/dev/null || true)
  for r in $refs; do
    [ -n "${r:-}" ] || continue
    tv="${r#refs/tags/}"
    if [ -z "$best" ] || [ "${tv##*.}" -lt "${best##*.}" ]; then best="$tv"; fi
  done
  echo "$best"
}

# 本轮 tag 对应的 release 是否已建好（并发时可能稍晚几秒）
ensure_release() {
  local tag="$1"
  gh release view "$tag" --repo "$REPO" >/dev/null 2>&1 && return 0
  local notes_file="${RUNNER_TEMP:-/tmp}/vx-release-notes.txt"
  if [ -s .github/latest-upstream-changelog.md ]; then
    cp .github/latest-upstream-changelog.md "$notes_file"
  else
    printf '由构建自动创建，各平台产物将在构建完成后上传。\n' > "$notes_file"
  fi
  gh release create "$tag" --repo "$REPO" \
    --title "$tag" \
    --notes-file "$notes_file" >/dev/null 2>&1 && return 0
  # 别人刚好也建了，视为成功
  gh release view "$tag" --repo "$REPO" >/dev/null 2>&1
}

# 同 MAJOR.MINOR 下已有的最大 patch 号（以 tag ref 为准，比 release 列表更及时）
max_patch() {
  local max="$CURRENT_PATCH" refs r tv p
  refs=$(gh api "repos/$REPO/git/matching-refs/tags/v${MAJOR_MINOR}." --paginate \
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
  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    # 1) 本轮已有 tag → 复用
    EXISTING=$(find_round_tag)
    if [ -n "$EXISTING" ]; then
      created=$(gh api "repos/$REPO/releases/tags/$EXISTING" --jq '.created_at' 2>/dev/null || true)
      age_ok=true
      if [ -n "$created" ]; then
        created_epoch=$(date -u -d "$created" +%s 2>/dev/null || echo "$NOW_EPOCH")
        age_min=$(( (NOW_EPOCH - created_epoch) / 60 ))
        [ "$age_min" -lt "$WINDOW_MINUTES" ] || age_ok=false
      fi
      if [ "$age_ok" = true ]; then
        if ensure_release "$EXISTING"; then
          TARGET_TAG="$EXISTING"
          echo "Reusing release $EXISTING for round ${HEAD_SHA:0:7}"
          break
        fi
        # 本轮 tag 已存在但 release 还没建好（并发时序），等待后复查，
        # 绝不能在这里改去抢新号——那会让一次发布分裂成多个版本。
        echo "release for $EXISTING not ready yet, waiting"
        sleep 5
        continue
      fi
    fi

    # 2) 抢新号
    CAND_TAG="v${MAJOR_MINOR}.$(( $(max_patch) + 1 ))"
    if gh api "repos/$REPO/git/refs" \
         -f ref="refs/tags/$CAND_TAG" -f sha="$HEAD_SHA" >/dev/null 2>&1; then
      TARGET_TAG="$CAND_TAG"
      echo "Claimed tag ref $CAND_TAG"
      # 向下扫描：并发时别人可能已抢到更小的号（matching-refs 列表延迟），
      # 单点查 ref 是实时的。若发现更小的 round tag 指向本提交，改用它，
      # 并删掉自己刚抢的多余 tag（ref 创建者唯一，删除安全）。
      CAND_PATCH="${CAND_TAG##*.}"
      for ((p = CURRENT_PATCH + 1; p < CAND_PATCH; p++)); do
        smaller="v${MAJOR_MINOR}.${p}"
        smaller_sha=$(gh api "repos/$REPO/git/ref/tags/$smaller" --jq '.object.sha' 2>/dev/null || true)
        if [ "$smaller_sha" = "$HEAD_SHA" ]; then
          echo "Found smaller round tag $smaller, reusing it instead of $CAND_TAG"
          gh api -X DELETE "repos/$REPO/git/refs/tags/$CAND_TAG" >/dev/null 2>&1 || true
          TARGET_TAG="$smaller"
          break
        fi
      done
      ensure_release "$TARGET_TAG" || echo "::warning::release create failed for $TARGET_TAG"
      break
    fi

    # 抢不到：可能是并发的别人刚好创建了这个候选 tag。matching-refs 列表有
    # 最终一致性延迟，find_round_tag 短期内看不到它；但单点查 ref 是实时的。
    # 并发 workflow 都基于同一个 HEAD_SHA，所以若候选 tag 已指向本提交，
    # 说明别人抢到了同一个号，直接复用。绝不能在这里 +1 去抢新号，否则同一
    # 发布会裂成 vX.Y.Z 和 vX.Y.(Z+1)，而 latest 落到资产不全的后者。
    CAND_SHA=$(gh api "repos/$REPO/git/ref/tags/$CAND_TAG" --jq '.object.sha' 2>/dev/null || true)
    if [ "$CAND_SHA" = "$HEAD_SHA" ]; then
      TARGET_TAG="$CAND_TAG"
      echo "Reusing contended tag $CAND_TAG (created by a parallel workflow)"
      ensure_release "$CAND_TAG" || echo "::warning::release create failed for $CAND_TAG"
      break
    fi

    echo "tag $CAND_TAG unavailable, backing off before recheck (attempt $attempt)"
    sleep $(( attempt * 3 ))
  done

  if [ -z "$TARGET_TAG" ]; then
    echo "::error::unable to claim a release tag under ${MAJOR_MINOR}.x after 10 attempts"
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
