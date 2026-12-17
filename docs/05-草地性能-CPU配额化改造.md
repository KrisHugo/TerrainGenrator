# 草地性能：CPU 配额化改造

> **主题**：从逐株伯努利拒绝到 CoverageField 解析配额的完整 CPU 改造链，含被证伪结论的纠错记录。
>
> **涵盖原文**：原《现状梳理》§10.7~10.10(A1/A2/B1/B2)、§11 CoverageField、§12 格系映射与失效清单、§13 解析配额、§15 S0 归因与回收。
>
> **原始完整版**：[地形生成器_现状梳理与优化目标清单.md](archive/地形生成器_现状梳理与优化目标清单_原始完整版.md)
>
> **导航**：[← 上一篇](04-草地性能-问题诊断与投入反思.md) · [索引](README.md) · [下一篇 →](06-草地性能-带宽瓶颈与GPU重构.md)

---

## 10.7 A1+A2 实施结果（已提交）

- **A1 上传轮转**：`_apply_budget()` 改为逐帧只处理一档、单档吃满 3500µs 预算，游标 `_upload_tier` 每帧前进一档。这样 tier1/2/3 不再饿死，同时每帧只让**一块** MultiMesh 缓冲变脏。
  - 试过“每帧四档各分 1/4 预算”：四档都上传了，但 p95 从 ~128ms 涨到 ~200ms；原因是四块按 cap 预分配的大缓冲同帧重传。已改为轮转方案。
  - 对照实验：仅去重、保留旧顺序上传时 p95 114ms；轮转方案 p95 116ms，确认帧时已回到基线范围。
- **A2 脏槽位去重**：新增每档 `_dirty_set`，`_mark_dirty()` 保证同一槽位一周期只入队一次；上传后从集合移除，队列清空时同步清集合；`_reset_cache()` 一并重置。未改密度、容量或预算参数。
- **验证**：
  - 诊断：队列从 200 万级降到收尾 <2 万；唯一槽位数等于队列长度；四档均有上传（一次采样 t0 874k / t1 989k / t2 904k / t3 252k）；合并当帧前方 15 点采样缺草 **0/15**。
  - 重建本身仍中位 ~1.69s / 前进 ~60m，未变——这部分属于 B1/B2。
  - `perf_spike`：365 帧、跨格 24 次、平均 34.02ms、p50 17.00ms、p95 116.15ms、跨格帧平均 111.61ms（非跨格 p95 108.50ms）；改动前对照 336 帧、平均 32.63ms、p50 17.65ms、p95 128.10ms、跨格 63.53ms。p50/p95 改善，跨格帧仍有抬升，需 B1/B2 继续处理。无 GPU/脚本/着色器错误。
  - 回归：P9 `27/27 fail=0`、P2 `fail=0`、P1-2 `6/6 fail=0`、P8 `0 failures`、`verify_gpu_bake fail=0`，密度与确定性不变。
- **当时未做**：A3 上传优先级（近档/视锥内优先）、B1 拆 64m 全量重建、B2 滑动高度格、C 预取/剔除解耦、D merge 分帧。B1/B2 已在 10.9 完成。

## 10.8 调试 HUD 渲染统计（本轮新增）

- `scripts/Main.gd`：左上角 `Status` 增加一行 `渲染: FPS / ms | Draw | 三角面 | 对象 | 显存`，数据来自 `Performance.TIME_FPS`、`RENDER_TOTAL_DRAW_CALLS_IN_FRAME`、`RENDER_TOTAL_PRIMITIVES_IN_FRAME`、`RENDER_TOTAL_OBJECTS_IN_FRAME`、`RENDER_VIDEO_MEM_USED`，沿用 0.2s HUD 刷新节流。
- `Main.tscn`：`Status` 宽度 960→1120、高度 58→84，容纳新增行；`Help` 位置不变。
- 显示模式实测：`75.0 FPS / 13.3 ms | Draw 130 | 三角面 90.4K | 对象 390 | 显存 217.8 MiB`。
- 说明：`RENDER_TOTAL_PRIMITIVES_IN_FRAME` 在 Forward+ 下即本帧三角形/图元数；Compatibility 后端可能拿不到这些计数，项目当前为 Vulkan Forward+。

## 10.9 B1+B2 实施结果（本轮）

- **B2 滑格**：运行时高度/密度格改为 `64m / 12 = 5.333m` 世界格，格数保持 65×65（与原密度格一致，避免细化采样改变密度）；`pad` 与原点都对齐格步长。中心跨 64m 量化块时，新旧矩形重叠区的格点世界坐标完全相同，`_build_height_grid()` / `_build_density_grid()` 从旧数组逐点复用，只重算进入的边条；法线全刷（7k 点，代价可忽略），密度/生长只重算新旧边界两圈。
- **B1 打包复用**：滑格时按 `_grid_safe_rect`（离新旧边界至少一格 + 半 cell）筛掉边界带 `_cell_pack` / `_cache`，安全区内已打包 cell 原样复用；不再 `_cell_pack.clear()` 后重打包全部 2000–4000 个 cell。滑格当帧跳过视锥剔除，避免旧格数据配新 `terrain_rect` 误剔。
- **坐标解耦**：`INSTANCE_CUSTOM.b/a` 改为绝对世界 XZ，`field_origin` 固定 `Vector2.ZERO`；否则滑格后复用旧 pack 会让 shader 的 `v_world` 跟 origin 漂移。
- **阶段计时**（新增 `grid=` / `worker=` / `point=` / `pack=` / `merge=` 日志）：初始全量 3.8s；稳态滑格帧 `grid` 0–300ms（原方案格重建后还要全量重打包），非滑格帧 `grid=0`；worker 0.2–1.0s。中位重建约 1.34s / 前进 44m（原 1.49s / 60.5m），但未达到 <300ms 目标。
- **根因转移**：剩余耗时来自玩家在重建期间进入的**新 cell**。稳态每周期新增/换层约 100–400 个 cell，point+pack CPU 求和约 2–3.6s / 4 worker。8 worker 对照无改善（物理核心限制），已回退。要继续压低必须做 C1 方向预取，让新 cell 在进入视野前生成。
- **确定性增强**：`verify_p2_determinism.gd` 的中心平移从 1 个吸附步改为 3 步（约 67.5m，跨 64m 量化块），并比较完整 16 float 草签名：共同世界草株 13336、不一致 0；树石签名仍全 0 不一致，`P2_VERIFY fail=0`。
- **回归**：P9 `27/27 fail=0`、P1-2 `6/6 fail=0`、P1-3、P8 `0 failures`、`verify_gpu_bake fail=0`。`perf_spike` 当前 p50 17ms、p95 约 190ms；同机基线两次 p95 126/183ms，波动较大，不能宣称帧时改善，跨格尖峰仍待 C1/C2 处理。无脚本/着色器/GPU 错误。

## 10.10 只读诊断：密度场是否只用于拒绝（未改生成代码）

- **方法**：复用 10.9 的 `grid=/worker=/point=/pack=/merge=` 现有日志；另用一次性只读脚本复算 64 个 cell 的 40×40 候选循环，直接调用现有 `_rt_density()` / `TerrainKernel.hash2()` 计数与计时。脚本运行后已删除，`baseline/grass_latency.txt` 已还原，工作区除本报告外无改动。
- **候选/调用**：每 cell 候选固定 **1600**（40×40，0.2m 间距）；`_rt_density` 调用 **1 次/候选**，64 cell 共 102400/102400，严格 1:1。候选位置由 `(cell, i, j, seed+501/502)` hash 解出，与密度无关。
- **命中数**：64 cell 共命中 **62545**，均值 **977.3/ cell**（min 443 / max 1228），命中率 0.6108；平均 cover 0.6091，`sum(cover)=62376`，与实际命中 62545 仅差 0.27%——命中就是 `keep<=cover` 的伯努利拒绝。
- **配额对照**：`round(center_cover × 1600)` 预测 62401，逐 cell 平均绝对误差 **16.6 株（1.7%）**。即 `n = round(coverage × 1600)` 可以在不降密度的前提下替代 1600 次逐点拒绝。
- **阶段计时**（本次 headless 复测，point/pack 为 4 worker 求和）：初始全量 `grid=985 worker=2077 point=6563 pack=1629 merge=308 ms`；稳态 `grid=0–384 / worker=244–1797 / point=371–4375 / pack=274–2360 / merge=55–379 ms`。按新增/换层 cell 增量折算，单 cell wall 约 point 0.9–2.2ms + pack 0.65–1.2ms。
- **hash 占比**：24 cell / 26207 株打包基准，`_pack_points` 共 280.4ms，其中 P2-2 的 6 次世界坐标 hash 合计 114.2ms，占 **40.7%**；其余为高度/法线格查询与基向量构造。
- **结论**：前提成立。密度场当前只决定“每个候选是否被拒绝”，不是显式配额；它只通过伯努利期望间接影响数量，因此必须跑满 1600 候选。后续切解析配额可直接以 `MAX_PER_CELL=1600`、四档 `steps=[1,2,10,30]` 保持可见密度。

## 11. 第 1 步：CoverageField（纯函数、零接入）

- 新增 `scripts/CoverageField.gd`：`sample(world_gx, world_gz, seed)` 只接受 8m 绝对世界格索引 + seed，输出 `grass_density / woody_prob / shrub_prob / rock_prob / tint / phase`。温湿、群系权重、坡度、海洋 mask、海拔全部来自 `TerrainKernel.sample()`；大尺度覆盖噪声与 `ToonStyle.SHADER_PARAMS.grass_field_cover_bias/width` 共用同一套参数。四类权重归一、和为 1，作为互斥仲裁。不读玩家位置、不读相机、不读相对中心坐标，未接入任何生成链路。
- `DENSITY_GAIN=0.70` 是按同 seed 的 `_build_density_grid` 实测标定，保证解析配额阶段不降密度。
- 验收 `tools/verify_coverage_field.gd`（headless）：参考格密度均值 0.5053 vs CoverageField 0.5175（**ratio 1.024**），Pearson **0.992**；169 个绝对世界格在 3 步吸附平移（67.5m，跨 64m 块）后六项签名逐字一致，**不一致 0/169**，`COVERAGE_VERIFY fail=0`。

## 12. 第 2 步：格系映射与失效清单（只读，未改代码）

现有六套格距 → 目标两套：

| 现有格距 | 现在用途 | 目标 | 处理 |
|---|---|---|---|
| 22.5m | `center_snap` + P0 环 `grad_step` | 保留给地形环带 LOD | 与装饰彻底解耦；不得再作为树石窗口/留空计算原点 |
| 18m | `_decor_build_thread` 树石/稀疏草格 | **8m 绝对世界格** | 格号、hash 输入、jitter、留空判定全部改写；按面积比 64/324≈0.198 缩放单格概率以保密度 |
| 8m | `GrassScatter.tile_size` 草 cell | **8m 绝对世界格**（保留） | 已是目标锚点；tier 选择仍按视距，但实例身份/姿态必须只依赖世界格 |
| 5.333m | 草高度/密度格 `64/12`，65×65 | 高度格保留，密度格退役 | 密度改由 CoverageField 解析给出；滑格后只刷 y/法线，不再逐点 `_rt_density` |
| 2.4m（另有 1.9m 回退） | P5 内置草场 `grass_field_step` | 读 8m 格覆盖参数 | 当前被外部高密度草海隐藏，切回时必须共用 CoverageField，禁止独立覆盖阈值 |
| 105m | P5 `grass_field_chunk` | **64m 量化块**（8×8 cell） | 105 与 64 不整除：chunk key 失效，需按 64m 重索引；流式容器可暂留但窗口按 64m 对齐 |

失效清单（后续各步必须逐项处理）：

1. 树石/稀疏草的世界签名会随 18m→8m 改变；`verify_p2_determinism` 只验证平移不变性，不比较旧签名。
2. 88m 外稀疏补位草的方形留空 + 欧氏兜底必须以世界坐标重写，不能依赖 `cx/cz`（22.5m 吸附中心）。
3. 地表草皮色带 `0.45 / 0.085 / 300m`、tier3 `78→104m` dither、雾色主题必须改读 CoverageField 的同一套覆盖参数；不碰 P0-1 色彩空间规则。
4. `_rt_density` / `_rt_growth` 的所有调用方在密度格退役后需迁移；高度/法线格仍保留供 y 与 up 向量使用。
5. `_apply_decor_budget` 与 `_apply_budget` 目前是两套上传状态机，必须在第 5 步收敛为同一 64m 块事件 + 同一预算调度 + 同一 dirty_set 语义。
6. P5 chunk key、LRU、节点池全部按 105m 索引，切 64m 后失效；外部草开启时影响小，关闭后必须重建。

## 13. 第 3 步：草海解析配额（单通道接入，已验收）

> **⚠️ 本节 A/B 墙钟数字已被第 15 节作废。** `diag_stage3_wall.gd` 当时有摆位 bug（`_place()` 挂在 `_frame == 1`，但首帧因 `_scatter` 未就绪提前 return，摆位从未发生），角色从世界原点起跑而地形环停在出生点，环覆盖全程缺失。可视总量、四档分布、最近邻、身份稳定性这些**静态**结论仍然成立；只有墙钟/p50/周期数需要按第 15 节读。

**实现（`scripts/GrassScatter.gd`，`quota_mode` 默认开，旧路径保留做 A/B）**

- `_runtime_chunk_points_quota()`：只读 `CoverageField.sample(cell, world_seed)["grass_density"]` 单通道，`n0 = round(grass_density × 1600)`；tier0 取全长，tier1/2/3 按 stride `[1,2,10,30]` 取同一序列的子集。互斥仲裁（树石/灌木/岩石）、18m 树石格系、0.198 面积比缩放**本步均未启用**，留给第 5 步。
- 位置骨架仍是 40×40 均匀网格：第 k 株的槽位 = `perm[(k+offset) % 1600]`，`perm` 是 4 份预生成 Fisher-Yates 按 cell hash 选一份，`offset` 按 cell hash 旋转。因此第 k 株位置只由 `(cell_x, cell_y, k)` 决定，**tier 不进位置 hash**；抖动 `h1/h2` 也只依赖 `(cell,k)`，四档同一株位置完全相同。
- 姿态/尺度/色调沿用 P2-2 的世界坐标 hash（`round(world×10)` 量化），切层不换身份。逐点 `_rt_density()` 拒绝与 1600 候选循环在配额路径中**整段删除**。
- `_quota_perms` 原先懒加载在 worker 里首次触发，出现 `index out of bounds` 竞态；改为 `_ready()` 主线程预建，worker 只读。
- `_cache_signature()` 加入 `quota_mode`，A/B 切换不会误用旧缓存。

**第 3 步前补齐的只读口径**

- 逐 cell 配额误差（陆地）：平均 **32.4 株**、p95 **94 株**、max **179 株**；相对每 cell 均值 977 约为 3.3% / 9.6% / 18.3%。整体偏置 **+1.5%**（配额略多，方向安全）。
- 水边分组 22 格误差 **0**：CoverageField 与旧密度格共用同一套海洋 mask/阈值，海岸线不产生系统性偏差。
- 977 株/cell 对应 **tier0 基准**（`n0`），四档是它的 stride 1/2/10/30 子集，不是四档各自再乘密度。
- `point=` / `pack=` 是 **4 个 worker 的求和**，不是墙钟；主验收因此改用 `diag_stage3_wall.gd` 的 `_last_ms` 中位墙钟。

**A/B 墙钟（同起点、同航向 23°、同 42 m/s、同 45s 真实时长；headless）**

| 口径 | quota | legacy | 变化 |
|---|---|---|---|
| 重建周期数 | 206 | 17 | 12.1× |
| 墙钟 p50 | **59 ms** | 2613 ms | **44×** |
| 墙钟 p90 / p99 | 450 / 490 ms | 3310 / 3485 ms | — |
| 墙钟 max | 2600 ms | 5041 ms | — |
| >1s 的重建 | 1 次 | 16 次 | — |
| 45s 内重建窗口累计（latency，不是 CPU 占用） | 29.6s（65.8%） | 43.5s（96.7%） | — |
| merge（真正占主线程）p50 / p95 | **2 / 3 ms** | 135 / 317 ms | 67× |
| point 求和 | 16.8s | 79.9s | 4.8× |
| pack 求和 | 0.40s | 15.6s | 39× |

- 读法：`ms` 是"开始重建 → 实例可见"的延迟窗口，不是主线程占用；真正的主线程 merge 现在是 **p50 2ms / p95 3ms**，而 legacy 是 135/317ms。legacy 在 45s 里只完成 17 次重建、每次窗口 2.6s 且仍被角色甩开；quota 完成 206 次、p50 59ms，能跟上 42m/s 冲刺。唯一 2600ms 尖峰是跨 64m 量化块时的格重建＋全量重打包，属于 B2/第 4 步范围。
- 这组数字只代表共享同一份 `_last_ms` 的同机同路线对照，不与 10.9 的历史中位混用。

**验收结果（全部通过）**

- 可见总量：quota **109170** vs legacy **106021**（**+3.0%**）；四档 `[27197, 52855, 23173, 5945]` vs `[25945, 51702, 22609, 5765]`，**四档均不低于旧实现**；`n0` 合计 538763 vs 523994（+2.8%）。
- 最近邻：均值 **0.181m vs 0.181m**，p05 **0.102 vs 0.095**（更均匀，无 clumping / 稀洞）。
- 身份稳定：598 个 cell 中 stride 数量关系不符 **0**，四档位置子集不一致 **0**。
- `verify_p2_determinism`：3 步平移 / 共同草株 13750 / 16 float 签名 → `P2_VERIFY fail=0`。
- 全套回归：P9 `27/27`、P1-2 `6/6`、P1-3、P8 `0 failures`、GPU bake、纹理复用、着色器编译全部 `fail=0`；`STAGE3_VERIFY fail=0`、`COVERAGE_VERIFY fail=0`。
- 同机位截图 `baseline/stage3_quota/01_quota_eye.png` `02_quota_top.png` `03_legacy_eye.png` `04_legacy_top.png`：平视无规则格感、色调/雾一致、密度不降；俯视可见的方形边界在两模式完全一致，来自草场加载范围/地形纹理边界，非本步引入，留待后续。

**后续未做（按顺序）**：第 4 步 64m 块打包结果池（pack 仍占 0.4s，主要花在 6 次世界坐标 hash）、第 5 步树石接入同一 coverage 与 8m 格系、`_apply_decor_budget`/`_apply_budget` 收敛；C1 方向预取、P3 仍排在其后。

## 15. S0 归因落地 + 第 2 步回收 + 被证伪的"第 3 步"前提

**15.1 先纠错：上一轮墙钟 A/B 作废**

`tools/diag_stage3_wall.gd` 的摆位挂在 `if _frame == 1: _place()`，但首帧 `_scatter` 还没取到会先 `return false`，于是 `_place()` **从未执行**：角色从世界原点起跑，而地形环停在出生点 `(-94000, 170800)`。后果是环覆盖全程缺失（`hgfall` 恒等于新算点数），所有高度点走最贵的 `ground_height()` 解析回退。第 13 节那组 `quota p50 59ms / legacy 2613ms / 44×` 因此无效，已在第 13 节顶部标注。

修法：加 `_placed` 标志，取到 scatter 后立即摆位。**静态验收（总量、四档分布、最近邻、tier 子集一致性）不受影响**，它们不依赖位移。

**15.2 S0：把 grid 拆成四段，前提直接被推翻**

`GrassScatter` 新增 `_grid_pre_ms / _grid_queue_ms / _grid_cpu_ms`，并把 cpu 再拆 `_hg_cpu_ms / _dg_cpu_ms` 与 `新算点数 / 复用点数 / 解析回退点数`；`diag_stage3_wall` 输出 `WALLGRID` / `WALLGRID2`。

正确摆位、显示模式（GPU 环真正烘焙）下，跨 64m 块的 32 次事件：

| 段 | p50 | 含义 |
|---|---|---|
| gridpre（主线程） | **90–97 ms** | 主线程准备：置换/槽位释放/视锥/缓存扫描 |
| **gridqueue** | **0 ms** | 线程池排队——**上一轮"3/4 是调度"的判断是错的** |
| gridcpu | 48 ms（p95 63） | 其中 height 9–10 ms、density 38–39 ms |
| 检测延迟 | ≈ grid − pre − cpu | 逐帧轮询的 1 帧误差 |

- `hgnew 780 / hgreuse 3445 / hgfall 0`：环覆盖在正常摆位下**完全够用**，`ground_height()` 回退为 0。之前 399ms 的"格计算"是摆位 bug 造出来的假象。
- 结论：**"解耦 grid 不阻塞 point"没有收益**——queue 已经是 0，这个前提被证伪。

**15.3 第 2 步（已实施）：quota 下停建覆盖场通道**

- `_build_density_grid` 增加 `want_cover = not quota_mode`；quota 模式不再分配/填充 `_rd_data`，省掉每点一次 `grass_cover_at`（两次 value_noise）。`_rg_data`（草高生长因子）保留，`_pack_points` 仍要用。
- `_rt_density()` 在 `_rd_data` 为空时走**解析回退**，公式必须与格内一致：`cover × grass_traits_at().x`（不是裸 cover）。第一版写成裸 cover，直接把 `verify_coverage_field` 的 ratio 打成 0.745、`verify_stage3_quota` 的 legacy 总量抬到 146598；补上 traits 后恢复 1.024 / 109170。
- **我引入又修掉的一个回归**：`use_prev` 原本判断 `_rd_prev` 非空，停建覆盖场后它永远为空 → 边条复用失效、密度格从 1452 点变全量 4225 点。改挂 `_rg_prev` 后恢复。
- 效果：grid cpu **67 → 48 ms**，density **57 → 38 ms**，`dgnew 1452`（增量仍有效）。

**15.4 附带（等价优化）：四档不再各自重算位置**

`_runtime_chunk_points_quota` 先算一遍完整 tier0 序列，tier1/2/3 按 stride 从它拷贝。位置只由 `(cell,k)` 决定，stride 子集与逐个重算逐字相同（顺序也一致），省掉 1/2+1/10+1/30 ≈ 63% 的位置 hash 与置换查表。`point` 4-worker 求和 **520 → 265–316**，`STAGE3_VERIFY` 的 `tier_identity 0/598` 仍全过。

**15.5 修正后的 A/B（显示模式 1280×720、同起点、23°、42 m/s、真实 45s、4 worker）**

| 口径 | quota | legacy |
|---|---|---|
| 45s 内完成重建 | **70–78 次** | 34 次 |
| 墙钟 p50 | **300–335 ms** | 1277 ms |
| 墙钟 p95 / max | 1146–1177 / 1267 ms | 1702 / 1819 ms |
| point 求和（4 worker） | 265–316 ms | 2060 ms |
| pack 求和（4 worker） | 283–379 ms | 1210 ms |
| grid cpu | 48 ms | 72 ms |

quota 相对 legacy：p50 **3.8×**、每 45s 重建次数 **2.1×**、point 求和 **6.5×**、pack **3.2×**。这是可信口径；第 13 节的 44× 不再引用。

**15.6 真正的瓶颈：每轮重建都在"换一批槽位"**

同一轮重建的实测（quota）：

- 中心按 22.5m 吸附前进（≈2.8 个 8m cell），598 个可见 cell 里 **474–487 个被释放**：
  **tier 变化 300 个** + **离开视野 174 个**。
- 释放槽位 **10.5 万**（总可见 13.0 万），即每轮约 **80% 实例要重新打包 + 重新上传**。
- `backlog`（待上传脏槽位）**无上限增长**：245k → 318k → 363k → 398k → 521k，每轮 +40~50k。`_apply_budget` 每帧 3.5ms 只够消化一部分，于是永远追不上——这就是"移动时草跟不上"的引擎。

`tier` 变化占多数，是因为三/四条档界（15/40/78/104 m）在 22.5m 位移下各扫过 **~3 格厚**的带，而换档 = 释放 + 重新打包 + 全量重传。

**15.7 第 3 步的下一步（尚未实施，需确认口径）**

原计划的"解耦 grid / 独立异步"已无收益（queue=0）。按收益排序改成：

1. **3a tier 迟滞**：cell 已有槽位时，只有越过档界 ≥1.5 格才换档（`_tier_for` 读 `_cell_slots` 旧档）。预期把 300 个 tier churn 压到接近 0，backlog 停止增长。方向安全（低档停留更久 = 密度只增不减），但必须验收：四档总量不低、tier 分布偏移 <2%、`tier3 78→104 dither` 无可见 pop、同机位截图。
2. **3b 上传背压**：backlog 设上限并按"近档优先"调度；超限时主动放弃远档本轮重传（下一轮自然刷新），避免脏队列把近处草拖住。
3. **3c 才是 C1 方向预取**：按速度把重建中心前推一个预期构建时长，把"22.5m/轮总是落后"换成"提前量"。

**15.8 回归**：`COVERAGE_VERIFY`、`P1FIELD_VERIFY`、`P1TEXTURE_VERIFY`、`P9_VERIFY 27/27`、`P2_VERIFY`、`STAGE3_VERIFY`、`P8 0 failures`、`COMPILE VERIFY OK` 全 `fail=0`；`verify_gpu_bake` 在 headless 下按既有约定 SKIP（无 RenderingDevice）。

---

**导航**：[← 上一篇](04-草地性能-问题诊断与投入反思.md) · [索引](README.md) · [下一篇 →](06-草地性能-带宽瓶颈与GPU重构.md)
