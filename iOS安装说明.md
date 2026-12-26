# MC Weather Launcher Mobile（iOS / TrollStore）安装说明

应用显示名：**MC Weather** ｜ Bundle ID：`com.taijisectleader.mcweather` ｜ 版本：0.15.0

## 安装文件怎么选

- **推荐：`com.taijisectleader.mcweather.slimmed-0.15.0-ios-trollstore.tipa`（约 30 MB）**
  精简包，首次进入启动器后由应用自动下载对应版本的 Java 运行时，安装快、占用小。
- **备用：`com.taijisectleader.mcweather-0.15.0-ios-trollstore.tipa`（约 181 MB）**
  完整包，已内置 Java 8 / 17 / 21 / 25 运行时，适合不想在手机上下载 Java 的情况。

> 请使用带 `trollstore` 的 `.tipa` 文件安装（已写入 JIT / 提高内存上限的 entitlement），不要用普通 `.ipa`。

## TrollStore 安装步骤

1. 把 `.tipa` 文件保存到 iPhone 的「文件」App（或通过 AirDrop / 网盘下载到本机）。
2. 在「文件」中长按该文件 → **共享** → 选择 **TrollStore**（或在 TrollStore 里点右上角 `+` 选择该文件）。
3. 在 TrollStore 的安装确认页点击 **Install**，等待安装完成。
4. 回到桌面打开 **MC Weather**。

## 需要知道的限制（首版）

- 系统要求 **iOS 14.0 及以上**，建议 iPhone XS 及以上（官方不建议 iPhone XR / SE2）；iOS 17 / 18 的 JIT 可能需要在电脑辅助下开启，TrollStore 通常会自动启用 JIT。
- 本版本基于开源项目 **AngelAura Amethyst (iOS)**（GPL-3.0）构建，保留其启动引擎、微软登录、版本与 Forge / Fabric / OptiFine / Quilt 安装、触控与键鼠手柄支持。
- **电脑版专属功能尚未移植**：音乐播放/歌词、地图管理、服务器 AI 助手、游戏优化设置、自定义 URL 整合包等仍是电脑版功能。
- 这是首次构建的手机版，**尚未在真机验证**；如遇到闪退或启动失败，先确认 TrollStore 已为应用启用 JIT，再尝试完整包内置的 Java 运行时。
- 源码仓库：<https://github.com/TaijiSectLeader/rustmc-launcher-ios>（公开，遵循 GPL-3.0）。
