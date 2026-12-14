# win-space-forensics

[![Smoke Tests](https://github.com/libai4hao/win-space-forensics/actions/workflows/smoke.yml/badge.svg)](https://github.com/libai4hao/win-space-forensics/actions/workflows/smoke.yml)

Windows 上「磁盘莫名被吃掉」的取证与治理工具包。不猜、不靠经验，用可复现的取证把「谁在吃盘」定位到进程，再给可回滚的处置。

## 为什么需要它

排查磁盘空间时最常见的三种失败：

1. **看一次体积就下结论**。单独一个 9 GB 的数字没有意义，两次快照相减才知道谁在涨。
2. **先怀疑杀毒软件/清理工具**。这类猜测会浪费大量时间，而且通常猜错。
3. **清理完就结束**。没定位到产生者，几小时后原样长回来——本次真实案例里，清空到 0.10 GB 后两小时内又回到 9.26 GB。

这个工具包把「快照 → 差分 → 归属 → 处置 → 看门狗」固化成命令，避免每次重新发明流程。

## 核心思路

```
Get-SpaceSnapshot          采集基线（卷 / 回收站 / 热点目录）
        ↓
Watch-SpaceDrain           量化速率（MB/分、GB/天、多久耗尽）
        ↓
Get-RecycleBinDetail       解析 $I 记录：谁扔的、扔了什么、什么时候扔的
        ↓
Start-DeleteAudit          SACL + 4663：把删除动作归属到具体进程
        ↓
Clear-RecycleBinFast       止血（比 Clear-RecycleBin 快一到两个数量级）
Install-RecycleGuard       看门狗：超阈值自动清空，防止再次灌满
        ↓
Invoke-SpaceDiagnosis      一键跑完上面全流程并产出 Markdown 报告
```

## 快速开始

```powershell
Import-Module .\src\WinSpaceForensics\WinSpaceForensics.psd1 -Force

# 一键诊断（推荐入口）
Invoke-SpaceDiagnosis -Volume C -Seconds 90 -ReportPath .\report.md

# 需要确定"是哪个进程在删"时，加取证（需管理员）
Invoke-SpaceDiagnosis -Volume C -Seconds 60 -AuditPath "$env:USERPROFILE\.某应用数据目录" -ReportPath .\report.md
```

分步用：

```powershell
$a = Get-SpaceSnapshot -Volume C
Start-Sleep 300
$b = Get-SpaceSnapshot -Volume C
Compare-SpaceSnapshot -Baseline $a -Current $b

Watch-SpaceDrain -Seconds 120 -Volume C -IncludeProcessIO
Get-RecycleBinDetail -Volume C -Top 10

# 止血与防护
Clear-RecycleBinFast -Volume C            # 需 -Confirm:$false 才不询问
Install-RecycleGuard -Volume C -ThresholdGB 4 -IntervalMinutes 30
```

## 命令一览

| 命令 | 作用 | 需要管理员 |
| --- | --- | --- |
| `Get-SpaceSnapshot` | 采集卷容量、回收站体积、热点目录体积 | 否 |
| `Compare-SpaceSnapshot` | 两份快照相减，按增长排序 | 否 |
| `Watch-SpaceDrain` | 采样速率、预计耗尽时间、进程写入 IO Top | 否 |
| `Get-RecycleBinDetail` | 解析 `$I` 记录并聚合归属 | 否 |
| `Clear-RecycleBinFast` | robocopy 空目录 `/MIR` 快速清空 | 否 |
| `Start-DeleteAudit` | SACL + 4663 取证，**自动回滚** | 是 |
| `Install-RecycleGuard` | 安装/卸载回收站看门狗计划任务 | 否 |
| `Invoke-SpaceDiagnosis` | 编排全流程，输出 Markdown 报告 | 视参数 |

## 设计约束

- **只读优先**：除 `Clear-RecycleBinFast`、`Install-RecycleGuard` 外全部只读；这两个都支持 `-WhatIf`。
- **可回滚**：`Start-DeleteAudit` 用 `auditpol /backup` 备份策略、用 `RemoveAuditRuleSpecific` 精确撤规则，`finally` 里无条件还原，中途失败也不会留下审计残留。
- **不做启发式猜测**：结论来自规则（`R1-RecycleInflow`、`R2-Exhaustion`、`R3-Hotspot`、`R4-SingleOwner`、`R5-DeleteAttribution`），报告里写明触发的是哪条规则。
- **路径不硬编码**：所有路径来自参数或环境变量，可直接在别人机器上跑。

## 目录结构

```
src/WinSpaceForensics/
  Public/            对外命令
  Private/Helpers.ps1  $I 解析、robocopy 体积统计等底层工具
  WinSpaceForensics.psd1 / .psm1
docs/
  diagnosis-playbook.md   症状 → 假设 → 取证 → 处置 的通用playbook
  case-dsh-next-recycle.md  真实案例（脱敏）：桌面壳把临时文件删进回收站
tests/Smoke.Tests.ps1    不依赖 Pester 的冒烟测试，5.1 与 7 双跑
```

## 测试

```powershell
pwsh -File .\tests\Smoke.Tests.ps1 -SkipAudit            # PowerShell 7
powershell -File .\tests\Smoke.Tests.ps1 -SkipAudit      # Windows PowerShell 5.1
```

含审计自检的完整测试需要在**提权**的 PowerShell 里跑（否则自动跳过）：会验证 SACL 是否被正确回滚。

## 兼容性

- Windows 10 1809+ / Windows 11，PowerShell 5.1 与 7.x 双跑通过。
- 脚本文件统一 UTF-8 **带 BOM**：PowerShell 5.1 对无 BOM 的 UTF-8 按 ANSI 解析，中文会破坏语法（这一点在 5.1 上会以 `InvalidManifest` / 字符串未终止的形式报错，很隐蔽）。
- 依赖系统自带 `robocopy`、`auditpol`；不需要额外安装。

## 已知局限

- 回收站体积与条目数按 **当前用户 SID** 的 `$I` 记录统计（声明大小求和）；其他账户的回收站子目录需要提权才能读，不在本工具视野内。提权排查多用户堆积时需手动检查 `$Recycle.Bin` 下其他 SID 目录。
- `Start-DeleteAudit` 依赖安全日志的 4663 事件，若安全日志被策略关闭或写满，会拿到 0 事件。SACL 读写需要 `SeSecurityPrivilege`（提权即有）；其 API 在 PowerShell 5.1 与 7.x 上不同，模块内已做双版本适配（见 `Helpers.ps1` 的 `Get-WinsfDirectoryAuditAcl`）。
- `Watch-SpaceDrain -IncludeProcessIO` 依赖 `Win32_PerfFormattedData_PerfProc_Process`，部分精简系统上该性能类不可用，取不到时自动跳过。
- 回收站配额（`BitBucket\Volume\{GUID}\MaxCapacity`）未必被某些应用的删除路径遵守——不要指望调小配额就能兜住，看门狗才是可靠兜底。
- procmon 在启用内存完整性的机器上可能加载不了驱动；`wpr -start FileIO` 会产生超大 ETL 且 tracerpt 常转不动。SACL 路线在这些环境里更可靠。

## 许可

MIT