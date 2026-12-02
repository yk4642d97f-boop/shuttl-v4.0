# 开发说明

## 版本与架构

Shuttl 采用纯云端分析架构：iOS 客户端负责录制、Pre-Flight Alignment（实时球场框线引导与外参锁定）以及结果交互复盘；云端后端负责视频存储、AI 追踪、球路分类（含 `rally_prior_ss22.json` HMM 先验）与三维重建。

模型权重（TrackNet / RTMPose / HitNet / BST 等）与比赛视频需按部署环境自行准备；公开仓库保留完整源码、测试与配置模板。

## iOS

工程配置为 Xcode 16.2、Swift 5.10，最低 iOS 17.0。项目入口是 `iOS/Shuttl.xcodeproj`，工程配置源为 `iOS/project.yml`（安装 XcodeGen 后可运行 `xcodegen generate` 重新生成）。

准备开发环境时需要：

1. 在 Xcode 中设置自己的开发团队和 Bundle Identifier；默认模板为 `com.example.shuttl`。
2. 在 `iOS/Resources/Info.plist` 设置自己的后端地址 `ShuttlAPIBaseURL`（默认占位 `https://api.example.com`，`ShuttlCloudAnalysisEnabled` 已开启）。
3. 真机运行可完整体验 Pre-Flight 实时球场框线引导；无真机相机时可通过 `-UIDemoMode -UIDemoTab record -UIDemoCourtLock warning` 在模拟器预览框线状态。

## 后端

后端工程要求 Python 3.12+；依赖见 `backend/requirements.txt`。云端模型依赖另见 `backend/requirements-cloud-models.txt` 和 `backend/requirements-cloud-models-cuda.txt`。

配置入口：

- `backend/.env.example`：数据库、Redis、认证和存储配置示例。复制为自己的 `.env` 后设置真实配置；示例值不能直接用于公网部署。`ENVIRONMENT` 默认是 `production`，此时 API 拒绝用占位或短于 32 字符的 `SECRET_KEY` 启动（可用 `openssl rand -hex 32` 生成）；只有本机开发设为 `development` 才允许占位密钥。`CORS_ORIGINS` 默认为空（原生 App 不需要 CORS）。
- `backend/app/main.py`：FastAPI 应用。
- `backend/app/worker.py`：Celery 应用。
- `backend/docker-compose.yml`：API、worker、dispatcher、PostgreSQL 和 Redis 的开发编排。
- `backend/app/services/tracking/tasks.py`：推理模型与运行选项入口。

启动 API 不代表推理权重已就绪；可请求 `GET /ready` 查看各云端模型文件与权重就绪状态（`models` 字段），再用合法测试录像进行端到端验收。

## 测试

- 后端：在 `backend/` 下运行 `python -m pytest`。依赖真实数据的用例（TrackNetV2 Test split、姿态与检测权重、DELIVERY_R2 计分向量、旋转视频语料）在数据缺失时自动跳过；PostgreSQL / Docker 契约测试需按各测试文件开头的说明设置环境变量。BWF 计分由 `tests/bwf_reference.py`（按 BWF 规则独立实现的裁判）在数千场随机比赛上逐字段对拍，不依赖外部数据。
- Swift 包：在各包目录运行 `swift test`。`ShuttlCore` / `ShuttlCourt` 的对拍夹具已随仓库提供，可在 `backend/` 下用 `python -m scripts.swift_fixtures.core`、`python -m scripts.swift_fixtures.court primitives manual images gates` 重新生成（需 OpenCV 4.11，与 Swift 移植逐位对齐的版本）；体积较大的 `court fallback` / `sweep2` / `colour` 与需要真实片段的夹具不入库，缺失时对应测试跳过。
- App 测试使用的 `iOS/Tests/Fixtures/cloud_archive.json` 由 `backend/tests/test_mobile_archive.py` 校验与后端输出一致，`SHUTTL_WRITE_FIXTURES=1` 时重写。
