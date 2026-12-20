# 本机资料管理 · Local automation

**设置 → 隐私 → 允许本地自动化访问**（Settings → Privacy → Allow local automation access），默认关闭。
权限覆盖同一 macOS 用户下的其他程序，不是单个 Agent、特定标签或仅限自己写入的条目。标题、标签和时间也可能敏感。
即使未命名，纯文本也可以被命名后读取、修改或单条删除。不信任同一账户下的其他程序时，请保持关闭。
关闭时撤销当前监听以及已连接但尚未执行的请求；不会撤回已经提交的修改。不提供设置权限的命令。

## 入口和定位

`/Applications/WitsCopy.app/Contents/MacOS/WitsCopy agent <命令>`（按实际安装位置调整）。
须使用**已运行的同一份应用**。客户端核对应用标识、可执行文件路径及对端 PID；本机 Unix 域套接字双向核对 UID。
客户端不加载历史库，不启动、激活应用，不使用网络、系统剪贴板或辅助功能。只有宿主能通过应用模型修改资料。

- `status` 不读 stdin，只返回运行版本、构建号、PID。其他命令从 stdin 读一个 UTF-8 JSON 对象，**请求字段值都是字符串**。空查询写 `{}`。请求及返回各限 8 MiB。写成功只输出 `ok` 和换行。
- 文本定位：`{"tag":"星图","title":"月港"}`，或 `{"scope":"untagged","title":"月港"}`。未分类用 `scope`，不是名叫“未分类”的标签。`tag`、`scope`、`id` 不可混用。标题精确区分大小写，标签整名不分大小写、最多 32 字符且无空白。名称与查询不含控制字符或首尾空白。正文不可全空白或含 NUL。
- 所有列表均查询完整已加载历史，不受面板当前筛选、搜索、折叠影响。无结果返回空数组（`tags` 是对象中的 `tags: []`）。自动标题可能来自正文或路径，不作为元数据返回；按应用既有迁移规则，来源未知的旧非空标题视为自定义。请把返回结果也当作私密数据。
- `id` 是运行中条目的标识；`version` 是不透明的状态校验值，不是权限凭据。重启、条目被替换后重新查询；改写和删除前使用**自己核对过的版本**。条目版本绑定身份、标题来源、标签、置顶、修订和可管理的纯文本字节；目录版本覆盖完整顺序、样式和关联，即使过滤查询也一样。版本过期应停下核对，不能自动取最新版本强行重试。

## 面板与数据模型覆盖矩阵

| 现有功能 / 数据 | 已开放的命令 | 边界与原因 |
| --- | --- | --- |
| 「全部」、分类、类型筛选、历史搜索 | `items` 按范围、类型、标题查询；`list` / `search` 定位可管理文本 | 不切换用户视图，不返回摘要、文件位置或来源应用，不扫描正文做模糊匹配，降低意外披露 |
| 新建文本、预览正文、行标题、删除 | `add`、`get`、`update`、`delete` | 写正文和删除只接受唯一、已命名、单一 UTF-8 纯文本表示；不按正文去重，不提供按 ID 强删或批量删除 |
| 未命名历史、自定义标题、恢复自动标题 | `items` 查未命名；`item-update` 命名、改名；纯文本可恢复自动标题 | 不直接按 ID 读取正文。非纯文本不代生成标题，以免解析富文本或暴露文件名 |
| 富文本、多格式、图片、音视频、文件及其他表示 | `items` 查元数据；`item-update` 改自定义标题、标签、置顶 | 不替换正文、不删除或导出附件、不转码；兼容旧版精确 `get` 的文本回退。不能执行文件、打开网址、复制、粘贴或触发 OCR |
| 侧栏独立目录、空标签、图标、颜色、拖拽排序、改名、合并、删除 | `tags`、`tag-add`、`tag-update`、`tag-merge`、`tag-delete` | 复用 `WorkspaceTagDirectory` 与 `WorkspaceTagAppearance`；改名不隐式合并。移除标签只解除关联，不删记录 |
| 行标签、预览分类、拖动归类 | `update` / `item-update` 移入、移出、换标签；`scope: untagged` 查未分类 | 现有界面以单分类为主，`HistoryItem.tags` 可保留多个旧标签；只替换或移除指定一项，不整组覆盖 |
| 置顶、置顶快捷键 | `items` 查置顶；`item-update` 设定或取消置顶、设置或清除字母 | 遵从应用快捷键保留规则；不抢占其他条目的字母。不写全局排序和快捷键偏好 |
| 首次、末次复制时间与次数 | 元数据 `created`、`lastCopied`、`copies`，只读 | 保留原有时间与计数语义，不伪造复制事件。去掉最后一个标签且未置顶后，会重新受正常历史容量策略约束 |
| 隐私与忽略规则、存储、清空历史、更新、全局设置 | 不开放 | 不允许接口自授权、改变采集策略、清库或执行系统操作。一次改动一个条目或一个标签；改名、合并、删除标签会同步其全部关联 |

## 字段速查

### 文本

| 命令 | 请求 | 结果 |
| --- | --- | --- |
| `add` | 文本定位 + `text` | 只新增；可带出新标签，同键存在即拒绝 |
| `list` | `tag` 或 `scope: untagged`，可加精确 `title` | 只列可管理文本；同键有其他记录（包括非文本、自动标题）则跳过，用 `items` 区分 |
| `search` | 同上但必须传 `query` 而非 `title` | 不分大小写匹配自定义标题中的子串 |
| `get` | 文本定位，可加 `version` | stdout 是正文原字节，不另加换行。兼容原有不带版本的 `tag` + `title` 精确读取，包括有纯文本回退的富文本；带版本或未分类读取只限可管理文本 |
| `update` | 文本定位 + `version`，至少一项 `text` / `newTitle` / `newTag` / `removeTag` | 同次保存，可组合改正文、改名、移动。`removeTag` 写当前标签名，与 `newTag` 互斥 |
| `delete` | 仅文本定位 + `version` | 单条删除，无交互确认；不接受查询、通配、仅 ID 或多个键 |

### 全类型元数据

`items` 三选一：`tag`、`id` 或 `scope`（`all` / `untagged` / `untitled` / `pinned`）。可附 `query` 匹配自定义标题、`kind` 过滤 `text` / `image` / `file` / `audio` / `video`。例如 `{"scope":"untitled","kind":"image"}`。

`items`、`list`、`search` 均返回 JSON 数组，字段为 `id`、`version`、可选 `title`、`tags`、`kind`、`plain`、`pinned`、可选 `shortcut`、`created`、`lastCopied`、`copies`。`kind: text` 不保证可改正文；`plain` 指格式满足要求，仍需唯一且已命名。日期为 ISO 8601。

`item-update` 必须带 `id` 和该条 `version`，不接受 `text`。可组合：

- `newTitle` 命名 / 改名；或 `titleMode: auto` 仅为纯文本恢复自动命名。
- `newTag` 设分类，已有多个标签时必须加 `fromTag` 指定替换哪一个。`removeTag` 指定只移除哪一个。移动到不存在的标签会创建它。
- `pin: on` 置顶并保留已有字母，`off` 取消置顶，`none` 置顶但不设字母；也可传一个可用小写字母设置快捷键并置顶。不可用或占用即拒绝。

### 标签目录

- `tags` 输入 `{}`、`{"tag":"星图"}` 精确查询或 `{"query":"星"}` 子串查询，返回 `{version, tags, colors, palette, symbols}`。`tags` 按侧栏顺序，每项含 `tag`、关联条数 `count`、`color`、`resolvedColor` 和 `symbol`。`palette` 是按索引排列的 sRGB 三元组；写入用 `colors` 中的字符串，图标限 `symbols`。`auto` 恢复自动色，`dot` 恢复圆点。
- `tag-add` 只需 `tag`，可选 `color`、`symbol`、`before`；可创建空标签。`before` 是放在哪个现有标签前，空字符串表示末尾。标签名重复即拒绝。
- `tag-update` 提供 `tag` + 目录 `version`，再传 `newTag` / `color` / `symbol` / `before` 中至少一项。改名保留原外观（包括冻结原自动色）及关联，可同时重新排序。
- `tag-merge` 提供 `tag` + `into` + 目录 `version`，合入另一个已存在的标签，保留目标样式与顺序；同一记录两边都有时只留一个目标关联。会导致同名键冲突则整次拒绝。
- `tag-delete` 只接受 `tag` + 目录 `version`。删除目录项、样式及相应关联，保留所有记录和其他标签。若产生同名未分类记录，请用 `items` 查看并按 `id` 区分，不会覆盖任何内容。

## 版本化调用示例

以下只用虚构样本，适用于开启权限且目录中不存在同名标签的测试环境。正文、查询和版本都走管道；示例不回显结果。

```python
import json
import subprocess

exe = "/Applications/WitsCopy.app/Contents/MacOS/WitsCopy"

def call(command, **fields):
    return subprocess.run([exe, "agent", command], input=json.dumps(fields).encode(),
                          stdout=subprocess.PIPE, check=True).stdout

key = dict(tag="云海实验室", title="纸飞船")
call("tag-add", tag=key["tag"], color="5", symbol="folder.fill")
call("add", **key, text="试飞一号")
[row] = json.loads(call("list", **key))
if call("get", **key, version=row["version"]) != "试飞一号".encode():
    raise ValueError("样本不符，停止操作")
call("update", **key, version=row["version"], newTitle="纸飞船二号", text="试飞二号")

catalog = json.loads(call("tags", tag=key["tag"]))
call("tag-update", tag=key["tag"], version=catalog["version"], newTag="云海归档", symbol="star.fill")
[renamed] = json.loads(call("items", id=row["id"]))
if renamed.get("title") != "纸飞船二号" or renamed["tags"] != ["云海归档"]:
    raise ValueError("关联不符，停止操作")
call("item-update", id=renamed["id"], version=renamed["version"], pin="on", removeTag="云海归档")
```

## 失败与验证

退出码：`0` 成功，`2` 输入无效，`3` 未找到，`4` 已存在、歧义、快捷键占用或正在编辑，`5` 非可管理文本，`6` 保存失败，`7` 超限，`8` 未授权、宿主不可用或通信失败，`9` 版本过期。失败时 stdout 为空，stderr 只给固定错误名。通信中断无法推断写入是否已提交，先重新查询，勿盲目重放。

宿主在主线程连续校验、保存并刷新；未保存更改、目标有草稿等情况拒绝冲突写入。目录和外观存于应用偏好，关联存于 SwiftData；先核对偏好写入，模型保存失败时回滚模型并恢复偏好。两种存储之间不保证断电或进程崩溃时跨库原子性。

在工程根目录运行隔离测试（需要 Xcode 及项目依赖）：

```sh
WITSCOPY_INCLUDE_CLIPBOARD=0 WITSCOPY_INCLUDE_UI=0 ./scripts/test.sh -only-testing:WitsCopyTests/TextAgentTests
```

`TextAgentTests` 使用内存存储、独立偏好、虚构数据及测试宿主自身的可执行文件，通过真实 CLI 与本机套接字验证权限开关、文本版本、标签关联、冲突、保存失败和面板同步。结果位于 `lab/results/*.xcresult`。无需启用日用版或读取系统剪贴板。
