# Shuttl

**让每一拍，都有数据可循。**

Shuttl 是一款 AI 羽毛球分析软件：融合视觉追踪、时序击球识别与空气阻力物理建模，从单机位比赛录像中提取击球、球路与球员运动信息，并估算三维轨迹、球速和落点，为逐拍复盘提供依据。

**Swift · Python / PyTorch · FastAPI / Celery · Pre-Flight 实时球场引导 · 单目三维重建**

本仓库包含纯云端架构的 iOS 客户端与后端分析引擎：iOS 端专注低延迟拍摄、**Pre-Flight Alignment（实时取景框线引导）**、相机内参采集、三脚架移动记录与结果复盘；云端负责 AI 检测、球员跟踪、击球与回合推断、三维物理飞行重建和 BWF 计分，另有可选的学习型击球模型与 Rally-Grammar HMM 球路解码。

## 核心架构与特性

### 1. Pre-Flight Alignment（实时取景框线引导）

开拍前在 `RecordingView` 叠加实时球场投影线框，端上轻量几何标定实时诊断远端底线遮挡、机位过低导致透视过扁（`farEndTooFlat` > 0.22 m/px）、边线出画或倾斜问题，并以琥珀色/绿色引导提示；若复杂光线下 8 秒未自动锁定，提供安静的「手动锁定四角」预锁定入口。开拍瞬间将 `camera_hint`、`focal_hint_px` 与 `camera_moved_at_seconds` 一并锁入任务输入传给云端：`refine_camera` 先在视频帧上局部精调手机给的相机，四角漂移不超过 12 px 才采纳，否则回退到全自动标定，避免“分析半天却提示未识别球场”（`camera_moved_at_seconds` 目前只写入诊断信息）。

### 2. 从单机位画面估算三维飞行与球路语法解码

结合球场几何、相机标定、重力和二次空气阻力，使用多初始解优化与数值积分拟合羽毛球飞行，并输出三维轨迹、初速度、落点与不确定度；默认流水线用可解释的规则与统计推断完成击球检测、击球方解码（2 状态 HMM 前向-后向）、回合切分和 BWF 计分；可选的 BST 球路分类层（需 HitNet、BST、RTMPose 权重，仅单打，默认关闭）再结合 ShuttleSet22 回合状态转移先验（`rally_prior_ss22.json`），用 24 状态 HMM 的前向-后向后验（`decode_rally_grammar`）抑制违背羽毛球对抗语法的误判序列。

代码入口：[分析流水线](backend/app/services/tracking/pipeline_v2.py)、[回合与计分](backend/app/services/tracking/rally.py)、[球路分类与 HMM](backend/app/services/tracking/bst.py)、[三维重建](backend/app/services/tracking/reconstruct3d.py)、[Pre-Flight 引擎](iOS/Packages/ShuttlPresent/Sources/ShuttlPresent/CourtLock)。

### 3. 纯云端克制流水线

iOS 客户端采用 Swift / SwiftUI / SwiftData，彻底移除端上重型全量模型推理与热控/排队妥协；录制完成后直接走云端异步管线（创建 → 上传 → 分析 → 轮询 → 取回完整归档），配合端上轻量 7-Package 模块拆分与云端 `/ready` 模型就绪健康检查。

## 可复现的合成端到端基准

无需任何模型权重或数据集，在 `backend/` 下运行即可复现（合成回合，注入漏检、误检与抖动后走完整条链路；种子 1000–1029 未参与开发调参，共 150 个回合、1,007 拍、10.9 万帧）：

```bash
python scripts/benchmark.py --stage e2e --n 30 --rallies 5 --seed 1000
```

| 指标 | 结果 |
| --- | ---: |
| 轨迹关联帧级 F1 | 0.962 |
| 击球检测 F1（±3 帧） | 0.794 |
| 落点中位误差 | 6.7 cm |
| 初速度中位误差 | 4.0 km/h |
| 回合切分 F1 | 0.885 |
| 胜方判定准确率 | 79.3% |
| 球种准确率 | 84.9% |

注意：合成数据与三维重建使用同一空气阻力模型，这些数字偏乐观，只反映算法链路在已知物理下的上限，不能替代真实比赛的独立真值评测。

## 已记录的实验结果

以下是历史研究仓库 [`shuttl`](https://github.com/yk4642d97f-boop/shuttl) 中 **2026-10-07** 的研究结果，未在本次公开整理中重新运行；被评测的 HitNet 在 v4.0 中是可选组件（默认关闭），评测时的输入特征来自当时的端上提取器。它们描述候选模型及指定评测条件，不等同于任意录像上的完整 App 准确率，也不构成全球排名。

| 指标 | 原基线 | 新候选 | 评测范围 |
| --- | ---: | ---: | --- |
| 击球检测 F1，容差 ±2 帧 | 92.12% | **94.55%** | 5 场既有单打测试比赛，3,499 次标注击球 |
| 击球检测 F1，容差 ±2 帧 | 94.70% | **96.97%** | 本轮 HitNet 训练和选模之外的 2 场隔离评测 |
| 首拍检出率 | 50.5% | **78.9%** | 上述 5 场既有测试比赛，426 次首拍 |
| 击球时刻与球种联合 F1 | 80.18% | **81.53%** | 同一组 5 场测试，3,320 次具有可用球种标签的事件 |

详见历史仓库中的 [HitNet 模型卡](https://github.com/yk4642d97f-boop/shuttl/blob/main/research/cloud_upgrade/MODEL_CARD.md) 和 [击球与球种联测](https://github.com/yk4642d97f-boop/shuttl/blob/main/research/cloud_upgrade/STROKE_CHAIN_REPORT.md)（`research/` 目录不随本仓库发布）。这些评测基于标注回合范围；联合 F1 评测时尚未包含 v4.0 新增的 HMM 语法层；连续休息段误报、新球馆、双打、球速和落点的独立真值精度仍需专门验证。模型卡中的候选状态以该实验日期为准。

## 浏览源码

| 目录 | 内容 |
| --- | --- |
| [`iOS/`](iOS/) | Swift 应用（7 个精简模块：Core / Design / Court / Present / CalibrationUI / ResultsUI / Runtime）、Pre-Flight 取景引导与测试 |
| [`backend/`](backend/) | FastAPI / Celery 云端分析引擎、v2 追踪管线、BWF 计分（附独立裁判一致性测试）、可选 HMM 球路解码、物理重建及测试 |
| [`docs/GETTING_STARTED.md`](docs/GETTING_STARTED.md) | 开发环境、配置入口和缺失资源说明 |
| [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) | 第三方研究、代码与许可入口 |

## 开发与授权

从 [开发说明](docs/GETTING_STARTED.md) 开始。本仓库不是已部署的在线分析服务，也不包含可直接安装的 iPhone 应用。

源码公开供查看与技术交流；项目原创代码尚未指定统一的开源许可证。第三方代码保留其原许可和署名，详见 [授权说明](LICENSE.md)。
