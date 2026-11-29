# MotoNav for iOS

这是 [CharlesXu/MotoNav](https://github.com/CharlesXu/MotoNav) 的社区 iOS 移植，源码位于本 fork。适用于 iOS 17 及以上，搭配 Waveshare ESP32-S3-Touch-AMOLED-1.75 和 MotoNav 固件 7.8.11 使用。原项目的[非商业使用条款](../LICENSE.md)继续适用。

## 构建和安装

1. 用 Xcode 打开 `ios/MotoNav.xcodeproj`，选择 `MotoNav` scheme。
2. 在目标的 Signing & Capabilities 中启用自动签名并选择自己的开发团队。若 Bundle Identifier 已被占用，改用自己团队可用的标识。
3. 连接并解锁 iPhone，选择该设备作为运行目标，然后点击 Run。首次安装开发签名应用时，按 iPhone 的提示开启开发者模式。

工程使用 SwiftUI、MapKit、Core Location 和 Core Bluetooth，无需安装额外的第三方包。个人签名的有效期取决于所用开发团队。

## 功能与使用

- iPhone 可搜索地点、规划 Apple 地图驾车路线、语音播报和巡航测速。路线类型与 Apple 地图的驾车服务一致。
- 点击右上角「圆屏」，搜索附近 MotoNav 圆屏并按圆屏提示配对。打开「导航画面」选择固件内置的 12 种主题或转向箭头。龙珠雷达可直接显示路线，其他地图主题需要联网获取 Apple 道路或卫星底图。
- 和风天气为可选功能，在 App 内填写 API Host 和 API Key。Key 保存在 iPhone 钥匙串。
- 驾车引导、天气和蓝牙功能由此 fork 的 iOS 客户端实现。上游 Android 的高德摩托车算路、离线底图及音乐控制尚未移植。

iOS 0.2.2 已通过 Xcode 构建和 iPhone 安装、启动检查。路线、栅格编码与蓝牙分包已检查，圆屏主题的实机显示仍待验证。
