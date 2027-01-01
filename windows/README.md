# Windows 换机指南 · Dot 本机派单自动修复

[下载完整 ZIP](https://github.com/FDQ-shrimp/codex-dot-dispatch-postmortem/archive/refs/heads/main.zip) · [查看故障复盘](../README.md#更新后设备在线却无法派单)

适用于使用本地系统代理的 Windows 电脑。支持在樱花猫和 v2rayN 之间切换，TUN 可以保持关闭。脚本每分钟检查系统代理、桌面长连接和 Dot 本机执行器，必要时等客户端空闲再自动退出并重开。它还会校验并补齐执行器插件。

这是社区修复脚本。已核对的桌面版本为 `26.1218.14179.0`。客户端的包名、日志格式或数据库结构变化后，需要重新验证。下一次真实更新触发的完整自动重开流程仍待验证。

## 1. 新电脑先准备好这三项

1. 用日常登录 Windows 的账户安装并登录带 Codex 的 ChatGPT 桌面版（MSIX 包族 `OpenAI.Codex_2p2nqsd0c76g0`）。打开一个本机 Codex 对话，完成一轮普通消息。在 Dot 的设备页允许访问**此电脑**。新电脑要单独授权，别从旧电脑复制登录档案、数据库或设备 ID。
2. 打开代理客户端的 **设置系统代理** 功能，确认 Windows 设置里的手动代理已启用，指向本机回环地址的 HTTP 或混合端口。脚本每次启动时重新读取地址和端口，不绑定 v2rayN。仅有 PAC、纯 SOCKS、带用户名密码的代理或远程代理地址不适用。
3. 使用默认的 `%USERPROFILE%\.codex` 目录、64 位 Windows PowerShell 5.1、任务计划程序和 Windows Script Host（含 VBScript）。脚本调用客户端内置的 Node.js，无需单装 Node.js。若电脑禁用了这些组件，先核对系统策略。无需关闭安全防护。

## 2. 预检和安装

下载并检查仓库内容。若 ZIP 属性里有「解除锁定」，确认来源后勾选并应用，再**全部解压**。进入解压后的 `windows` 文件夹，在资源管理器地址栏输入 `powershell.exe` 并回车。以下命令均在该目录运行。

先预检，不注册任务、不改配置、不开关客户端。

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\Install.ps1 -CheckOnly
```

出现 `Preflight OK` 后执行安装。这里的执行策略只对本次 PowerShell 进程生效。

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\Install.ps1
```

首次安装看到 `Installed in` 后，从桌面或开始菜单的 **ChatGPT（系统代理）** 打开客户端。若客户端原本就开着，请保存草稿，在空闲时完整退出一次再从快捷方式打开。从旧版升级时，现有任务会在下一轮检查加载新脚本，首次记录当前代理作为基准。

### 平时怎样切换

1. 在目标代理软件中选好节点，开启它的系统代理。仅让一个软件管理 Windows 系统代理，避免两个软件轮流覆盖设置。
2. 继续使用客户端。脚本会等待新端口稳定，确认能通过该端口建立 HTTPS 连接，复查对话状态后再自动重开。通常无需手动重启。自动重开会短暂关闭窗口，未发送的草稿请先保存。任务仍在运行时会推迟。
3. 如果在下一次检查前已切回原端口，脚本不会为了这次短暂切换而重开。换节点但端口相同时，只在检测到持续故障时才尝试恢复。

脚本只在准备重开时通过新代理访问 `https://chatgpt.com/robots.txt`，不携带登录信息。此探测使用系统自带的 `curl.exe`，连接失败时保留当前客户端。探测通过并不能保证节点支持所有接口。

**安装会改什么**

- 复制 6 个运行文件到 `%LOCALAPPDATA%\CodexDotRepair`，从本机客户端读取图标，创建两个快捷方式。可以移走解压目录，卸载时再下载即可。
- 在 `%USERPROFILE%\.codex\config.toml` 的 `[features]` 中启用 `respect_system_proxy = true`。修改已有配置前在旁边备份为 `config.toml.dot-日期时间.bak`。备份可能包含私密配置，勿上传。若安装器要求手动配置，在已有的 `[features]` 下修改或添加该行，避免重复建表，然后重新预检。
- 注册 `CodexDotRepair-ExecutorPlugin`，使用当前用户的普通权限，登录时及登录期间每分钟静默执行。只给启动的客户端进程树传入代理变量，保留本机回环直连。不会替你开启系统代理、TUN 或授予设备访问权。
- 再次运行安装命令可更新脚本和同名任务。若上次中途报错，修正原因后可重跑。碰到其他程序创建的同名快捷方式或任务时会停止，请先核实归属。

## 3. 如何验收

安装约一分钟后，在 PowerShell 查看任务和最近的修复记录。

```powershell
Get-ScheduledTaskInfo -TaskName CodexDotRepair-ExecutorPlugin |
    Select-Object LastRunTime, LastTaskResult, NextRunTime
Get-Content -LiteralPath "$env:LOCALAPPDATA\CodexDotRepair\repair.log" -Tail 12
```

`LastTaskResult` 为 `0` 只表示脚本正常返回。没有变化时可能没有新日志。`watching` 表示已开始跟踪当前实例，`pending reason=proxy-switch` 表示检测到代理变化，`requested-launch` 表示已请求重开。确认派单恢复需要 **Dot 从外部实际回读**。可以把下面这段发给 Dot。

> 只使用此电脑上的本机 Codex 原生工具。新建一个空白测试对话，让它只回复 DOT-A，回读并确认。继续同一个对话，让它只回复 DOT-B，再回读并返回对话 ID 和两次结果。不要碰已有任务，不用云端或替代路径。超时请停下并说明卡在哪一步。

如果只看到设备在线或某次消息超时，先回读原对话，核对是否已经收到指令，避免重复派单。

## 4. 常见问题

| 现象 | 处理 |
|---|---|
| 找不到包、档案、执行器注册或历史库 | 确认安装的是对应 MSIX，已用当前用户登录、打开本机对话并允许 Dot 访问。只安装 CLI 不够。 |
| 代理预检失败 | 核对 Windows 系统代理和本地监听端口。预检只测端口及本机条件，无法保证上游节点可用。 |
| 脚本被阻止或任务注册被拒 | 检查 ZIP 的解除锁定状态、VBScript 和任务计划程序权限。使用同一个 Windows 账户安装，遵守设备管理策略。 |
| 切换后没有立即重开 | 检查系统代理是否启用、端口是否变更，日志中是否出现 `route-unavailable`。近期有操作、仍有运行中轮次、历史库读不到、非默认档案或多个实例时会推迟或跳过。 |
| 端口没变，设备却注册不可用 | 即使桌面已联网，脚本也会单独检查 Dot。连续两次采样没有连接且同一轮等待满 3 分钟，才判断执行器卡住。桌面长连接则要求跨多个连接 ID 持续失败至少 3 分钟，并在下一轮复核。 |
| 仍然无法派单 | 先手动用快捷方式重开。检查 `repair.log` 的 `proxy-recovery error` 和 `synchronized` 记录。检查客户端日志中 `durable` 是否已连接、是否出现 `Local Work executor connected to rendezvous`，最后再做上面的测试。 |

自动重开只请求正常退出，不强制结束进程。空闲检查依据近期日志和本次启动以来的本机轮次，不能识别所有未保存的草稿或外部工作。需要暂时禁止自动重开时，可在任务计划程序中禁用该任务，用完再启用。

## 5. 卸载

在解压后的 `windows` 目录执行以下命令。无需先开启代理。

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\Install.ps1 -Uninstall
```

卸载会移除本工具的计划任务和两个快捷方式。等已启动的检查结束后，可手动删除 `%LOCALAPPDATA%\CodexDotRepair`。用户配置、配置备份、已同步的插件和对话数据都会保留。如需撤销配置，参照备份仅还原 `respect_system_proxy` 原来的值，原先没有就删除该行，避免覆盖后来修改的其他设置。

## 文件说明

| 文件 | 用途 |
|---|---|
| [Install.ps1](Install.ps1) | 预检、安装、重复部署及卸载 |
| [Test-Recovery.ps1](Test-Recovery.ps1) | 在解压目录运行 `powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\Test-Recovery.ps1`，用临时日志离线检查切换、恢复和防误重启条件，不操作客户端 |
| [RunHidden.vbs](RunHidden.vbs) | 静默运行快捷方式和计划任务，传回退出码 |
| [Start-ChatGPTWithProxy.ps1](Start-ChatGPTWithProxy.ps1) | 读取当前用户的系统代理、核对档案并启动客户端 |
| [Sync-ExecutorPlugin.ps1](Sync-ExecutorPlugin.ps1) | 检查更新恢复逻辑，按本机清单同步 5 个文件。4 个随包文件需匹配安装包哈希，另一个是本机生成的 `.mcp.json`，其工作目录必须匹配。条件不符时跳过 |
| [UpdateProxy.ps1](UpdateProxy.ps1) | 比较代理地址、分析连接日志、复查空闲状态并限制重复重开 |
| [Test-Idle.cjs](Test-Idle.cjs) | 通过内置 Node.js 只读查询当前启动后的进行中轮次 |
| [ProxyRestartManager.cs](ProxyRestartManager.cs) | 用 Windows Restart Manager 按 PID 和启动时间请求正常退出 |

启动器把客户端进程标识和本机代理地址写入 `proxy-launch.json`。监测任务用 `proxy-session.json` 保存当前实例和恢复状态。两个文件仅在本机使用，无需随电脑迁移。仓库不包含客户端、官方插件副本、登录凭据或本机运行记录。
