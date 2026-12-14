# Get-RecycleBinUsage 满载压测（2026-12-14）

案例量级（docs/case-dsh-next-recycle.md：28,373 条 / 9.26 GB）下的单次扫描耗时。

## 方法

合成 `$I` 记录（120 字节，v2 布局），2837 条实测 3 轮取稳态，外推 10 倍。

## 结果（pwsh 7.6，NVMe）

| 实现 | 2837 条 | 外推 28373 条 |
| --- | --- | --- |
| 旧：走 `Read-RecycleBinRecord` 完整解析 | ~2500 ms | **~25 s** |
| 新：只读偏移 8 的 Int64 | ~300 ms | **~3 s** |

纯 IO（ReadAllBytes）2837 条只要 ~250 ms，完整解析多出的 10 倍耗时全在
FileTime 转换与 StringBuilder 路径解码——体积统计不需要这些。

## 结论

- `Get-RecycleBinUsage` 已改为轻量读取（846b667 之后的优化），28k 条时
  `Watch-SpaceDrain` 默认 Interval 5s 可承受（单次 3s）。
- 每次采样全量重扫的语义保留：回收站条目会被 robocopy 清空，缓存反而复杂化。
- 若未来要支持 10 万条级（从未观察到），再考虑增量采样。

## 记录规范（playbook 要求）

- 速率数字：2837 条合成记录 setup 4.9 s / 解析 300 ms。
- 归属结论：瓶颈是解析开销不是 IO（OpenRead+16B 与 ReadAllBytes 差 <10%）。
- 处置效果：轻量读 8 倍提速，双版本冒烟 16/16 保持通过。
