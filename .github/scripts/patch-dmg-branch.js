#!/usr/bin/env node
/**
 * 对上游 dmg 分支应用定制补丁的补充改动。
 *
 * 上游 dmg 分支（macOS DMG 打包用）的以下文件与 main 分支存在差异，导致
 * .github/patches/vx-customizations.patch 无法直接应用（已在 workflow 中用
 * --exclude 排除）：
 *   - lib/app/settings/general/general.dart（多了 flutter_sparkle 检查更新按钮）
 *   - .github/workflows/linux.yml（只有 x64 一个 job，没有 arm64）
 *   - pubspec.yaml（多了 flutter_sparkle 的 git 依赖，行号偏移导致上下文不匹配）
 *
 * 本脚本对这三个文件做等价的最小改动，使 dmg 分支与 main 的定制保持一致。
 * 幂等：重复执行不会产生重复内容。
 */

const fs = require('fs');
const path = require('path');

const GENERAL = 'lib/app/settings/general/general.dart';
const LINUX_YML = '.github/workflows/linux.yml';
const PUBSPEC = 'pubspec.yaml';

const IMPORT_ANCHOR = "import 'package:vx/app/settings/general/sync.dart';";
const WEBDAV_IMPORT = "import 'package:vx/app/settings/general/webdav.dart';";

const TILE_ANCHOR = `            const Divider(),
            const Padding(
              padding: EdgeInsets.only(
                top: 10,
                bottom: 10,
                left: 16,
                right: 16,
              ),
              child: ThemeModeSetting(),
            ),`;

const TILE = `            ListTile(
              minTileHeight: 64,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
              leading: const Icon(Icons.cloud_upload_outlined),
              title: const Text(
                'WebDAV 备份',
                style: TextStyle(fontSize: 16),
              ),
              trailing: const Icon(Icons.keyboard_arrow_right_rounded),
              onTap: () {
                Navigator.of(context).push(
                  CupertinoPageRoute(
                    builder: (ctx) => const WebDavBackupPage(),
                  ),
                );
              },
            ),
`;

const CHECKOUT_ANCHOR = `      - name: Checkout code
        uses: actions/checkout@v5
        with:
          fetch-depth: 0
`;

const BUMP_STEP = `
      - name: Bump version
        id: bump
        shell: bash
        env:
          GH_TOKEN: \${{ secrets.PAT_TOKEN }}
        run: bash .github/scripts/bump-version.sh
`;

function read(p) {
  return fs.readFileSync(path.resolve(p), 'utf8');
}

function write(p, s) {
  fs.writeFileSync(path.resolve(p), s, { encoding: 'utf8' });
}

function patchGeneral() {
  let src = read(GENERAL);
  let changed = false;

  if (!src.includes(WEBDAV_IMPORT)) {
    if (!src.includes(IMPORT_ANCHOR)) {
      throw new Error('import anchor missing in ' + GENERAL);
    }
    src = src.replace(IMPORT_ANCHOR, IMPORT_ANCHOR + '\n' + WEBDAV_IMPORT);
    changed = true;
  }

  if (!src.includes('WebDavBackupPage()')) {
    if (!src.includes(TILE_ANCHOR)) {
      throw new Error('tile anchor missing in ' + GENERAL);
    }
    src = src.replace(TILE_ANCHOR, TILE + TILE_ANCHOR);
    changed = true;
  }

  if (changed) {
    write(GENERAL, src);
    console.log('patched ' + GENERAL);
  } else {
    console.log('already patched ' + GENERAL);
  }
}

function patchLinuxYml() {
  let src = read(LINUX_YML);
  let changed = false;

  if (!src.includes('bump-version.sh')) {
    if (!src.includes(CHECKOUT_ANCHOR)) {
      throw new Error('checkout anchor missing in ' + LINUX_YML);
    }
    src = src.replace(CHECKOUT_ANCHOR, CHECKOUT_ANCHOR + BUMP_STEP);
    changed = true;
  }

  // 单引号会阻止 shell 展开 $VERSION_NAME，导致产物被传到字面量 tag
  if (src.includes("TAG='v$VERSION_NAME'")) {
    src = src.split("TAG='v$VERSION_NAME'").join('TAG="v${VERSION_NAME}"');
    changed = true;
  }

  if (changed) {
    write(LINUX_YML, src);
    console.log('patched ' + LINUX_YML);
  } else {
    console.log('already patched ' + LINUX_YML);
  }
}

function patchPubspec() {
  let src = read(PUBSPEC);
  const lines = src.split('\n');
  const out = [];
  let changed = false;

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];

    // 删除 ads 本地 path 依赖（两行）
    if (/^\s{2}ads:\s*$/.test(line) && (lines[i + 1] || '').includes('packages/ads')) {
      i += 1;
      changed = true;
      continue;
    }

    // 删除 assets/ads/ 资源声明
    if (/^\s*-\s*assets\/ads\/\s*$/.test(line)) {
      changed = true;
      continue;
    }

    out.push(line);
  }

  if (changed) {
    write(PUBSPEC, out.join('\n'));
    console.log('patched ' + PUBSPEC);
  } else {
    console.log('already patched ' + PUBSPEC);
  }
}

function main() {
  patchGeneral();
  patchLinuxYml();
  patchPubspec();
}

try {
  main();
} catch (e) {
  console.error('ERROR: ' + e.message);
  process.exit(1);
}
