#!/usr/bin/env bash
#
# LivePusherPro iOS framework 一键编译
# 适用：任意 macOS 机器（本机 / 云 Mac / CI 的 macOS runner），Xcode 15.2+
# 产出：本目录下 livepusherpro-ios.zip（含 ios/ 与 package.json）
#
# 用法：chmod +x build.sh && ./build.sh
#
set -euo pipefail

cd "$(dirname "$0")"
ROOT="$(pwd)"
echo "== 构建目录: $ROOT =="

# ---------- 0. 环境前置 ----------
if [ "$(uname -s)" != "Darwin" ]; then
  echo "::error::iOS framework 只能在 macOS + Xcode 上编译（Apple 工具链授权限制）"
  exit 1
fi
if ! command -v xcodebuild >/dev/null 2>&1; then
  echo "::error::找不到 xcodebuild，请先安装 Xcode 并运行 sudo xcode-select -s /Applications/Xcode.app"
  exit 1
fi

XCODE_VER="$(xcodebuild -version | head -1 | awk '{print $2}')"
MAJOR="$(echo "$XCODE_VER" | cut -d. -f1)"
MINOR="$(echo "$XCODE_VER" | cut -d. -f2)"
# HaishinKit 1.9.x 的 Package.swift 声明了 .visionOS(.v1)，manifest 需要 Xcode 15.2+
if [ "$MAJOR" -lt 15 ] || { [ "$MAJOR" -eq 15 ] && [ "$MINOR" -lt 2 ]; }; then
  echo "::error::Xcode $XCODE_VER 太旧，需要 15.2+（HaishinKit 1.9.x 的 Package.swift 含 .visionOS(.v1)）"
  exit 1
fi
echo "Xcode $XCODE_VER"

if ! xcodebuild -showsdks 2>/dev/null | grep -q iphoneos; then
  echo "== 本机没有 iOS SDK，尝试下载（可能较慢）=="
  sudo xcodebuild -downloadPlatform iOS || true
fi
xcodebuild -showsdks | grep -i iphoneos || {
  echo "::error::找不到 iOS SDK"; exit 1; }

# Xcode 26 起 Metal 工具链拆成独立组件。
# 本项目含 source/LivePusherProBeauty.metal，缺工具链会直接报：
#   error: cannot execute tool 'metal' due to missing Metal Toolchain
#
# 这里曾经无条件先跑 `xcodebuild -downloadComponent MetalToolchain`，结果在 Codemagic 上
# 它第一步就去 fetch Apple 的 MobileAsset catalog（mesu.apple.com），网络不通直接失败退出 ——
# 哪怕镜像里工具链其实早就装好了，也被这一行挡住，报的还是「下载失败」，非常误导。
#
# 正确顺序：先真编一个最小 .metal 探测，通了就完全跳过下载。
# 不能用 `xcrun -f metal` 探测：usr/bin/metal 这个 shim 始终存在，会把「缺工具链」误判成可用。
probe_metal() {
  local d="/tmp/lpp_metal_probe"
  rm -rf "$d"; mkdir -p "$d"
  cat > "$d/probe.metal" <<'METALEOF'
#include <metal_stdlib>
using namespace metal;
kernel void lpp_probe(texture2d<float, access::read> src [[texture(0)]],
                      texture2d<float, access::write> dst [[texture(1)]],
                      uint2 gid [[thread_position_in_grid]]) {
    dst.write(src.read(gid), gid);
}
METALEOF
  xcrun -sdk iphoneos metal -c "$d/probe.metal" -o "$d/probe.air" >/dev/null 2>&1
}

if [ "$MAJOR" -ge 26 ]; then
  if probe_metal; then
    echo "== Metal 工具链已就绪（编译探测通过，跳过下载）=="
  else
    echo "== Metal 工具链缺失，尝试下载（Xcode $XCODE_VER 独立组件）=="
    xcodebuild -downloadComponent MetalToolchain || true
    if probe_metal; then
      echo "== Metal 工具链下载后可用 =="
    else
      echo "::error::Metal 工具链不可用：镜像未预装，且 downloadComponent 拉不到 Apple 的 MobileAsset catalog"
      echo "处理办法（任选其一，改完重跑）："
      echo "  1) codemagic.yaml 里把 xcode: 26.5 换成自带 Metal 的版本，例如 16.4"
      echo "  2) 或把 instance_type 换成 mac_mini_m4（镜像不同，通常已预装）"
      exit 1
    fi
  fi
else
  echo "== Xcode $XCODE_VER 低于 26，Metal 工具链内置，无需处理 =="
fi

# ---------- 1. 检查输入文件 ----------
for f in project.yml package.json ci-include/DCUniModule.h \
         source/LivePusherProEngine.swift source/LivePusherProBeauty.swift \
         source/LivePusherProBeauty.metal \
         source/LivePusherProModule.h source/LivePusherProModule.m \
         source/LPPWHIPPublisher.swift source/LivePusherPro-Bridging-Header.h \
         source/LPPNoiseSuppressor.h source/LPPNoiseSuppressor.m; do
  [ -f "$f" ] || { echo "::error::缺少文件 $f"; exit 1; }
done
echo "输入文件齐全（12 个）"

# ---------- 2. 安装 XcodeGen ----------
if command -v xcodegen >/dev/null 2>&1; then
  echo "已安装 xcodegen: $(xcodegen --version 2>/dev/null || echo unknown)"
elif command -v brew >/dev/null 2>&1 && brew install xcodegen >/dev/null 2>&1; then
  echo "brew 安装 xcodegen 完成: $(xcodegen --version 2>/dev/null || echo unknown)"
else
  echo "brew 不可用或安装失败，改用 XcodeGen 2.43.0 官方二进制"
  curl -fsSL -o /tmp/xcodegen.zip \
    https://github.com/yonaskolb/XcodeGen/releases/download/2.43.0/xcodegen.zip
  rm -rf /tmp/xg && mkdir -p /tmp/xg
  unzip -q -o /tmp/xcodegen.zip -d /tmp/xg
  # 同样避开 pipefail + head 的 SIGPIPE 陷阱
  find /tmp/xg -name xcodegen -type f -perm +111 > /tmp/xg_bin.txt 2>/dev/null || true
  BIN="$(head -1 /tmp/xg_bin.txt 2>/dev/null || true)"
  [ -n "$BIN" ] || { echo "::error::xcodegen 二进制解压失败"; exit 1; }
  export PATH="$(dirname "$BIN"):$PATH"
  "$BIN" --version
fi
command -v xcodegen >/dev/null 2>&1 || { echo "::error::xcodegen 不可用"; exit 1; }

# ---------- 3. 生成 Xcode 工程 ----------
# SPM 会按 project.yml 的 exactVersion: "1.9.9" 拉取 HaishinKit，需要能访问 github.com
rm -rf LivePusherPro.xcodeproj build pkg
xcodegen generate

# ---------- 4. 编译 ----------
# Swift 6.3.x (Xcode 26.x) 在 -O 下编译 HaishinKit 1.9.9 的 AudioNode.init(format:)
# 会触发 CopyPropagation ownership verifier 崩溃（"Found ownership error?!"），
# 属编译器 bug 而非源码错误（Swift issue #91756 / #90614，Xcode 26.3/26.5/26.6 均受影响）。
# 官方验证 -Onone 可编过；万一仍遇到，自动追加 -enable-copy-propagation=false 重试一次。
mkdir -p build
BUILD_LOG="build/xcodebuild.log"
run_xcodebuild() {
  xcodebuild build \
    -project LivePusherPro.xcodeproj \
    -scheme LivePusherPro \
    -configuration Release \
    -sdk iphoneos \
    -destination 'generic/platform=iOS' \
    -derivedDataPath build \
    ARCHS=arm64 \
    ONLY_ACTIVE_ARCH=NO \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    ENABLE_USER_SCRIPT_SANDBOXING=NO \
    SWIFT_OPTIMIZATION_LEVEL=-Onone \
    "$@" 2>&1 | tee "$BUILD_LOG"
}

if ! run_xcodebuild; then
  if grep -q "Found ownership error" "$BUILD_LOG"; then
    echo "== 检测到 Swift 编译器 CopyPropagation bug，禁用该优化后重试 =="
    run_xcodebuild OTHER_SWIFT_FLAGS='-Xfrontend -enable-copy-propagation=false' || exit 1
  else
    # Codemagic 默认只展示日志最后 50 行，而 Swift 的 error 往往埋在几千行编译命令里。
    # 把 error 行重新打印到末尾，打开页面就能直接看到失败原因。
    echo "================ 编译错误摘要 ================"
    grep -nE '(^|: )error: |BUILD FAILED|The following build commands failed' "$BUILD_LOG" | head -40 || true
    echo "============================================"
    echo "::error::xcodebuild 失败（非已知编译器 bug），原因见上方错误摘要"
    exit 1
  fi
fi

# ---------- 5. 自检 + 打包 ----------
OUT="build/Build/Products/Release-iphoneos"
echo "== 产物目录 =="
ls -la "$OUT"
mkdir -p pkg/ios
cp -R "$OUT/LivePusherPro.framework" pkg/ios/
if [ -d "$OUT/HaishinKit.framework" ]; then
  cp -R "$OUT/HaishinKit.framework" pkg/ios/
  echo "HaishinKit 为动态库，已一并打包"
else
  echo "HaishinKit 为静态库，已链入主 framework"
fi

# WebRTC 是 SPM 的 binaryTarget（stasel/WebRTC）。它是动态库，
# 运行期必须能被宿主按 @rpath 找到，所以要和主 framework 一起放进 nativeplugins。
# Xcode 有可能把它内嵌进 LivePusherPro.framework/Frameworks/，那样 uni-app 打基座时
# 嵌套签名容易出问题，这里统一「取出并平铺」，保证最终只有一份、且是平级放置。
WEBRTC_FW=""
EMBED_FW="$OUT/LivePusherPro.framework/Frameworks/WebRTC.framework"
if [ -d "$EMBED_FW" ]; then
  cp -R "$EMBED_FW" pkg/ios/
  rm -rf "$EMBED_FW"
  rmdir "$OUT/LivePusherPro.framework/Frameworks" 2>/dev/null || true
  WEBRTC_FW="pkg/ios/WebRTC.framework"
  echo "WebRTC 原本内嵌在主 framework 里，已取出改为平铺"
else
  # 不能写 `[ -d "$cand" ] && WEBRTC_FW="$cand"`：
  # 脚本开了 set -e，而 $OUT/WebRTC.framework 在 SPM binaryTarget 场景下大概率不存在，
  # 这条 && 列表会返回 1，set -e 直接终止脚本 —— 表现为"编译成功但没有产物、也没有报错"。
  for cand in "$OUT/WebRTC.framework"; do
    if [ -d "$cand" ]; then
      WEBRTC_FW="$cand"
    fi
  done
  if [ -z "$WEBRTC_FW" ]; then
    # 同理不能直接 `find ... | head -1`：pipefail 下 head 提前退出会给 find 发 SIGPIPE(141)，
    # 管道按失败算，set -e 又会静默终止。先落盘再取第一行。
    find build -type d -name 'WebRTC.xcframework' > build/webrtc_xc.txt 2>/dev/null || true
    echo "定位到的 WebRTC.xcframework:"
    cat build/webrtc_xc.txt 2>/dev/null || true
    WEBRTC_XC="$(head -1 build/webrtc_xc.txt 2>/dev/null || true)"
    if [ -n "$WEBRTC_XC" ] && [ -d "$WEBRTC_XC/ios-arm64/WebRTC.framework" ]; then
      cp -R "$WEBRTC_XC/ios-arm64/WebRTC.framework" pkg/ios/
      WEBRTC_FW="pkg/ios/WebRTC.framework"
    fi
  fi
fi

if [ -n "$WEBRTC_FW" ]; then
  if [ "$WEBRTC_FW" != "pkg/ios/WebRTC.framework" ]; then
    cp -R "$WEBRTC_FW" pkg/ios/
  fi
  echo "WebRTC 已打包：$(du -sh pkg/ios/WebRTC.framework | cut -f1)"
else
  echo "::error::没找到 WebRTC.framework，检查 project.yml 的 packages.WebRTC 是否解析成功"
  find build -maxdepth 6 -name "WebRTC*" 2>/dev/null | head -10 || true
  exit 1
fi

BIN="pkg/ios/LivePusherPro.framework/LivePusherPro"
[ -f "$BIN" ] || { echo "::error::framework 里没有可执行文件"; exit 1; }
[ -f "pkg/ios/LivePusherPro.framework/Info.plist" ] || {
  echo "::error::framework 里没有 Info.plist（project.yml 需要 GENERATE_INFOPLIST_FILE: YES）"; exit 1; }

# 美颜 Metal kernel 的资源必须随 framework 一起打包。
# 缺了它运行时 makeDefaultLibrary 会失败并静默退回 memcpy 直通：
# 画面正常但美颜完全无效，且没有任何报错，极难排查。
# 这里在构建期直接判失败；运行期另有 kernelReady 自检上报兜底。
if [ -f "pkg/ios/LivePusherPro.framework/default.metallib" ]; then
  echo "default.metallib 已打包，大小: $(stat -f%z pkg/ios/LivePusherPro.framework/default.metallib) 字节"
else
  echo "::error::framework 缺少 default.metallib，美颜不会生效（检查 project.yml 是否包含 source/LivePusherProBeauty.metal）"
  exit 1
fi

echo "== 架构 ==";        lipo -info "$BIN"
echo "== 动态依赖 ==";    otool -L "$BIN" > build/otool.txt; head -20 build/otool.txt
echo "== Info.plist ==";  plutil -p pkg/ios/LivePusherPro.framework/Info.plist > build/plist.txt; head -12 build/plist.txt
echo "== 模块类符号 =="
# 脚本开了 pipefail，绝不能写 `nm ... | grep -q ...`：grep 命中后提前退出，
# nm 写剩余输出时收到 SIGPIPE(141)，整条管道按失败算，会把"符号其实存在"误判成缺失。
# 一律先落盘再 grep；同理 otool/plutil 也不再接 head 管道。
nm -gU "$BIN" > build/nm-gU.txt 2>/dev/null || true
nm -a  "$BIN" > build/nm-all.txt 2>/dev/null || true
strings "$BIN" > build/strings.txt 2>/dev/null || true
if grep -qi "LivePusherProModule" build/nm-gU.txt; then
  grep -i -m 10 "LivePusherProModule" build/nm-gU.txt
elif grep -qFi '_OBJC_CLASS_$_LivePusherProModule' build/nm-all.txt; then
  echo "类符号为 private-external（Xcode 26 新链接器），类仍在二进制中："
  grep -i -m 10 "LivePusherProModule" build/nm-all.txt
elif grep -qi "LivePusherProModule" build/strings.txt; then
  echo "警告：nm 未见类符号，但 ObjC 类名在二进制中（宿主按类名 NSClassFromString 查找）"
  grep -i -m 5 "LivePusherProModule" build/strings.txt
else
  echo "::error::LivePusherProModule 未进入二进制，产物不可用（检查 project.yml 的 sources 路径）"
  echo "== 诊断：nm -gU 前 30 行 =="; head -30 build/nm-gU.txt
  echo "== 诊断：源码是否参与编译 =="; grep -c "LivePusherProModule.m" "$BUILD_LOG" || true
  exit 1
fi

cp package.json pkg/
rm -f livepusherpro-ios.zip
( cd pkg && zip -qry ../livepusherpro-ios.zip ios package.json )
echo ""
echo "=========================================="
echo "构建成功: $ROOT/livepusherpro-ios.zip"
ls -lh livepusherpro-ios.zip
echo "解压后把 ios/ 覆盖到 nativeplugins/LivePusherPro/ios/，"
echo "package.json 放到 nativeplugins/LivePusherPro/ 根目录，再制作自定义基座。"
echo "=========================================="
