# 更新日志

## 1.3.4

- GitHub Actions 使用 PowerShell 7 生成图标、编译和测试，修复 Windows PowerShell 5.1 读取无 BOM 的 UTF-8 构建脚本时出现的解析错误。
- 图标生成脚本写入项目自己的 `build` 目录，并显式使用 `PointF[]`，使其可在 PowerShell 7 下运行。

## 1.3.3

- 兼容 DSH v0.3.0-rc.2 之后的技能迁移：内置 Office 指导合并为 `office`；安装 `office-docx`、`office-pptx`、`office-xlsx` 自定义技能时，在 GUI/CLI 标明它们不再覆盖内置 Office 指导。
- 已装技能列表显示兼容提示；旧名称仍允许作为用户技能 ID，安装器不自动重命名、删除或迁移用户数据。
- 修复单文件 EXE 解压 UTF-8 PowerShell 脚本到 Windows PowerShell 5.1 时中文源代码乱码的问题，并让 CLI 控制台使用 UTF-8 输出。

## 1.3.2

- 修复安装时开启插件功能可能丢失包内默认配置的问题。按入口 ID 合并 `insert[].config`，保留 `models: ['*']` 等值并设定 `enabled: true`。
- 已有的同 ID 配置保持原样。卸载会清理安装器标记的整块覆盖，并保留相邻的手动配置。
- 修复命令行 `uninstall` 因缺少布尔参数而退出的问题。
- 包内没有匹配配置或 YAML 解析失败时，继续写入 `enabled: true`。解析失败会记入日志。

## 1.3.1

- 提示词和技能导入支持选择发布 ZIP、含内层 ZIP 的归档及 gpt-instruct 源码 ZIP，并在界面中列出可选文档。

## 1.3.0

- 新增「技能…」窗口：把技能包（含 `SKILL.md` 的文件夹、单文件 Markdown、单层 ZIP）装到 `$DSH_HOME/skills/<技能 ID>/`，也就是 DSH 的 user 级技能目录，装完开新会话即可在技能清单里看到。
- 安装时会检查并补齐 `SKILL.md` 头部的 `name` / `description` / `whenToUse`，正文和 `references`、`scripts` 等资料文件原样复制；其余自定义头部字段保留，布尔值和数字不强制加引号，避免 `disable-model-invocation: false` 被写成字符串后语义反过来。
- 每个装好的技能写一份 `.dsh-plugin-installer-skill.json` 清单（版本、来源、文件数、正文 SHA-256），用来判断「已安装 / 已修改 / 缺失 / 外部」，卸载只动本工具装的目录，且一律先移到 `plugin-installer-backups` 下，不直接删除。
- 拒绝覆盖没有清单的同名目录；覆盖自己的旧版本会先备份；ZIP 里的 `..`、绝对路径和重复条目会被丢弃，包大小、文件数、单文件大小都有上限。
- 新增命令行 `skill-list`、`skill-install -SkillPath ... [-SkillName] [-SkillDesc]`、`skill-remove -SkillName [-AllowUnmanaged]`。
- 构建脚本改用文件接住编译器输出并检查产物是否新生成，不再依赖管道捕获和退出码，受限环境里也能构建。
- 回归测试覆盖技能安装、覆盖、卸载、外部技能保护、ZIP 越界、暂存目录清理，并加了 EXE 冒烟项。

## 1.2.1

- 提示词包改为写入 `$DSH_HOME/AGENTS.md` 的受管全局指令，不再新建技能；支持预览、安装和卸载，只修改对应受管区段。
- 1.2.0 已安装的技能保留为「旧版技能（仅卸载）」，不自动迁移。

## 1.2.0

- 新增「提示词包」：从 UTF-8 文本、文件夹或单层 ZIP 选择并预览一份文档，作为 DSH 原生技能导入；可查看和卸载本工具管理的技能，不改全局指令和 profile。
- 保留现有技能的 YAML；拒绝覆盖同名目标，保护手动修改过的内容和另外加入的资料。
- 修复单文件 EXE 漏打包插件管理模块、插件管理命令误进 GUI；支持 `-Action` 形式和重定向输出。
- 增加隔离目录下的功能回归及打包 EXE 冒烟测试。

## 1.1.0

### 新增

- 「管理已装插件…」窗口：列出所有配置目录里的第三方插件，显示启用状态、版本、占用空间和体检结论
- 彻底卸载并清残留：一次清掉 `dependencies`、`dsh.profile.bundles`、`node_modules`、`cordis.patch.yml` 里的配置块、`compatibility.json` 的版本豁免，并删除不再被引用的 `local-plugins` 副本，最后复核残留
- 急救：停用全部第三方 / 恢复启用（只改 bundles + 隐藏 `cordis.patch.yml`，不删文件）
- 单个插件的启用 / 停用开关
- 命令行新增 `list-plugins`、`purge`、`toggle-on`、`toggle-off`、`disable-all`、`restore-all`

### 修复

- 读写 `cordis.patch.yml` 时强制按 UTF-8 读取，避免 PS 5.1 把中文注释读成乱码后写回破坏文件
## 1.0.0

首个公开版本。

### 安装

- 图形界面（WPF）+ 命令行双入口，不打开 DSH 也能装插件
- 走官方 CLI 通道 `dsh plugin add`，自动维护 `dependencies`、`dsh.profile.bundles`、`node_modules`
- 官方 CLI 不可用时自动退到备用安装模式（自己改 profile + Junction）
- 插件自动发现：`plugins\`、桌面、下载目录，也支持选文件夹或压缩包
- 安装前把插件复制到 `~/.dsh/local-plugins/`，源文件夹可删
- 改动前自动备份 profile 配置文件，支持一键卸载
- 可选顺便打开插件功能开关（写入带标记的 `cordis.patch.yml` 条目）
- 支持 desktop / web 两个配置，支持版本不兼容豁免（`compatibility.json`）

### 进阶

- 解除插件版本限制：自适应定位判定函数并插入放行语句，先在沙盒做行为自检再替换，还原为字节级精确删除
- 官方更新后自动修复补丁（可关）
- 应急开关：改用目录加载（绕开 asar 校验）、降低检测强度（改 fuse 字节），均可一键还原
- 补丁点配置化（`core/unlock-targets.json`），官方函数改名或换文件时靠内容搜索重新定位

### 打包

- 单文件 `DSH插件安装器.exe`（约 350 KB），由 .NET Framework 自带 `csc.exe` 编译，无需联网与额外依赖
- 解压落点自动退让：`LocalAppData` → `TEMP` → 程序旁边；支持 `DSH_INSTALLER_HOME` 指定
