# NVIDIA GPU-PV 说明

## 这是什么

GPU 半虚拟化（GPU-PV）让 Hyper-V 虚拟机使用主机 NVIDIA 显卡的一部分能力，同时保留主机显示和计算能力。它不是 PCIe 整卡直通，也不会把显卡从主机独占出去。

微软架构说明：
<https://learn.microsoft.com/en-us/windows-hardware/drivers/display/gpu-paravirtualization>

## 配额单位：VRAM 与其他资源不同

`GpuPercent` 同时用于 VRAM、Compute、Encode、Decode，但单位不能混用：

- **VRAM**：`MaxPartitionVRAM` / `OptimalPartitionVRAM` 使用**字节**，按 `TotalVRAM × GpuPercent / 100` 计算。
- **Compute / Encode / Decode**：使用十亿分比，60% 对应 `600000000`。
- 设为 0 时移除该虚拟机的 GPU 分区适配器。

例如，主机报告 12GiB TotalVRAM、配置 60% 时，VRAM 应为 `7730941132` 字节，其他三类资源配额为 `600000000`。脚本设置后逐项回读 Min/Optimal/Max；属性和环境提供 Current 时还检查 `Current ≤ Max`。

微软参数文档：
<https://learn.microsoft.com/en-us/powershell/module/hyper-v/add-vmgpupartitionadapter?view=windowsserver2022-ps>
<https://learn.microsoft.com/en-us/powershell/module/hyper-v/set-vmgpupartitionadapter?view=windowsserver2025-ps>

**配额正确只证明 Hyper-V 资源配置正确，不证明客户机 NVIDIA 设备健康，也不等于 Code 43 已修复。**

## 驱动检测与复制边界

`Install-GpuDriver.ps1` 不写死驱动目录名，流程是：

1. 从 `Win32_VideoController`、`Win32_PnPSignedDriver` 和 `Get-WindowsDriver -Online` 确定当前 NVIDIA 设备及原始 DriverStore 路径。
2. 检查 INF 和 `nvlddmkm.sys`。
3. **必须再检查同目录 `nvhvv.inf`，且其中声明 `VEN_1414` 与 `DEV_008E`。**缺少或硬件 ID 不匹配时返回 `Blocked`，停止 HostDriverStore 自动复制路线。
4. 支持时通过 PowerShell Direct 复制到临时目录，逐文件校验长度和 SHA256，成功后才替换目标；随后复核 HostDriverStore 文件数、字节数和关键文件哈希。
5. 默认安装入口使用 `-NoRestart`，不自动重启虚拟机；需要关机再开机时必须另外取得用户明确同意。
6. 最终区分 `DriverHealthy`、`PendingRestart` 和 `Blocked`，不会仅凭文件复制成功报告 GPU 已解决。

只读检测需要管理员权限读取 Hyper-V 与 DISM 信息：

```powershell
.\scripts\Install-GpuDriver.ps1 -DetectOnly
```

仅复制到普通 `DriverStore` 或对物理显卡 INF 运行 PnPUtil，并不等同于为 GPU-PV 准备虚拟 GPU 绑定组件。

## 当前 Blocked：官方完整安装包路线尚未实测成功

一次实际 Windows 11 + GeForce 部署中观察到：Guest GPU-PV 设备为 `VEN_1414&DEV_008E`，主机物理显卡 INF 未声明该硬件 ID，驱动目录也缺少 `nvhvv.inf`；修正 VRAM、注册物理 INF、扫描设备和复制驱动文件均未消除 Code 43。

这些证据只说明**该环境缺少可绑定 Hyper-V 虚拟 GPU 的组件**，不能外推为所有消费级 GeForce 驱动都必然缺少同一文件。后续候选路线是在虚拟机内运行 NVIDIA 官方完整安装包，由安装程序检测并安装匹配组件。

该路线尚未取得并完成实测验证，因此当前状态统一为 **Blocked**：

- 不宣称完整安装包必然修复。
- 不把某个 NVIDIA 直链在特定网络返回 403 写成所有网络均无法下载。
- 不使用第三方驱动包绕过官方来源。
- 不在未验证时把状态改成“已解决”。

## 为什么禁用检查点

GPU-PV 与 Hyper-V 检查点/保存状态存在兼容性限制，因此创建和资源脚本会禁用自动检查点及检查点类型。需要备份时，应在正常关机后备份虚拟硬盘，并自行验证恢复流程。

## 资源释放

真正正常关机后，虚拟机内存分配应归零，NVIDIA 分区的可用资源应恢复。仅关闭 VMConnect、RDP 或控制面板不会关机，也不会释放这些资源。

完整电源验证会正常关闭并重新启动虚拟机，必须另行取得用户明确同意：

```powershell
.\scripts\Test-ResourceRelease.ps1 -ConfigPath .\config.local.ps1 -FromConfig
```
