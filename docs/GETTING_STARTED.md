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

- `backend/.env.example`：数据库、Redis、认证和存储配置示例。复制为自己的 `.env` 后设置真实配置；示例值不能直接用于公网部署。
- `backend/app/main.py`：FastAPI 应用。
- `backend/app/worker.py`：Celery 应用。
- `backend/docker-compose.yml`：API、worker、dispatcher、PostgreSQL 和 Redis 的开发编排。
- `backend/app/services/tracking/tasks.py`：推理模型与运行选项入口。

启动 API 不代表推理权重已就绪；可请求 `GET /ready` 查看各云端模型文件与权重就绪状态（`models` 字段），再用合法测试录像进行端到端验收。
