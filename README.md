# 纸间 · PaperCompanion

<img src="Resources/Icon.png" width="128" height="128" alt="纸间应用图标">

纸间是用于阅读英文论文和编辑 LaTeX 的 macOS 应用。在 PDF 里选中文字即可查看中文翻译，或引用选段向 AI 提问。论文库保留分类、阅读进度和批注，写作工作区提供可编译的 PDF 预览和本地版本历史。

## 安装

- 需要 macOS 15 或更新版本，支持 Apple 芯片和 Intel Mac。
- 首次安装或从 1.6.0 之前的版本升级时，从 [Releases](https://github.com/JavisOS/papercompanion/releases/latest) 下载 macOS ZIP。解压后把 `纸间.app` 拖到「应用程序」。
- 官方发布版从 1.6.0 起可以在「纸间」菜单中选择「检查更新…」，发现新版本后直接安装。菜单中的「自动检查更新」控制后台检查。
- 发布包使用临时应用签名（ad hoc），尚未通过 Apple 公证。应用内更新由 Sparkle 单独验证更新清单和 ZIP 的签名。若系统拦截手动下载的应用，可核对下载来源和发布说明中的 SHA‑256，也可在本机从源码构建。

在顶部菜单栏打开「帮助 → 纸间帮助」，可以离线查阅操作指南，也可以搜「钥匙串」「缩放」或「编译日志」。[帮助文档](Resources/Help)

## 阅读论文

- 打开文字可选中的 PDF，选中英语段落，右侧会显示翻译。扫描件需要先添加 OCR 文本层。
- 导入时可仅本次阅读、存入论文库，或存入并通过 API 自动分类。
- 使用高亮、下划线和笔记记录重点。可导出带批注的 PDF 副本。
- 原文件在外部编辑器中改完后会自动刷新，尽量保留阅读位置和缩放。批注按 PDF 版本保存。论文库会优先查找同一磁盘上移动或改名的原件，并在需要时核对 SHA‑256。找不到原件时，可用「重新关联文件…」选取。
- 对于反复覆盖保存的草稿，可在导入时或论文库条目的右键菜单中开启「跟随此路径（适合草稿）」。纸间会加载覆盖到该路径的新 PDF。
- 在阅读区和写作区的 PDF 预览中，按住 Option（⌥）滚动鼠标滚轮，即可以指针位置为中心缩放。

## 解释与问答

- 在右栏打开「解释」，可以引用 PDF 选段提问，并将回答插入批注。解释可沿用翻译 API，也可配置单独的服务。
- 「查找论文上下文」在本机搜索当前 PDF 的相关段落，最多随问题发送 4 段，并在回答下方显示可跳转的页码。「联网搜索」按次启用，使用所配置接口和模型的网页搜索工具，返回的来源可以点击。
- 论文库内的完整聊天记录保存在本机，目录可在解释设置中更改。默认随请求发送最近 8 轮问答，可调为 1–20 轮或「不带历史」。开启自动压缩后，每有 8 轮完整问答移出近期窗口，会额外调用一次 API 更新摘要。
- 每条新回答显示接口返回的 token 用量。生成摘要的请求用量会单独显示。解释用到的选段、补充段落和所选历史会发送给你配置的 API。

## 学词汇与复习

阅读和写作工作区都有「词汇」面板，共用一个本机单词本。只有主动点击识别按钮时，纸间才会调用一次翻译 API 提取词汇。打开论文、切换面板和重新编译都不会触发词汇识别。

- 「正文识别进度」显示已完成的段落数、下一批页码和字符数。点「继续发现新词」优先处理尚未识别的正文，跳过已完成的句子。可提取的英文正文全部处理后会提示并收起全文识别按钮。进度表示正文覆盖范围，模型仍可能漏选词条。
- 每轮从 PDF 预览的最多 12 页抽取最多 12,000 个字符，附页码及摘录中已识别过的本文英文词条（最多 4,000 字符）。「只识别选区」只发送选中文字和页码，不影响正文进度。
- 每轮保留所有能在原文核对的有效词条。模型输出截断时保留完整条目并提示，不自动重试。新词点「加入单词本」，熟悉的勾「已掌握」。纸间会在本机过滤已推荐和学过的词。
- 每轮词汇、释义、例句、页码和用于核对进度的句子指纹都保存在本机，包括「仅本次阅读」时主动识别的结果。阅读区按 PDF 内容匹配，写作区按主文件路径匹配。重新编译后可复用未改动句子的进度。清空本文识别记录会重置正文进度，保留单词本。
- 每轮显示附带的历史英文词条数和 API 报告的 token 用量。选「本文全部 → 查看各轮用量」可离线比较各轮输入、输出和合计。未报告的用量和旧版缺失的记录不会按零计算。
- 按 **⇧⌘L** 打开单词本。支持「看英写中」「看中写英」、提示、答案比对和自评。复习记录保存在本机，练习不调用 API。详见[词汇帮助](Resources/Help/vocabulary.md)。

## 编辑 LaTeX

安装 MacTeX，或为 BasicTeX 补装 `latexmk`、SyncTeX 和你要用的 `pdflatex` 或 `xelatex`，以及项目依赖的宏包。然后在纸间打开项目文件夹或主 `.tex` 文件。项目有 `main.tex` 时会优先选择它，也可以手动选择主文件。

- 按住 Control 点击源码或 PDF，可以在两者间跳转。遇到公式、重复文字等歧义，位置可能只精确到附近行。
- 右栏切到「中译英」，在 PDF 里单击一句或拖选英文，纸间会尝试打开对应的子文件并选中源码。也可以在源码中选中文字或放置光标。无法确定选区时，纸间会提示手动选择。上下拖动分隔线可调整源码和中译英面板的比例，切换标签后仍会保留。
- 句子中有可识别的行内公式或引用时，点「沿用原句」直接改英文，或用「公式与引用」把编号插入中文草稿。英文中每个编号要保留一次，写入时会自动还原对应的 LaTeX。
- 输入中文，选择本机或 API，按 ⌘↩ 翻成英文。可以直接润色译文，点位置栏核对原文和将写入的 LaTeX，再点「确认替换」或「确认插入」。特殊字符会自动转义。在源码中按 ⌘Z 可撤销整次修改。详见[写作帮助](Resources/Help/writing.md)。
- 源码即时保存，停笔约 5 秒后重编译 PDF。右上角的编译按钮可立即刷新预览，导出按钮可选择保存路径。
- 源码改动在停笔约 3 分钟后进入版本历史，`⌃S` 或 `⌘S` 可立即记录一版。可以查看行差异、命名版本和恢复源码。

## 本机数据与 API

本机翻译使用 macOS 的 Translation 框架，首次使用时可能需要下载语言包。API 英译中会发送选中的文字。写作区中译英共用翻译 API，仅在主动翻译时发送「中文原意」里的内容。启用 API 自动分类时，会发送论文标题和开头的文字摘录。API 密钥保存在 macOS 钥匙串。

接口类型包括 OpenAI、Anthropic、DeepSeek、豆包（火山方舟）、Kimi、Qwen（阿里云百炼）、GLM、Gemini，以及 OpenAI 和 Anthropic 兼容中转。输入密钥后点「获取模型」，可以在服务商返回的列表中搜索和选择模型 ID。中转不提供列表时，可以手动填写并测试。百炼查询模型列表可填写对应的工作空间地址。

保存过的密钥在升级时会保留。macOS 可能要求临时签名的新版本再次授权，可在「API 设置」里点「授权已保存的密钥」。系统弹窗要的是「登录」钥匙串密码。选择「拒绝」会保留原密钥。

论文库记录、批注、阅读进度和写作历史保存在本机应用支持目录。导入论文库后，PDF 仍存放在你原来选择的位置。

## 从源码构建

需要带 macOS 26 或更新版 SDK 的 Xcode 或 Xcode Command Line Tools。从本仓库根目录运行下面的命令。

```bash
bash build.sh
```

构建完成后，双架构应用位于 `dist/纸间.app`。可用 `bash build.sh <输出目录>` 指定其他目录。

构建脚本会下载固定版本的 Sparkle 并校验发行包的 SHA-256。离线构建时，可通过 `PAPERCOMPANION_SPARKLE_ARCHIVE` 指定本地的 `Sparkle-2.10.1.tar.xz`。

解释功能的回归检查使用模拟 API。从仓库根目录运行以下命令即可检查请求、聊天记录、用量和联网开关。

```bash
test_directory=$(mktemp -d)
xcrun swiftc -module-cache-path "$test_directory/module-cache" \
  -o "$test_directory/check-explanation" scripts/check-explanation.swift \
  Sources/PaperAPI.swift Sources/ExplanationWebAPI.swift \
  Sources/ExplanationData.swift Sources/ExplanationModel.swift \
  Sources/PaperData.swift Sources/ReadingPosition.swift && \
  "$test_directory/check-explanation"
```

单词本、PDF 取词和手动识别的回归测试使用合成 PDF 和模拟接口，可运行 `bash scripts/check-vocabulary.sh`。测试不会向外部服务发送请求。

运行 `bash scripts/check-writing.sh` 可检查中译英模拟接口、选区匹配、写入保护和多文件同步。测试会在临时目录编译示例论文，需要 `latexmk`、`pdflatex` 和 `synctex`。

## 发布更新

应用内更新使用 Sparkle 验证签名后的更新清单和 ZIP。维护者负责在发布机的钥匙串保管 `io.yiban.papercompanion.updates` 账户下的 Sparkle Ed25519 私钥。仓库和发布包只包含公钥。

1. 用正确的 `CFBundleShortVersionString` 和递增的 `CFBundleVersion` 构建应用。保留框架中的符号链接，用 `ditto` 将应用打包为 `PaperCompanion-<版本>-macOS.zip`。
2. 将 [Sparkle 2.10.1](https://github.com/sparkle-project/Sparkle/releases/tag/2.10.1) 的完整发行包解压到本机，再运行下方命令。脚本会生成 `appcast.xml`，核对签名并输出 ZIP 的 SHA‑256。

   ```bash
   scripts/prepare-update.sh ./Sparkle-2.10.1 ./PaperCompanion-2.4.1-macOS.zip ./release-artifacts
   ```

3. 创建相同版本标签的 GitHub Release 草稿，附上原 ZIP、`appcast.xml` 和含 SHA‑256 的发布说明。确认附件齐全后再正式发布为最新稳定版本。应用会从最新 Release 读取 `appcast.xml`。

## 许可证

项目代码采用 [MIT 许可证](LICENSE)。Sparkle、SwiftMath 和随附的数学字体沿用各自许可证，见[第三方声明](THIRD-PARTY-NOTICES.txt)。
