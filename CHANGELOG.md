# 更新记录

本项目按部署实测持续迭代；所有真实密码、Tailscale 地址、NAT 地址和私人报告只保存在仓库外，不写入本仓库。

## 文档细节校正

- 修正 `docs/硬件要求.md` 中重复的停止条件条目。
- 去掉 `docs/故障排查.md` 对仓库中不存在的 `Test-MuseInstallFlow.ps1` 的引用。
- README 与故障排查中的 GitHub 网络说明改为当前状态：仓库暂无 Releases，使用可信代理时核对提交号和文件哈希。

## 文档去品牌化 — 仓库只讲部署与连接

- `README.md` 去掉具体第三方应用名称，改为统一表述“不安装任何第三方应用软件”；删除与连接无关的社交软件风控提示段。
- 部署提示词改为“不要安装任何第三方应用软件”，连接提示词保持不变。
- 新增“常见问题”入口，指向 `docs/故障排查.md`。

## 18b5ef9 — Tailscale 登录链接阶段

- 新增 `install.ps1 -Stage TailscaleLink`：客户机 Tailscale 为 `NeedsLogin` 时触发 `tailscale login` 并返回官方 `AuthURL`，供部署 AI 原样发到聊天页面。
- 使用者本人点开链接登录同一个 Tailscale 私有网络；部署 AI 不代替登录、不索要密码或验证码。
- `README.md` 与 `docs/故障排查.md` 补充“把登录链接发到聊天页面”的完整步骤；链接过期可重新执行 `-Stage TailscaleLink`。
- 使用者回复“登录好了”后仍用 `install.ps1 -Stage ResumeAfterTailscale` 回读 `Connected` 与 `100.x.x.x`，再生成交接话术。

## 58396bf — 真实部署问题修复与空密码模式

- **Blank 模式空密码**：不再擅自生成随机强密码；`muse` 保持空密码并同步自动登录，`LimitBlankPasswordUse=0` 仅配合私有 NAT / Tailscale 防火墙使用。显式填写 `$GuestPassword` 或改用 Manual 才会设置密码。
- **空密码登录处理**：新增 `New-MuseInitialGuestCredential`，修复 PowerShell 5.1 拒绝 `ConvertTo-SecureString -String ''` 的问题；`ResumeAfterTailscale` 复用该函数。
- **交接话术**：空密码时明确写“密码为空（登录时直接回车）”，密码信息仍单独保存在私人凭据文件；更新 `prompts/muse-connect-one-line.txt`、`docs/muse-setup.md`。
- **UEFI 启动失败**：重打包 ISO 优先使用 `efisys_noprompt.bin`，避免无人值守时卡在“按任意键”。
- **安装停在产品密钥页**：`autounattend.xml` 补默认公开 KMS 客户端安装密钥，可用 `$WindowsProductKey` 覆盖（仅通过安装界面，不代表激活）。
- **安装停在分区选择 / C 盘 RAW**：移除 GPT/UEFI 无效的 `<Active>true</Active>`；安装版本改用 `/IMAGE/INDEX` 选择。
- **oscdimg 输出污染 JSON**：用 `Start-Process` 分离 stdout/stderr。
- **缺少函数报错**：补 `Convert-MuseSecureString` 并加入离线回归。
- **静态 IP 配置断开 PowerShell Direct**：改为先添加新 IPv4 再删除旧地址，先清理旧默认路由再添加新网关。
- **文档**：`docs/故障排查.md` 记录上述全部真实部署问题与修复；README、配置模板同步说明。

## 1586b2d — 部署流程补强

- Tailscale 仅在服务运行、`BackendState=Running`、`Self.Online=true` 且读到 `100.x.x.x` 时才判定 Connected；未登录保持未完成，不复用旧地址。
- CPU / 内存 / 存储 / GPU 配置同步写入控制面板运行时 `resources.json`。
- 增加私有 NAT 网段不一致时的写操作前阻断。
- README 补充 ADK 自动无人值守与 Manual 手动安装两条路线。

## a372e23 — 基线版本

- 一句话部署骨架：Hyper-V 检查、虚拟机创建、Unattend Windows 安装、GPU-PV、控制面板“虚拟机”入口、Tailscale + RDP 防火墙、仓库外私人报告。
- GPU-PV 采用完整驱动目录 + 关联运行库 + PnPUtil + `nvlddmkm` 自动服务 + 3GiB/33280MiB MMIO + `GuestControlledCacheTypes`。
- 官方完整 NVIDIA 安装包路线仍标记为未验证（Blocked）。