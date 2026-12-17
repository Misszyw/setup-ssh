# setup-ssh 变更记录

> 这份文件保存了 `setup-ssh.ps1` 每一版"为什么这么改"的实证过程。
> **改脚本之前先读「平台事实」一节**，否则很容易把已经验证过、已经修好的坑重新踩一遍。

## 平台事实（不随版本变化，所有奇怪写法的根源）

1. **sshd 以 SYSTEM 运行，而 `sshd -t` / `sshd -d` 以管理员运行。** 主机私钥的 ACL 只能含
   `{SYSTEM, Administrators}`，且文件 owner 也必须是其中之一；否则 SYSTEM 身份加载私钥时报
   `UNPROTECTED PRIVATE KEY FILE ... too open`，外面看到的是服务 SCM 7034 秒退。
2. **Windows 的 SYSTEM 不绕过文件 ACL**（不是 Linux root）。`authorized_keys` 与 `.ssh`
   目录必须给 SYSTEM + Administrators 读权限，否则 `Permission denied (publickey)`。
   `StrictModes no` 绕不过这一条。
3. **不要用 `Match Group administrators` 块。** 实测匹配到用户时鉴权子进程访问冲突崩溃
   （0xc0000005），客户端报 `Connection reset by peer`。统一走用户级 authorized_keys。
4. **sshd 的家目录跟随 `ProfileList\<SID>\ProfileImagePath`。** 若 `C:\Users\<user>`
   被预先创建过，Windows 会改注册 `<user>.<COMPUTERNAME>` 临时 profile，公钥写错地方。
   必须先 `LoadUserProfile`，再写任何文件。
5. **服务启动期 stderr 被 SCM 丢弃**（事件日志只剩 7034）。要拿真实报错，只能前台
   `sshd -d -e`，或用一次性 SYSTEM 计划任务跑同一命令。
6. **编码**：含中文的 `.ps1` 必须 UTF-8 **带 BOM**；`.bat/.cmd` 必须 CRLF + ASCII 内容。
   （v8.2 实测：任何自动改写工具都可能把 BOM 吃掉。丢掉 BOM 后 `powershell.exe`（5.1）
   按 ANSI936 读全文 → 整篇语法错误、报 '&' 保留字符；`pwsh` 7 却正常，容易漏检。
   改完必须复核前 3 字节 = `EF BB BF`，并用 `powershell -File ... -Preflight` 实跑一次。）
7. **不要把动态值拼进 `cmd /c`**（`%` 二次展开 + 注入面）；用 Start-Process 或参数数组。
8. **离线包里的 `sshd.exe` 必须是 Microsoft 签名的。** `System32\OpenSSH` 那一套是签名版
   （`Valid / CN=Microsoft Windows`），但 GitHub 的 Portable zip、自制编译、或从别处拷来的同名
   文件多半是 `NotSigned`。`setup-ssh.ps1` 的签名闸门会拒收未签名负载 —— 所以离线包只能从
   "已正式安装 OpenSSH Server 的机器"上用 `Build-Bundle.ps1` 采集，不要手工拼包。

# v8.4（2026-12-17）—— 回补 v7.7 的三项判定/解读（v8.3 本地版丢失，Win11 实机日志暴露）

> 起点：DESKTOP-8C0LG93（Win11 专业版 build 26200）跑 `一键部署.cmd` 的日志。8/8 全绿，但：
> - `[!] DISM 返回 -2146498224` —— 一个没人看得懂的十进制数字，没有十六进制、没有原因、没有说去哪看日志
> - 没有检查 ActiveStore 里的 Block 规则、没有检查放行规则是否被限定（v7.7 有、v8.3 没了）
>
> 日志另一条主线：`-PreferOffline` 被自己的闸门拒（那份包 sshd.exe = NotSigned），回退 winget 装了 224.7s。
> 这是旧包的问题，闸门行为正确，见 v8.3；桌面这份包实测 Valid / 9.5.6.4。

## 改动

| # | 项 | v8.3 | v8.4 |
|---|---|---|---|
| 1 | 错误码可读 | DISM 失败只印十进制 | 回补 `Format-Win32Code`（`0x{0:X8}`）与 `Get-ErrorHint`（v7.7 原表）；Add-WindowsCapability / DISM / winget 三处失败都附十六进制与解读；未收录的码提示看 DISM/CBS 日志 |
| 2 | Block 规则 | 无 | 回补 `Get-BlockingFirewallRule`：查 `-PolicyStore ActiveStore`（含 GPO 下发），有覆盖端口的入站 Block 规则时告警 |
| 3 | 规则被限定 | 无 | 回补 `Test-FirewallRuleUnrestricted`（Program / RemoteAddress / LocalAddress / Service / InterfaceType / Authentication 任一被限定即不算覆盖）与 `Test-FirewallPortInFilter`（`{22}`、`20-25`、`Any`） |
| 4 | 步骤 3 文案 | 「未写入…（尚无公钥或写入失败）」每台机器都会出现 | 改为「暂未写入：公钥要到步骤 7 才生成」 |

## 未做
- 未移植 `Get-FirewallProfileBit / Get-EffectiveFirewallProfile / Test-FirewallRuleCoversProfiles / Get-FirewallPortFilterMap / Get-RulePortFilter`：v8.2 内联的「全档规则 + 回读」已覆盖其用途，v8.4 又叠加了受限判定
- 未回补 `Test-HostReachable / Format-HostReach`：本地用更快的 `Test-TcpPort`
- `Get-BlockingFirewallRule` 未做正向验证（测试机非管理员，建不了 Block 规则；本机 ActiveStore 的 Block 数为 0）；只验证了可调用与返回空

## 验证（2026-12-17 本机，PowerShell 5.1 解析 + 执行）
- `Parser::ParseFile(setup-ssh.ps1)` → PARSE_OK；UTF-8 BOM `EF BB BF` 在；136873 → 143692 字节
- `_test/verify-v84.ps1`（27 项全 PASS）：
  - T1 `Format-Win32Code` 4 项：`-2146498224 → 0x800F0950`、`-2147024891 → 0x80070005`、`0`、`3010`
  - T2 `Get-ErrorHint` 7 项：DNS / WSUS / 组件源 / winget / 原文关键词 / 未收录码返回空 / 空串
  - T3 `Test-FirewallPortInFilter` 10 项：精确、列表、范围内外、Any、`{22}`、带引号、数组
  - T4 真实规则（只读）：本机 555 条入站 Allow → 判 true 57 / false 498；`Wi-Fi Direct Spooler Use (In)`（Program+Service 受限）判 false；`Remote Assistance (RA Server TCP-In)`（仅限 raserver.exe）传 raserver.exe 判 true、传 sshd.exe 判 false
  - T5 `Get-BlockingFirewallRule -Port 65022` 可调用、返回 0 条
# v9.1-win（2026-12-16）—— 全新 Win11 报「签名有问题」：先分清是哪一种，再对症

> 起点：全新 Windows 11 上双击本包的 .cmd，提示「程序的签名有问题」。这句话至少对应 5 种完全不同的机制，
> 处理方式互不通用。先做出可判定的体检，再谈修。

### 五条口径（全部在本机实测过，不是查来的）

| # | 提示长什么样 | 真实机制 | 修法 |
|---|---|---|---|
| 1 | `File ... cannot be loaded. The file ... is not digitally signed.` / 中文「未进行数字签名，无法在当前系统上运行该脚本」 | ①执行策略 `AllSigned`；②`RemoteSigned`+文件带 MOTW | ②清 MOTW 即可（实测：清完同策略下直接跑通）；①必须真签名 |
| 2 | 「Windows 已保护你的电脑」/「发布者: 未知」 | SmartScreen 看 MOTW | 清 MOTW（右键属性→解除锁定 等价于 `Unblock-File`） |
| 3 | UAC 弹窗「发布者: 未知」 | `.cmd`/`.bat` **无法**带 Authenticode | 只能买证书签 exe 包装；或接受它（不影响功能） |
| 4 | 「离线负载未通过 Microsoft 签名校验（NotSigned）」 | `setup-ssh.ps1` 自己的闸门（v8.3 加的） | 用 `System32\OpenSSH` 那套已签名负载重建包（`Build-Bundle.ps1`） |
| 5 | 「此应用已被 Smart App Control 阻止」 | SAC 开着（新机默认可能是开/评估） | 自签证书无效，只能关 SAC 或上 OV/EV 证书 |

实测证据（v9.1 本轮）：

- `RemoteSigned` + 带 MOTW + 未签名 → 复现 `is not digitally signed. You cannot run this script on the current system.`
- 同一文件 `Unblock-File` 后，同策略 → 直接输出 `RAN_OK`；`Zone.Identifier` 流确实消失（只剩 `:$DATA`）
- `AllSigned` + 未签名 → 同样那句；签名后 + 证书入 `TrustedPublisher`/`Root` → `Valid`，`-ExecutionPolicy AllSigned` 下真的跑起来了
- 自签证书签名保留 UTF-8 BOM（`EF BB BF` 前后一致），5.1 中文不乱码
- 删 `Cert:\CurrentUser\Root` 里的证书用 `Remove-Item` 会失败（`此操作针对用户根存储，不允许使用 UI`），必须 `certutil -user -delstore`

### 改动

| # | 项 | 内容 |
|---|---|---|
| 1 | 新增 `Fix-Signature.ps1` | 体检（策略 5 个作用域 / SAC 状态 / 每个文件的签名+MOTW / CodeIntegrity 最近 3033 记录）+ `-Apply`（清 MOTW→自签证书→导入 `Root`+`TrustedPublisher`→签 `*.ps1`→回读 `Valid`→校验 BOM）+ `-Rollback`（certutil 删证书、从 `_sig_backup` 还原、移除 .cer） |
| 2 | 新增 `修复签名问题.cmd` | ASCII+CRLF 入口，`chcp 65001`，双击=只体检，参数透传给 ps1 |
| 3 | 4 个入口统一加两行 | `一键部署.cmd` / `setup-ssh.bat` / `创建SSH账号.cmd` / `fix-sshd-keys.cmd` 开头递归 `Unblock-File`，从根上消掉分发带来的 MOTW（纯 ASCII、CRLF 保持不变） |
| 4 | 新增 `_test/verify-signature-fix.ps1` | 12 项只读自检 |

### 顺手抓到的真 bug（不是需求，是实现缺陷）

- 从 pwsh 7 里 `cmd /c` 起 `powershell.exe` 时，进程继承的 `PSModulePath` 让 5.1 加载 `Microsoft.PowerShell.Security` 失败（types.ps1xml 冲突：`AuditToString is already present`），
  表现是 `Get-ExecutionPolicy` / `Get-AuthenticodeSignature` 全报 “module could not be loaded”。
  原实现把这些吞进 `catch` → 表格里一片 `n/a`，**看起来像“没有签名”，实际是读不到** —— 典型的静默降级。
  已改：启动先把 `%WINDIR%\System32\WindowsPowerShell\v1.0\Modules` 提到 `PSModulePath` 最前；读失败时显式打印原因。
- 自签证书导入 `Root` 后，`CA` 存储里也会留一份副本；`-Rollback` 与自检的清理都补上了 `CA`。

### 验证清单（本轮实跑）

- `_test/verify-signature-fix.ps1` → **12/12 PASS**（含证书链路与清理）
- 临时目录副本上跑 `-Apply`：MOTW 1→0、3 个 .ps1 全 `Valid`、BOM 保留、`_sig_backup` 生成；`AllSigned` 下 `setup-ssh.ps1 -Preflight` 真的进入“步骤 1/2 环境预检”
- 同目录 `-Rollback`：证书从 4 个存储删净、`.cer` 删除、文件还原为 `NotSigned`、BOM 仍在、残留证书 0
- 入口链路：`cmd /c 修复签名问题.cmd < nul` 在「被污染的 PSModulePath」下也能正确读出全部状态（回归验证上面的 bug）

### 边界（写清楚，免得当成万能）

- 自签证书只在**导入过它的那台机器、那个用户**有效；换机/换用户要各自跑一次 `-Apply`（脚本已幂等）
- SAC 开着时自签一律无效；关 SAC 是单向操作（关了不能自己再开），上 OV/EV 证书才有跨机信誉
- `.cmd`/`.bat` 签不了，UAC 永远显示“未知发布者”，这与是否被拦截无关
- 本轮**未在全新 Win11 上复现用户看到的那句原始提示**（不知道他命中的是 5 条里的哪一条），所以先给了 `-Diagnose`；
  等目标机输出回来再决定是否补 `build-bundle` 那条路
# v9.0-linux（2026-12-16）—— Debian 13 装不上，根因被脚本自己藏起来了

> 起点：Debian 13 (trixie) 上 `sudo ./setup-ssh.sh` 第 3 步失败：
> `E: Package 'openssh-server' has no installation candidate`，
> 而上一行脚本还打印着 `正在更新软件源（apt-get update） ... 完成`。

### 先证伪：不是"装"失败，是"看不见"

| # | 查证 | 结论 |
|---|---|---|
| 1 | 旧 `install_via` 里 `"$PM" update -y >/dev/null 2>&1 &` + `spinner` + `wait \|\| warn` | apt 的 stdout/stderr 全进 `/dev/null`；`spinner` 的收尾 `printf '... 完成'` 与退出码无关 → **失败也印"完成"**。用户唯一线索只剩那行 no candidate |
| 2 | `E: Package 'X' has no installation candidate` 的语义 | apt 的索引里**有别的包在引用 X**，但没有 `Package: X` 条目。典型成因：只剩 CD-ROM 源 / 只剩 updates+security 子集 / deb822 源被 `Enabled: no` 关掉 / 镜像同步不全 / pin 把候选压成 `(none)`。**索引为空**是另一种报错（`Unable to locate package`），所以这不是"没网" |
| 3 | 本次没能在 Debian 上复现（开发机只有 Windows + Git bash） | **未验证**：具体是哪一种。所以不再猜 —— 判据做进 `--diagnose`（一条命令打印源、索引数、候选、生效配置），并把 apt 原始输出全部留档 |

### 改动（setup-ssh.sh v9.0，`_history/setup-ssh.sh.bak-20261216-pre-v9` 是旧版）

| # | 缺陷 | v8 写法 | v9.0 写法 |
|---|---|---|---|
| 1 | **apt 失败被伪装成成功** | `>/dev/null 2>&1 &` + spinner 恒定 `完成` | 所有命令走 `run_logged`：输出只进 `/var/log/setup-ssh-*.log`，失败时打印 `Err/E:/W:` 要点 + 日志尾部 + 处置建议；`apt-get update` 失败还会按关键字判读（时钟 / 网络 / 密钥 / 锁 / 镜像 404） |
| 2 | **源坏了就只会喊"换国内源"** | 只有一句提示 | 三步自愈：① 非破坏性修复（`Enabled: no`→`yes`、注释 CD-ROM 行、时钟未同步时开 NTP 并用 `Check-Valid-Until=false` 重试）；② 逐个镜像重写（当前源 → deb.debian.org → 清华 → 中科大 → 阿里云 → 腾讯云 → 南大 → 华为），每个都要求 `apt-cache policy` 真有候选才算通过；③ 换源前整目录备份到 `/var/backups/setup-ssh/sources-*` 并生成可执行 `restore.sh` |
| 3 | **一条路走死** | 只有 apt | 三级降级：apt → 本地 `openssh-*.deb`（`--deb-dir`）→ 纯 bash `/dev/tcp` 直取 `Packages.gz` + `.deb`（不依赖 curl/wget，压缩包用 gzip，切包用状态机） |
| 4 | **Debian 13 专属坑** | 未处理 | `NEEDRESTART_MODE=a` + `NEEDRESTART_SUSPEND=1`（needrestart 交互会把非交互 apt 卡死）；`DPkg::Lock::Timeout=240`（dpkg 锁）；`Acquire::ForceIPv4=true`（IPv6 黑洞导致 update 挂住）；`Dpkg::Options=--force-confold`（配置文件提问） |
| 5 | **自定义端口被 ssh.socket 吃掉** | 只 `disable ssh.socket` 然后启 `ssh.service` | 先 `systemctl cat ssh.socket` 判存在；端口≠22 才 disable socket（套接字激活下 `Port` 不生效）；22 则保留套接字激活。最后用 `sshd -T` 回读 `port/passwordauthentication/permitrootlogin` 并与目标比对 |
| 6 | **OpenSSH 10 删了 DSA** | 无 | 残留 `ssh_host_dsa_key*` 移到 `/etc/ssh/backup-dsa-*`，注释掉 `HostKey ...dsa` 行（否则 `sshd -t` 直接失败） |
| 7 | **sudo 用不了还只会喊 sudo** | `err "需要 root 权限，请用 sudo 重试"` | 依次试 `sudo -n` → `sudo`（交互）→ `su - -c`；识别 `not in the sudoers` 并直接给 `usermod -aG sudo <用户>` 的修法 |
| 8 | **端口通了就报"已就绪"** | `</dev/tcp/127.0.0.1/$PORT` 能连就算通 | 读 `SSH-2.0` banner 才算通（socket 激活下 TCP connect 成功 ≠ sshd 起得来），失败时附 `journalctl -u ssh` 尾部 |
| 9 | **改主配置、无回滚** | `sed` 改 `/etc/ssh/sshd_config` | 只写 `/etc/ssh/sshd_config.d/00-setup-ssh.conf`（第一个出现的值生效，且能压过 cloud-init 的 `50-*`）；写前备份，`sshd -t` 失败自动回滚 |
| 10 | **步骤 2 什么都不打印** | 有可用账号时静默通过 | 打印实际命中的账号名；无账号才走交互 |

### 验证清单（本次实跑，Windows + Git bash 5.2）

- `bash -n` 通过；`--version` / `--help` / `--diagnose` 在缺 apt/dpkg/systemctl、非 root 的机器上不炸（所有外部命令都有 `command -v` 守卫）
- 函数级断言：`pkg_filename_from_index`（命中/未命中）、`current_mirror`（单行源 / deb822 / 带 `[options]`）、`apt_hint_from_log`（时钟/网络/密钥/锁/镜像/兜底 6 类）、`apt_fix_nondestructive`（CD-ROM 行被注释、`Enabled: no`→`yes`、正常源不动）、端口校验（`08`→8 合法、`70000` 拒绝）
- HTTP 直取链路：本地 node server（127.0.0.1:18080）→ `http_get_plain` 取回 20 字节含 NUL 与 CRLF 的二进制，`cmp` 一致；404 正确拒绝；`Content-Length` 与实收不符判失败；无 `CRLFCRLF` 判失败；端口关闭时返回失败且不杀 shell
- `errexit` 语义实测（决定了整篇写法）：`a && b` 中 a 失败**不**退出；`x=$(false)` **会**退出；函数最后一句失败**会**让整脚本退出；`set -o pipefail` 下 `n=$(ls /nope|wc -l)` **会**退出 → 这些位置全部改成 `|| true` 或 `if` 包裹
- **未验证**：真机 Debian 13 上的 apt 换源、`dpkg -i`、systemd/ssh.socket、banner 读取。留给目标机：先 `bash setup-ssh.sh --diagnose`，再 `bash setup-ssh.sh`

### 遗留（未做，等指令）

- `setup-ssh.sh` 目前只在 Debian 家族走完了"体检+换源+三级降级"；RHEL/SUSE/Arch/Alpine 仍是"包管理器直装"一条路（`install_by_pm`），没有对应的源自愈
- 直取 `.deb` 只走 HTTP 80；若目标网络只放 443 且镜像强制跳 HTTPS，这条兜底不可用（会打印原因）
# v8.3（2026-11-19）—— 离线链路不许再"一份坏包打死整条链"

> 起点：SER9 PRO（Windows 11 家庭版 build 26300，无外网）双击 `一键部署.cmd`，第 2 步直接失败。
> 截图证据：`离线负载未通过 Microsoft 签名校验（NotSigned）` —— 于是整个离线安装中止。

### 先证伪：「包坏了」不是根因，根因是三处"单点失败"

| # | 查证 | 结论 |
|---|---|---|
| 1 | 解包现包 → 12 个 exe 全部 `Valid / CN=Microsoft Windows`，`sshd.exe -V` 输出 `OpenSSH_for_Windows_9.5p2` | 截图上那份是 11-18 16:22 **重建之前**的旧包（备份在 `_history\OpenSSH-Offline-Bundle.zip.bak-20261118-1619-unsigned`）；现包可装 |
| 2 | 读 `Resolve-OfflinePayload`（v8.2）→ 返回"第一个含 sshd.exe 的候选"，**不校验**；签名闸门在 `Install-FromPayload` 里才判 | 只要旁边躺着一份过期/未签名 `OpenSSH-Offline-Bundle` 目录或旧 zip，它会一直被选中，新版签名 zip 永远轮不到 → 离线链路整体失效 |
| 3 | 读 `Build-Bundle.ps1`（v8.2）→ 无条件 copy `System32\OpenSSH`，全文无 Authenticode 调用 | 在一台装了自制/未签名 OpenSSH 的机器上重采，就把"装不上"的包带出去了 —— 这就是 11-18 事故的来源 |

### blocker / high（已修）

| # | 缺陷 | 实测证据 | v8.3 改法 |
|---|---|---|---|
| 1 | **一份坏候选打死整条离线链**：候选选择与签名校验分离，且无重试 | 新单测 T1：同一目录里放"未签名 payload 目录 + 签名 zip"，新逻辑跳过前者、返回 zip 内的 payload；T2：只有坏目录时返回 `$null` 且留下被拒原因 | 拆出 `Test-PayloadSignature`；`Resolve-OfflinePayload` 逐候选校验，跳过坏的并记进 `$script:PayloadRejects`；第 2 步把每条原因 + 两条处置（`-PackagePath` / 重采负载）打印出来。**闸门水位不动**（不签名的包仍然不自动用） |
| 2 | **打包端没有闸门**：`Build-Bundle.ps1` 采什么就发什么 | 实跑改造后的 `Build-Bundle.ps1`：`payload : 16 个文件` → `payload : 签名全部有效（Microsoft）` | 打包前逐个 `*.exe` 校验，未签名直接 `throw`（附问题清单）；确需自制负载时 `-AllowUnsigned` 显式跳过 |
| 3 | **%TEMP% 泄漏**：只在成功路径清理，且删的是 bundle 内的 `payload` 子目录，不是 `%TEMP%\openssh-payload-*` 整棵 | 本机实测残留 `openssh-payload-105af78f`（11-18 16:12，8.2 MB / 21 文件）、`openssh-payload-32655e16`（16:22，8.1 MB / 21 文件） | 新增 `Remove-OwnedTempPayload`：自叶子向上找到 `%TEMP%` 下那一层 `openssh-payload-*` 整棵删，不在该前缀下的一概不动（单测 T5/T5b）；`Install-FromPayload` 改为 `finally` 清理 |
| 4 | **两个入口结论相反**：包内 `Install-OpenSSHServer.ps1` 对同一份负载毫无签名提示，`setup-ssh.ps1` 却拒收 | 包内脚本全文无 Authenticode 调用 | 包内入口加**软提示**（不拦：双击本入口=人工确认）：列出未签名 exe 并说明 `setup-ssh.ps1` 会拒收、正式分发请重采 |

### 验证清单（本次实跑）

- `_test/v83-payload-gate.ps1` → 5.1 与 pwsh 7.7 均 **10/10 PASS**（T6 直接校验随包 zip 的 `sshd.exe` = `Valid`）
- `_test/check-parse.ps1 -Target setup-ssh.ps1` → 两宿主 `PARSE-OK`；前 3 字节复核 `EF BB BF`（**edit 工具会吃掉 BOM**，改完必须补回，否则 5.1 按 ANSI936 解析整篇报语法错）
- 重建 `OpenSSH-Offline-Bundle.zip`：21 entries、条目用正斜杠、12 个 exe 全部 Microsoft 签名、`sshd.exe -V` 正常
- 未在本机实跑"复制进 System32 + 建服务 + 建账号"：本机已有生产 sshd/ssh 账号，实跑会覆盖。`Install-FromPayload` 只改了收尾清理（`finally`），复制/注册逻辑一行未动；服务与账号链路沿用 v8.1/v8.2 已验证代码

### 遗留（未做，等指令）

- 首次运行仍会先试 Windows Update（`Add-WindowsCapability`）再落离线包。有网机器上这是更"正规"的安装（能力状态会被记录、后续 WU 能更新）；无网机器上会多花几分钟超时。若要把"有可信离线包就直接用"设为默认，需要先决定是否接受"能力状态恒为 NotPresent"这个代价 —— 见 `_review/` 讨论

## v8.2（2026-11-18）—— 离线优先 + 一键部署 + 22 端口真的能连

> 起点是用户要求「直接用本地离线包装服务端、自动建 ssh 专用账号、自动开放 22」。
> 三项在脚本里都有代码，但实测 **两项实际不生效**：离线路径被自己的签名闸门拒收，
> 22 端口"显示已放行"其实只对 Private 档生效。下面是实证。

### blocker / high（已修）

| # | 缺陷 | 实测证据 | v8.2 改法 |
|---|---|---|---|
| 1 | **离线路径在这份包上 100% 失效**：`Install-FromPayload` 的签名闸门要求 `sshd.exe` 的 Authenticode 为 Valid 且签名者是 Microsoft；而随包 payload 是 `NotSigned`。于是 `-PreferOffline` 每次都判"负载安装未成功"，静默回退到联网链路——无网机器到此就装不上 | 用脚本自身的 `Resolve-OfflinePayload` 复现：`签名: NotSigned → 闸门判定=拒绝: True`；同一文件 `sshd.exe -V` 能跑（`OpenSSH_for_Windows_9.5p2`），说明不是坏包，是**没签名**。对照本机 `System32\OpenSSH\sshd.exe` = `Valid / CN=Microsoft Windows / 9.5.6.4`，包内是 `9.5.6.3 NotSigned`——两者不是同一批文件 | 用本机 `System32\OpenSSH` 那套**已签名 9.5.6.4**（16 个文件全部 Valid）重建 `payload\`；**闸门不动**（不降安全水位）。复核：新包解析后 `签名: Valid`、`闸门判定=拒绝: False`。失败时的提示也从一句 Warn 改成点名原因 + `-PackagePath` 处置命令 |
| 2 | **22 端口"已放行"假成功**：覆盖判定只看"有没有 Allow+Inbound+Enabled 的规则"，把 Windows 内置的 `OpenSSH-Server-In-TCP`（**只对 Private 档生效**）也算作已放行 → 打印"防火墙已放行 TCP 22"并跳过建规则，公用/域网络下 22 根本连不通 | 本机同一份状态跑两套判定：旧判定 `covered=True`（跳过建规则），新判定 `covered=False`；规则实测 `Profile=Private`，而活动网络是 `xiaomi 5G=Public`、`RD_5G=Public` | 覆盖判定加"配置档"维度：只认 `Any` / `Domain, Private, Public`；不足就补一条 `-Profile Any` 规则，并**回读验收**配置档，不是 Any 就 `Write-Err` 点名（沿用 v8.1「绝不谎报」的原则） |

### medium（已修/新增）

| # | 项 | 改法 |
|---|---|---|
| 3 | 双击即完成三件事 | 新增 `一键部署.cmd`（ASCII + CRLF，自提权）= `setup-ssh.ps1 -PreferOffline -AddSshUser -SshUserName ssh -SshUserPassword ssh -Port 22`。`setup-ssh.bat` 无参行为**保持原样**，两条入口互不影响 |
| 4 | 包内 `config\sshd_config` 里留着 `Match Group administrators` | 删除该块（平台事实 3：实测匹配到用户时鉴权子进程 0xc0000005，客户端 `Connection reset by peer`）；包 README 增补"与 setup-ssh.ps1 的关系"一节 |

### 验证清单（本次实跑）

- `powershell -File setup-ssh.ps1 -Preflight` → 5.1 下正常输出中文、无语法错误（顺带修回被改写工具吃掉的 BOM）
- 新包 `Resolve-OfflinePayload` → `Valid` / 闸门放行 / `sshd.exe -V` 正常
- 防火墙新旧判定对照 → 旧 True（跳过）、新 False（补 Any 规则）
- 未在本机实跑「建账号 + 改 sshd_config + 重启服务」：本机已有可用 sshd 与 ssh 账号，实跑会改动生产配置；这几步沿用 v8.1 已验证代码，未改一行
## v8.1（2026-11-12）—— 对抗性审查后的修复

> ⚠️ **必读**：v8.0 为"重跑不重启 vsdd"引入的 `$script:ConfigTouched` 门控是错的——两个独立审查员各自沙箱复现出同一个 blocker。教训写在下面。

### blocker / high（已修）

| # | v8.0 缺陷 | 实测/证据 | v8.1 改法 |
|---|---|---|---|
| 1 | **漏置位 → 修了配置却不重启**：`ConfigTouched` 只在 4 处赋值，而 `sshd_config` 有 6 个写盘点（Match 块注释、PasswordAuthentication 回滚两处没置位）→ 磁盘改了、运行中进程还用旧配置。最坏实例正是平台事实 3 那个 0xc0000005 崩溃路径：该崩溃发生在**鉴权期**，所以服务恰好是 `Running`，修复完全空转 | 两名审查员各自在 `%TEMP%` 沙箱用原样代码块复现：`PS7/5.1 均 [FAIL] ConfigTouched=False`；自带 selftest 14/14 通过但**没有一条断言碰门控** | 放弃"我写没写字节"这种判据，改为**配置指纹标记**：`Get-SshdStateSignature` 算 `sha256(sshd_config) + 每把主机密钥的 sha256`，重启成功后写入 `%ProgramData%\setup-ssh\applied.sig`；下次运行对不上就重启。任何来源的漂移（本脚本写了没重启 / 人工改过 / 异机拷来）都会自动纠正 |
| 2 | **ACL 假成功（最严重）**：`Ensure-SshDataAcls` 用 `icacls /remove:g\|:d "*SID"` 逐条摘 ACE，而**孤儿 SID（异机/域/已删账号）上 icacls 恒 exit 1332 摘不掉**——而那正是"从别的机器拷贝主机密钥"这个本源场景。函数却照样计入 `$fixed`、打印"已规范化"、每次重跑都重写+重启 | 审查员沙箱实验 + 我方独立复核：`icacls <f> /remove:g '*S-1-5-21-9-9-9-9-500'` → exit 1332、ACE 不变；`/reset` 才清 | 改用 `.NET` 精确重建 DACL：`SetAccessRuleProtection($true,$false)`（断继承**且不保留副本**）+ 只加两条白名单 ACE。**并且回读验收**：`Test-PrivateKeyAclCompliant` 要求 ACE 集合**恰好**为 `{SYSTEM, Administrators}` 且 owner 也在内，不过就 `Write-Err` 点名，绝不谎报 |
| 3 | **`/setowner` 失败被吞**，且从不回读 owner → 假成功 + 永远非幂等（每次重跑都 3 条命令 + 重启） | 审查员：非提权 `/setowner` exit 5/1307；4 连跑每次都是 `fixed=1/ConfigTouched=True` | owner 单独用 `Set-ObjectOwner`（icacls 只动 owner，不碰 DACL）并回读比对；**不再把 SetOwner 混进 `Set-Acl`**——Set-Acl 是原子的，混进去会因 owner 失败导致连 DACL 都没改（已实测 `The security identifier is not allowed to be the owner of this object`） |
| 4 | **`Set-SshUserFileAcl` 无返回值/无校验**：账号名解析失败时（域账号/机器改名）`/inheritance:r` 已生效、`grant:r` 失败 → `.ssh` DACL 留空 → **用户自己被锁在自己的 `.ssh` 外面**，调用方还打印"已写入…" | 审查员：`DESKTOP-NOSUCH\ghost` → exit 1332 + 空 DACL，随后 `ReadAllText(authorized_keys)` → Access denied | 授予对象改用 **SID**（先用 `Get-LocalUser`，退 `NTAccount.Translate`），拿不到就 `return $false` 不碰 ACL；改走 `Set-AclExact` + 三 SID 回读；`Add-PublicKeyToUser` 只在返回 `$true` 时才报成功 |
| 5 | **`-Encoding ascii` 把脚本自己写的中文打成 `?`** | 生产物证：本机 `C:\ProgramData\ssh\sshd_config` 里真的是 `# ???????` | 新增 `Get-TextFileEncoding`（BOM 探测 → 严格 UTF-8 试解码 → 回退 ANSI），读写都按文件自己编码；**新生成的配置注释一律 ASCII**（配置是字节文件，不该依赖任何编码转换） |
| 6 | **`Get-Content` 省略 `-Encoding`**：5.1 按 ANSI936、7 按 UTF-8 → 同一份 GBK 配置重写后 5.1 出 65B、7 出 75B，"没变就不写"的幂等只在单宿主成立 | 审查员双宿主实测字节数 | 同上，读写同一编码，跨宿主产出一致（selftest 断言：改后二次调用返回 `$false` 且 SHA256 不变） |
| 7 | **口令明文进日志**：`Log "forward args for reboot-resume: [...]"` 把 `-SshUserPassword` / `-CreateUser user:pass` / `-AdminPassword` 写进 `%TEMP%\setup-ssh-*.log`（与 v7.1【9】矛盾） | 审查员定位 v8.0:951 | 日志用脱敏副本（`<已隐去>`）；续跑任务仍用真实值 |

### medium / low（已修）

- **端口占用预检被改窄**：v8 只在"sshd 没在跑"时才查，恰好漏掉**换端口**场景（旧 sshd 在跑、新端口被别人占）。改回无条件查，且不再用 `-State Listen` 过滤（部分环境该字段为空会假阴性）。
- **`sshd -t` 排在 ACL 修复之前**：全部主机密钥读不到时，`sshd -t` 先失败并被报成"语法校验失败"+`exit 1`，ACL 修复永远执行不到。现 ACL 规范化前置；`sshd -t` 失败按输出分流（`Bad permissions`/`UNPROTECTED`/`Unable to load host key`/`no hostkeys` → 归为**权限问题**并直接打印被点名的 SID）。
- **`Get-PrivateKeyCipher` 把"读不到"与"不是 OPENSSH 格式"混为一谈**：新增 `'unreadable'` 返回值，4 个调用点全部区分处理——**读不到绝不改名/删除**（否则会干掉还能用的主机密钥）。
- **私钥 ACL 收紧无校验**：授权失败会留空 DACL（连属主都读不了），却照样打印"已收紧"。改用 `Set-AclExact` + 回读，失败明确报错。
- **第 7 步 icacls 未合并**（v8.0 CHANGELOG 谎称已合并）：现真正改调 `Set-SshUserFileAcl`。
- **`Add-LocalGroupMember -SilentlyContinue` + 无条件报"已加入"**：改 `-ErrorAction Stop` + try/catch，失败如实告警。
- **`Test-TcpPort` 超时路径泄漏句柄**（实测 30 次超时精确泄漏 30 个）：finally 里关 `AsyncWaitHandle`。
- **步骤 8 自检失败仍 `exit 0`**：新增 `$script:VerifyFailed`，失败 → `exit 1`（.bat 随之报错，不再假报成功）。
- **日志横幅仍写 v7.4**：已改 v8.1。
- **`$ForwardArgs` 尾部反斜杠吃掉闭合引号**（`-PackagePath "D:\pkg\"` → 收到 `D:\pkg"`）：值尾补一个反斜杠。

### 两个自己踩的坑（写下来防重踏）

1. **双引号里的 `$var:` 陷阱**：`"*$userSid:(OI)(CI)F"` 被当成**驱动器限定变量** `$userSid:` → 整个文件解析失败（"':' 后没有有效的变量名称字符"）。必须写 `"*${userSid}:(OI)(CI)F"`。
2. **`Set-Acl` 是原子的**：把 `SetOwner` 和 DACL 写在同一个 `FileSecurity` 里，owner 没权限时**整个 Set-Acl 失败，连 DACL 都没落下**——表现出来就像"修了但没生效"。改 DACL 与改 owner 必须分两步。

### 验证（全部实跑）

- 语法解析：PS 5.1 + PS 7 双宿主 OK；引号平衡扫描 0 异常。
- `_test\v8-selftest.ps1`：**22 项 × 双宿主 全部通过**。新增的关键回归断言：
  - `AclFix-exact-two-aces`：带孤儿 SID 的密钥文件经修复后，ACE 集合必须**恰好**是 `[S-1-5-18, S-1-5-32-544]`（这条直接锁死 blocker 2）。
  - `AclFix-reports-when-unfixable`：非提权下 owner 改不动时，必须**如实报不可修**而不是假报成功。
  - `Encoding-preserve-ansi-cjk` / `-utf8bom`：GBK 中文不被写成 `?`、BOM 保留、二次调用幂等且哈希不变。
  - `SetUserAcl-badname-safe`：账号解析失败时返回 `$false` 且**不锁死目录**。
  - `RestartNeeded-signature-marker`：无标记 / 标记匹配 / 内容变 / 重打标记 四种情形。
- 端到端（管理员 + Windows PowerShell 5.1，与 .bat 同路径）：首跑 7.2s（补写标记、重启一次）→ 二跑 5.2s 且打印 `sshd 已在运行且已加载当前配置，保持不变`，密钥登录自检通过，exit 0。

### 明确未改（都是有意保留）

- **`InstallPending` 粘性且短路整条降级链**（含 `-PreferOffline`）：审查员报了 high。不改的理由：组件已由 CBS 暂存时，往 `System32\OpenSSH` 硬塞一份自己拷的文件会与 CBS 待提交事务抢同一目录，后续可能互相覆盖或让 CBS 失败。"先重启让它落地" 是更安全的选择；防死循环已有（续跑仍 InstallPending 就停）。
- **`setup-ssh.bat` 的 `%*` 拼进 `-Command "..."`**：含 `'`/`"`/`&` 时理论上可越界。属 v1 起就有的实现，未改；如需彻底解决应改为写参数文件而非命令行透传。
- **`-AddSshUser` 重跑会把口令重置回默认 `ssh`**：v4 起就是"默认值即重置"的语义，属设计选择；已在 CHANGELOG 标注风险，未改默认行为（改它会影响 `创建SSH账号.cmd` 的既有预期）。

---

## v8.0（2026-11-12）—— 结构调整 + 实证缺陷修复

本机（Win11 build 28120，OpenSSH_for_Windows_9.5p2）实测：v7.4 与 v8.0 均 8 步全绿、
密钥登录自检通过；v8 全程 5.8s / v7.4 7.2s，且 v8 重跑不再重启 sshd。

### 结构
* 文件头 265 行版本流水账搬到本文件（那是变更史，不是使用说明），头注释只留当前行为 +
  四条平台事实 + 参数说明。setup-ssh.ps1 从 1949 行降到约 1930 行，但可读性显著提升。
* 5 个内联在主流程中间的函数（`Set-SshdPort`、`Get-PlainText`、`Get-RandomPassword`、
  `Get-Password`、`Get-UsableAccounts`）提到文件顶部函数区，主流程只剩步骤。
* 新增 `#region` 分段；删除从未被调用的 `Write-Step`。

### 缺陷修复（每条都有实测依据）
1. **`Get-UsableAccounts` 是死代码**：原实现用正则从 `net user` 多列文本里找
   `Active/Passive/没有任何密码`，本机实测 **0 命中**（`net user` 无参数时只输出 3 列并排的
   用户名，根本没有状态列），所以"系统账号"从来没有打印过。改用 `Get-LocalUser` +
   按 SID `S-1-5-32-544` 取管理员组成员，输出 `账号 / 启用状态 / 是否管理员`，不受系统语言影响。
2. **幂等重跑会重启 sshd**：原实现无条件 `Restart-Service -Force`，会把正在用的 SSH 会话打断。
   现在跟踪 `$script:ConfigTouched`（端口/主机密钥/ACL 真的变了才算），未改动时只打印
   "sshd 已在运行且本次未改动配置，保持不变"。
3. **每次重跑都白写一份 sshd_config 备份**：`Set-SshdPort` 现在先比对内容，未变化直接返回，
   不备份、不写盘、不触发重启。
4. **`Port` 插入位置的边界 bug**：原实现只在 `Match` 块行号 > 0 时插到它前面；若配置文件
   第一行就是 `Match`，`Port` 会被追加到文件末尾 —— 那样它落进 Match 块、成为条件指令而失效。
   现在显式处理 index 0（插到最顶部）。
5. **`Get-NetTCPConnection -State Listen` 会假阴性**：本机实测 sshd 正常监听 22，但该查询
   拿到的 `State` 为空、过滤后 0 条 —— v7.4 因此打印过自相矛盾的
   "未检测到端口 22 监听" + "TCP 回环连接成功"。端口可达性改用直接 TCP 连接判定，
   并轮询等待（最多 10s）取代盲等 2s。
6. **`Test-NetConnection` 太慢**：实测单次 1.2–2.0 秒（要加载 NetTCPIP 模块）。
   换成 `TcpClient.BeginConnect`，毫秒级且不依赖模块。
7. **主机密钥指纹写死 ed25519**：密钥集不含 ed25519 时什么都不显示。改为列出全部
   `ssh_host_*_key.pub` 的指纹；并且**只接受真正的指纹行**（`<bits> <fingerprint> ...`），
   绝不能把 ssh-keygen 的报错（非提权时是 `Permission denied`）当指纹打印出去。
8. **`-CreateUser` / 交互建号用的是硬编码组名 `'Administrators'`**，非英文系统会加组失败
   （v6 只修了 `-AddSshUser` 分支）。统一改走 `Get-AdminGroupName`（按 SID 解析）。
9. **主机私钥 ACL 规范化不摘 deny ACE**：原实现只 `/remove:g`，白名单 SID 上若存在 Deny
   ACE 会残留，SYSTEM 依旧被拒载。现在对白名单外 SID 同时 `/remove:g` + `/remove:d`，
   对白名单内的 deny ACE 也摘掉。
10. **口令重复打印**：`-AddSshUser` 非交互时口令在"连接信息"和页脚各打印一次。
    加 `$script:PasswordShown` 去重。
11. 杂项：`sc.exe create sshd` 三段重复代码合并为 `Register-SshdService`；
    `.ssh`/`authorized_keys` 两处重复的 5 行 icacls 合并为 `Set-SshUserFileAcl`；
    `-Uninstall` 的 `C:\ProgramData` 硬编码改为 `$env:ProgramData`；
    `-Preflight` 中 ssh.exe 查不到时显示"缺失"而不是空；
    启动失败诊断里 `$dbg.ExitCode` 做了空值保护；权限提示里的字符串拼接改成 `-f` 格式化。

### 验证方式
* AST 语法解析（PS 5.1 / PS 7 双宿主）：通过。
* `_test\v8-selftest.ps1`：按名提取 15 个函数单测 14 项，**双宿主各 14/14 通过**
  （Port 插入边界、幂等不写盘、空口令密钥 cipher=none、加密密钥/PEM 识别、备份轮转、
  账号列表、TCP 判定、指纹格式等）。
* 端到端（管理员、经 Windows PowerShell 5.1，与 .bat 实际路径一致）：
  v7.4 与 v8.0 都 8 步全绿、`密钥登录自检通过`、exit 0。

### 未改动（有意保留）
* 五级安装降级链（能力 → DISM → 离线包 → winget → GitHub）：都是实测踩过坑才加的路径，
  DISM 与 Add-WindowsCapability 虽然同源，但前者在 WU 被墙/WSUS 异常时仍有独立价值。
* 失败诊断段（SCM/OpenSSH/App 日志 + 管理员探针 + SYSTEM 探针）：这是"服务秒退无日志"时
  唯一的信息来源，不能省。
* `Match` 块注释、`administrators_authorized_keys` 清理、profile 预建顺序：全部是实证结论。

---

# 历史记录（v7.4 及更早，原样保留自 setup-ssh.ps1 文件头）
=== v7.4 修复（2026-10-16，本机实证复现：主机密钥 ACL/owner 的"服务必挂"根因）===
【1】根因（本机 15:44-15:46 用 SYSTEM 身份探针逐步实证）：sshd 对主机私钥的
    UNPROTECTED PRIVATE KEY FILE 检查有两条硬性要求：
    a) ACL 只能含 {SYSTEM, Administrators} —— ssh-keygen 以管理员账号运行会残留
       创建者用户 ACE，服务以 SYSTEM 运行时即属 "others" → "too open"；
    b) 文件 OWNER 也必须是 SYSTEM 或 Administrators —— 实证：ACL 清干净但 owner
       仍是创建者用户时依旧被拒，/setowner 后立即通过。
    管理员跑 sshd -t 时白名单含当前用户所以能过 —— 完整解释「sshd -t 过、
    服务起不来(SCM 7034)」。一切由脚本现场生成主机密钥的机器都会命中此坑
    （此前反复出现的「全新系统经常失败」极可能主要就是它）。
【2】修复：主机私钥强制规范化 —— 断继承 + 摘掉白名单外全部 ACE（含创建者用户 /
    Users / Authenticated Users）+ 授予 SYSTEM:F 与 Administrators:F +
    /setowner Administrators。达标机器为无操作；第 3 步与第 6 步各幂等执行。

=== v7.3 修复（2026-10-16，目标机实测反馈：SCM 7034「服务意外停止」无声退出）===
【1】启动失败时新增两级决定性诊断（服务秒退且无事件日志时唯一的信息来源）：
    探针 1：管理员上下文前台运行 `sshd -d -e` 3 秒并捕获输出；
    探针 2：若探针 1 正常，再通过一次性计划任务以 SYSTEM（服务的真实身份）
            运行同一探针，输出到 ProgramData\ssh\probe-system.txt ——
            覆盖「管理员能跑、SYSTEM 跑不了」的权限/上下文类故障。
    两级都正常才判定为服务层拦截（安全软件/策略）；另打印 `sc qc sshd`。
【2】修 v7.2 引入的瑕疵：Ensure-SshDataAcls 返回值泄漏到控制台（步骤 3/6 出现多余的 0）。

=== v7.2 修复（2026-10-16，目标机实测反馈：sshd 服务启动失败专项）===
【1】第 6 步启动失败时自动收集诊断：服务控制管理器(SCM)事件、OpenSSH/Operational
    日志、Application 崩溃记录、sshd.log 末尾，并自动重试一次启动；
    RebootPending 时给出「先重启再重跑」的明确提示。此前失败只能靠人工翻事件日志。
【2】新增 Ensure-SshDataAcls（第 3、6 步调用）：数据目录 / sshd_config / 主机密钥
    对 SYSTEM 与 Administrators 的可读性自动检查并补齐（仅缺时补，幂等）。
    sshd 服务以 SYSTEM 运行；从其它机器拷贝的密钥常缺 SYSTEM ACL ——
    典型症状正是「sshd -t 以管理员身份通过、服务却启动失败」。
【3】启动前端口占用预检：端口被其它进程占用时点名 PID/进程名（sshd 绑定失败
    同样表现为服务起不来）。

=== v7.1 修复（2026-10-16 对抗性审查后的加固；三路独立审查 + 本机双宿主复现）===
【1】修复 v7 引入的命令注入/`%` 二次展开面：New-EmptyPassphraseKey 首选路径
    从「cmd.exe /c 拼命令行」改为「Start-Process 直拉 ssh-keygen」（不经 shell）。
    实测复现：cmd 对路径/注释里的 % 会再展开一次（%USERNAME% 等被替换；若某环境
    变量值含 " 与 & 即可越出引号执行命令——审查用 marker 文件双宿主复现成功）。
    Start-Process 只做 CRT 参数解析：% 保持字面、& | ^ 无解析；并拒绝含 " 的
    路径/注释（真实输入不可能出现）。三个写法回退与 cipher 校验保留。
【2】生成校验升级：每次尝试要求「退出码=0 + 私钥 cipher=none + .pub 已存在」
    三项全过（原实现 .pub 写入失败可被静默吞掉，私钥被锁场景会假报成功）。
【3】主机密钥自愈扩展：加密的旧式 PEM（Proc-Type: 4,ENCRYPTED / DEK-Info）
    同样被 sshd 拒载，现一并识别并改名重生成；未加密 PEM 仍保守跳过。
【4】自愈改名加随机后缀（同秒重入撞名时 Rename-Item 会抛错并走到兜底删除）。
【5】离线负载加固：自动探测到的负载先校验 sshd.exe 的 Microsoft Authenticode
    签名（显式 -PackagePath 视为已人工确认）；注册后复核 sshd 服务、补建
    ssh-agent 服务、成功后清理临时解压目录；sc.exe 改免内嵌引号写法；
    zip 内含多架构时优先 Win64；-PackagePath 无效时明确告警。
【6】-PreferOffline 不再抢先于「组件已暂存待重启（InstallPending）」的处置。
【7】-ClientOnly 不再绕过 -Uninstall 的管理员门禁；卸载流程复核删除结果，
    不再无条件打印成功。
【8】-RebootNow 注册的续跑任务现在原样透传本次参数（原实现只带
    -ResumeAfterReboot，-Port/-AddSshUser 等重启后全部丢失）。
【9】-AddSshUser 弱口令告警不再把口令明文写进日志文件（审查确认日志会落盘）。
【10】步骤计数优先级修正：预检/卸载 2 步优先于客户端模式的 4 步判定。

=== v7 修复（2026-10-16，全新系统安装失败专项；在本机 28120 上双宿主实测）===
【1】修复「空口令」密钥生成的宿主差异 —— v6.1 新增的主机密钥补齐用了
    ssh-keygen -N '""'，该写法在 Windows PowerShell 5.1 下是空口令，
    但在 PowerShell 7 下会把两个引号字符本身当口令、生成 AES 加密的密钥：
    sshd 无法加载主机密钥（sshd -t 报 "no hostkeys available -- exiting"），
    全新系统安装必挂在第 4 步 —— 因为 .bat 走 5.1 所以时灵时不灵。
    用户密钥（第 8 步）同理会生成带口令私钥，ssh-add / 密钥自检全挂。
    另一种写法 -N '' 在 5.1 下同样错（空串被吞、下一个参数 -q 被当成口令）。
    现统一走 New-EmptyPassphraseKey()：生成后解析私钥头部校验，失败自动换
    写法重试（三种写法全败才报错）。
    注：v7.1 修复了该函数首选路径 cmd.exe 拼行带来的 % 二次展开/注入面（见 v7.1【1】）。
【2】主机密钥自愈：已存在但带口令的主机密钥（旧版正是在 pwsh7 下生成的）
    会被原「存在即跳过」逻辑永远跳过、永远装不好 —— 现在检测到
    cipher≠none 时改名保留（.broken-<时间戳>）并重新生成；正常密钥不动。
【3】新增本地离线负载降级路径（全新系统常无外网/被墙：WU/DISM 与
    winget/GitHub 全链路都会失败）：脚本目录（或上级目录）放
    OpenSSH-Offline-Bundle.zip / 解出的 payload 目录即可离线完成安装，
    插在 DISM 之后、winget 之前；-PreferOffline 供无网机器直接走离线安装；
    -PackagePath 可显式指定离线包（zip 或目录）。
【4】用户私钥带口令检测：旧版 pwsh7 下生成的现有 id_ed25519/id_rsa 会被
    检出并给出处置指引（不自动重建 —— 该公钥可能已授权到其它服务器，
    重建会更换身份）。
【5】GitHub 离线包解压改到唯一临时目录（原实现扫 TEMP 里所有
    OpenSSH-Win64*，可能命中历史残留目录）。
【6】PS5.1 下对联网路径补 TLS1.2（老系统 .NET 默认协议可能不含 TLS1.2，
    GitHub API / 下载会直接失败）。
【7】步骤计数修正：正常运行实为 8 步（原显示 x/9）、预检/卸载 2 步、
    客户端模式 4 步。

=== v6 修复（专用 SSH 账号 + 若干稳健性修复）===
【1】新增 -AddSshUser：一键创建专用 SSH 登录账号（默认 ssh/ssh，自动加入
    Administrators）。幂等：账号已存在则启用 + 重置密码 + 确认管理员成员。
    可用 -SshUserName / -SshUserPassword 覆盖默认值。
【2】修复 authorized_keys 的两个顺序缺陷（v5 起就存在，都会让第 9 步密钥自检必挂）
    a) 第 4 步写 keys 时账号还没创建（第 6 步才建），$script:UserReady 为空
       → -CreateUser / -AddSshUser 的新账号永远拿不到 authorized_keys；
    b) 密钥对到第 8 步才生成 → 全新机器首次运行，第 4 步公钥还不存在，
       整段写入被静默跳过（老机器有现成密钥所以没暴露）。
    现提取 Add-PublicKeyToUser()：账号创建后立即补写，并在第 8 步密钥就绪后
    为相关用户统一补写（幂等）。
【3】创建带密码账号后自动检查 sshd_config：若 PasswordAuthentication no
    则改回 yes（原文件备份 .bak-pwauth 并明确警告），否则新账号从设计上就无法登录。
【4】弱密码被本机密码策略拒绝时，错误信息附带 net accounts 排查与放宽指引。
【5】防火墙「快速路径」修复顺序依赖：原逻辑只看第一条命中的规则，
    内置规则与自定义规则并存时结果取决于枚举顺序，可能误判或退化到慢速全量比对；
    且仍会枚举全部入站规则。现改为按规则名定向查询（不再全量枚举），
    采用「任一命中规则覆盖当前端口即放行」语义。
【6】管理员组按 SID S-1-5-32-544 解析，避免非中英文系统组名本地化导致加组失败。
【7】修复「新账号公钥登录必然失败」的真正根因（2026-10-12 本机实测定位，两轮定位）
    症状：账号/密码登录全正常，唯独公钥报 "Permission denied (publickey)"（密码
    登录不读文件，所以只有密钥路径暴露问题）。真机链条：
      写公钥时预建了 C:\Users\<user> 目录 → 该账号首次 profiling 时 Windows 认为
      该目录不是有效 profile，改用 C:\Users\<user>.<COMPUTERNAME> 注册为【临时
      profile】（注册表 ProfileList\<SID>\ProfileImagePath，实测 Flags=1）→ sshd 的
      home 与 authorized_keys 查找路径都跟随 ProfileImagePath（session 内
      $env:USERPROFILE 实测 = C:\Users\<user>.<COMPUTERNAME>）→ 写在规范路径的
      公钥永远读不到。
    修复（三处配合）：
      a) 账号创建后立即 Initialize-UserProfile（LogonUser+LoadUserProfile）预建
         标准 profile —— 必须赶在任何目录被预建之前，profile 才会落在规范路径；
      b) Add-PublicKeyToUser 按 ProfileImagePath 解析家目录写公钥 —— 历史账号即使
         profile 已被注册到带 <计算机名> 后缀的路径也能正确工作；
      c) 未注册 profile 时双路径兜底写入。
【8】Add-PublicKeyToUser 内文件写入补 -ErrorAction Stop
    ErrorActionPreference=Continue 下非终止错误会被吞掉、函数假报成功（实测踩到）。
【9】v6.1: 全新安装「缺主机密钥」死锁修复（2026-10-12 目标机实测踩中）
    全新机器 C:\ProgramData\ssh 下还没有任何主机密钥时，第 4 步的
    sshd -t 语法校验会报 "no hostkeys available -- exiting"（退出 1），
    脚本在校验处直接中止 —— 而主机密钥本应在第 7 步服务首次启动时自动生成，
    「先校验、后起服务」的顺序让首次安装必挂。现于校验前主动补齐
    rsa/ecdsa/ed25519 三把默认主机密钥（幂等，已存在即跳过）。
    注：v7 修正了该补齐流程的空口令写法（见 v7【1】）—— 原 -N '""' 写法
    在 PowerShell 7 下会把密钥加密，反成新的全新安装必挂点。

=== v5 修复（在 v4 可用基础上复核脚本自身逻辑，全部有实测依据）===
【1】安装位置不再写死 System32\OpenSSH
    新增 Get-SshdExePath()：依次从「服务注册的 ImagePath」→ System32 →
    Program Files\OpenSSH → ProgramData\OpenSSH 解析实际生效的 sshd.exe。
    原逻辑只认 System32，导致：明明装好且服务在跑，脚本仍判定「未安装」，
    重复折腾甚至误报「需要重启」；winget / 离线包装到 Program Files 后
    也用 System32 的路径判成败 → 永远 False。
【2】安装判定以「磁盘上是否真有可用 sshd.exe」为准，而非 capability 状态
    本机实例：sshd 装在 Program Files 且正常运行，但 capability 因 CBS 卡死
    永远停在 InstallPending，旧逻辑据此误报「需要重启」并拒绝继续。
【3】新增真实密钥登录自检（步骤 9）—— 全脚本最有价值的一步
    TCP 通不等于能登录。本机曾出现 TCP 全绿、公钥鉴权却全挂（根因是
    authorized_keys 缺 SYSTEM/Administrators 读权限）。有了自检，这类问题
    会在安装当场暴露并直接给出修法，而不是留到用户第一次连接时才炸。
【4】写完 sshd_config 立刻 sshd -t 校验语法（本机排查时正是靠它定位问题）
【5】修复 ssh-add 参数错误
    原代码传的是「公钥文件的内容」，而 ssh-add 需要「私钥文件的路径」。
    参数类型都不对且输出被吞，一直静默失败 —— 实测 ssh-add -l 永远为空。
【6】防火墙检测性能：原写法对每条入站规则都调一次 Get-NetFirewallPortFilter
    （N+1 查询），本机实测耗时 21 秒。改为先按规则名精确匹配，命中即秒回。
【7】sshd_config 备份只保留最近 3 份，避免反复运行堆满目录。

=== v4 关键修复 ===
【1】authorized_keys 的 ACL 必须含 SYSTEM + Administrators
    sshd 的鉴权子进程以特权身份读取 authorized_keys，但 Windows 的 SYSTEM
    并不像 Linux root 那样绕过文件 ACL。若 authorized_keys 或 .ssh 目录的 ACL
    只授予用户本人（很多教程的写法），sshd 根本读不到文件，表现为
    "Permission denied (publickey)" —— 即使密钥明明写在文件里。
    正确 ACL：用户本人 + SYSTEM(S-1-5-18) + Administrators(S-1-5-32-544)。
    注意 StrictModes no 无法绕过这一条（它不是常规的 StrictModes 检查）。
【2】不要用 Match Group administrators 块
    本机实测：只要该块匹配到用户，鉴权子进程立即访问冲突崩溃
    （事件日志 Application Error 1000，异常码 0xc0000005），客户端表现为
    "Connection reset by peer"。OpenSSH 9.5.6.2（OS 组件）与 10.0p2
    （官方独立版）均复现，非构建特有。故统一使用用户级 authorized_keys。
    若检测到旧配置里残留该块，会自动注释掉。
【3】.ssh 目录 ACL 不能只给用户
    目录只给用户时，特权子进程连目录都无法穿越，同样读不到密钥文件。

=== v2/v3 累积的修复 ===
  1) 账号检测：v1 用 Get-LocalUser 的 PasswordRequired 判断可用账号，
     而微软账号（MSA）该属性恒为 False，v1 会误判「无可用账号」并直接 exit 1。
     现改用 Get-LocalUser 的 Enabled + net user 解析，并支持 -SkipAccount。
  2) 检测 Component Based Servicing RebootPending（存在时 Add-WindowsCapability
     会失败并报 0x800f0954 / 0x800f081f）。
  3) 识别 InstallPending 状态：组件已下载暂存、只差重启落地，不是失败。
  4) 四级安装降级链：Add-WindowsCapability -> DISM -> winget -> GitHub 离线包。
     winget 正确包 ID 是 Microsoft.OpenSSH.Preview（不是 .Beta）；
     GitHub 资产 tag 形如 10.0.0.0p2-Preview，资产名 OpenSSH-Win64.zip。
  5) 修复 SecureString BSTR 内存泄漏（PtrToStringAuto 后未 FreeBSTR）。
  6) 新增 -ClientOnly / -SkipAccount / -Uninstall / -NoKeygen。
  7) 全程写日志到 %TEMP%，失败时保留现场。
  8) 新增 ssh-agent 客户端服务配置与密钥对生成。
  9) 修复 bat 提权时未转发 %* 导致 -RebootNow 等参数被静默丢弃的问题。
