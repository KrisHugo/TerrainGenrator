#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
TerrainGenrator 脚本关联图生成器
================================

扫描项目内所有 .gd / .gdshader / .tscn，解析它们之间的依赖，生成一份
自包含的交互式力导向关联图 HTML。

用法：
    python tools/script_graph.py                 # 扫描并生成 script_graph.html
    python tools/script_graph.py -o out.html     # 指定输出文件
    python tools/script_graph.py --json          # 仅把图数据打印为 JSON
    python tools/script_graph.py --serve         # 本地服务器：页面“刷新”按钮可实时重扫
    python tools/script_graph.py --serve -p 8765 # 指定端口

“动态更新”的两种方式：
  1. 脚本变动后重新运行本脚本 → 覆盖生成新的 HTML（离线可用）。
  2. 用 --serve 启动 → 打开页面后点“重新扫描”，服务端即时重扫脚本并刷新图。
"""

import argparse
import json
import os
import re
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent  # 项目根目录

# 默认排除的历史/外部目录（这些是 baseline 快照与外部参考源，不属于当前活跃工作区）
EXCLUDE_TOP = {"baseline", "_lib_sources"}

# 为关键脚本提供精确的一句话职责（自动提取做不到的地方以此为准）
DESC_OVERRIDES = {
    "scripts/Main.gd": "主场景装配入口：组装地形世界、第一人称角色、天空/云昼夜系统与调试 HUD，注入主题并驱动昼夜循环。",
    "scripts/FirstPersonController.gd": "第一人称角色控制器：鼠标视角 + WASD/冲刺/跳跃/飞行，沿地形三角面行走并每帧驱动世界 recentre。",
    "scripts/TerrainWorld.gd": "核心世界系统：玩家中心同心环 LOD 地形、后台重采样、GPU 顶点位移、水系/深度纹理、树石装饰与 P5 草场的统一调度中枢。",
    "scripts/TerrainGPUBaker.gd": "GPU 烘焙器：用 RenderingDevice compute 把纯函数高度/法线烘焙进纹理，供顶点位移使用；失败自动回退 CPU。",
    "scripts/TerrainKernel.gd": "纯函数地形内核：以 (seed, 世界格坐标) 为输入计算高度/海陆/温湿/群系/坡度，逐点独立、接缝恒为 0。",
    "scripts/TerrainLODProfile.gd": "环形 LOD 挡位配置：由少量参数派生近/中/远三套环表及吸附步长等常量，校验共边拓扑约束。",
    "scripts/TerrainLOD.gd": "按相机距离连续退化的环形 LOD 定义：L0~L4 逐层删高频，共享同一大陆骨架。",
    "scripts/TerrainParams.gd": "地形命名预设与岛屿遮罩：把 kernel 参数打包成 default/archipelago/continental 等预设。",
    "scripts/TerrainFluvial.gd": "水系润色层（v33）：折扣 D8 流向、找圈水位、跨块 halo、河网下切；独立于内核叠加。",
    "scripts/CoverageField.gd": "统一覆盖场：以 8m 绝对世界格 + seed 解析草/木/灌/岩概率与色调，是解析配额与树石接入的统一数据源。",
    "scripts/GrassScatter.gd": "高密度草海：8m 世界格四档 LOD 的 MultiMesh 实例化、解析配额、稳定槽位池、后台 worker 生成与分帧上传。",
    "scripts/GrassBladeMesh.gd": "程序化草叶源网格：十字交叉叶片、顶点色风掩码与解析法线，只负责源 mesh 不涉及实例化。",
    "scripts/GrassLODMeshes.gd": "草海低模：L1 草簇卡 / L2 低模草丛 patch 的程序化网格，供远景档替换单片草。",
    "scripts/HighDensityGrass.gd": "P6/P7 桥接节点：把 GrassScatter 运行时草海接入主场景，同步色板/风/太阳方向并管理开关与统计。",
    "scripts/ToonStyle.gd": "风格化总控：群系三档色板 LUT、昼夜主题、太阳/雾/天空参数集中定义与各材质注入。",
    "scripts/SkyLookModel.gd": "昼夜总控纯函数：把太阳仰角映射成天空/太阳/光能/雾/云整包画面参数，供连续昼夜循环插值。",
    "scripts/CloudField.gd": "程序化云场：自生成三层赛璐璐云片网格，固定 rng seed 保证确定性，随相机水平跟随。",
}

# 引擎基类（不作为项目节点）
ENGINE_BASES = {
    "RefCounted", "Node", "Node3D", "Node2D", "CharacterBody3D",
    "SceneTree", "Object", "Resource", "CanvasLayer", "Control",
}

CATEGORY_LABEL = {
    "core": "核心运行时脚本",
    "tool": "工具 / 验证脚本",
    "shader": "着色器",
    "scene": "场景",
}


def rel(path: Path) -> str:
    return path.resolve().relative_to(ROOT).as_posix()


def strip_comments(text: str) -> str:
    """去掉整行注释，保留代码（用于符号引用扫描，避免注释里的类名误计）。"""
    out = []
    for line in text.splitlines():
        s = line.lstrip()
        if s.startswith("#"):
            continue
        out.append(line)
    return "\n".join(out)


def extract_doc(text: str, max_len: int = 150) -> str:
    """从文件顶部提取 ## / # 注释作为职责描述。"""
    lines = text.splitlines()
    picked = []
    for ln in lines[:70]:
        s = ln.strip()
        if s.startswith("##"):
            t = s[2:].strip()
            if t:
                picked.append(t)
        elif s.startswith("#") and not s.startswith("#!"):
            t = s.lstrip("#").strip()
            if t and not picked:
                picked.append(t)
        elif picked:
            break
    doc = " ".join(picked)
    doc = re.sub(r"\s+", " ", doc).strip()
    if len(doc) > max_len:
        doc = doc[:max_len].rstrip() + "…"
    return doc


def classify(path_rel: str) -> str:
    if path_rel.endswith(".gdshader") or path_rel.endswith(".glsl"):
        return "shader"
    if path_rel.endswith(".tscn"):
        return "scene"
    if path_rel.startswith("tools/"):
        return "tool"
    return "core"


def role_tag(path_rel: str, category: str) -> str:
    """细分角色标签，用于着色 / 图例。"""
    name = Path(path_rel).name
    if category == "shader":
        if "grass" in name:
            return "shader-grass"
        if "terrain" in name or "bake" in name or "displace" in name:
            return "shader-terrain"
        if "decor" in name:
            return "shader-decor"
        if "sky" in name or "cloud" in name:
            return "shader-sky"
        return "shader-other"
    if category == "scene":
        return "scene"
    if category == "tool":
        stem = name[:-3]
        if stem.startswith("verify_"):
            return "tool-verify"
        if stem.startswith("diag_") or stem.startswith("probe") or stem.startswith("_probe"):
            return "tool-diag"
        if stem.startswith("shot") or stem.startswith("_shot"):
            return "tool-shot"
        if stem.startswith("perf_"):
            return "tool-perf"
        if stem.startswith("regress_"):
            return "tool-regress"
        if stem.endswith("_demo"):
            return "tool-demo"
        if stem.startswith("gen_"):
            return "tool-gen"
        return "tool-other"
    # core 脚本细分
    if name in ("Main.gd", "FirstPersonController.gd"):
        return "core-entry"
    if name.startswith("TerrainWorld") or name.startswith("TerrainGPUBaker"):
        return "core-world"
    if name.startswith("Grass") or name == "HighDensityGrass.gd":
        return "core-grass"
    if name in ("ToonStyle.gd", "SkyLookModel.gd", "CloudField.gd"):
        return "core-style"
    return "core-kernel"


def build_graph() -> dict:
    files = []
    for p in ROOT.rglob("*"):
        if not p.is_file():
            continue
        parts = p.relative_to(ROOT).parts
        if parts and parts[0] in EXCLUDE_TOP:
            continue  # 跳过 baseline 历史快照 / 外部参考源
        if any(part.startswith(".") for part in parts):
            continue  # 跳过 .workbuddy / .godot 等隐藏目录
        if p.suffix in (".gd", ".gdshader", ".glsl", ".tscn"):
            files.append(p)
    files.sort(key=lambda p: rel(p))

    rels = [rel(p) for p in files]
    rel_set = set(rels)

    # 第一遍：收集 class_name、行数、描述、角色
    nodes = []
    class_to_file = {}
    file_info = {}
    for p in files:
        r = rel(p)
        try:
            text = p.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            text = p.read_text(encoding="utf-8", errors="replace")
        m = re.search(r"^\s*class_name\s+([A-Za-z_]\w*)", text, re.M)
        cname = m.group(1) if m else ""
        if cname:
            class_to_file[cname] = r
        ext = re.search(r"^\s*extends\s+([A-Za-z_]\w*)", text, re.M)
        base = ext.group(1) if ext else ""
        category = classify(r)
        info = {
            "id": r,
            "name": p.stem,
            "path": r,
            "category": category,
            "role": role_tag(r, category),
            "class_name": cname,
            "extends": base,
            "lines": len(text.splitlines()),
            "desc": DESC_OVERRIDES.get(r) or extract_doc(text),
        }
        file_info[r] = info
        nodes.append(info)

    # 第二遍：解析依赖边
    edges = {}
    RES_RE = re.compile(r"res://([A-Za-z0-9_./\-]+\.(?:gd|gdshader|glsl|tscn))")

    def add_edge(src, dst, kind):
        if src == dst or dst not in rel_set or src not in rel_set:
            return
        key = (src, dst)
        d = edges.setdefault(key, {"source": src, "target": dst, "kinds": set()})
        d["kinds"].add(kind)

    for p in files:
        r = rel(p)
        try:
            raw = p.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            raw = p.read_text(encoding="utf-8", errors="replace")
        code = strip_comments(raw)
        ext = re.search(r"^\s*extends\s+([A-Za-z_]\w*)", code, re.M)
        if ext and ext.group(1) in class_to_file:
            add_edge(r, class_to_file[ext.group(1)], "extends")

        # preload/load 的 res:// 路径 → 依据后缀判类型
        for m in RES_RE.finditer(code):
            target = "res://" + m.group(1)
            tgt = m.group(1)
            if tgt not in rel_set:
                continue
            if tgt.endswith(".gdshader") or tgt.endswith(".glsl"):
                kind = "shader"
            elif tgt.endswith(".tscn"):
                kind = "scene"
            else:
                # 区分 preload 与 load
                prefix = code[max(0, m.start() - 12):m.start()]
                kind = "preload" if "preload" in prefix else "load"
            add_edge(r, tgt, kind)

        # 全局类名引用（类型标注 / 静态方法 / 常量调用）
        for cname, target in class_to_file.items():
            if target == r:
                continue
            if re.search(r"\b" + re.escape(cname) + r"\b", code):
                add_edge(r, target, "ref")

    edge_list = []
    for (s, t), d in edges.items():
        kinds = sorted(d["kinds"])
        primary = next((k for k in ("extends", "preload", "shader", "scene", "load", "ref") if k in kinds), kinds[0])
        edge_list.append({"source": s, "target": t, "kinds": kinds, "primary": primary})

    # 计算度
    indeg = {n["id"]: 0 for n in nodes}
    outdeg = {n["id"]: 0 for n in nodes}
    for e in edge_list:
        outdeg[e["source"]] += 1
        indeg[e["target"]] += 1
    for n in nodes:
        n["in"] = indeg[n["id"]]
        n["out"] = outdeg[n["id"]]

    return {
        "meta": {
            "generated_at": time.strftime("%Y-%m-%d %H:%M:%S"),
            "root": str(ROOT),
            "node_count": len(nodes),
            "edge_count": len(edge_list),
        },
        "nodes": nodes,
        "edges": edge_list,
    }


HTML_TEMPLATE = r"""<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>TerrainGenrator · 脚本关联图</title>
<style>
  :root{
    --bg:#0e1420; --panel:#151d2b; --panel2:#1b2638; --line:#26344a;
    --txt:#dce6f5; --muted:#8ea0bb; --accent:#5cc8ff;
  }
  *{box-sizing:border-box}
  html,body{margin:0;height:100%;background:var(--bg);color:var(--txt);
    font-family:"Segoe UI","Microsoft Yahei",system-ui,sans-serif;overflow:hidden}
  #app{display:flex;height:100%;width:100%}
  #stage{position:relative;flex:1;min-width:0}
  canvas{display:block;width:100%;height:100%;cursor:grab}
  canvas.drag{cursor:grabbing}
  #topbar{position:absolute;top:0;left:0;right:0;padding:12px 16px;display:flex;
    gap:12px;align-items:center;flex-wrap:wrap;pointer-events:none;
    background:linear-gradient(180deg,rgba(14,20,32,.92),rgba(14,20,32,0))}
  #topbar>*{pointer-events:auto}
  h1{font-size:16px;margin:0;font-weight:600;letter-spacing:.3px}
  h1 small{color:var(--muted);font-weight:400;font-size:12px;margin-left:8px}
  .btn{background:var(--panel2);color:var(--txt);border:1px solid var(--line);
    border-radius:7px;padding:6px 11px;font-size:12px;cursor:pointer}
  .btn:hover{border-color:var(--accent);color:var(--accent)}
  .btn.on{background:var(--accent);color:#062033;border-color:var(--accent);font-weight:600}
  input[type=text]{background:var(--panel2);border:1px solid var(--line);border-radius:7px;
    color:var(--txt);padding:6px 10px;font-size:12px;width:170px;outline:none}
  input[type=text]:focus{border-color:var(--accent)}
  #legend{position:absolute;left:14px;bottom:14px;background:var(--panel);
    border:1px solid var(--line);border-radius:9px;padding:10px 12px;font-size:11.5px;
    max-width:230px;box-shadow:0 6px 24px rgba(0,0,0,.35)}
  #legend b{font-size:12px;display:block;margin-bottom:7px}
  .lg{display:flex;align-items:center;gap:7px;padding:3px 0;cursor:pointer;color:var(--muted)}
  .lg:hover{color:var(--txt)}
  .lg.off{opacity:.35}
  .dot{width:10px;height:10px;border-radius:50%;flex:none}
  .edgekey{margin-top:8px;border-top:1px solid var(--line);padding-top:8px;line-height:1.7}
  .edgekey i{display:inline-block;width:18px;height:0;border-top-width:2px;
    border-top-style:solid;vertical-align:middle;margin-right:5px}
  #hint{position:absolute;right:14px;bottom:14px;color:var(--muted);font-size:11px;
    background:var(--panel);border:1px solid var(--line);border-radius:8px;padding:8px 11px;
    line-height:1.6;max-width:230px}
  #tip{position:absolute;pointer-events:none;background:#0a1019;border:1px solid var(--accent);
    border-radius:7px;padding:7px 10px;font-size:11.5px;line-height:1.55;opacity:0;
    transition:opacity .12s;max-width:280px;z-index:5;box-shadow:0 4px 18px rgba(0,0,0,.5)}
  #tip .t{color:var(--accent);font-weight:600}
  #tip .m{color:var(--muted)}
  #panel{width:320px;flex:none;background:var(--panel);border-left:1px solid var(--line);
    overflow:auto;padding:16px}
  #panel h2{font-size:15px;margin:0 0 4px}
  #panel .path{color:var(--muted);font-size:11px;word-break:break-all;margin-bottom:12px}
  #panel .desc{font-size:12.5px;line-height:1.7;color:#c4d3e8;background:var(--panel2);
    border-radius:8px;padding:10px 11px;margin-bottom:14px}
  #panel .stat{display:flex;gap:8px;margin-bottom:14px}
  #panel .stat div{flex:1;background:var(--panel2);border-radius:8px;padding:8px;text-align:center}
  #panel .stat b{display:block;font-size:18px;color:var(--accent)}
  #panel .stat span{font-size:10.5px;color:var(--muted)}
  #panel h3{font-size:12px;color:var(--muted);margin:14px 0 7px;text-transform:uppercase;letter-spacing:1px}
  .rel{font-size:12px;padding:5px 8px;border-radius:6px;background:var(--panel2);
    margin-bottom:5px;cursor:pointer;display:flex;justify-content:space-between;gap:8px}
  .rel:hover{background:#22304a}
  .rel .k{color:var(--accent);font-size:10px;white-space:nowrap}
  .empty{color:var(--muted);font-size:12px}
  #overview .ov{font-size:12px;line-height:1.9;color:var(--muted)}
  #overview .ov b{color:var(--txt)}
  .swatch{display:inline-block;width:9px;height:9px;border-radius:50%;margin-right:6px}
  #err{position:absolute;top:60px;left:50%;transform:translateX(-50%);background:#5a1b1b;
    color:#ffd7d7;padding:8px 14px;border-radius:7px;font-size:12px;display:none;z-index:9}
</style>
</head>
<body>
<div id="app">
  <div id="stage">
    <canvas id="cv"></canvas>
    <div id="topbar">
      <h1>TerrainGenrator · 脚本关联图 <small id="meta"></small></h1>
      <input id="search" type="text" placeholder="搜索脚本名 / 路径…">
      <button class="btn" id="rescan">重新扫描</button>
      <button class="btn" id="relayout">重排布局</button>
      <button class="btn" id="fit">适应视图</button>
    </div>
    <div id="legend"><b>图例（点击筛选）</b><div id="lgItems"></div>
      <div class="edgekey">
        <div><i style="border-color:#ff6b81"></i>继承 extends</div>
        <div><i style="border-color:#5cc8ff"></i>preload / load</div>
        <div><i style="border-color:#b48cff"></i>全局类引用</div>
        <div><i style="border-color:#57d9a3"></i>着色器引用</div>
        <div><i style="border-color:#f7b955"></i>场景挂载</div>
      </div>
    </div>
    <div id="hint">拖拽节点移动 · 拖空白处平移 · 滚轮缩放<br>悬停看摘要 · 点击节点看详情 / 固定 · 双击节点聚焦</div>
    <div id="tip"></div>
    <div id="err"></div>
  </div>
  <aside id="panel"><div id="detail"></div></aside>
</div>
<script>
const EMBEDDED = __GRAPH_JSON__;
const LIVE = __LIVE__;
const ROLE_META = {
  "core-entry":{label:"入口与控制",color:"#ffd166"},
  "core-world":{label:"地形世界 / 渲染",color:"#5cc8ff"},
  "core-kernel":{label:"地形内核 / 数据",color:"#4dd0c1"},
  "core-grass":{label:"草地系统",color:"#8fd14f"},
  "core-style":{label:"风格 / 天空 / 云",color:"#c792ea"},
  "tool-verify":{label:"工具·验证",color:"#ef9a9a"},
  "tool-diag":{label:"工具·诊断探针",color:"#ffa726"},
  "tool-shot":{label:"工具·截图",color:"#f06292"},
  "tool-perf":{label:"工具·性能",color:"#ff7043"},
  "tool-regress":{label:"工具·回归",color:"#d4a5ff"},
  "tool-demo":{label:"工具·演示",color:"#a1887f"},
  "tool-gen":{label:"工具·生成",color:"#90a4ae"},
  "tool-other":{label:"工具·其它",color:"#9e9e9e"},
  "shader-grass":{label:"着色器·草",color:"#66bb6a"},
  "shader-terrain":{label:"着色器·地形",color:"#26c6da"},
  "shader-decor":{label:"着色器·装饰",color:"#7e57c2"},
  "shader-sky":{label:"着色器·天空云",color:"#9575cd"},
  "shader-other":{label:"着色器·其它",color:"#78909c"},
  "scene":{label:"场景",color:"#cfd8dc"},
};
const EDGE_COLOR = {extends:"#ff6b81",preload:"#5cc8ff",load:"#5cc8ff",
  shader:"#57d9a3",scene:"#f7b955",ref:"#b48cff"};

let graph = EMBEDDED;
const cv = document.getElementById("cv"), ctx = cv.getContext("2d");
const tip = document.getElementById("tip"), panel = document.getElementById("detail");
let W=0,H=0,DPR=window.devicePixelRatio||1;
let view={x:0,y:0,k:1};
let hiddenRoles=new Set();
let selected=null, hovered=null, dragNode=null, panning=false, lastMouse=null;
let pinned=new Set();
let searchTerm="";

function resize(){const r=cv.getBoundingClientRect();W=r.width;H=r.height;
  cv.width=Math.round(W*DPR);cv.height=Math.round(H*DPR);ctx.setTransform(DPR,0,0,DPR,0,0);}
window.addEventListener("resize",resize);

// ---- 初始化节点位置（按角色分环，核心在内、工具在外）----
function seedPositions(){
  const order=Object.keys(ROLE_META);
  const groups={};
  graph.nodes.forEach(n=>{(groups[n.role]=groups[n.role]||[]).push(n)});
  const cx=0, cy=0;  // 世界坐标以原点为中心；w2s 负责映射到屏幕中心
  const ringOf={entry:0,world:1,kernel:1,grass:2,style:2};
  order.forEach((role,gi)=>{
    const arr=groups[role]||[];
    const isCore=role.startsWith("core-"), isTool=role.startsWith("tool-");
    const radius = isCore? Math.min(W,H)*0.16 : isTool? Math.min(W,H)*0.40 : Math.min(W,H)*0.31;
    const baseAng = (gi/order.length)*Math.PI*2;
    arr.forEach((n,i)=>{
      const a=baseAng + (i/arr.length)*0.9;
      n.x=cx+Math.cos(a)*radius+(Math.random()-.5)*30;
      n.y=cy+Math.sin(a)*radius+(Math.random()-.5)*30;
      n.vx=0;n.vy=0;
      n.r=6+Math.min(n.in+n.out,14)*0.9+(n.role==="core-entry"?6:0);
    });
  });
}

// ---- 力导向模拟 ----
let alpha=1;
function step(){
  if(alpha<0.005) return;
  const nodes=graph.nodes.filter(n=>!hiddenRoles.has(n.role));
  const byId={}; nodes.forEach(n=>byId[n.id]=n);
  const kRep=1400, kSpring=0.012, kCenter=0.0016, damp=0.86;
  const cx=0, cy=0;
  for(let i=0;i<nodes.length;i++){
    const a=nodes[i];
    for(let j=i+1;j<nodes.length;j++){
      const b=nodes[j];
      let dx=b.x-a.x, dy=b.y-a.y, d2=dx*dx+dy*dy+0.01;
      if(d2>360000) continue;
      const d=Math.sqrt(d2), f=kRep/d2;
      const fx=dx/d*f, fy=dy/d*f;
      a.vx-=fx;a.vy-=fy;b.vx+=fx;b.vy+=fy;
    }
  }
  graph.edges.forEach(e=>{
    const a=byId[e.source], b=byId[e.target]; if(!a||!b)return;
    const dx=b.x-a.x, dy=b.y-a.y, d=Math.sqrt(dx*dx+dy*dy)+0.01;
    const rest=e.primary==="ref"?130:95;
    const f=(d-rest)*kSpring;
    const fx=dx/d*f, fy=dy/d*f;
    a.vx+=fx;a.vy+=fy;b.vx-=fx;b.vy-=fy;
  });
  nodes.forEach(n=>{
    n.vx+=(cx-n.x)*kCenter; n.vy+=(cy-n.y)*kCenter;
    if(pinned.has(n.id)||n===dragNode){n.vx=0;n.vy=0;return;}
    n.vx*=damp;n.vy*=damp;
    const sp=Math.hypot(n.vx,n.vy), cap=18;
    if(sp>cap){n.vx=n.vx/sp*cap;n.vy=n.vy/sp*cap;}
    n.x+=n.vx*alpha; n.y+=n.vy*alpha;
  });
  alpha*=0.994;
}

// ---- 绘制 ----
function w2s(x,y){return {x:(x-view.x)*view.k+W/2, y:(y-view.y)*view.k+H/2};}
function draw(){
  ctx.clearRect(0,0,W,H);
  const related = selected ? new Set([selected.id]) : null;
  if(selected) graph.edges.forEach(e=>{if(e.source===selected.id)related.add(e.target);if(e.target===selected.id)related.add(e.source);});
  // 边
  graph.edges.forEach(e=>{
    const a=graph.nodes.find(n=>n.id===e.source), b=graph.nodes.find(n=>n.id===e.target);
    if(!a||!b)return;
    if(hiddenRoles.has(a.role)||hiddenRoles.has(b.role))return;
    const p=w2s(a.x,a.y), q=w2s(b.x,b.y);
    let dim = selected && !(related.has(e.source)&&related.has(e.target));
    const color=EDGE_COLOR[e.primary]||"#889";
    ctx.globalAlpha=dim?0.08:(hovered&&(hovered===a||hovered===b)?0.95:0.42);
    ctx.strokeStyle=color; ctx.lineWidth=(e.primary==="extends"?2.0:1.2);
    ctx.setLineDash(e.primary==="ref"?[4,3]:[]);
    ctx.beginPath();ctx.moveTo(p.x,p.y);ctx.lineTo(q.x,q.y);ctx.stroke();
    ctx.setLineDash([]);
    // 箭头
    const ang=Math.atan2(q.y-p.y,q.x-p.x), ar=5;
    const ex=q.x-Math.cos(ang)*(b.r*view.k+2), ey=q.y-Math.sin(ang)*(b.r*view.k+2);
    ctx.fillStyle=color;ctx.beginPath();
    ctx.moveTo(ex,ey);
    ctx.lineTo(ex-Math.cos(ang-.5)*ar,ey-Math.sin(ang-.5)*ar);
    ctx.lineTo(ex-Math.cos(ang+.5)*ar,ey-Math.sin(ang+.5)*ar);
    ctx.closePath();ctx.fill();
  });
  ctx.globalAlpha=1;
  // 节点
  graph.nodes.forEach(n=>{
    if(hiddenRoles.has(n.role))return;
    const p=w2s(n.x,n.y), r=Math.max(3,n.r*view.k);
    const meta=ROLE_META[n.role]||{color:"#888"};
    let dim = selected && !related.has(n.id);
    const isHL = hovered===n || selected===n;
    ctx.globalAlpha=dim?0.18:1;
    if(isHL){ctx.shadowColor=meta.color;ctx.shadowBlur=16;}
    ctx.fillStyle=meta.color;ctx.beginPath();ctx.arc(p.x,p.y,r,0,7);ctx.fill();
    ctx.shadowBlur=0;
    if(pinned.has(n.id)){ctx.strokeStyle="#fff";ctx.lineWidth=1.5;ctx.beginPath();ctx.arc(p.x,p.y,r+3,0,7);ctx.stroke();}
    const showLabel = view.k>0.55 || n.role==="core-entry";
    if(showLabel && !dim){
      ctx.fillStyle=isHL?"#fff":"#c6d4e8";
      ctx.font=(isHL?"600 ":"")+Math.max(10, Math.min(13,11*view.k))+"px Segoe UI, Microsoft Yahei";
      ctx.textAlign="center";ctx.textBaseline="top";
      ctx.fillText(n.name,p.x,p.y+r+3);
    }
    if(searchTerm && n.name.toLowerCase().includes(searchTerm)){
      ctx.strokeStyle="#fff";ctx.lineWidth=2;ctx.beginPath();ctx.arc(p.x,p.y,r+5,0,7);ctx.stroke();
    }
  });
  ctx.globalAlpha=1;
}

// ---- 交互 ----
function screenToWorld(sx,sy){return {x:(sx-W/2)/view.k+view.x, y:(sy-H/2)/view.k+view.y};}
function hit(sx,sy){
  let best=null,bd=1e9;
  graph.nodes.forEach(n=>{
    if(hiddenRoles.has(n.role))return;
    const p=w2s(n.x,n.y), d=Math.hypot(p.x-sx,p.y-sy);
    if(d<Math.max(8,n.r*view.k+3)&&d<bd){bd=d;best=n;}
  });
  return best;
}
function pos(e){const r=cv.getBoundingClientRect();return {x:e.clientX-r.left,y:e.clientY-r.top};}

cv.addEventListener("mousedown",e=>{
  const {x,y}=pos(e); const n=hit(x,y);
  if(n){dragNode=n;n.fx=x;n.fy=y;}
  else{panning=true;lastMouse={x,y};cv.classList.add("drag");}
});
window.addEventListener("mousemove",e=>{
  const {x,y}=pos(e);
  if(dragNode){
    const w=screenToWorld(x,y);dragNode.x=w.x;dragNode.y=w.y;dragNode.vx=0;dragNode.vy=0;alpha=Math.max(alpha,.3);
  }else if(panning){
    view.x-=(x-lastMouse.x)/view.k;view.y-=(y-lastMouse.y)/view.k;lastMouse={x,y};
  }else{
    const n=hit(x,y);
    if(n!==hovered){hovered=n;showTip(n,x,y);}
    else if(n){tip.style.left=(x+14)+"px";tip.style.top=(y+14)+"px";}
  }
});
window.addEventListener("mouseup",e=>{
  if(dragNode){dragNode=null;}
  if(panning){panning=false;cv.classList.remove("drag");}
});
cv.addEventListener("dblclick",e=>{const {x,y}=pos(e);const n=hit(x,y);if(n){focusNode(n);}});
cv.addEventListener("wheel",e=>{
  e.preventDefault();const {x,y}=pos(e);const before=screenToWorld(x,y);
  view.k*=e.deltaY<0?1.12:0.89;view.k=Math.max(.2,Math.min(4,view.k));
  const after=screenToWorld(x,y);view.x+=before.x-after.x;view.y+=before.y-after.y;
},{passive:false});

function showTip(n,x,y){
  if(!n){tip.style.opacity=0;return;}
  const meta=ROLE_META[n.role]||{label:n.role};
  tip.innerHTML=`<div class="t">${n.name}</div><div class="m">${meta.label} · ${n.path}</div>`+
    (n.class_name?`<div class="m">class_name ${n.class_name}</div>`:"")+
    `<div class="m">依赖 ${n.out} · 被引用 ${n.in} · ${n.lines} 行</div>`;
  tip.style.opacity=1;tip.style.left=(x+14)+"px";tip.style.top=(y+14)+"px";
}
function focusNode(n){view.x=n.x;view.y=n.y;view.k=Math.max(view.k,1.15);alpha=Math.max(alpha,.3);}

// ---- 侧栏 ----
function relList(ids,label){
  if(!ids.length)return `<h3>${label}</h3><div class="empty">无</div>`;
  const rows=ids.map(id=>{
    const e=arguments.callee&&null; return id;
  });
  return "";
}
function showDetail(n){
  const meta=ROLE_META[n.role]||{label:n.role};
  const outgoing=graph.edges.filter(e=>e.source===n.id);
  const incoming=graph.edges.filter(e=>e.target===n.id);
  const row=(id,kinds)=>{
    const t=graph.nodes.find(x=>x.id===id);if(!t)return "";
    return `<div class="rel" data-id="${id}"><span>${t.name}</span><span class="k">${kinds.join("·")}</span></div>`;
  };
  panel.innerHTML=
    `<h2 style="color:${meta.color}">${n.name}</h2>`+
    `<div class="path">${n.path}</div>`+
    `<div class="desc">${n.desc||"（无描述）"}</div>`+
    `<div class="stat"><div><b>${n.out}</b><span>依赖出度</span></div>`+
      `<div><b>${n.in}</b><span>被引用</span></div>`+
      `<div><b>${n.lines}</b><span>代码行</span></div></div>`+
    (n.class_name?`<div class="path">class_name ${n.class_name}${n.extends&&!ENGINE.has(n.extends)?" · extends "+n.extends:""}</div>`:"")+
    `<h3>它依赖 →（${outgoing.length}）</h3>`+
    (outgoing.length?outgoing.map(e=>row(e.target,e.kinds)).join(""):`<div class="empty">无</div>`)+
    `<h3>被谁引用 ←（${incoming.length}）</h3>`+
    (incoming.length?incoming.map(e=>row(e.source,e.kinds)).join(""):`<div class="empty">无</div>`);
  panel.querySelectorAll(".rel").forEach(el=>{
    el.onclick=()=>{const t=graph.nodes.find(x=>x.id===el.dataset.id);if(t){selected=t;showDetail(t);focusNode(t);}};
  });
}
const ENGINE=new Set(["RefCounted","Node","Node3D","Node2D","CharacterBody3D","SceneTree","Object","Resource","CanvasLayer","Control"]);

function showOverview(){
  const total=graph.meta.node_count, ec=graph.meta.edge_count;
  const counts={};
  graph.nodes.forEach(n=>counts[n.role]=(counts[n.role]||0)+1);
  const items=Object.entries(ROLE_META).map(([k,m])=>counts[k]?`<div><span class="swatch" style="background:${m.color}"></span>${m.label}: <b>${counts[k]}</b></div>`:"").join("");
  panel.innerHTML=
    `<h2>项目脚本全景</h2><div class="path">生成于 ${graph.meta.generated_at}</div>`+
    `<div class="desc">本图由扫描器自动解析全部 <b>.gd / .gdshader / .tscn</b> 生成：箭头方向表示「依赖 →」。悬停看摘要，点击节点进入详情并可跳转到相邻脚本。</div>`+
    `<div class="stat"><div><b>${total}</b><span>脚本/资源</span></div><div><b>${ec}</b><span>依赖关系</span></div><div><b>${Object.keys(counts).length}</b><span>类别</span></div></div>`+
    `<h3>分类统计</h3><div class="ov">${items}</div>`+
    `<h3>如何动态更新</h3><div class="ov">脚本改动后：① 重新运行 <b>python tools/script_graph.py</b> 生成新页面；或用 <b>--serve</b> 启动后点上方「重新扫描」实时刷新。</div>`;
}

cv.addEventListener("click",e=>{
  if(dragNode||panning)return;
  const {x,y}=pos(e), n=hit(x,y);
  if(n){selected=n;showDetail(n);alpha=Math.max(alpha,.25);}
  else{selected=null;showOverview();}
});

// ---- 控件 ----
document.getElementById("rescan").onclick=async()=>{
  if(!LIVE){
    const err=document.getElementById("err");
    err.textContent="离线模式无法重扫：请重新运行 python tools/script_graph.py，或用 --serve 启动本地服务。";
    err.style.display="block";setTimeout(()=>err.style.display="none",4200);return;
  }
  try{
    const r=await fetch("/api/graph.json?t="+Date.now());
    graph=await r.json();selected=null;hovered=null;pinned.clear();
    seedPositions();alpha=1;buildLegend();showOverview();document.getElementById("meta").textContent=metaText();
  }catch(err){alert("重新扫描失败："+err)}
};
document.getElementById("relayout").onclick=()=>{seedPositions();alpha=1;};
document.getElementById("fit").onclick=()=>{view={x:0,y:0,k:1};};
document.getElementById("search").oninput=e=>{searchTerm=e.target.value.trim().toLowerCase();};
document.getElementById("search").onkeydown=e=>{
  if(e.key==="Enter"){const n=graph.nodes.find(n=>n.name.toLowerCase().includes(searchTerm));if(n){selected=n;showDetail(n);focusNode(n);}}
};

function metaText(){return `${graph.meta.node_count} 节点 · ${graph.meta.edge_count} 依赖 · ${graph.meta.generated_at}`;}
function buildLegend(){
  const box=document.getElementById("lgItems");box.innerHTML="";
  const counts={};graph.nodes.forEach(n=>counts[n.role]=(counts[n.role]||0)+1);
  Object.entries(ROLE_META).forEach(([k,m])=>{
    if(!counts[k])return;
    const d=document.createElement("div");d.className="lg";
    d.innerHTML=`<span class="dot" style="background:${m.color}"></span>${m.label} (${counts[k]})`;
    d.onclick=()=>{if(hiddenRoles.has(k)){hiddenRoles.delete(k);d.classList.remove("off");}else{hiddenRoles.add(k);d.classList.add("off");}alpha=Math.max(alpha,.4);};
    box.appendChild(d);
  });
}

// ---- 启动 ----
resize();seedPositions();buildLegend();showOverview();
document.getElementById("meta").textContent=metaText();
function loop(){step();draw();requestAnimationFrame(loop);}loop();
setTimeout(()=>{alpha=Math.max(alpha,.6);},1500);
</script>
</body>
</html>
"""


def render_html(graph: dict, live: bool) -> str:
    payload = json.dumps(graph, ensure_ascii=False).replace("</", "<\\/")
    return HTML_TEMPLATE.replace("__GRAPH_JSON__", payload).replace("__LIVE__", "true" if live else "false")


def run_server(port: int):
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path.startswith("/api/graph.json"):
                data = json.dumps(build_graph(), ensure_ascii=False).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
            else:
                data = render_html(build_graph(), live=True).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        def log_message(self, fmt, *args):
            sys.stderr.write("[script_graph] " + (fmt % args) + "\n")

    srv = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    print(f"脚本关联图服务已启动： http://127.0.0.1:{port}  （Ctrl+C 退出）")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        print("\n已停止。")
        srv.shutdown()


def main():
    ap = argparse.ArgumentParser(description="扫描 GDScript 依赖并生成交互式关联图")
    ap.add_argument("-o", "--output", default=str(ROOT / "script_graph.html"), help="输出 HTML 路径")
    ap.add_argument("--json", action="store_true", help="仅输出图数据 JSON 到 stdout")
    ap.add_argument("--serve", action="store_true", help="启动本地服务，支持页面内实时重扫")
    ap.add_argument("-p", "--port", type=int, default=8765, help="--serve 端口")
    ap.add_argument("--include-baseline", action="store_true",
                    help="把 baseline/ 历史快照与 _lib_sources/ 一并纳入（默认排除）")
    args = ap.parse_args()

    global EXCLUDE_TOP
    if args.include_baseline:
        EXCLUDE_TOP = set()
    graph = build_graph()
    if args.json:
        print(json.dumps(graph, ensure_ascii=False, indent=2))
        return
    if args.serve:
        run_server(args.port)
        return
    out = Path(args.output)
    out.write_text(render_html(graph, live=False), encoding="utf-8")
    print(f"扫描完成：{graph['meta']['node_count']} 个脚本/资源，{graph['meta']['edge_count']} 条依赖")
    print(f"已生成：{out}")
    print("离线打开即可交互；脚本变动后重新运行本命令即可更新，或用 --serve 实时刷新。")


if __name__ == "__main__":
    main()
