#!/bin/bash
#
# rollback-edge-autoupdate.sh
# ---------------------------------------------------------------------------
# 撤销 fix-edge-autoupdate.sh 所做的一切改动，让 Edge 恢复自动更新能力。
#
#   - 移除 /etc/hosts 里本脚本写入的下载 CDN 屏蔽块（标记块）
#   - 解锁并重新启用 com.microsoft.EdgeUpdater.wake 唤醒代理
#   - 把 Edge.app 归属交还给当前用户（更新器重新可以替换它）
#   - 顺手清理早期「托管偏好策略 / 配置描述文件」方案留下的残留
#
# 用法：
#   sudo bash rollback-edge-autoupdate.sh                 # 完全恢复（允许更新）
#   sudo bash rollback-edge-autoupdate.sh --keep-app-locked   # 保留归属锁定
#   sudo bash rollback-edge-autoupdate.sh --restore-block     # 额外恢复对
#                                                             # edge.microsoft.com
#                                                             # 的屏蔽（会一并
#                                                             # 弄坏同步与扩展）
# ---------------------------------------------------------------------------

set -u

DOMAIN="com.microsoft.EdgeUpdater"
HOSTS_FILE="/etc/hosts"
BLOCKED_HOST="edge.microsoft.com"
PROFILE_ID="local.edge.autoupdate"
EDGE_APP="/Applications/Microsoft Edge.app"
WAKE_LABEL="${DOMAIN}.wake"
MARK_BEGIN="# >>> edge-autoupdate-fix >>>"
MARK_END="# <<< edge-autoupdate-fix <<<"

# 本方案管理的下载 CDN（与 fix 脚本保持一致）
CDN_HOSTS=(
  "msedge.sb.tlu.dl.delivery.mp.microsoft.com"
  "msedge.sf.tlu.dl.delivery.mp.microsoft.com"
  "dl.delivery.mp.microsoft.com"
)

KEEP_APP_LOCKED=0
RESTORE_BLOCK=0
for a in "$@"; do
  case "$a" in
    --keep-app-locked) KEEP_APP_LOCKED=1 ;;
    --restore-block)   RESTORE_BLOCK=1 ;;
  esac
done

if [ -t 1 ]; then
  RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'; BLD=$'\033[1m'; RST=$'\033[0m'
else
  RED=''; GRN=''; YEL=''; BLD=''; RST=''
fi
ok()   { printf '%s  [OK]%s %s\n' "$GRN" "$RST" "$1"; }
warn() { printf '%s  [!!]%s %s\n' "$YEL" "$RST" "$1"; }
info() { printf '      %s\n' "$1"; }
hdr()  { printf '\n%s=== %s ===%s\n' "$BLD" "$1" "$RST"; }

[ "$(id -u)" -ne 0 ] && { printf '%s需要 root：sudo bash %s%s\n' "$RED" "$0" "$RST"; exit 1; }

CONSOLE_USER="$(stat -f %Su /dev/console)"
[ -z "$CONSOLE_USER" ] && CONSOLE_USER="${SUDO_USER:-}"
if [ "$CONSOLE_USER" = "root" ]; then
  CONSOLE_USER="${SUDO_USER:-}"
fi
[ -z "$CONSOLE_USER" ] && { printf '%s无法确定控制台用户%s\n' "$RED" "$RST"; exit 1; }

CONSOLE_HOME="$(dscl . -read "/Users/${CONSOLE_USER}" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
[ -z "$CONSOLE_HOME" ] && CONSOLE_HOME="/Users/${CONSOLE_USER}"
UID_NUM="$(id -u "$CONSOLE_USER")"
CONSOLE_GROUP="$(id -gn "$CONSOLE_USER" 2>/dev/null || echo staff)"

info "控制台用户 : ${CONSOLE_USER} (uid=${UID_NUM}, gid 组 ${CONSOLE_GROUP})"

# ---------------------------------------------------------------------------
hdr "1. 清理早期「策略方案」残留"

for f in "/Library/Managed Preferences/${DOMAIN}.plist" \
         "/Library/Managed Preferences/${CONSOLE_USER}/${DOMAIN}.plist" \
         "/Library/Managed Preferences/com.microsoft.autoupdate2.plist" \
         "/Library/Managed Preferences/com.microsoft.edgemac.plist"; do
  if [ -e "$f" ]; then
    rm -f "$f" && ok "已删除 ${f}" || warn "删除失败：${f}"
  else
    info "不存在，跳过：$(basename "$f")"
  fi
done
rmdir "/Library/Managed Preferences/${CONSOLE_USER}" 2>/dev/null && ok "已清理空目录"

if /usr/bin/profiles -L 2>/dev/null | grep -q "$PROFILE_ID"; then
  /usr/bin/profiles remove -identifier "$PROFILE_ID" 2>/dev/null \
    && ok "已移除配置描述文件 ${PROFILE_ID}" \
    || warn "移除描述文件失败，请在「系统偏好设置 → 描述文件」中手动移除"
else
  info "未安装相关描述文件"
fi

# ---------------------------------------------------------------------------
hdr "2. 恢复 /etc/hosts"

# 无论 hosts 里是「受控标记块」还是早期手工写下的「裸行」，这里都一次清干净。
# 只针对本方案管理的 3 个下载 CDN，绝不触碰你自己的其它条目。
FOUND=0
if [ -f "$HOSTS_FILE" ]; then
  grep -q "^${MARK_BEGIN}$" "$HOSTS_FILE" 2>/dev/null && FOUND=1
  for h in "${CDN_HOSTS[@]}"; do
    grep -qiE "^[[:space:]]*(0\.0\.0\.0|127\.0\.0\.1)[[:space:]]+${h//./\\.}[[:space:]]*$" "$HOSTS_FILE" 2>/dev/null && FOUND=1
  done
fi

if [ "$FOUND" = 1 ]; then
  cp -p "$HOSTS_FILE" "${HOSTS_FILE}.edge-fix-bak.$(date +%Y%m%d-%H%M%S)" 2>/dev/null
  RTMP="$(mktemp /tmp/edge-rollback-hosts.XXXXXX)" || { warn "无法创建临时文件"; RTMP=""; }
  if [ -n "$RTMP" ]; then
    awk -v mb="$MARK_BEGIN" -v me="$MARK_END" -v cdn="${CDN_HOSTS[*]}" '
      BEGIN { n = split(cdn, C, " "); skip = 0; blanks = 0 }
      $0 == mb { skip = 1; next }
      $0 == me { skip = 0; next }
      skip == 1 { next }
      {
        t = $0
        gsub(/^[ \t]+/, "", t); gsub(/[ \t]+$/, "", t); gsub(/[ \t]+/, " ", t)
        if (t == "") { blanks++; next }
        m = split(t, A, " ")
        if (m >= 2 && (A[1] == "0.0.0.0" || A[1] == "127.0.0.1")) {
          for (i = 1; i <= n; i++) { if (A[2] == C[i]) next }
        }
        while (blanks > 0) { print ""; blanks-- }
        print
      }
    ' "$HOSTS_FILE" > "$RTMP" && cat "$RTMP" > "$HOSTS_FILE"
    rm -f "$RTMP"
    ok "已移除 Edge 下载 CDN 屏蔽（含标记块与裸行）"
  fi
else
  info "未发现本脚本管理的 CDN 屏蔽"
fi

if [ "$RESTORE_BLOCK" = 1 ]; then
  if grep -qiE "^[[:space:]]*(0\.0\.0\.0|127\.0\.0\.1)[[:space:]]+${BLOCKED_HOST}[[:space:]]*$" "$HOSTS_FILE"; then
    info "屏蔽已存在，无需重复添加"
  else
    printf '\n0.0.0.0 %s\n' "$BLOCKED_HOST" >> "$HOSTS_FILE"
    warn "已恢复对 ${BLOCKED_HOST} 的屏蔽"
    warn "  注意：该域名同时承载收藏同步与扩展下载，恢复屏蔽会一并弄坏它们。"
  fi
else
  info "未改动 ${BLOCKED_HOST}（保持放行，同步与扩展正常）"
fi

dscacheutil -flushcache 2>/dev/null
killall -HUP mDNSResponder 2>/dev/null
ok "已刷新 DNS 缓存"

# ---------------------------------------------------------------------------
hdr "3. 恢复 EdgeUpdater 唤醒代理"

WAKE_PLIST="${CONSOLE_HOME}/Library/LaunchAgents/${WAKE_LABEL}.plist"
if [ -f "$WAKE_PLIST" ]; then
  chflags nouchg "$WAKE_PLIST" 2>/dev/null && ok "已解除 uchg 锁定"
  launchctl enable "gui/${UID_NUM}/${WAKE_LABEL}" 2>/dev/null \
    && ok "已重新启用唤醒代理" \
    || warn "重新启用失败（可忽略）"
  launchctl bootstrap "gui/${UID_NUM}" "$WAKE_PLIST" 2>/dev/null \
    && ok "已加载唤醒代理" \
    || info "唤醒代理将在下次登录时自动加载"
else
  warn "未找到 ${WAKE_PLIST}：Edge 下次启动或更新时会自动重建，属正常"
fi

# ---------------------------------------------------------------------------
hdr "4. 恢复 Edge.app 归属"

if [ "$KEEP_APP_LOCKED" = 1 ]; then
  info "按 --keep-app-locked 要求，保留 root:wheel 归属锁定"
else
  if [ -d "$EDGE_APP" ]; then
    chown -R "${CONSOLE_USER}:${CONSOLE_GROUP}" "$EDGE_APP" 2>/dev/null \
      && ok "已把 ${EDGE_APP} 交还给 ${CONSOLE_USER}:${CONSOLE_GROUP}" \
      || warn "chown 失败，请手动检查"
    find "$EDGE_APP" -type d -exec chmod u+w {} + 2>/dev/null
    warn "更新器现在可以再次替换 Edge.app —— 下次更新可能升到与本机不兼容的版本。"
  else
    warn "未找到 ${EDGE_APP}"
  fi
fi

# ---------------------------------------------------------------------------
hdr "完成"
if [ "$RESTORE_BLOCK" = 1 ]; then
  warn "已恢复 edge.microsoft.com 屏蔽：收藏同步与扩展功能将再次异常。"
else
  info "Edge 已恢复自动更新能力；edge.microsoft.com 保持放行，同步与扩展正常。"
fi
echo
