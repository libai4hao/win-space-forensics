# 磁盘空间异常排查 playbook

面向「磁盘莫名其妙越来越小」这类问题。核心原则：**先用速率判断要不要动手，再用归属判断该动谁。**

## 第 0 步：先分清是"泄漏"还是"本来就这么大"

| 观察 | 含义 | 下一步 |
| --- | --- | --- |
| 体积稳定、只是历史遗留大文件 | 一次性占用 | 直接清理，不需要取证 |
| 空闲空间持续下降，且与"应用空闲时长"正相关 | 有进程在持续写 | 走第 1 步 |
| 每天固定时段下降 | 定时任务（备份、索引、更新） | 查计划任务与更新日志 |

判断工具：`Watch-SpaceDrain -Seconds 120`。看 `RateGBPerDay` 和 `MinutesUntilFull`。

**经验阈值**：空闲状态下 > 50 MB/分 就值得查；> 500 MB/分 属于紧急，先止血再定位。

## 第 1 步：把增长归属到"位置"

```
$a = Get-SpaceSnapshot -Volume C
Start-Sleep 300
$b = Get-SpaceSnapshot -Volume C
Compare-SpaceSnapshot -Baseline $a -Current $b
```

三处必须分开看，因为指向完全不同的根因：

| 增长位置 | 典型根因 | 取证重点 |
| --- | --- | --- |
| `$Recycle.Bin` | 应用用了"可撤销删除"来清理临时文件 | `Get-RecycleBinDetail` → `Start-DeleteAudit` |
| 应用数据目录（如 `~/.xxx`、`%LOCALAPPDATA%\xxx`） | 日志轮转不设上限、缓存无淘汰 | 该目录内的 `*.log` / `*.jsonl` / `cache` 体积与修改时间 |
| `Windows\Logs`、`SoftwareDistribution\Download`、`WinSxS` | 系统组件、更新残留 | `DISM /Online /Cleanup-Image /AnalyzeComponentStore` |

## 第 2 步：把删除动作归属到进程（回收站类问题的关键）

现象：回收站体积暴涨、条目成千上万、清空后很快回来。

1. `Get-RecycleBinDetail -Volume C -Top 10`
   看 `TopOwners`：如果 80% 以上来自单一目录，说明是某个应用，不是用户误删。
2. `Start-DeleteAudit -Path <该目录> -Seconds 20`（需管理员）
   返回 `ByProcess`：谁在删，一目了然。

**这一步的价值在于排除法**：把"杀毒软件扫描删除""清理工具""删除重定向"这些常见猜测一次性排除掉，避免几小时的无效排查。

### 取证环境里的三个坑

- **SACL 的读写 API 按 PowerShell 版本分叉**：5.1（.NET Framework）用 `DirectoryInfo` 实例方法 `GetAccessControl('Audit')`/`SetAccessControl`；7.x（.NET Core）实例方法**不存在**，必须走 `[IO.FileSystemAclExtensions]::GetAccessControl($di, 'Audit')` 静态扩展（本仓库封装为 `Get-WinsfDirectoryAuditAcl`/`Set-WinsfDirectoryAuditAcl`）。用错版本的话 SACL 静默不生效或直接抛错，审计抓到 0 事件，看起来像"没有进程在删"，其实是取证没挂上。两者都需要 `SeSecurityPrivilege`（提权）。
- **procmon 可能加载不了驱动**（启用内存完整性/驱动签名策略的机器上常见），表现是 PML 文件 0 字节。
- **`wpr -start FileIO` 20 秒就能产出 GB 级 ETL**，`tracerpt` 常转不动；不如 SACL 精准。

## 第 3 步：判断"可撤销删除"还是"永久删除"

`$I` 记录能直接区分：

- 回收站里有 `$I`/`$R` 配对、且原始路径是应用自己的临时文件 → 应用把一次性垃圾当成了"用户可能要恢复"的文件。
- 文件命名带 `~RFxxxx.TMP` → 走了 `ReplaceFile` 的原子替换路径，旧文件被当成备份保留了。
- 回收站里查不到记录、但文件确实消失 → 应用用的是 `unlink`/`rm`，永久删除，正常。

## 第 4 步：处置

| 处置 | 适用 | 代价 |
| --- | --- | --- |
| `Clear-RecycleBinFast` | 立刻回收空间 | 回收站内容不可恢复（对应用临时文件无损失） |
| `Install-RecycleGuard` | 应用不修，长期兜底 | 每 30 分钟检查一次，阈值以上清空 |
| 迁移数据目录到其他卷 | 写入量大且可重定向 | 需要应用支持自定义目录；**不支持时别硬上 junction**（见下） |
| 提 issue / 等修复 | 根因在应用侧 | 需要能复现的证据链 |

### 迁移数据目录的陷阱

用目录 junction 把 `C:\Users\x\.app` 指到 `D:\app-data` 是常见做法，但**有些应用会检测符号链接/junction 并拒绝启动**（表现通常是启动即报错、只剩一个进程）。判断方法：把原目录改回真实目录再启动一次做 A/B。

如果应用拒绝链接，还可以依次尝试：应用自带的数据目录设置 → 环境变量（部分应用支持 `XXX_HOME`）→ 都不行就放弃迁移，改用看门狗。

## 常见同类问题的签名表

| 签名 | 可能原因 |
| --- | --- |
| 回收站条目以万计、`$I` 时间连续、原始路径集中在单一应用目录 | 应用用 IFileOperation 做临时文件清理，未关闭 FOF_ALLOWUNDO |
| 某目录下 `*.log` 单文件超过数百 MB，且没有 `.1/.2` 轮转 | 轮转未启用或失败 |
| `.tmp`/`.tmpdir` 数量与运行时长成正比 | 临时文件写入后未被清理（异常退出残留） |
| 休眠文件 `hiberfil.sys` 与物理内存同量级 | 默认开启休眠 |
| `System Volume Information` 增长 | 卷影副本/还原点占用 |
| `SoftwareDistribution\Download` 反复变大 | 更新反复失败重下 |
| WinSxS 占用大但 AnalyzeComponentStore 显示可回收少 | 正常现象，硬链接计数导致误判 |

## 记录规范

每次排查至少留三样东西，否则下次等于从零开始：

1. 速率数字（含采样窗口）；
2. 归属结论（进程名 + 对象路径样例）；
3. 处置动作与效果（清理前后体积、耗时）。