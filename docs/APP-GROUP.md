# App Group：App 和扩展

两个示例 App（`Example-Swift` 和 `Example`）都带一个“App 和扩展同时使用一个缓存”页面，以及三个真正的扩展：App 自己启动的自定义扩展（ExtensionFoundation，iOS 26）、小组件和操作扩展。它们各自是一个进程，用多进程模式（`multiProcess: true`）同时读写 App Group 容器里的同一个缓存目录。下表中的“扩展”指自定义扩展。用来确认：

- 两边能读到对方写的内容，写入不失败、不丢失；
- App 经过内存缓存（`HJCommonCache`）读，也不会读到扩展修改之前的旧值；
- 写入途中被挂起时，不会被系统终止（`0xDEAD10CC`）。

| 场景 | 内容 | 预期 |
| --- | --- | --- |
| existing | 目录已存在，两边同时写 | 两边的数据都完整 |
| new | 两边同时首次创建目录 | 两边的数据都完整 |
| clear | App 反复清空，扩展在写 | 写入不失败；刚写入的条目可能被清掉（gone right after），最后剩下的是末次清空之后写的 |
| follow | 扩展把一个 key 从 1 写到 3000，App 用 `HJCommonCache` 反复读它 | 0 次读到旧值（0 old） |
| media | 对图片、视频、资源缓存做同样的事：扩展写 400 次、App 读，再反过来；最后一方全部删除 | 0 old、0 wrong、last 400，删除后 still finds 0 of 4 |
| sdwebimage | 两边都用 SDWebImage，共用一个 `HJCommonCache`：App 加载 40 张图片，扩展按同样的地址加载（原文件已删除，只能来自缓存）；扩展把一张图片替换 400 次、App 反复查询；扩展清空。然后两边交换角色 | 对方加载时 40 from the cache；0 old、0 wrong、last 400；清空后 still finds 0 of 41 |
| observe | App 监听扩展修改的 key：隔 0.1 秒改一次共 40 次，连续改 3000 次，再改 3000 次后扩展立即退出 | heard 40 of 40；后两次最后收到的都是 3000 of 3000 |
| suspended | App 监听一个 key 后进入后台并被挂起，扩展在此期间写完最后的修改；随后 App 回到前台 | 恢复后立即收到通知，读到 300 of 300 |
| killed-writing | 扩展连续修改一个 key，并在随机时刻被强制结束，1 分钟内反复约 260 次 | 四个次数都是 0：内存里是旧值、下一次写入后仍是旧值、没有得知最后的修改、数值倒退 |
| killed-once | 扩展每次启动只改一次，并在写完前后被强制结束，1 分钟内反复约 130 次 | not heard of 0 times |
| widget | App 改 40 次，小组件每次读取并写回，App 监听写回的值；然后 App、扩展、小组件三个进程同时写；最后小组件从 1 写到 3000，App 反复读 | 0 of 40 times；三方数据都完整；0 old |
| action | 三个进程同时写、边写边读，与 widget 的后两步相同，第三个进程是操作扩展 | 三方数据都完整；0 old |
| action-outside | App 被挂起，在别的 App 里打开操作扩展写 300 次，再回到 App | 恢复后立即收到通知，读到 300 of 300 |
| background | App 一直写，切到后台 | 不被终止，已写成功的数据都在 |
| background-both | App 和扩展一直写，切到后台 | 都不被终止，已写成功的数据都在 |
| killed | App 和扩展一直写，强制结束 App | 已写成功的数据都在，缓存可以继续使用 |

## 在真机上运行

手机连线、解锁，然后在仓库根目录执行：

```bash
Scripts/test-on-device.sh <设备 UDID> [轮数，默认 3] [场景，默认全部]
```

默认测 `Example-Swift`。测 CocoaPods 的 `Example` 时，先在 `Example` 目录执行 `pod install`，再在命令前加 `HJ_EXAMPLE=Example`。

widget、action、action-outside 需要手动配合，只在写明场景名时运行：

- widget：先长按主屏幕上的 App 图标，在菜单顶部选小组件。系统会限制刷新次数，刚跑过几次后可能要等一两分钟才开始。
- action：脚本启动 App 后，在弹出的分享菜单里选 HJCache。
- action-outside：按脚本的提示操作。

脚本最后为每一轮打印 PASS 或 FAIL。数据丢失或写错、场景没有按时完成、App 在后台被终止，都算失败，这时脚本以状态 1 退出。

UDID 用 `xcrun devicectl list devices` 查看。也可以在 Xcode 里运行 App 手动点；测挂起时不要连着调试器，否则系统不会挂起 App。

- 需要 `DEVELOPMENT_TEAM` 能签 App Group `group.navy.HJCacheSwift`。换团队时，要一起改 Bundle ID、App Group、扩展点标识（两个工程的签名设置、`Scenario.swift`、`Assignment.swift`、`Extension.swift` 及其 `Info.plist`、entitlements 和脚本）。
- 三个扩展各要一个 App ID（`.probeext`、`.widget`、`.action`）。个人免费账号每 7 天最多新建 10 个 App ID；达到上限时，两个示例都不能在真机上签名，单元测试也只能在模拟器上跑。
- 两个示例的 Bundle ID 相同（`navy.HJCacheSwift`），共用上面的 App ID，后安装的会替换手机上的另一个。
- 代码只有一份，都在 `Example-Swift`：`HJCacheDemo/AppGroup`（页面和场景）、`HJCacheDemoShared`（各进程共用）、`HJCacheDemoExtension`、`HJCacheDemoWidget`、`HJCacheDemoAction`。`Example` 引用同一份：自定义扩展（ExtensionFoundation）和小组件只有 Swift 接口。`Example` 的 App 支持 iOS 15，这个页面从 iOS 26 起显示。
- 被终止时，崩溃报告在手机的“设置 > 隐私与安全性 > 分析与改进 > 分析数据”里。
