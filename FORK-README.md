# VX 无广告定制版（fork of 5VNetwork/VX）

本仓库是 [5VNetwork/VX](https://github.com/5VNetwork/VX) 的 fork，在原项目基础上做了三类定制，并配置了上游自动同步 + 全平台自动构建。

## 一、已完成的定制

### 1. 移除广告与 Pro 付费墙（全平台通用）
- 删除所有横幅广告 `BannerAdWidget`、广告页 `PromotionPage`、广告包 `ads`（含 pubspec 依赖与资产）。
- 删除购买弹窗、升级 Pro 按钮、恢复购买、激活码、Pro 徽章等全部推广入口及 `pro_promotion` / `pro_icon` / `iap` 组件。
- 产品层门控统一放开：`user.isProUser`、`user.lifetimePro`、`AuthState.proUser`、`BackupSerevice.canUpload` 恒为 `true`。
- 注意：账号登录体系保留；云端（Supabase）备份按钮仍只对已登录用户显示，属正常行为。

### 2. 新增 WebDAV 备份
入口：设置 → 通用 → **WebDAV 备份**。
- 填写 WebDAV 服务地址、账号、密码（凭据存入 `FlutterSecureStorage`），可点"测试连接"。
- **上传备份**：调用原有 `BackupSerevice.saveLocalBackup`（VACUUM 导出独立 sqlite）后 PUT 到 WebDAV。
- **恢复备份**：从列表选择备份 → GET 到本地临时文件 → 复用原有 `restoreFromLocalBackup` 恢复。
- 新增文件：`lib/utils/webdav_client.dart`（HTTP Basic Auth，PUT/GET/PROPFIND）、`lib/app/settings/general/webdav.dart`（页面 UI）。

### 3. Fork 构建迁移
- 12 个构建 workflow 的发布目标由硬编码的 `${{ github.repository_owner }}/vx` 改为 `${{ github.repository }}`，确保产物发布到本仓库而非上游。

### 4. 应用内更新改为指向本仓库
- 原版 `lib/main.dart` 里 `AutoUpdateService` 的更新源写死为上游：`repository: '5vnetwork/vx'`、`downloadUrl: 'https://download.5vnetwork.com'`，会导致本定制版在 App 内"检查更新"时提示升级到**带广告的上游原版**。
- 已改为 `repository: '1939095794/VX'`、`downloadUrl: 'https://github.com/1939095794/VX/releases/latest/download'`：
  - 版本检查走本仓库 GitHub Release API（`https://api.github.com/repos/1939095794/VX/releases`）。
  - 更新包下载走 GitHub 官方 `releases/latest/download/{assetName}` 端点，自动指向本仓库最新 Release 资产。
  - 资产名沿用上游约定：Android `vx-arm64-v8a.apk.zip`、Windows `VXInstaller.exe`、Linux `vx-arm64.deb` / `vx-x64.deb` / `vx-arm64.rpm` / `vx-x64.rpm`，需与本仓库 Release 中的资产名保持一致。
- 注意：若将来修改 Release 资产命名，需同步修改 `lib/utils/auto_update_service.dart` 的 `assetName()`。

### 5. 主界面节点累计流量统计
- 主页每个节点卡片新增 **总上传 / 总下载** 两项，显示该节点自使用以来累计的上传与下载字节数，**每个节点单独计算**（不是全局汇总）。
- 数据来自 core 的 stats 流（`stat.up` / `stat.down` 为采样区间内增量），在 `RealtimeSpeedNotifier` 中按节点 id 累加，并用 `SharedPreferences` 持久化（key `nodeTraffic.<id>.up` / `.down`），跨 App 重启保留；每 10 秒节流写盘，退出时强制落盘。
- 改动文件：`lib/app/home/realtime_speed.dart`（`NodeInfo` 增加 `totalUpload`/`totalDownload`，notifier 累加与持久化，`NodeCard` 增加显示行）、`lib/main.dart`（构造 notifier 时传入 `prefs`）。
- 注：统计从本版本开始累加，之前的流量无法追溯；节点 id 变化时视为新节点重新计数。
- 构建防覆盖：12 个构建 workflow 均加了 `concurrency.group: release-${{ github.workflow }}`（`cancel-in-progress: false`），让同名 workflow 排队顺序执行，避免旧的并发构建以 `--clobber` 覆盖新包（曾发生旧包覆盖含本功能的新包）。

### 6. 每次构建自动递增版本号
- 原版 `pubspec.yaml` 固定为 `version: 3.12.5+2100`，每次构建都发到同一个 tag `v3.12.5`；而 App 内更新用 `versionNewerThan()` 只比较 `X.Y.Z` 三段整数，同版本号永远返回"不更新"，导致**在 App 里根本收不到更新**。
- 现在每个构建 workflow 在 checkout 之后先跑 `.github/scripts/bump-version.sh`，**一次发布的所有平台共用同一个版本号**：
  1. 先看本轮是否已有 tag，即是否存在指向当前提交的 tag。有就直接复用——十几个 workflow 并行构建同一提交时会收敛到同一个版本号。
  2. 没有则取同 `MAJOR.MINOR` 下最大 patch 号 +1（如 `3.12.5` → `3.12.6`），通过创建 tag ref 抢占；GitHub 保证同一 tag 只能创建一次（重复返回 422），这本身就是一把互斥锁。抢不到就退避后回到第 1 步复查，不会让一次发布分裂成多个版本号。
  3. 抢到后创建同名 release 占位（此时无资产），再写回 `pubspec.yaml` 的 `version: X.Y.Z+BUILD`，Android 的 `versionCode`/`versionName` 自动跟随。
- 空 release 因找不到 asset 会被 App 的更新检查跳过，不会提示用户下载空包；构建失败时 `if: failure()` 的清理步骤会删除仍无资产的占位 release。
- 需要 `PAT_TOKEN` secret（`gh` 用它查询/创建 release）；未配置时脚本会警告并退回 pubspec 原版本号（此时不会递增）。

## 二、自动同步机制（`.github/workflows/sync-upstream.yml`）

每天北京时间 08:00（也可手动 `workflow_dispatch` 触发）检查上游 `main`：

1. 比对 `.github/synced-upstream-sha` 与上游最新提交，无更新则跳过。
2. 从**干净的上游代码**重建分支，用 `git apply --3way` 重放定制补丁
   `.github/patches/vx-customizations.patch`（含去广告、WebDAV、构建迁移全部改动）。
3. 恢复同步工作流自身与元数据文件，写入新基线 SHA，强制推送到本仓库 `main`。
4. 触发 `repository_dispatch`（`trigger-vx-release`）驱动 12 个构建 workflow。
5. 冲突时自动开 Issue 告警，不会静默失败。

> 维护提示：以后若在本仓库继续改定制代码，需同步更新 `.github/patches/vx-customizations.patch`，否则下次同步会丢失新改动。生成方式见文末。

## 三、构建需要的 Secrets（在仓库 Settings → Secrets and variables → Actions 配置）

上游构建依赖大量私有凭据。fork 默认没有这些 secrets，未配置的 workflow 会失败。已知清单：

**基础/核心（几乎所有平台构建都需要）**
- `PAT_TOKEN`：一个有 repo 权限的 GitHub Personal Access Token，用于克隆私有依赖 `tm-plugin`、`flutter_common` 及下载 `vx-core` 核心二进制（`-R 5VNetwork/vx-core` 的 release）。
- `LOG_KEY`：构建期 dart-define。

**核心二进制依赖**：`tm-plugin` / `flutter_common` 为同级仓库依赖，`vx-core` 的 release 提供 `x.aar` / `x.dll` / `x.so` 等原生库。若上游这些依赖可公开拉取，可把 `PAT_TOKEN` 换成 `GITHUB_TOKEN`；若私有则必须提供 PAT。

**可选平台签名/发布（不需要对应平台则可不配，其 workflow 会失败但不影响其他平台）**
- Android 上架：`FASTLANE_PLAY_STORE`、`KEY_PROPERTY`、`UPLOAD_KEY`
- iOS：`APPLE_ID`、`FASTLANE_IOS_KEY`、`FASTLANE_IOS_KEY_ID`、`MATCH_FILE_GITHUB_URL`、`MATCH_PASSWORD`、`KEYCHAIN_PASSWORD`、`BUILD_CERTIFICATE_BASE`、`CERTIFICATE_PRIVATE_KEY`、`DMG_PROVISION_PROFILE`、`DMG_SE_PROVISION_PROFILE`
- App Store Connect / TestFlight：`APP_STORE_CONNECT_ISSUER_ID`、`APP_STORE_CONNECT_KEY_IDENTIFIER`、`APP_STORE_CONNECT_PRIVATE_KEY`
- macOS 公证/Sparkle：`NOTARYTOOL_PASSWORD`、`SPARKLE_PRIVATE_KEY`
- Microsoft Store：`TENANT_ID`、`CLIENT_ID`、`CLIENT_SECRET`、`SELLER_ID`
- Sentry：`SENTRY_AUTH_TOKEN`
- Cloudflare/R2：`CLOUDFLARE_TOKEN`、 aggregates `P`/`R`/`SI`/`CN_DIRECT_APPS_KEY` 等分发变量

> 无签名凭据时，Android APK 使用 **debug 签名**（可正常安装，但不能上架应用商店）；iOS IPA、Store 上架、公证签名包需补齐上述凭据。

**无可选密钥时的容错（已修改）**
- Android 签名：`android/app/build.gradle.kts` 已把 release 签名配置改为可选；`android_apk.yml` / `android_release.yml` 检测到 `UPLOAD_KEY`/`KEY_PROPERTY` 缺失时跳过密钥写入，release 构建**回退到 debug 签名**（构建机自动生成 debug keystore），产出**可正常安装的 APK**——不会因 `null cannot be cast to kotlin.String` 失败，也不会产出无法安装的未签名包。注意 debug 签名的 APK 不能用于 Google Play 上架，上架需配置 `UPLOAD_KEY`/`KEY_PROPERTY`。
- Sentry 调试符号上传：所有活跃的 `Upload debug symbols` 步骤已加 `continue-on-error: true`；未配 `SENTRY_AUTH_TOKEN` 时跳过上传（401 不再让整个构建失败）。若你有 Sentry 账号并配上 token，上传会正常工作。
- 因此只配 `PAT_TOKEN` + `LOG_KEY` 两个 Secret，Android APK 与 Windows exe 就能编译完成。

## 四、已知限制

- 本机未安装 Flutter/Dart SDK，无法在本地做编译验证；代码改动经过静态检查（残留引用、括号平衡、patch 试应用）但未经真机/模拟器编译。
- 上游依赖 `download.5vnetwork.com` 的字体/GeoIP/wintun 等资源，网络不通时相关步骤会失败。

## 五、常用命令

```bash
# 重新生成本仓库相对基线的定制补丁（在含原始上游 commit 的克隆中）
git diff <upstream-base-sha> HEAD --binary > .github/patches/vx-customizations.patch
```
