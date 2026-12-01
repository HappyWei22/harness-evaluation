# Windows 工作台配置与运行器版本

工作台当前登记五款实机产品。每一行的运行器版本由入口、宿主脚本、虚拟机脚本和共用代码的 SHA-256 文件指纹定位。SHA-256 用来确认文件字节是否相同。指纹清单同时记录本地源文件和公开配置模板的指纹，模板把本机绑定改成配置字段。表中的客户端版本来自已有产品运行记录。 [配置示例](配置.example.json) · [逐文件指纹](运行器指纹.json)

| 产品 | 运行器入口与指纹分组 | 已记录的客户端或可执行文件版本 | 配置字段 |
| --- | --- | --- | --- |
| DeepSeek Harness（DSH） | `dsh` · [run_dsh_task.py](runner-src/gate/windows/run_dsh_task.py) | 0.2.2.0，可执行文件的 ProductVersion | `dsh` |
| WorkBuddy | `workbuddy` · [run_workbuddy_copy_line.py](runner-src/gate/windows/run_workbuddy_copy_line.py) | 5.11.3.0 | `workbuddy` |
| Codex | `codex` · [run_codex_task.py](runner-src/gate/windows/run_codex_task.py) | 26.1120.5083.0 | `codex` |
| 豆包工作 | `doubao` · [run_doubao_task.py](runner-src/gate/windows/run_doubao_task.py) | 11 月 25 日及 29 日实跑记录均为 Windows 安装登记 `2.37.19`、启动程序文件 `2.38.3`。当时运行的产品构建号未知 | `doubao` |
| 元宝 | `yuanbao` · [run_yuanbao_task.py](runner-src/gate/windows/run_yuanbao_task.py) | 检查点 v1 为 2.94.0.605，v2 为 2.95.1.611 | `yuanbao` |
| 共用工作台 | `workbench`、`shared` · [workbench.py](runner-src/工作台/workbench.py) | 由各产品分别记录 | 同一 `control_root` 连接五款入口的锁和台账 |

## 换机器时填写的值

1. 将 [配置示例](配置.example.json) 复制到自己的本地配置文件，再填入宿主机与专用测试虚拟机的数据，最后把 `example` 设成 `false`。在宿主机用 Hyper-V 的 `Get-VM`、`Get-VMSnapshot` 和 `Get-VMHardDiskDrive` 查询实际值。每款产品使用自己的虚拟机和检查点。示例可用 `check` 读回，示例标志会阻止实机调用。
2. `control_root` 是宿主机控制目录。五款运行器共用这里的 `attempts.sqlite3` 和启动锁。WorkBuddy、Codex、豆包工作和元宝把文件取回到 `diagnostics/<运行ID>/results/`。DSH 使用 `requests/<运行ID>/`，交付在该请求的 `results/`。工作台另用 `--state-dir` 保存队列和冻结题包，用 `--library` 指定题库，宿主机工作目录由 `--runtime-dir` 指定。
3. `vm_name` 和 `vm_id` 是宿主机上的虚拟机名称和唯一标识。各 `checkpoint_N_name`、`checkpoint_N_id` 填实际 Hyper-V 检查点的名称和标识。`computer` 是虚拟机内部 Windows 计算机名，要求与产品检查的大小写一致。 `user` 是虚拟机内自动登录的 Windows 用户名。示例采用普通本地测试账号和 `C:\Users\<user>` 下的默认子目录。
4. Codex、豆包工作和元宝的 `disk_path` 是专用虚拟机硬盘所在目录，目录下须有运行器能核对的差分虚拟硬盘。WorkBuddy 的 `vm_path` 填 Hyper-V `Get-VM` 返回的 `Path`。它还需要 `baseline_directory`、`default_model` 和虚拟机内的 `executable`，后者为测试账号下 `AppData\Local\Programs\<安装目录>\WorkBuddy.exe`。 `init` 会按配置建立 WorkBuddy 运行元数据。
5. DSH 的 `share_drive` 是保存题包和控制目录的宿主机盘符。DSH 正式入口在提交前核验宿主文件共享隔离，要求 Windows 默认 Hyper-V 交换机和启用的宿主防火墙入站阻断规则 `Harness-Eval-G01-DefaultSwitch-SMB-Block`，作用于交换机接口的 TCP 139 和 445 端口。规则、共享、评分文件路径和虚拟机桌面均由入口实际核对。DSH 检查点默认 v3，包含桌面访问快捷方式 `DeepSeek Harness - Accessibility.lnk`。
6. 产品须在虚拟机检查点中安装并完成各自的产品登录。运行器另外需要 Windows 测试账号的 PowerShell Direct 凭据。由宿主机实际运行脚本的 Windows 用户在本机用 `Get-Credential` 获取并通过 `Export-Clixml` 保存到 `%LOCALAPPDATA%\Harness-Eval\Credentials\<vm_name>.xml`。先用该凭据在测试虚拟机验证 PowerShell Direct，凭据须在换机器后重新建立。

## 启动方法

使用 Python 3.12 和 Windows PowerShell 5.1。在公开包目录执行以下检查。它调用真实 Python 入口读取配置并显示工作台能选择的检查点，无发题。

```powershell
python -B -X utf8 .\启动.py --config .\配置.example.json check
```

在宿主机管理员终端用填好的本地配置初始化目录和台账，再启动实机工作台。示例 `--library` 与 `--state-dir` 路径可换成自己的路径。下列工作台端口只绑定本机。

```powershell
$cfg = '.\本地配置.json'
$runtime = 'D:\HarnessDemo\Runner'
python -B -X utf8 .\启动.py --config $cfg --runtime-dir $runtime init
python -B -X utf8 .\启动.py --config $cfg --runtime-dir $runtime workbench --mode dsh --port 8766 --library "$runtime\tasks" --state-dir 'D:\HarnessDemo\Queue' --no-history
```

可把上一条命令的 `workbench` 及后续参数换成下表的入口和参数。首次配置先用各入口的 `--help` 检查。

| 入口 | 单题命令参数示例 |
| --- | --- |
| `dsh` | `run --baseline v3 --request-id <新ID> --task <task.json> --dry-run` 用于干跑，去掉 `--dry-run` 才进入真实运行 |
| `workbuddy` | `--model deepseek-v4.1-flash` 使用包内「复制一行」。指定题包时同时传 `--task <task.json> --request-id <wb-加24位小写十六进制>` |
| `codex` | `probe` 先核对产品桌面。`run --checkpoint <自动登录检查点名> --task <task.json>` 启动单题 |
| `doubao` | `--probe --checkpoint <豆包检查点名>` 做预检。真实运行去掉 `--probe`，仍需按原入口使用 `wb-` 加 24 位小写十六进制 ID |
| `yuanbao` | `--probe --checkpoint <元宝检查点名>` 核对设置和附件。真实运行去掉 `--probe`。已发题且台账开放时用 `--resume --request-id <原ID>` |

元宝工作台默认 v1。验收中的较新客户端和补验使用显式选择的 v2。Codex 工作台只列自动登录检查点。豆包工作和元宝固定使用各运行器代码中已核对的推理配置。本包验证范围为本机配置读回和报告内列明的实机证据，第二台机器尚未运行。

元宝的正常取回与原场恢复验收另附全尝试表、场次摘录和产物样例。 [Issue #7 第一个 P0 实跑验收](../../evidence/windows-issue7-p0-2026-12-01/README.md)
