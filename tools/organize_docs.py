#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
把综合大文档按主题拆解为多篇单一主题文档。

- 输入：根目录《地形生成器_现状梳理与优化目标清单.md》
- 输出：docs/01..08-*.md，每篇带统一头部（主题 / 涵盖章节 / 导航）
- 原文完整副本写入 docs/archive/，保证零丢失

按【行号区间】精确切片原文（1-based, 闭区间），不做内容改写，
只在每篇前加头部、后加导航。原文更新后调整 SECTIONS 行号重跑即可。
"""

from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / "地形生成器_现状梳理与优化目标清单.md"
DOCS = ROOT / "docs"
# 原文归档副本：根目录原文移除后，脚本改从此处读取，保证可重复运行
SRC_FALLBACK = DOCS / "archive" / "地形生成器_现状梳理与优化目标清单_原始完整版.md"

# 每篇文档：(文件名, H1标题, 一句话主题, 涵盖的原章节说明, [(start,end),...], 前一篇, 后一篇, 标题降级量)
# 行号来自对原文 927 行的逐行核对，见 README 的映射表。
# 标题降级量 heading_shift：原文 §10 以后用 ####/### 作层级，独立成文后统一降为 ##/###，
#   -2 表示把 ####→##、###→##；0 表示原样（§0~§9 已是 ##/###）。
DOCS_SPEC = [
    (
        "01-现状架构与根因诊断.md",
        "现状架构与根因诊断",
        "回答“项目现在长什么样、画面糊/卡顿/确定性差的根因分别是什么”。",
        "原《现状梳理》§0 结论先行、§1 现状架构、§2 原概述与代码实况的差异、§3 根因诊断（含引言元信息）。",
        [(3, 8), (10, 17), (21, 56), (60, 71), (75, 117)],
        None,
        "02-优化目标与约束.md",
    ),
    (
        "02-优化目标与约束.md",
        "优化目标与约束",
        "回答“要按什么优先级做、第一步做什么、有哪些不能碰的红线”。",
        "原《现状梳理》§4 优化目标清单(P0~P4)、§5 建议的第一步、§6 风险与约束。",
        [(121, 166), (170, 177), (181, 187)],
        "01-现状架构与根因诊断.md",
        "03-核心系统-画面性能与确定性.md",
    ),
    (
        "03-核心系统-画面性能与确定性.md",
        "核心系统：画面 / 性能尖峰 / 确定性",
        "记录地形内核层的三项实施：P0/P1 主链路改造、GPU 烘焙断崖修复、P2 确定性收口。",
        "原《现状梳理》§7 P0/P1 实施记录、§8 GPU 烘焙未同步致断崖、§9 P2 确定性收口。",
        [(191, 236), (238, 251), (253, 262)],
        "02-优化目标与约束.md",
        "04-草地性能-问题诊断与投入反思.md",
    ),
    (
        "04-草地性能-问题诊断与投入反思.md",
        "草地性能：问题诊断与投入反思",
        "草地性能攻坚的“诊断方法论 + 复盘”：量化现状、架构核查、并把每一步花费与收益算清。",
        "原《现状梳理》§10.1~10.6（草地加载现状量化/根因/改进方向）、§14 架构核查、§16 分步花费核算。",
        [(264, 321), (437, 480), (551, 631)],
        "03-核心系统-画面性能与确定性.md",
        "05-草地性能-CPU配额化改造.md",
    ),
    (
        "05-草地性能-CPU配额化改造.md",
        "草地性能：CPU 配额化改造",
        "从逐株伯努利拒绝到 CoverageField 解析配额的完整 CPU 改造链，含被证伪结论的纠错记录。",
        "原《现状梳理》§10.7~10.10(A1/A2/B1/B2)、§11 CoverageField、§12 格系映射与失效清单、§13 解析配额、§15 S0 归因与回收。",
        [(322, 360), (362, 366), (368, 388), (390, 435), (482, 549)],
        "04-草地性能-问题诊断与投入反思.md",
        "06-草地性能-带宽瓶颈与GPU重构.md",
    ),
    (
        "06-草地性能-带宽瓶颈与GPU重构.md",
        "草地性能：带宽瓶颈与 GPU 重构",
        "把问题定性为 CPU→GPU 上传带宽缺口后，设计并落地 GPU 常驻解析草场（P0/P1/P2）。",
        "原《现状梳理》§17 端到端刷新延迟实测、§18 引导 + §18.1~18.4 方案、§18.5(P0)、§18.6(P1)、§18.7(P2)。",
        [(633, 740), (742, 784), (786, 806), (808, 824), (826, 843)],
        "05-草地性能-CPU配额化改造.md",
        "07-视觉-草影与光照迭代.md",
    ),
    (
        "07-视觉-草影与光照迭代.md",
        "视觉：草影与光照迭代",
        "S1/S2/S3 三轮视觉改造：风格化草影、远景 LOD 重构、真方向光阴影与色调对齐。",
        "原《现状梳理》§18.8(S1 风格化草影)、§18.9(S2 远景 LOD 重构)、§18.10(S3 真方向光阴影)。",
        [(845, 860), (862, 880), (882, 902)],
        "06-草地性能-带宽瓶颈与GPU重构.md",
        "08-视觉-海岸与昼夜修复.md",
    ),
    (
        "08-视觉-海岸与昼夜修复.md",
        "视觉：海岸与昼夜修复",
        "针对海边凸起/无草/沙滩、草影斑驳、昼夜不可见、光照方向错位六问的根因与修复。",
        "原《现状梳理》§18.11 海岸/沙滩/草影/草光照方向修复。",
        [(905, 927)],
        "07-视觉-草影与光照迭代.md",
        None,
    ),
]

SRC_NAME = "地形生成器_现状梳理与优化目标清单.md"
ARCHIVE = "archive/地形生成器_现状梳理与优化目标清单_原始完整版.md"


def nav_line(prev_doc, next_doc):
    parts = ["[索引](README.md)"]
    if prev_doc:
        parts.insert(0, f"[← 上一篇]({prev_doc})")
    if next_doc:
        parts.append(f"[下一篇 →]({next_doc})")
    return " · ".join(parts)


def main():
    src = SRC if SRC.exists() else SRC_FALLBACK
    if src == SRC_FALLBACK:
        print("提示：根目录原文已移除，改从 archive 存档读取原文。")
    lines = src.read_text(encoding="utf-8").splitlines()
    n = len(lines)
    print(f"原文共 {n} 行（来源：{src.relative_to(ROOT)}）")

    # 校验：所有声明的区间都在范围内且可解析
    for fname, *_rest in DOCS_SPEC:
        pass
    for spec in DOCS_SPEC:
        fname, title, topic, covers, ranges, prev_d, next_d = spec
        for s, e in ranges:
            assert 1 <= s <= e <= n, f"{fname}: 越界区间 {s}-{e}"

    # 原文完整存档：用字节复制，保证 CRLF/编码一字未改
    import shutil
    target = DOCS / ARCHIVE
    if src != target:
        shutil.copyfile(src, target)
    assert target.read_bytes() == src.read_bytes(), "存档副本与原文不一致"
    print(f"原始完整版已存档（字节级一致）：{target.relative_to(ROOT)}")

    # 标题层级归一化：§10 之后原文用 ####/###，独立成文后降为 ##/###，与 §0~§9 篇统一。
    # 按文件序号索引：01~03 原样(0)；04~08 降两级(2)。
    heading_shift = {f"0{i}": (0 if i <= 3 else 2) for i in range(1, 9)}

    import re

    def demote_headings(text, amount):
        if not amount:
            return text

        def repl(m):
            hashes = m.group(1)
            level = max(2, len(hashes) - amount)  # 最低保留到 ##，绝不动 H1
            return "#" * level + m.group(2)

        return re.sub(r"^(#{2,6})(\s)", repl, text, flags=re.M)

    # 逐篇生成
    for spec in DOCS_SPEC:
        fname, title, topic, covers, ranges, prev_d, next_d = spec
        chunks = []
        for s, e in ranges:
            chunks.append("\n".join(lines[s - 1:e]))
        body = "\n\n".join(chunks).strip("\n")
        body = demote_headings(body, heading_shift[fname[:2]])
        header = (
            f"# {title}\n\n"
            f"> **主题**：{topic}\n>\n"
            f"> **涵盖原文**：{covers}\n>\n"
            f"> **原始完整版**：[{SRC_NAME}]({ARCHIVE})\n>\n"
            f"> **导航**：{nav_line(prev_d, next_d)}\n\n"
            f"---\n\n"
        )
        footer = f"\n\n---\n\n**导航**：{nav_line(prev_d, next_d)}\n"
        out = DOCS / fname
        out.write_text(header + body + footer, encoding="utf-8")
        print(f"生成 {out.relative_to(ROOT)}  (原文 {len(body.splitlines())} 行内容)")

    # 覆盖完整性检查：每个区间出现过且仅出现一次，列出未被引用的行数
    used = set()
    for *_, ranges, _p, _nx in [(s[0], s[1], s[2], s[3], s[4], s[5], s[6]) for s in DOCS_SPEC]:
        for s, e in ranges:
            for i in range(s, e + 1):
                assert i not in used, f"原文第 {i} 行被重复分配"
                used.add(i)
    print(f"覆盖检查：已分配 {len(used)} 行，未分配 {n - len(used)} 行（分隔线/空行/标题，属正常裁剪）")


if __name__ == "__main__":
    main()
