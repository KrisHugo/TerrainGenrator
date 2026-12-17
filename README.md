# TerrainGenrator

自然地貌生成器 v33（Godot 4.7.2 / Forward+）：纯函数地形内核 + 玩家中心环形 LOD + 水系润色 + 程序化视觉与草地系统。

## 文档

技术文档已按主题拆解到 [docs/](docs/README.md)，从那里可按需选择阅读路径：

- **想快速了解项目现状与设计红线** → [docs/01 现状架构与根因诊断](docs/01-现状架构与根因诊断.md) · [docs/02 优化目标与约束](docs/02-优化目标与约束.md)
- **想跟进草地性能攻坚（本项目最大的专题）** → [docs/04 诊断与反思](docs/04-草地性能-问题诊断与投入反思.md) → [docs/05 CPU 配额化改造](docs/05-草地性能-CPU配额化改造.md) → [docs/06 带宽瓶颈与 GPU 重构](docs/06-草地性能-带宽瓶颈与GPU重构.md)
- **想看视觉/光照的最新成果** → [docs/07 草影与光照迭代](docs/07-视觉-草影与光照迭代.md) · [docs/08 海岸与昼夜修复](docs/08-视觉-海岸与昼夜修复.md)
- 完整的章节映射与原始存档说明见 [docs/README.md](docs/README.md)。

草地制作任务与验收铁律见 [grasstasks.md](grasstasks.md)。

## 工具

- `tools/script_graph.py` — 生成可交互的脚本依赖关联图（`python tools/script_graph.py`）。
- `tools/organize_docs.py` — 按行号把综合文档拆解为上述主题文档（`python tools/organize_docs.py`）。
