#!/bin/bash
# repair-edge-install.sh
# ---------------------------------------------------------------------------
# 用途：从 DMG 重新安装 Edge 之后，把它修复到「能启动 + 防更新」的正确状态。
#
# 为什么需要这个脚本 —— 两个已实测确认的坑：
#
#  坑 1：DMG 里的 app 自带 com.apple.FinderInfo（实测 1169 个文件）
#        源卷是 HFS+，把 app 拷到 APFS 的 /Applications 时这个（空）属性会被带过去。
#        Edge 带 hardened runtime + restrict（codesign flags=0x12a00(kill,restrict,
#        library-validation,runtime)），于是：
#          codesign --verify --deep --strict "/Applications/Microsoft Edge.app"
#          → exit=1  "resource fork, Finder information, or similar detritus not allowed"
#                     In subcomponent: .../Current/mac_addons.so
#        连【源盘上的 app】本身都过不了这个校验。官方 .install 脚本结尾只清
#        com.apple.quarantine，不清 FinderInfo。
#
#  坑 2：LaunchServices 重复/僵尸登记
#        com.microsoft.edgemac 可能出现多条登记：DMG 挂载卷上的活副本、
#        ~/Library/Application Support/Microsoft/EdgeUpdater/apps/ 下已删除的
#        更新暂存副本（僵尸）、以及 /Applications 的真身。
#        混着失效路径时 LSCopyApplicationURLsForBundleIdentifier() 直接失败：
#          open -a "Microsoft Edge"  →  -10825 / Unable to find application named
#
# 本脚本依次做：卸载残留 DMG 卷 → 清空扩展属性 → 锁定归属 → 签名校验
#              → 注销僵尸登记 → 重建 LaunchServices 索引 → 复核
#
# 用法： sudo bash repair-edge-install.sh
# ---------------------------------------------------------------------------

set -u

APP="/Applications/Microsoft Edge.app"
LSR="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

if [ "$(id -u)" -ne 0 ]; then
  echo "必须以 root 运行： sudo bash $0" >&2
  exit 1
fi

if [ ! -d "$APP" ]; then
  echo "找不到 $APP —— 请先把 Microsoft Edge.app 拖进 /Applications" >&2
  exit 1
fi

# ---- 找出控制台用户（LaunchServices 是按用户分域的，必须以本人身份操作）----
CONSOLE_USER="$(stat -f %Su /dev/console)"
[ -z "$CONSOLE_USER" ] && CONSOLE_USER="${SUDO_USER:-}"
if [ "$CONSOLE_USER" = "root" ]; then CONSOLE_USER="${SUDO_USER:-}"; fi
if [ -z "$CONSOLE_USER" ]; then
  echo "无法确定控制台用户" >&2
  exit 1
fi
CONSOLE_HOME="$(dscl . -read "/Users/${CONSOLE_USER}" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
[ -z "$CONSOLE_HOME" ] && CONSOLE_HOME="/Users/${CONSOLE_USER}"

# 以控制台用户身份运行 lsregister（管理员身份跑只会改到 root 自己的 LS 域）
as_user_lsr() {
  if [ "$CONSOLE_USER" != "$(id -un)" ]; then
    sudo -u "$CONSOLE_USER" /usr/bin/env HOME="$CONSOLE_HOME" "$LSR" "$@" 2>/dev/null
  else
    "$LSR" "$@" 2>/dev/null
  fi
}

echo "控制台用户 : ${CONSOLE_USER}"
echo "目标 app   : ${APP}"
echo

# ---------------------------------------------------------------------------
echo "=== 1. 停止相关进程 ==="
pkill -f "Microsoft Edge" 2>/dev/null
pkill -f EdgeUpdater       2>/dev/null
sleep 1
echo "已处理"

# ---------------------------------------------------------------------------
echo
echo "=== 2. 卸载残留的 Edge DMG 卷 ==="
# 挂载着的 Edge 卷是 LaunchServices 重复登记的主要来源，必须先摘掉
FOUND_VOL=0
for v in /Volumes/*; do
  [ -d "$v" ] || continue
  if [ -d "$v/Microsoft Edge.app" ]; then
    echo "  发现: $v  正在卸载..."
    hdiutil detach "$v" >/dev/null 2>&1 || hdiutil detach -force "$v" >/dev/null 2>&1
    if [ -d "$v" ]; then
      echo "  [!!] 卸载失败，可能被占用：$v"
    else
      echo "  [OK] 已卸载 $v"
    fi
    FOUND_VOL=1
  fi
done
[ "$FOUND_VOL" = 0 ] && echo "  没有发现挂载中的 Edge 卷（正常）"

# ---------------------------------------------------------------------------
echo
echo "=== 3. 清除全部扩展属性（关键）==="
before="$(xattr -lr "$APP" 2>/dev/null | grep -c ':' || true)"
echo "  清理前带 xattr 的条目数 : ${before}"
xattr -cr "$APP"
after="$(xattr -lr "$APP" 2>/dev/null | grep -c ':' || true)"
echo "  清理后带 xattr 的条目数 : ${after}"

# ---------------------------------------------------------------------------
echo
echo "=== 4. 锁定归属与权限 ==="
# 注意：官方 .install 脚本对 /Applications 下的安装会主动设成 ug+w，
# 目的就是让 EdgeUpdater 免密更新。这里反过来剥掉写权限，正是防更新的关键。
chown -R root:wheel "$APP"
chmod -R go-w "$APP"
ls -ld "$APP"

# ---------------------------------------------------------------------------
echo
echo "=== 5. 签名深度校验 ==="
if codesign --verify --deep --strict "$APP" >/dev/null 2>&1; then
  echo "  [OK] exit=0 通过"
else
  echo "  [!!] 仍然失败，输出如下："
  codesign --verify --deep --strict "$APP" 2>&1 | sed 's/^/     /'
fi

echo
echo "  附：Gatekeeper 评估"
spctl -a -vvv -t exec "$APP" 2>&1 | sed 's/^/     /'

# ---------------------------------------------------------------------------
echo
echo "=== 6. 注销僵尸 LaunchServices 登记 ==="
DUMP="$(mktemp /tmp/ls-dump.XXXXXX)" || DUMP=""
if [ -n "$DUMP" ]; then
  as_user_lsr -dump > "$DUMP"

  # 解析要点（踩过坑）：
  #   · dump 里每条记录以一行 "----…----" 分隔，且记录内 path: 在开头、
  #     identifier: 在末尾（中间隔着很长的 localizedMicrophoneUsage），
  #     所以【不能】按「先 identifier 后 path」的顺序匹配。
  #   · 路径含空格，行尾还有 " (0x....)"，必须整行处理后剥尾巴。
  PATHS="$(awk -v want="com.microsoft.edgemac" '
    function flush() {
      if (has_id && pathline != "") print pathline
      has_id = 0; pathline = ""
    }
    /^-{20,}[[:space:]]*$/ { flush(); next }
    {
      if ($0 ~ /^[[:space:]]*identifier:[[:space:]]*/) {
        v = $0
        sub(/^[[:space:]]*identifier:[[:space:]]*/, "", v)
        sub(/[[:space:]]+$/, "", v)
        if (v == want) has_id = 1
      }
      if ($0 ~ /^[[:space:]]*path:[[:space:]]*/) {
        v = $0
        sub(/^[[:space:]]*path:[[:space:]]*/, "", v)
        sub(/ \(0x[0-9a-f]+\)[[:space:]]*$/, "", v)
        pathline = v
      }
    }
    END { flush() }
  ' "$DUMP" | sort -u)"

  if [ -z "$PATHS" ]; then
    echo "  LS 中暂无 com.microsoft.edgemac 登记"
  else
    while IFS= read -r p; do
      [ -z "$p" ] && continue
      if [ -e "$p" ]; then
        echo "  保留（存在）: $p"
      else
        as_user_lsr -u "$p" && echo "  [OK] 已注销僵尸: $p"
      fi
    done <<< "$PATHS"
  fi
  rm -f "$DUMP"
fi

echo
echo "  附：LS 中所有指向 Edge.app 的登记路径"
as_user_lsr -dump 2>/dev/null | grep "path:.*Microsoft Edge\.app" | sed 's/^ */     /' | head -20

# ---------------------------------------------------------------------------
echo
echo "=== 7. 强制重新登记真身并让 LS 丢弃缓存 ==="
as_user_lsr -f "$APP"
# 官方 .install 脚本在装完后会 touch 一下最外层 .app，目的就是让 LaunchServices
# 即使没跑 lsregister 也会作废它对 bundle 的缓存信息。这里照做。
touch -cf "$APP" 2>/dev/null
sleep 1
as_user_lsr -f "$APP"
sleep 1
echo "  已重新登记 ${APP}"
echo "  （若 open -a 仍失败，可手动以本人身份执行："
echo "     lsregister -kill -r -domain local -domain system -domain user）"

# ---------------------------------------------------------------------------
echo
echo "=== 8. 复核 ==="
VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null)"
MIN="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$APP/Contents/Info.plist" 2>/dev/null)"
SYS="$(sw_vers -productVersion)"
echo "  Edge 版本    : ${VER}"
echo "  要求最低系统 : ${MIN}"
echo "  本机系统     : ${SYS}"
if [ -n "$MIN" ] && [ "$(printf '%s\n%s\n' "$MIN" "$SYS" | sort -V | tail -1)" = "$SYS" ]; then
  echo "  [OK] 版本兼容"
else
  echo "  [XX] 这个 Edge 要求的系统(${MIN}) 高于本机(${SYS}) —— 启动不了，需要换更低的 DMG"
fi
echo "  归属         : $(stat -f '%Su:%Sg %Sp' "$APP")"
echo "  带 xattr 条目: $(xattr -lr "$APP" 2>/dev/null | grep -c ':')"
echo "  本 bundle 登记数: $(as_user_lsr -dump 2>/dev/null | grep -c '^ *identifier: *com.microsoft\.edgemac$')  (期望 1)"

echo
echo "REPAIR-DONE"
echo
echo "接下来："
echo "  1) 试一下 open -a \"Microsoft Edge\" 能否启动"
echo "  2) 能启动后，跑一次防更新配置："
echo "       sudo bash $(cd "$(dirname "$0")" && pwd)/fix-edge-autoupdate.sh"
