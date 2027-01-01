# LiblibAIStudio（LiblibAI 创作台 · iPad App 壳）

原生 WKWebView 壳 + 原生网络桥：
- `LiblibAIStudio/Resources/console.html` 是页面本体（22 个接口、表单向导、余额显示等，源码压缩后放在 `html_parts/part_*.txt`，CI 组装并校验 sha256）。
- `BridgeScript.swift` 注入脚本接管 `window.fetch`，通过 `webkit.messageHandlers.nativeFetch` 把请求交给原生；
- `NativeBridge.swift` 用 `URLSession` 发请求（不受浏览器 CORS 限制），把状态码和响应体回传给页面。
- App 内默认关闭"中转服务"（`window.__NATIVE_APP__ = true`），直接请求 `openapi.liblibai.cloud` 和 OSS。

注意：仓库里的 console.html 不含任何密钥，首次打开请在 App 左侧「密钥与连接设置」里填入自己的 AccessKey / SecretKey（保存在本机）。

构建：GitHub Actions `macos-15-intel` → 未签名 IPA → release `unsigned-latest`。
