# 旷野之息风格草地｜Godot 4.7.2 工作清单

> **引擎**：Godot 4.7.2 / Forward+（禁用 Compatibility）
> **目标**：草叶细长（约 1.0~1.4m）、高密度不见地面、整片草浪、尖端摆动明显而根部不动、去塑料感
> **铁律**：① 先读【参考链接表】再写代码；② 每项交付需附 场景树截图 + Inspector 参数 + 运行录屏；③ 任何“为帧率降密度”的改动必须先确认；④ `godot --headless --quit-after 3` 不得出现 SCRIPT ERROR

---

## 参考链接表（先读，后动手）

| 编号 | 用途 | 链接 |
|---|---|---|
| L1 | MultiMeshInstance3D 官方用法 | https://docs.godotengine.org/zh_CN/4.x/tutorials/3d/multimesh_instance_3d.html |
| L2 | Spatial Shader 官方参考 | https://docs.godotengine.org/zh_CN/4.x/tutorials/shaders/shader_reference/spatial_shader.html |
| L3 | 草 shader（顶点色/曲线/风，CC0） | https://godotshaders.com/shader/my-grass/ |
| L4 | 完整多网格草 shader（风+交互+日夜） | https://godotshaders.com/?p=7219 |
| L5 | 公告牌草 + 风 + 图集 | https://godotshaders.com/?p=14747 |
| L6 | 菲涅尔/边缘光（去塑料感） | https://docs.godotengine.org/zh_CN/4.x/tutorials/shaders/your_first_shader/your_second_3d_shader.html |
| L7 | OpenGrass 插件（4.7，MIT，可复用/可替代） | https://godotengine.org/asset-library/asset/5668 · https://github.com/javimosch/opengrass |
| L8 | 密度图+高度图驱动的实例化架构 | https://blog.csdn.net/weixin_30614109/article/details/98973003 |
| L9 | 可交互草（GDScript+Shader） | 掘金《使用 MultiMeshInstance3D 和 Shader 绘制可交互草》 |

---

## 任务 1｜草叶网格

- 尺寸 `0.08 × 1.2m`，宽高比 1:10，3~4 段，十字交叉 2 片，带自然弧度
- 顶点色 R：根=0、尖=1；UV.y：根=0、尖=1
- 尖端法线朝上 `NORMAL = vec3(0,1,0)`，平滑法线，禁 flat shading
- **验收**：正交视图下宽高比 ≈1:10、有可见弯曲、非直锥体
- **参考**：L1 / L3 / L5

## 任务 2｜撒点与分布

- `GrassScatter.gd`：输入 DensityMap（R8，双线性）+ HeightMap → 输出 MultiMeshInstance3D
- **泊松圆盘采样**，禁规则网格；近景 ≥800 株/m²
- 每株随机：Y 旋转 0~360°、倾斜 ±12°、高度 ×0.8~1.2；朝向贴合坡面法线
- Chunk/Grid 管理 + 三级 LOD：0~15m 完整 / 15~40m 简化 3 片 / >40m 贴片+距离渐强 Alpha Clip
- **验收**：俯视无规则排列；平视视线不透地；目标 100 万株、3~5 Draw Call
- **参考**：L1 / L7（先读其密度图与 Chunk 实现）/ L8
- **省时替代**：直接启用 OpenGrass 插件，跳过自研撒点

## 任务 3｜风（核心）

新建 `grass_wind.gdshader`，`render_mode cull_disabled, depth_prepass_alpha`：
- **阵风层**：世界 XZ 采样滚动 Perlin FBM 噪声，波宽 10~20m，决定风向与强弱
- **抖动层**：`sin(TIME*15 + phase)`，phase 由实例世界坐标 hash，邻株不同步
- **弯曲**：贝塞尔 p0 根（不动）→ p1 根+刚度 → p2 根+风向×弯曲量 → p3 尖端+位移；位移乘 `pow(UV.y, 1.4)`
- `sin` 由 (-1,1) 重映射到 (0,1)——只“倒下回摆”，不左右对称甩
- 尖端摆幅 ≥ 草高 25%；同份位移写进 shadow / depth_prepass pass
- **验收**：可见风浪从一侧推到另一侧；草尖大幅摆动、根部静止；关风后不抽搐
- **参考**：L3 / L4 / L5 / L2

## 任务 4｜光照与配色

- 双色梯度：根暗偏黄绿、尖亮受光；叠加噪声做枯斑混合
- 上半段（用 UV.y 作 mask）加假 SSS 透光 + 菲涅尔高光，根部不做
- 草法线与地形法线混合，保证光照连续
- 底部 AO：`pow(UV.y, 5.0)`
- 草根与地表共用同一张噪声扰动色，消除接缝
- **验收**：逆光草尖透光；日落光下草与地面无硬边
- **参考**：L4 / L6

## 任务 5｜氛围配套

- `ProceduralSkyMaterial` 暖色日落渐变 + Environment 高度雾（暖黄，随距离加浓）
- Glow 开、`tonemap_mode=ACES`、饱和度略升
- 草关实时阴影、用地形阴影
- 可选：角色挂 `OpenGrassBody3D` / 传玩家位置 uniform，实现踩草倒伏
- **验收**：截图与参考图（日落骑马草海）色调接近

## 任务 6｜性能与剔除

- Chunk AABB 视锥剔除；蓝噪声距离抽稀（无规则消失圈）
- 可选 HiZ 遮挡剔除（Forward+ depth texture 自降采样）
- `MultiMesh.instance_count` 动态裁剪，禁止每帧重建
- **验收**：200×200m、100 万株、桌面 GPU ≥60fps，附性能统计截图

## 任务 7｜最终自评

由 WorkBuddy 逐条截图打分，不达标回退对应任务：

| 项 | 目标 |
|---|---|
| 宽高比 | 1:8 ~ 1:12 |
| 株高 | 1.0~1.4m |
| 近景密度 | ≥800 株/m²，不透地 |
| 尖端摆幅 | ≥ 株高 25%，根部位移 0 |
| 分布 | 泊松圆盘，无网格 |
| 草浪 | 单向推进可辨 |
| 影子 | 与草同步摆 |
| 光照 | 尖透光、根 AO、无接缝 |

---

## 避坑（附在每项末尾）

1. `wind_direction` 不能为零向量，否则草整体消失
2. 位移必须乘 `pow(UV.y, k)`，根部必须不动，否则像布料平移
3. 相位用世界坐标 hash，别用 `INSTANCE_ID`
4. 风位移必须同步进 shadow / depth_prepass pass
5. 为帧率偷偷降密度 = 任务失败
6. 优先复用 L3/L4/L7 的现成结构，不从零重写