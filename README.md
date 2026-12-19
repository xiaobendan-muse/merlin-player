# Fengplayer

自家版播放壳。以朋友授权的 MerlinPlayer 1.1.21 为底板独立发展，**不再跟进上游**：他改他的，我们改我们的。

- 显示名：Fengplayer
- 包名：`com.feng.player`（可与 MerlinPlayer 并存）
- 版本：0.2.0（订阅式源管理：一条订阅一张卡、开关、全部更新）
- 功能：Hamo JS 模块 + 猫源 + Emby + 八家网盘 + TMDB + 多播放内核 + 弹幕
- 未签名 IPA，需自签安装；打包已修只读框架导致签名工具写不进 `CodeResources` 的问题（chmod + 打包前只读拦截）。
