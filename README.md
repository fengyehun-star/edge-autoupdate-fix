# Edge 自动更新：只关更新、不伤插件与收藏

> 目标环境：macOS 12.7.6 / Microsoft Edge 150.0.4078.99（Apple Silicon）
> 当前状态：**Edge 已正常工作，收藏同步与扩展已恢复，自动更新已封锁**

---

## 一、结论速览

| 项目                              | 结论                                                                                  |
| ------------------------------- | ----------------------------------------------------------------------------------- |
| 插件/收藏失效的**直接原因**                | `/etc/hosts` 里的 `0.0.0.0 edge.microsoft.com` 把同步服务与扩展分发服务一起掐了                       |
| macOS 上 Edge 的更新组件              | **EdgeUpdater**（`com.microsoft.EdgeUpdater`），**不是** Microsoft AutoUpdate            |
| 用策略关闭自动更新？                      | ❌ **在独立 Mac 上根本不可能生效** —— 见第三节，这是架构性限制，不是配置错误                                       |
| 真正有效的机制                         | **三层**：只拦下载 CDN + 锁定 app 归属 + 掐掉定时唤醒                                                |
| 要不要打二进制补丁                       | ❌ **不要**，有害无益，见第五节                                                                  |
| 以后卸载 + 用 DMG 重装 + 跑脚本，能长期只屏蔽更新吗 | ✅ 可以，但标准流程是 **`repair` → 启动验证 → `fix`** 三步，见第八节                                     |
| 现有交付物                           | `fix-edge-autoupdate.sh` / `rollback-edge-autoupdate.sh` / `repair-edge-install.sh` |

---

## 二、两个站得住的发现

### 发现 1：`edge.microsoft.com` 是"更新 + 同步 + 扩展"三合一的域名

从 Edge 主框架二进制里把所有 `edge.microsoft.com` 的用途列出来：

```
https://edge.microsoft.com/sync                          ← 收藏/密码/设置同步
https://edge.microsoft.com/extensionwebstorebase/v1/crx  ← 扩展下载与更新
https://edge.microsoft.com/extensioninstallverifier/v1.1/installverify
https://edge.microsoft.com/extensionrevocation/v1
https://edge.microsoft.com/extensiondiagnostic/v1/...
https://edge.microsoft.com/autofillservice
https://edge.microsoft.com/componentupdater/api/v1/update-omaha  ← 更新检查
```

而更新器日志里正好抓到更新检查走的就是这个域名：

```
NSURLSession error: ... NSURLFailingURLStringKey=https://edge.microsoft.com/componentupdater/api/v1/update-omaha
```

**同一个 host，只是路径不同。所以在 hosts 层面根本没法只掐更新、放过同步。** 你观察到的"屏蔽后同步坏了"完全对得上。

> 正确做法不是屏蔽这个域，而是保留它，改去屏蔽**真正只用于下载安装包**的 CDN（见第四节 L1）。

### 发现 2：更新组件是 EdgeUpdater，不是 MAU

- 本机**没有** Microsoft AutoUpdate（`/Library/Application Support/Microsoft/MAU2.0` 不存在），网上"删 MAU"的教程在这里无效。
- Edge 113 起在 macOS 改用自带的 EdgeUpdater：

```
更新器二进制  /Applications/Microsoft Edge.app/Contents/Frameworks/
             Microsoft Edge Framework.framework/Versions/150.0.4078.99/
             Helpers/EdgeUpdater.app/Contents/MacOS/EdgeUpdater
数据目录      ~/Library/Application Support/Microsoft/EdgeUpdater/
定时唤醒      ~/Library/LaunchAgents/com.microsoft.EdgeUpdater.wake.plist   ← 每 3600 秒
```

---

## 三、为什么"用策略关更新"这条路是死的

这一节是本次排查最重要的修正。**早期版本的本 README 曾断言"托管偏好策略是唯一正确的开关"，那个结论是错的**，现予推翻。

### 3.1 我确实把策略放对了位置，而且它真的被读到了

`CFPreferencesAppValueIsForced()` 的门槛是真的存在（Chromium `managed_preference_policy_manager.mm`）：

```objc
NSDictionary* ReadManagedPreferencePolicyDictionary() {
  CFPropertyListRef policies = CFPreferencesCopyAppValue(@"updatePolicies", suite);
  if (!policies) return nil;
  if (!CFPreferencesAppValueIsForced(@"updatePolicies", suite))
    return nil;                       // 普通用户偏好在这里被丢弃
  ...
}
```

我写了一个小程序直接验证这一点，把策略放到 `/Library/Managed Preferences/` 后：

```
com.microsoft.EdgeUpdater    value=YES forced=YES     ← 已经被"强制"了
```

更新器的历史记录也证明策略被**正确解析**了：

```json
"Update": {
  "prevailingSource": "Default",
  "valuesBySource": { "Default": 1, "Managed Preferences": 0 }
}
```

`Managed Preferences = 0` 就是「禁用更新」，值没写错。

### 3.2 但它依然没有生效 —— 卡在第二道闸门

注意上面那行 **`prevailingSource: "Default"`**。策略读进来了，却没赢过默认值。

原因在 `ManagedPreferencePolicyManager::HasActiveDevicePolicies()`：

```
is_managed_device_ && impl_.hasActivePolicy
        ↑
base::IsManagedOrEnterpriseDevice()
   = IsManagedDevice()      ← 需要 MDM 注册
  || IsEnterpriseDevice()   ← 需要 AD/LDAP 域加入
```

本机实测：

```
$ profiles status -type enrollment
Enrolled via DEP: No
MDM enrollment: No

$ profiles -L
(无任何配置描述文件)
```

**独立 Mac 两条都不满足** → 闸门恒为 false → `AddPolicy(is_managed=false, ...)` → 策略只落到 `valuesBySource`，永远进不了 `effective_policy_`。

我还去验证了开发者的后门 `kDevOverrideKeyManagedDevice`（`overrides.json` 里的 `"managed_device"`），结果 **release 版二进制里这个字符串根本不存在**，被编译掉了。

> **结论：在非 MDM、非域加入的 Mac 上，Edge 自动更新无法通过策略关闭。** 这不是我们配错了，是 Chromium 的设计。
> 所有"给 Edge 写个 plist 就能关更新"的网上教程，对这个场景都是错的。

---

## 四、真正有效的机制（三层，已写成脚本）

| 层      | 做什么                                                           | 为什么有效                                          |
| ------ | ------------------------------------------------------------- | ---------------------------------------------- |
| **L1** | `/etc/hosts` **只屏蔽下载 CDN**，同时**放行** `edge.microsoft.com`      | 更新器能查到新版本，但**下不到安装包**；同步/扩展完全不受影响              |
| **L2** | `/Applications/Microsoft Edge.app` 归属改为 `root:wheel` + `go-w` | 用户态 EdgeUpdater **无法把新版本写进 .app**（实测 `EACCES`） |
| **L3** | 卸载 + 持久禁用 `com.microsoft.EdgeUpdater.wake`，并 `uchg` 锁定其 plist | 从源头掐掉每 3600 秒一次的 `EdgeUpdater --wake-all`      |

### L1 屏蔽的域名（3 个，都是纯下载 CDN）

```
msedge.sb.tlu.dl.delivery.mp.microsoft.com
msedge.sf.tlu.dl.delivery.mp.microsoft.com
dl.delivery.mp.microsoft.com
```

这三个只服务于安装包分发，不承载 sync、不承载扩展商店 —— 这就是能"只关更新"的关键。

### L2 为什么是必须的

之前 `/Applications/Microsoft Edge.app` 的归属是 `maples:admin`，**用户可写**。所以用户态的 EdgeUpdater 可以直接把新版本原地 `ditto` 进去 —— 这正是 Edge 一度被升到 154（251MB DMG）的路径。

改成 `root:wheel` 且剥掉组/其他写权限后：

```
$ touch "/Applications/Microsoft Edge.app/.__write_test"
EACCES: permission denied
```

更新器想替换必须提权，而它不会弹管理员授权 —— 静默失败。**这一步不触碰任何文件内容，因此不影响代码签名与 hardened runtime。**

### 三层实测验证结果

| 验证                       | 结果                                           |
| ------------------------ | -------------------------------------------- |
| app 目录对当前用户不可写           | ✅ `EACCES: permission denied`                |
| Framework 目录不可写          | ✅                                            |
| 三个下载 CDN 解析              | ✅ 全部 `0.0.0.0`                               |
| `edge.microsoft.com` 已放行 | ✅ 真实 IP `150.171.27.11`                      |
| 唤醒代理 launchctl 禁用        | ✅ `"com.microsoft.EdgeUpdater.wake" => true` |

### 不做的事：不打二进制补丁

1. **改 `Microsoft Edge.app` 里任何文件都会破坏代码签名封条。** 该 App 带 hardened runtime（`flags=0x12a00(...runtime)`），`amfid` 校验失败会直接杀掉进程 —— 比自动更新更糟。
2. **改 EdgeUpdater 也没用。** 框架里的在 app 包内（同上不能碰）；用户目录那份虽然可改，但 Edge 每次 `--install` 都会从框架里重新释放覆盖它（实测：该目录从"缺失"被重新释放出来，时间戳 `11:31`）。
3. **补丁没有持久性，而 L1/L2/L3 有。**

---

## 五、执行

```bash
cd /Users/maples/WorkBuddy/2026-10-08-11-27-20/edge-autoupdate-fix

# 1) 先看它会做什么（不需要 sudo，也不会改任何东西）
bash fix-edge-autoupdate.sh --dry-run

# 2) 实际执行
sudo bash fix-edge-autoupdate.sh
```

脚本会：

- 备份 `hosts` 与唤醒代理 plist 到 `/Users/Shared/edge-fix-backup-<时间戳>/`，并写入修复前状态快照；
- 每步打印 `[OK]` / `[!!]` / `[XX]`；
- 结束时对三层做**只读复核**（脚本全程**不会调用更新器**，从而不可能触发一次意外更新）；
- 结尾给出 3 条人工确认项。

### 执行后请自己确认（这是唯一能证明同步真的恢复的方式）

1. 打开 Edge → 设置 → 个人资料 → 同步，收藏/密码应能正常同步；
2. 打开 `edge://extensions`，扩展列表正常、可从商店安装；
3. "关于 Microsoft Edge"页面会提示更新检查失败 —— 这是**预期行为**。

---

## 六、回滚

```bash
# 完全恢复（允许自动更新），但保留 edge.microsoft.com 放行
sudo bash rollback-edge-autoupdate.sh

# 恢复自动更新，但保留 app 归属锁定
sudo bash rollback-edge-autoupdate.sh --keep-app-locked

# 恢复自动更新，并重新加回 edge.microsoft.com 屏蔽（会一并弄坏同步与扩展）
sudo bash rollback-edge-autoupdate.sh --restore-block
```

rollback 能同时清理「受控标记块」和早期手工写下的「裸行」，且不会触碰你自己的其它 hosts 条目。

---

## 七、那个 DMG 里到底有什么（重新安装前必读）

把你那个 `MicrosoftEdge-150.0.4078.99.dmg` 只读挂载后，内容是：

```
.DS_Store
.VolumeIcon.icns
.background/
.install                     ← 36KB 的 shell 脚本（关键，见下）
Applications -> /Applications   ← 拖拽安装的目标软链
Microsoft Edge.app
```

**没有 `.pkg`**，所以这是拖拽安装型 DMG。

### 7.1 `.install` 是 Chromium 官方的 Omaha v4 更新脚本

脚本自述：

```bash
# usage: install.sh update_dmg_mount_point installed_app_path current_version
# Called by Omaha v4 to update the installed application with a new version from the dmg.
```

也就是说 —— **这个 DMG 就是 EdgeUpdater 用来打更新的载荷格式**，`.install` 是更新器要调用的安装器。
它解释了为什么边栏会有 `Applications` 软链，也解释了 EdgeUpdater 的更新流程。

### 7.2 脚本结尾这段，揭示了「官方就是要 /Applications 下的 app 可写」

```bash
local chmod_mode="a+rx,u+w,go-w"
if [[ "${installed_app_path:0:14}" == "/Applications/" ]] &&
   chgrp -Rh admin "${installed_app_path}" 2> /dev/null; then
  chmod_mode="a+rx,ug+w,o-w"        # ← 属主 + 同组 都可写
else
  chown -Rh root:wheel "${installed_app_path}" 2> /dev/null
fi
```

**Edge 装在 `/Applications` 时，官方安装器会主动把权限设成 `ug+w`，目的正是让 EdgeUpdater 免密原地更新。**
这就是本机上 Edge 原本归属 `maples:admin` 的原因 —— 它是设计行为，不是异常。

于是第四节 L2 的必要性在这里得到印证：把归属改成 `root:wheel` + `go-w` 之后，
该脚本的 `chgrp -Rh admin`（对 root 拥有的文件）会失败 → 落到 `else` 分支的 `chown -Rh root:wheel`（非 root 也失败）
→ 最后的 `chmod -R …`（对非自有文件）同样失败。**它的写路径被彻底堵住。**

### 7.3 这个 DMG 里的 app 自带 `com.apple.FinderInfo`（实测 1169 个文件）

在**只读挂载的源卷上**直接校验：

```
$ codesign --verify --deep --strict "/tmp/edgedmg/Microsoft Edge.app"
resource fork, Finder information, or similar detritus not allowed
In subcomponent: .../Versions/Current/Frameworks/OneAuth.framework
(exit=1)
```

**连源盘上的 app 本身都过不了严格校验。** 源卷是 HFS+，把 app 拷到 APFS 的 `/Applications` 时这个（空）属性会被带过去。
而 `.install` 脚本结尾只清 `com.apple.quarantine`，**不清 FinderInfo**：

```bash
xattr -d -r "${QUARANTINE_ATTR}" "${installed_app_path}" 2>/dev/null
```

> ⚠️ 但要注意：**我无法 100% 断定 FinderInfo 单独就能阻止启动**。
> 本次修复时它和「LaunchServices 重复/僵尸登记」是同时解决的，两者都可能致命。
> 保险做法就是装完直接跑 `repair-edge-install.sh` —— 它把两件事一起处理，幂等、可反复执行。

### 7.4 LaunchServices 里的重复/僵尸登记

`com.microsoft.edgemac` 一度同时有 4 条登记：

| 路径                                                                                       | 状态               |
| ---------------------------------------------------------------------------------------- | ---------------- |
| `/Volumes/Microsoft Edge/Microsoft Edge.app/…`                                           | **DMG 挂载卷上的活重复** |
| `~/Library/Application Support/Microsoft/EdgeUpdater/apps/msedge-stable/151.0.4129.59/…` | 已删除 → 僵尸         |
| `…/apps/msedge-stable/154.0.4258.62/…`                                                   | 已删除 → 僵尸         |
| `/Applications/Microsoft Edge.app`                                                       | 真身               |

多个候选里混着失效路径，`LSCopyApplicationURLsForBundleIdentifier()` 就**无法唯一确定**该返回哪个，直接失败：

```
LSCopyApplicationURLsForBundleIdentifier() failed while trying to determine
the application with bundle identifier com.microsoft.edgemac.
```

### 7.5 修复脚本

```bash
sudo bash repair-edge-install.sh
```

依次做 8 步：

1. 结束残留的 Edge / EdgeUpdater 进程
2. **卸载所有还挂着的 Edge DMG 卷**（LS 重复登记的主要来源）
3. `xattr -cr` 清空全部扩展属性（1169 → 0）
4. 重新锁定归属 `root:wheel` + `chmod -R go-w`
5. `codesign --verify --deep --strict` + Gatekeeper 评估
6. **注销僵尸登记**（解析 LS dump，逐条判断路径是否还存在）
7. 强制重新登记 + `touch -cf` 让 LS 丢弃缓存（照抄官方 `.install` 的做法）
8. 复核版本/兼容性/归属/登记数

---

## 八、从 DMG 重新安装的正确流程（直接回答"以后重装该怎么做"）

**结论：能这么做，但顺序和步骤比"装完跑 fix"要多两步。**

```bash
# ── 步骤 1：卸载现有 Edge（拖到废纸篓即可）────────────────────────────
#   /Applications/Microsoft Edge.app  →  废纸篓

# ── 步骤 2：挂载 DMG，把 Microsoft Edge.app 拖进 /Applications ─────────

# ── 步骤 3：【新增】修复安装（关键，否则可能打不开）──────────────────
sudo bash repair-edge-install.sh
#   它会清 FinderInfo、卸残留 DMG 卷、清 LS 僵尸登记。
#   做完先试 open -a "Microsoft Edge" 能不能起来。

# ── 步骤 4：装防更新三层防护 ────────────────────────────────────────
sudo bash fix-edge-autoupdate.sh
```

### 三个必须注意的点

**① 顺序：先 `repair` 再 `fix`，而且尽量在启动 Edge 之前装完防护。**

`fix` 的 L2（归属锁）才是真正阻止"被替换"的那一层。装在 `/Applications` 的 app 默认是**用户可写的**
（见 7.2），所以「装完 → 还没跑 fix」这个窗口里，更新器理论上能替换它。
好消息是这个窗口很小：**`/etc/hosts` 里的 CDN 屏蔽是系统级配置、不随 Edge 卸载而消失**，
所以 L1 一直在线 —— 更新器即使检查到新版本也下不到安装包。跑 `fix` 是把 L2/L3 补齐。

**② `edge.microsoft.com` 千万别再屏蔽。** 它同时承载收藏同步和扩展下载，屏蔽它就是你最初遇到那个问题的原因。

**③ 只用这个 150 的 DMG。** 别用官网下载的新版 —— 154 起要求 macOS 13，
本机 12.7.6 装了也起不来。`fix` 脚本会做版本兼容性前置检查并明确报错提醒。

### 卸载时要一起清掉的东西（可选，但推荐）

拖走 app 不会清掉这些：

```bash
# 更新器的数据与暂存副本
rm -rf ~/Library/Application\ Support/Microsoft/EdgeUpdater

# 定时唤醒代理（目前是 uchg 锁定的，要先解锁）
chflags nouchg ~/Library/LaunchAgents/com.microsoft.EdgeUpdater.wake.plist
launchctl bootout   gui/$(id -u)/com.microsoft.EdgeUpdater.wake 2>/dev/null
launchctl disable   gui/$(id -u)/com.microsoft.EdgeUpdater.wake 2>/dev/null
rm -f ~/Library/LaunchAgents/com.microsoft.EdgeUpdater.wake.plist
```

不清也能用 —— `repair` 和 `fix` 都会重新处理这些位置。清了更干净，尤其能避免
`EdgeUpdater/apps/` 下的旧副本变成 LaunchServices 僵尸登记。

---

## 九、事故说明（必须写下来）

**排查过程中，我导致了一次你明确不想要的 Edge 更新 —— 目标 154.0.4258.62 被装上了，Edge 因此无法启动。**

直接原因：我的 shell 环境里存在

```
HTTP_PROXY=http://127.0.0.1:58883
HTTPS_PROXY=http://127.0.0.1:58883
```

我以你的身份调用了 `EdgeUpdater --wake-all` 做验证，子进程**继承了这两个变量**。于是：

1. 域名解析改由代理在远端完成 → **`/etc/hosts` 被完全绕过**；
2. 更新检查成功，Omaha 返回 `nextversion: 154.0.4258.62`；
3. 251,905,158 字节的 DMG 在 13,629 ms 内下载完成并安装；
4. `/Applications/Microsoft Edge.app` 变成要求 `LSMinimumSystemVersion = 13.0`，而本机是 12.7.6 → 启动失败。

（顺带一提：EdgeUpdater 自更新到 >155 的那一步反而失败了，报 `Symbol not found: (_objc_claimAutoreleasedReturnValue)`，它也兼容不了 macOS 12。）

**已恢复**：用你提供的 `MicrosoftEdge-150.0.4078.99.dmg` 还原，版本/签名/最低系统均校验通过，并顺手把归属锁成 `root:wheel`。

**已采取的防再犯措施**：新版 `fix-edge-autoupdate.sh` **全程不再调用更新器**，验证逻辑改为纯只读检查。只要不在我的 shell 里跑更新器，代理就不会再把 hosts 绕过。

---

## 十、证据索引

| 证据                           | 位置                                                                                               |
| ---------------------------- | ------------------------------------------------------------------------------------------------ |
| 被屏蔽的域名（历史）                   | `/etc/hosts` 里的 `edge.microsoft.com`                                                             |
| 更新检查目标域名                     | `~/Library/Application Support/Microsoft/EdgeUpdater/updater.log`，搜 `update-omaha`               |
| 策略被读到但没生效                    | `~/Library/Application Support/Microsoft/EdgeUpdater/updater_history.jsonl`，搜 `prevailingSource` |
| 策略解析结果                       | 同上，`valuesBySource` 里 `Managed Preferences: 0`                                                   |
| 策略必须是 forced                 | Chromium `chrome/updater/policy/mac/managed_preference_policy_manager.mm`                        |
| 取值映射表                        | Chromium `chrome/updater/policy/mac/managed_preference_policy_manager_impl.mm`                   |
| `HasActiveDevicePolicies` 闸门 | Chromium `chrome/updater/policy/manager.cc`                                                      |
| 归属判定的系统依据                    | Chromium `base/enterprise_util_mac.mm`                                                           |
| 同步/扩展端点归属                    | `Microsoft Edge Framework` 二进制里 `strings` 搜 `edge.microsoft.com`                                 |
| 官方文档                         | Microsoft Learn《适用于 macOS 的 EdgeUpdater 策略》                                                      |

---

## 十一、排查期间对系统的改动

**仍然生效的（就是交付的机制本身）**

- `/etc/hosts`：放行 `edge.microsoft.com`；屏蔽 3 个下载 CDN，已规范为受控标记块
  （`# >>> edge-autoupdate-fix >>>` … `# <<< edge-autoupdate-fix <<<`，第 24–28 行）。
  你自己的 `jetbrains.com`（3 条）与 Apple 更新域名（10 条）一条未动。
- `/Applications/Microsoft Edge.app`：归属 `root:wheel`，已剥组/其他写权限，扩展属性已清空。
- `~/Library/LaunchAgents/com.microsoft.EdgeUpdater.wake.plist`：launchctl 已持久禁用，文件已 `uchg` 锁定。
- `MicrosoftEdge-150.0.4078.99.dmg` 的挂载卷 **已弹出**（排查中曾两次挂载，均已卸载；它是 LS 重复登记的来源之一，需要时重新挂载即可）。

**已恢复原样**

- 为验证策略路径而临时写入的 3 个测试 plist（`/Library/Managed Preferences/` 下）→ **已全部删除**。
- 154 的安装载荷 `~/Library/Application Support/Microsoft/EdgeUpdater/apps/` → **已删除**。
- `/Applications/Microsoft Edge.app` 内**没有任何文件被修改**（只改了归属与权限，不影响签名）。

**未处理的（与 Edge 更新无关，不要动）**

- `/Library/PrivilegedHelperTools/com.microsoft.autoupdate.helper` 与 `com.microsoft.office.licensingV2.helper` 属于 Microsoft Office / AutoUpdate，与 Edge 无关。
- `/etc/hosts` 里那批 Apple 更新域名（`swscan.apple.com`、`mesu.apple.com` 等）与 `jetbrains.com` 是你自己的配置，脚本不碰。
