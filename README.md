# 纸间 · PaperCompanion

<img src="Resources/Icon.png" width="128" height="128" alt="纸间应用图标">

纸间是用于阅读英文论文和编辑 LaTeX 的 macOS 应用。在 PDF 里选中文字即可查看中文翻译。论文库保留分类、阅读进度和批注，写作工作区提供可编译的 PDF 预览和本地版本历史。

## 安装

- 需要 macOS 15 或更新版本，支持 Apple 芯片和 Intel Mac。
- 在本仓库的 **Releases** 下载 macOS ZIP，解压后把 `纸间.app` 拖到「应用程序」。从没有应用内更新的旧版本升级时，也使用这个方法。
- 发布包使用临时签名（ad hoc），目前未通过 Apple 公证。若系统拦截，先核对下载来源和发布说明中的 SHA‑256，也可按下面的步骤在本机从源码构建。
- 从 1.6.0 起，官方发布版会自动检查更新，也可以在「纸间」菜单中选择「检查更新…」。发现新版本后，点安装即可更新。菜单中的「自动检查更新」可以关闭后台检查。

## 阅读论文

- 打开文字可选中的 PDF，选中英语段落，右侧会显示翻译。扫描件需要先添加 OCR 文本层。
- 导入时可仅本次阅读、存入论文库，或存入并通过 API 自动分类。
- 使用高亮、下划线和笔记记录重点。可导出带批注的 PDF 副本。
- 论文库会跟踪同一磁盘上移动或改名的文件。已校验的本地 APFS 文件若路径和状态都未变，会直接打开。需要核对候选 PDF 时使用 SHA‑256。如果找不到原件，可用「重新关联文件…」选取。

## 编辑 LaTeX

安装 MacTeX，或为 BasicTeX 补装 `latexmk`、SyncTeX 和你要用的 `pdflatex` 或 `xelatex`，以及项目依赖的宏包。然后在纸间打开项目文件夹或主 `.tex` 文件。项目有 `main.tex` 时会优先选择它，也可以手动选择主文件。

- 按住 Control 点击源码或 PDF，可以在两者间跳转。遇到公式、重复文字等歧义，位置可能只精确到附近行。
- 源码即时保存，停笔约 5 秒后重编译 PDF。右上角的编译按钮可立即刷新预览，导出按钮可选择保存路径。
- 源码改动在停笔约 3 分钟后进入版本历史，`⌃S` 或 `⌘S` 可立即记录一版。可以查看行差异、命名版本和恢复源码。

## 本机数据与 API

本机翻译使用 macOS 的 Translation 框架，首次使用时可能需要下载语言包。选择 API 翻译时，选中的文字会发送给配置的服务；启用 API 自动分类时，会发送论文标题和开头的文字摘录。应用支持 OpenAI、Anthropic、DeepSeek 以及相应的 HTTPS 兼容服务，API 密钥保存在 macOS 钥匙串。

保存过的密钥在升级时会保留。macOS 可能要求临时签名的新版本再次授权，可在「API 设置」里点「授权已保存的密钥」。系统弹窗要的是「登录」钥匙串密码。选择「拒绝」会保留原密钥。

论文库记录、批注、阅读进度和写作历史保存在本机应用支持目录。导入论文库后，PDF 仍存放在你原来选择的位置。

## 从源码构建

需要带 macOS 26 或更新版 SDK 的 Xcode 或 Xcode Command Line Tools。从本仓库根目录运行下面的命令。

```bash
bash build.sh
```

构建完成后，双架构应用位于 `dist/纸间.app`。可用 `bash build.sh <输出目录>` 指定其他目录。

构建脚本会下载固定版本的 Sparkle 并校验发行包的 SHA-256。离线构建时，可通过 `PAPERCOMPANION_SPARKLE_ARCHIVE` 指定本地的 `Sparkle-2.10.1.tar.xz`。

## 发布更新

应用内更新使用 Sparkle 验证签名后的更新清单和 ZIP。维护者负责在发布机的钥匙串保管 `io.yiban.papercompanion.updates` 账户下的 Sparkle Ed25519 私钥。仓库和发布包只包含公钥。

1. 用正确的 `CFBundleShortVersionString` 和递增的 `CFBundleVersion` 构建应用。保留框架中的符号链接，用 `ditto` 将应用打包为 `PaperCompanion-<版本>-macOS.zip`。
2. 将 [Sparkle 2.10.1](https://github.com/sparkle-project/Sparkle/releases/tag/2.10.1) 的完整发行包解压到本机，再运行下方命令。脚本会生成 `appcast.xml`，核对签名并输出 ZIP 的 SHA‑256。

   ```bash
   scripts/prepare-update.sh ./Sparkle-2.10.1 ./PaperCompanion-1.6.0-macOS.zip ./release-artifacts
   ```

3. 创建相同版本标签的 GitHub Release 草稿，附上原 ZIP、`appcast.xml` 和含 SHA‑256 的发布说明。确认附件齐全后再正式发布为最新稳定版本。应用会从最新 Release 读取 `appcast.xml`。

## 许可证

项目代码采用 [MIT 许可证](LICENSE)。Sparkle、SwiftMath 和随附的数学字体沿用各自许可证，见[第三方声明](THIRD-PARTY-NOTICES.txt)。
