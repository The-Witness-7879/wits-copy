# Wit's Copy

A clipboard history for the macOS menu bar. Text, images and files you copy are kept on your Mac;
search them, pin them, tag them, and preview before you paste.

[中文说明](#中文说明)

Wit's Copy is built on [Maccy](https://github.com/p0deje/Maccy) by Alex Rodionov. It is an
independent derivative, not an official Maccy release, and keeps its own history, preferences
and update channel.

## Install

Download `WitsCopy-<version>-<build>.dmg` from [Releases](https://github.com/The-Witness-7879/wits-copy/releases/latest),
open it, and drag Wit's Copy into Applications. Requires macOS 14 or later.

The app is ad-hoc signed and not notarized by Apple. If macOS blocks the first launch, open
**System Settings → Privacy & Security** and choose **Open Anyway**. Pasting into other apps needs
Accessibility permission; macOS may ask for it again after an update.

Wit's Copy checks for updates once a day. Turn this off, or check manually, in
**Settings → General**. Updates are verified with this project's own signing key.

## Use

| Action | How |
|---|---|
| Open the panel | Menu bar icon, or <kbd>⇧</kbd><kbd>⌥</kbd><kbd>⌘</kbd><kbd>V</kbd> (configurable) |
| Reopen | Within one minute, resume the previous visible selection. After a minute (including sleep), select the first row in the current results. |
| Search | Start typing |
| Select / paste | Click selects; double-click pastes into the app you came from |
| Copy / paste the selection | <kbd>↩</kbd> copies; <kbd>⌥</kbd><kbd>↩</kbd> pastes |
| Pin / tag | <kbd>⌥</kbd><kbd>P</kbd> / <kbd>⌥</kbd><kbd>T</kbd>, or right-click a row |
| Switch category | Click the category chip at the bottom-right of the preview; choose from the in-window list |
| Clear all | Always asks for confirmation; **Settings → Storage** can keep tagged items (on by default) |
| Open / close the preview | Preview button in the toolbar (no default shortcut) |
| Open a copied URL or path | Link / folder button in the preview toolbar |
| Play / pause audio or video | <kbd>Space</kbd> while previewing media |
| Settings | <kbd>⌘</kbd><kbd>,</kbd> |
| Update when notified | **Download Update** appears above Settings after a new version is found; choose **Restart and Update** when ready |

## Local automation

Off by default. In **Settings → Privacy → Allow local automation access**, opt in only if you trust
**other apps running as the same macOS user**. They can read, add, change and delete named text,
inspect history metadata (including untagged items), name items, manage pins, and edit or merge tags.
This is not a per-app grant. The choice persists. Turning it off immediately closes the listener and
invalidates pending requests, including across a quick off/on cycle. All commands then return `8`.

Use the executable inside the running app: `agent status`, or `agent <command>` with UTF-8 JSON on
stdin. `add` and `get` are compatible. `list`/`search`, `items` and `tags` return metadata and live
versions for conditional edits. No bulk deletion, automatic launch, network or pasteboard access.
[Examples](#本机资料管理接口) · [Commands, safety limits and coverage](docs/LOCAL_AUTOMATION.md).

## Privacy

History is stored only on this Mac, in `~/Library/Application Support/Wit's Copy/`. The app does
not upload it anywhere. Passwords, one-time codes, tokens, private keys and card numbers can be
skipped automatically, and specific apps can be ignored (**Settings → Privacy**).

The app makes update checks to download the public feed and, when you agree, the signed update.
Opening a copied web address hands it to your default browser; previewing it does not fetch the page.

## Build

Requires Xcode 26 or later. If `xcode-select` points at the Command Line Tools, set
`DEVELOPER_DIR` to Xcode's `Contents/Developer` first.

```sh
./scripts/test.sh      # unit tests; never touches the real clipboard or runs UI tests
./scripts/deploy.sh    # build Release and install it (INSTALL_PATH, default /Applications)
./scripts/release.sh   # DMG, checksum and signed update feed under lab/releases/
```

Development notes are in [lab/LAB.md](./lab/LAB.md).

## Acknowledgements

Wit's Copy exists because of **[Maccy](https://github.com/p0deje/Maccy)**. Alex Rodionov and the
Maccy contributors built the clipboard engine, the panel and many of the details this app still
relies on. Wit's Copy started from Maccy 2.7.1 and keeps its MIT license and copyright notice.
If you want a mature, well-maintained clipboard manager, use Maccy.

It also builds on:

| Project | License |
|---|---|
| [Sparkle](https://github.com/sparkle-project/Sparkle) | MIT, with bundled BSD and zlib notices |
| [KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts) | MIT |
| [Defaults](https://github.com/sindresorhus/Defaults) | MIT |
| [LaunchAtLogin](https://github.com/sindresorhus/LaunchAtLogin-Modern) | MIT |
| [Sauce](https://github.com/Clipy/Sauce) | MIT |
| [Fuse](https://github.com/krisk/fuse-swift) | MIT |
| [SwiftHEXColors](https://github.com/thii/SwiftHEXColors) | MIT |
| [swift-log](https://github.com/apple/swift-log) | Apache 2.0 |

Full license texts ship inside the app (**About → Acknowledgements & Licenses**) and in
[Acknowledgements.txt](./WitsCopy/Acknowledgements.txt).

## License

[MIT](./LICENSE). Copyright © 2025 Alex Rodionov (Maccy); modifications copyright © 2026 TheWitness.

---

## 中文说明

Wit's Copy 是常驻 macOS 菜单栏的剪贴板历史工具。复制过的文字、图片和文件自动留存在本机，可以搜索、置顶、
打标签，粘贴前先预览。

本项目基于 Alex Rodionov 的开源项目 [Maccy](https://github.com/p0deje/Maccy) 2.7.1 改造，是独立的衍生版本，
不是 Maccy 官方发行版；历史、设置和更新渠道都与 Maccy 分开。感谢 Maccy 及其贡献者，这个应用的剪贴板核心、
面板和许多细节都来自他们的工作。

- **安装**：从 [Releases](https://github.com/The-Witness-7879/wits-copy/releases/latest) 下载 DMG，把应用拖进
  「应用程序」。需要 macOS 14 或更高版本。应用未经 Apple 公证，首次打开如被拦截，到「系统设置 → 隐私与安全性」
  选择「仍要打开」。粘贴到其他应用需要辅助功能权限，更新后系统可能要求重新授权。
- **再次呼出**：收起不到一分钟，续看上次的条目；满一分钟（含睡眠）后，选中当前结果的第一条。
- **分类切换**：点击预览右下角的分类胶囊，在窗内上拉列表中选择另一个分类。
- **更新提醒**：自动检查发现新版本后，「设置」上方会出现「下载更新」；准备完成后可选择「重启并更新」。没有更新时不显示，关闭自动检查的选择继续有效。
- **全部清除**：每次都需确认；「设置 → 存储」可选择保留带标签的内容，默认开启。
- **跳转**：复制的网址或本机路径，可通过预览工具栏的链接／文件夹按钮打开；文件会在访达中定位。
- **隐私**：历史只保存在 `~/Library/Application Support/Wit's Copy/`，应用不会上传。应用会联网检查更新；主动打开网址时由默认浏览器访问，预览本身不抓取网页。
- **许可**：MIT，见 [LICENSE](./LICENSE)。

### 本机资料管理接口

**默认关闭**，从没有此开关的版本升级也不会自动开启。入口：**设置 → 隐私 → 允许本地自动化访问**。
这不是单独授权给某个 Agent。开启后，同一 macOS 用户下的其他程序也能读写和单条删除已命名纯文本，
查看历史元数据（包括未分类、未命名记录），命名条目、调整置顶和管理标签。未命名纯文本可以先命名再读取。
选择跨重启保留；关闭立即停止监听并撤销待执行请求，包括 `status` 在内的命令均不可用（退出码 `8`）。

使用**正在运行的同一份**应用包内的可执行文件。下例仅为虚构内容，按 `/Applications` 安装示例，其他位置请调整。
真实材料请由调用程序通过管道传入并接收结果，避免出现在命令行参数、历史、终端回显或日志里。

```sh
wcapp=/Applications/WitsCopy.app/Contents/MacOS/WitsCopy
"$wcapp" agent status  # 运行版本、构建号、PID；不查询条目
printf '%s' '{"tag":"星图","color":"5","symbol":"star.fill"}' | "$wcapp" agent tag-add
printf '%s' '{"tag":"星图","title":"月港","text":"第一行\n第二行\n"}' | "$wcapp" agent add
printf '%s' '{"tag":"星图","title":"月港"}' | "$wcapp" agent get
printf '%s' '{"tag":"星图"}' | "$wcapp" agent list
printf '%s' '{"tag":"星图","query":"月"}' | "$wcapp" agent search
printf '%s' '{"scope":"untagged"}' | "$wcapp" agent items
printf '%s' '{}' | "$wcapp" agent tags
```

- `add` 不覆盖；`get` 唯一精确匹配时输出原文，不另加换行。`list` / `search` 只列可管理文本的元数据，不搜正文。
- `update` / `delete` 要求精确键及条目 `version`；`item-update` 只能按 `id` + `version` 整理一条记录的元数据。
- `tags` 含空标签、数量、颜色、图标和顺序；`tag-add` 独立创建，`tag-update` / `tag-merge` / `tag-delete` 使用目录版本。**删标签不删条目**。
- 接口通过本机 Unix 域套接字双向核对 UID，不联网、不经系统剪贴板、不启动或激活应用。保存成功后刷新面板。

[调用示例、覆盖矩阵、未开放项及原因、退出码和隔离验证](docs/LOCAL_AUTOMATION.md)
