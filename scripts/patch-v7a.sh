#!/usr/bin/env bash
# 把一份纯净的上游 checkout 就地改造成 armeabi-v7a 构建。
# 只在 CI 工作区里跑，不产生任何 commit —— 这样上游怎么改都不会有 merge 冲突。
#
#   用法: patch-v7a.sh <上游源码目录> <natives目录> [ABI列表，逗号分隔]
set -euo pipefail

SRC="${1:?需要上游源码目录}"
NATIVES="${2:?需要 natives 目录}"
ABIS="${3:-armeabi-v7a}"

echo "==> 打补丁: SRC=$SRC ABIS=$ABIS"

# ---------------------------------------------------------------- 1. ABI 配置
# 用 assert 而非静默替换: 上游一旦改动这几处锚点, 构建必须响亮地失败,
# 绝不能悄悄产出一个 ABI 不对的 APK。
python3 - "$SRC/app/build.gradle.kts" "$ABIS" <<'PY'
import sys, re
path, abis = sys.argv[1], sys.argv[2]
lst = ", ".join(f'"{a}"' for a in abis.split(","))
s = open(path, encoding="utf-8").read()

# ndk.abiFilters 决定 APK 里最终打包哪些 ABI —— 这一处是正确性的关键。
s, n_filter = re.subn(r'abiFilters\s*\+=\s*listOf\([^)]*\)',
                      f'abiFilters += listOf({lst})', s)

# 同时必须关掉 ABI splits: AGP 不允许同一个 ABI 既在 ndk.abiFilters 里
# 又在 splits.abi 的过滤器里, 否则报 "Conflicting configuration"。
# 只出一个 ABI 的话本来也不需要 splits, 关掉还更快, 产物就是 app-<type>.apk。
s, n_split  = re.subn(r'isEnable\s*=\s*!isBuildingBundle',
                      'isEnable = false', s)

problems = []
if n_filter != 1: problems.append(f"abiFilters 命中 {n_filter} 次(期望 1)")
if n_split  != 1: problems.append(f"splits.abi.isEnable 命中 {n_split} 次(期望 1)")
if problems:
    sys.exit("上游 build.gradle.kts 的补丁锚点已变化, 需要人工更新 patch-v7a.sh:\n  - "
             + "\n  - ".join(problems))

open(path, "w", encoding="utf-8").write(s)
print("    app/build.gradle.kts: ABI 已改为", lst)
PY

# ------------------------------------------------- 1b. 关掉 Crashlytics 上传
# release 开了 R8, Crashlytics 插件会把 mapping 文件传到 Firebase。
# fork 里的 google-services.json 是占位的, 这个上传必然失败并中断构建。
# 只关掉上传动作, 不动 SDK 本身 —— 反正没有真实凭据也上报不了任何东西。
python3 - "$SRC/app/build.gradle.kts" <<'PYCRASH'
import sys
path = sys.argv[1]
s = open(path, encoding="utf-8").read()

if "mappingFileUploadEnabled" in s:
    print("    Crashlytics 上传已被上游关闭, 跳过")
    sys.exit(0)

anchor = 'signingConfig = signingConfigs.getByName("release")'
if s.count(anchor) != 1:
    sys.exit(f"锚点 signingConfig 命中 {s.count(anchor)} 次(期望 1), 需人工更新 patch-v7a.sh")

# 用全限定类名, 免得再去动文件顶部的 import
inject = anchor + """
            configure<com.google.firebase.crashlytics.buildtools.gradle.CrashlyticsExtension> {
                mappingFileUploadEnabled = false
            }"""
open(path, "w", encoding="utf-8").write(s.replace(anchor, inject))
print("    已关闭 Crashlytics mapping 上传")
PYCRASH

# ------------------------------------------------------- 2. 放入 v7a 原生库
# 上游把预编译 .so 直接 commit 在各模块的 jniLibs 里, 但只有 arm64-v8a / x86_64 两份。
# 不写死清单, 以上游这次 checkout 里实际带的 arm64-v8a 库为准, 逐个换上 v7a 版:
#   - 上游删掉的库自动不再打包(2026-10 删了 mupdf, 写死清单时多塞了 6.5MB 的死库进 APK)
#   - 上游新增了库而 natives 里没有, 就拒绝构建 —— 打出来的 APK 用到那个功能就会崩
mapfile -t PREBUILT < <(cd "$SRC" && find . -path '*/src/main/jniLibs/arm64-v8a/*.so' | sed 's|^\./||' | sort)
if [[ ${#PREBUILT[@]} -eq 0 ]]; then
  echo "!! 上游一个预编译 .so 都没有了, 目录结构可能变了, 需要人工检查 patch-v7a.sh" >&2
  exit 1
fi

# 上游 arm64 的 proot 把 talloc / android-shmem 静态链接进去了, 这里用的 Termux 版是动态库,
# 所以这两个要跟着 libproot_exec.so 放进同一个目录
declare -A COMPANIONS=([libproot_exec.so]="libtalloc.so libandroid-shmem.so")

for p in "${PREBUILT[@]}"; do
  dir="$(dirname "$p")"; dir="${dir%/arm64-v8a}/armeabi-v7a"
  so="$(basename "$p")"
  for lib in $so ${COMPANIONS[$so]:-}; do
    if [[ ! -f "$NATIVES/$lib" ]]; then
      echo "!! natives 里没有 $lib(上游的 $p 需要它) —— 先重跑 Build v7a natives, 拒绝构建" >&2
      exit 1
    fi
    install -D "$NATIVES/$lib" "$SRC/$dir/$lib"
    echo "    + $dir/$lib ($(stat -c%s "$NATIVES/$lib") bytes)"
  done
done

# --------------------------------------------------- 3. Firebase 占位配置
# 上游走 secret 注入, fork 里没有。google-services 插件找不到文件会直接 fail,
# 且 debug 变体有 .debug 后缀, 两个包名都得列出来, 否则报 "No matching client".
if [[ ! -f "$SRC/app/google-services.json" ]]; then
  python3 - "$SRC/app/google-services.json" <<'PY'
import json, sys
def client(pkg, n):
    return {
        "client_info": {
            "mobilesdk_app_id": f"1:000000000000:android:{n:022d}",
            "android_client_info": {"package_name": pkg},
        },
        "oauth_client": [],
        "api_key": [{"current_key": "AIzaSyDummyDummyDummyDummyDummyDummyDum"}],
        "services": {"appinvite_service": {"other_platform_oauth_client": []}},
    }
json.dump({
    "project_info": {
        "project_number": "000000000000",
        "project_id": "rikkahub-v7a-placeholder",
        "storage_bucket": "rikkahub-v7a-placeholder.appspot.com",
    },
    "client": [client("me.rerere.rikkahub", 1), client("me.rerere.rikkahub.debug", 2)],
    "configuration_version": "1",
}, open(sys.argv[1], "w"), indent=2)
PY
  echo "    + app/google-services.json (占位, 遥测不会真正上报)"
fi

echo "==> 补丁完成"
