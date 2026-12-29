# APEX · 弯心

全新 iOS OBD 车辆信息 App（SwiftUI，Bundle `com.afu.apex`）。
竞速科技风 + 液态玻璃大圆角，六屏：首页 / 驾驶舱 / 数据 / 诊断 / 行程 / 我的。

- OBD 通信复用已验证 AD20 协议核心（`Apex/Core/`，来源 ct5_ipa obd-platform d32f2dc3，协议未改）
- 数据真实读取，无数据显 `--`，不估算冒充实测
- 安吉星行程：凭据只存手机 Keychain，行程只存手机本地 SQLite；仓库与 IPA 内无任何凭据/token/VIN/行程数据，只有接口与刷新逻辑
- 打包：GitHub Actions 公共 macOS runner 无签名构建，产物 `APEX-v<MARKETING_VERSION>.ipa`（版本唯一来源 `project.yml`）
