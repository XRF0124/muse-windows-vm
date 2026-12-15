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

脚本设置后逐项回读 Min/Optimal/Max；属性和环境提供 Current 时还检查 `Current ≤ Max`。配额正确只证明 Hyper-V 资源配置正确，不证明客户机 NVIDIA 设备健康。

## 已实测的 Code 43 根因：MMIO 太小

在一台 Windows 11 主机 + GeForce RTX 5070 Ti Laptop GPU + NVIDIA 621.01（`32.0.16.2101`）环境中，完整驱动目录、53 个 DriverStore 外运行库、`nvtfi.inf` 注册和 `nvlddmkm` 服务均已准备好，但两次重启后仍有：

- NVIDIA 虚拟设备 Code 43；
- `VirtualRender` Stopped；
- `nvidia-smi` 退出码 6，`Failed to initialize NVML: Not Found`。

当时虚拟机的配置为：

| 属性 | 修复前 | 修复后 |
|---|---:|---:|
| `LowMemoryMappedIoSpace` | 134217728（128 MiB） | 3221225472（3 GiB） |
| `HighMemoryMappedIoSpace` | 536870912（512 MiB） | 34896609280（33280 MiB） |
| `GuestControlledCacheTypes` | `false` | `true` |

只调整上述 MMIO/缓存配置并重启后，Code 43 消失，`VirtualRender` 正常运行，`nvidia-smi` 正常输出。**因此本例的决定性根因是 MMIO 太小，不是缺少 `nvhvv.inf`。**该实测结论不能外推为所有 Code 43 都只有一种原因。

`Set-MuseGpuPartition` 和 `Install-GpuDriver.ps1` 已把这三个值串入流程；它们只在虚拟机已关机时设置，并需在启动后回读验收。

## 完整驱动与运行库复制方法

`Install-GpuDriver.ps1` 不写死驱动目录名，也不要求 `nvhvv.inf` 必须存在：

1. 从 `Win32_VideoController`、`Win32_PnPSignedDriver` 和 `Get-WindowsDriver -Online` 确定当前 NVIDIA 设备及原始 DriverStore 路径。
2. 枚举当前驱动目录全部文件，生成相对路径、长度和 SHA256 清单。
3. 通过 `Win32_PNPSignedDriverCIMDataFile` 的 `.Antecedent.DeviceID` 与 `.Dependent.Name` 枚举关联文件，筛出 System32/SysWOW64 中、DriverStore 外的运行库；另外确保 `nvidia-smi.exe` 和 `nvml.dll` 在主机存在时进入清单。
4. 通过 PowerShell Direct 把驱动目录和运行库传到 Guest 暂存区，逐文件核对长度与 SHA256。
5. 将完整驱动目录复制到 `C:\Windows\System32\HostDriverStore\FileRepository\<驱动目录>`，将运行库复制到 Guest 的对应 Windows 相对路径，再次校验哈希。
6. 对暂存的原始 INF 执行 `pnputil /add-driver <INF> /install`，由 PnPUtil 管理系统 DriverStore。**不要直接用 Robocopy 覆盖 DriverStore；实测会在 PNF 文件上遇到拒绝访问。**
7. 若 PnPUtil 后仍无 `nvlddmkm` 服务，按 INF 的内核驱动定义补建注册表项：Type 1、ErrorControl 0、Group `Video`、ImagePath 指向系统 DriverStore 中的 `nvlddmkm.sys`。为满足本项目“重启后服务仍在运行”的验收，Start/StartupType 设为 Automatic。
8. 经用户明确许可后关闭测试虚拟机，设置 MMIO/缓存，再开机并同时验收设备、服务和 `nvidia-smi`。

本次实测参考清单已收入仓库：

- `docs/manifests/nvidia-621.01-driver-manifest.json`：223 个驱动目录文件；
- `docs/manifests/nvidia-621.01-runtime-manifest.json`：53 个 DriverStore 外运行库。

这些清单只对应上述驱动版本。脚本会在实际主机上重新生成清单，不能把参考清单硬套到其他驱动版本。

## 检测与验收

管理员只读检测：

```powershell
.\scripts\Install-GpuDriver.ps1 -DetectOnly
```

仅验收当前 Guest，不复制文件、不修改服务、不重启：

```powershell
.\scripts\Install-GpuDriver.ps1 -VerifyOnly
```

成功必须同时满足：

- NVIDIA 设备 `Status=OK` 且 ProblemCode 为 0；
- `nvlddmkm` 为 `Running`；
- `nvidia-smi.exe` 存在且退出码为 0、能输出 GPU 信息。

本次最终干净重启验收还确认：`nvlddmkm` StartMode 为 Auto，`VirtualRender` 为 Running，MMIO 回读与上表一致。文件复制成功、PnPUtil 返回 0 或单独看到服务存在，都不能替代这些验收。

## 官方完整安装包路线仍为 Blocked

本次成功路线是“主机当前驱动文件 + 关联运行库 + PnPUtil + 服务 + MMIO”，不是 NVIDIA 官方完整安装包路线。官方完整安装包在本项目中的独立安装流程尚未实测成功，仍标记 **Blocked**，不得写成已解决。

## 为什么禁用检查点

GPU-PV 与 Hyper-V 检查点/保存状态存在兼容性限制，因此创建和资源脚本会禁用自动检查点及检查点类型。需要备份时，应在正常关机后备份虚拟硬盘，并自行验证恢复流程。

## 资源释放

真正正常关机后，虚拟机内存分配应归零，NVIDIA 分区的可用资源应恢复。仅关闭 VMConnect、RDP 或控制面板不会关机，也不会释放这些资源。
