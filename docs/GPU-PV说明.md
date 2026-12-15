# NVIDIA GPU-PV 说明

## 这是什么

GPU 半虚拟化（GPU-PV）让 Hyper-V 虚拟机使用主机 NVIDIA 显卡的一部分能力，同时保留主机显示和计算能力。它不是 PCIe 整卡直通，也不会把显卡从主机独占出去。

微软架构说明：
<https://learn.microsoft.com/en-us/windows-hardware/drivers/display/gpu-paravirtualization>

## 本项目如何配置

`GpuPercent` 同时用于以下配额：

- VRAM
- Compute
- Encode
- Decode

Hyper-V 使用十亿分比单位，因此 60% 对应 600000000。设为 0 时移除该虚拟机的 GPU 分区适配器。

## 驱动复制逻辑

`Install-GpuDriver.ps1` 不写死驱动目录名，流程是：

1. 从 `Win32_VideoController` 找到当前 NVIDIA 设备、硬件 ID 和驱动版本。
2. 从 `Win32_PnPSignedDriver` 找到设备正在使用的 INF。
3. 用 `Get-WindowsDriver -Online` 查询该 INF 的原始 `DriverStore` 路径。
4. 检查 INF 和 `nvlddmkm.sys` 是否存在。
5. 通过 PowerShell Direct 复制到虚拟机的 `Windows\System32\HostDriverStore\FileRepository`。
6. 校验文件，正常关机再开机，并检查客户机 NVIDIA 设备状态。

仅复制到普通 `DriverStore` 或运行 PnPUtil，并不等同于为 GPU-PV 准备 `HostDriverStore`。本项目使用后者。

## 为什么禁用检查点

GPU-PV 与 Hyper-V 检查点/保存状态存在兼容性限制，因此创建和资源脚本会禁用自动检查点及检查点类型。需要备份时，应在正常关机后备份虚拟硬盘，并自行验证恢复流程。

## 资源释放

真正正常关机后，虚拟机内存分配应归零，NVIDIA 分区的可用资源应恢复。仅关闭 VMConnect、RDP 或控制面板不会关机，也不会释放这些资源。

运行完整验证：

```powershell
.\scripts\Test-ResourceRelease.ps1 -ConfigPath .\config.local.ps1 -FromConfig
```
