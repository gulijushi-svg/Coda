# N20xDuli/AM-Light

- 上游仓库：<https://github.com/N20xDuli/AM-Light>
- 参考提交：`f1defb4`
- 许可证：MIT License（Copyright (c) 2026 N20xDuli）

## 在 Coda 中的参考与改编范围

以下文件参考并改编了 `AM-Light` 的 Apple Music 网页鉴权、目录与逐字歌词方案：

- `Sources/Coda/Core/API/AppleMusicAuth.swift`：改编自 `src/am_api.rs` 中的公开 Developer JWT 抓取与评分逻辑（`get_public_dev_token` / `extract_best_dev_token`）、`Media-User-Token` 与 Cookie 字符串清洗（`normalize_user_token` / `looks_like_media_user_token` / `mask_user_token_preview`）以及 `/v1/me/account?meta=subscription`（含 401 刷新与 `/v1/me/recommendations` 回退）校验流程。
- `Sources/Coda/Core/API/AppleMusicAPI.swift`：改编自 `src/am_api.rs` 与 `src/lyrics.rs` 中的 `amp-api.music.apple.com` 分页参数合并（`build_next_amp_path`）、资料库歌单目录回退（`fetch_library_container_tracks`）、404 空库/分页终止处理以及官方 `syllable-lyrics` TTML 逐字歌词解析（`ttmlLocalizations` 优先、头部中文翻译/罗马音与行内 `x-translation`/`x-roman`/`x-bg` 处理）。
- `Sources/Coda/Core/API/AppleMusicWebLoginSession.swift`、`Sources/Coda/Features/Pages/AppleMusicLoginView.swift`：将 `src/web_am_player.rs` 中基于 Edge CDP 轮询 `window.MusicKit.getInstance().musicUserToken` 的交互登录流程移植为 macOS / iOS 通用原生隔离 `WKWebView` 实现，并补充 `WKHTTPCookieStore` `media-user-token` Cookie 回退提取。

## MIT 许可证全文

```text
MIT License

Copyright (c) 2026 N20xDuli

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
