# MotoNav for iOS 0.2.12

这是 [CharlesXu/MotoNav](https://github.com/CharlesXu/MotoNav) 的社区 iOS 移植。支持 iOS 17 及以上，可搭配 Waveshare ESP32-S3-Touch-AMOLED-1.75 和 MotoNav 固件 7.8.11 使用。原项目的[非商业使用条款](../LICENSE.md)继续适用。

## 构建和安装

1. 用 Xcode 打开 `ios/MotoNav.xcodeproj`，选择 `MotoNav` scheme。
2. 在目标的 Signing & Capabilities 中启用自动签名，选择自己的 Apple 开发团队。若默认 Bundle Identifier 已被占用，改用自己团队可用的标识。
3. 连接并解锁 iPhone，选中这台设备，然后点击 Run。首次安装开发签名应用时，按 iPhone 提示开启开发者模式。

工程使用 SwiftUI、MapKit、Core Location 和 Core Bluetooth，无需安装第三方软件包。免费 Apple 账号的开发签名有效期为 7 天。到期后，用同一团队和 Bundle Identifier 再次通过 Xcode Run 覆盖安装。

## 功能与使用

- **地图和搜索**。允许定位后，首页聚焦附近街道。搜索目的地时会提示地址和地点候选，点选即可规划 Apple 地图驾车路线。
- **导航和巡航**。支持语音播报、距离和车速显示，以及无需设定目的地的巡航模式。算路起点使用 Apple 地图的当前位置。
- **圆屏连接**。进入右上角「圆屏」，搜索设备。iPhone 弹出系统配对窗口时，输入圆屏显示的配对码。巡航或导航时，手机地图在跟随位置模式下与圆屏共用 iPhone 指南针朝向。
- **圆屏主题**。在「圆屏 → 导航画面」选择 12 种地图主题或转向箭头。龙珠雷达可直接显示路线，其他地图主题会联网获取 Apple 道路或卫星底图。
- **和风天气**。按需填写 API Host 和 API Key。Key 保存在 iPhone 钥匙串。

当前 iOS 版使用 Apple 地图驾车算路。上游 Android 的高德摩托车算路、离线底图和音乐控制尚未移植。
