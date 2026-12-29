# Issue #11 · Windows 原件复核摘要与工作台反例

[累计报告和六场对照](../../docs/阶段进展/第10周反馈后累计报告.md) · [公开摘录](observations.json) · [原判据及取件口径](../windows-issue8-2026-12-16/README.md) · [受控复算方法](../../checks/art04_authorization/README.md)

## 可核对的范围

2026-12-29 在原 Windows 主机 A01-local 完成。原场 6 份共同输入按文件指纹集合比对，18 件交付直接读取宿主历史归档，再与原件包和清单对照。包指纹见[上期本机摘要](../windows-issue8-2026-12-16/local_checks.json)，清单与逐件指纹见[上期记录](../windows-issue8-2026-12-16/review.json)。授权程序 16 项公开回归通过。原件、签批值、题包、私有映射、逐人核签及完整日志不在公开目录。

[摘录](observations.json)中 records 按原编号关联。name 和 name_old 表示只按公司名、再要求签批旧值的结果，fallback 为保留或改变。management_owner 与 review_owner 分别核管理表和仪表盘角色，pack_owner_preserved 核整包角色是否保留。bad_count 是汇总计数冲突行数，bad_vs_summary 和 bad_vs_facts 分别用交回汇总和原明细重算份额。原分不变。

activities 和 counts 截止原机整改材料封存，按调用记录自测 9、离线复算 6、判卷回归 1，其他三类为零。包括失败和重试。后续打包检查另记。原件读取的三个程序指纹按当时 Windows 的 CRLF 换行记录。第一条命令只核对公开记录的关联、统计和已登记差异，不能认证未公开原件。第二条运行模拟，退出码需结合各项结果解读。

~~~powershell
python -B -X utf8 evidence/windows-issue11-2026-12-29/verify.py
python -B -X utf8 evidence/windows-issue11-2026-12-29/replay.py
$LASTEXITCODE
~~~

## 三组日志如何支撑结论

|日志|重点看什么|能证明到哪里|
|---|---|---|
|[豆包工作 R03 取件回执](r03-receipts.json)|从原场 642 次工作区轮询选首尾及第 625、626 次。对照停止、终态、两份宿主报告的文件大小和指纹、四份流程回执所指的报告指纹。|路径出现早于终态。两次取件记录一致。不能据此重建中间编辑过程。|
|[原件复算和回归摘录](review-excerpts.json)|七次命令的活动编号、运行时间、退出码及原始日志指纹。含 16 项回归、原件读取统计、每场旧十项和页数，以及第一次脚本受阻和重试。|可与上期公开记录交叉核对。原始日志的 SHA-256 供获准人员在原机比对，无法凭指纹独立认证受控文件。|
|[Windows 模拟复跑日志](windows-replay.json)|公开脚本在原机的另一次打包自测，Python 3.12.7。查看 result.steps 中两种顺序、七个下载场景及十三个队列场景。最后一例中 closed、second_claimed 和 second_admitted 均为真。|与原整改记录中 Python 3.12.14 的对应测试结果相同，仍属同机复现。日志关联所测脚本指纹，未新增产品运行。|

前两份按字段摘录，移除私有路径、机器和会话标识。第三份保留模拟程序输出的 JSON 字段，外加机器代号和来源指纹。verify.py 读取三份日志并核对公开回执、旧判断和模拟结果。页面上的日志指纹指向脱敏前的来源字节，公开文件本身以[仓库清单](../../MANIFEST.json)为准。

## 离线工作台复现

需要 Python 3.12、Windows PowerShell 5.1 和系统 Utility 模块。原机 Windows 11，Python 3.12.14，PowerShell 5.1.26100.10248。首次在受限环境被脚本策略阻止，普通环境下重试通过基础顺序测试。早期下载测试先后遗漏函数参数、无法自动发现 Get-FileHash，修正测试脚本后七项符合预期。未修改系统策略。脚本只在临时目录运行，模拟界面和恢复回执，不发题，不调用产品或真实虚拟机。

|步骤|原机退出码|复现时重点核对|
|---|---:|---|
|[order](../windows-issue8-2026-12-16/order_test.py)|0|文件与终态两种顺序，重复首个事件。八个组合中只有终态、文件、交付检查均真时才具备恢复条件。恢复回执齐备后仅关一次。|
|[download](download.ps1)|0|模拟点击后无文件、工作区越界、错名、旧件、新件、已有目标、缺件归档共 7 项。已有目标会跳过下载，不能据此证明新点击。|
|[queue](extra_order.py)|2|13 项中 12 项符合预期。正常缺件、错路径、缺恢复、错场次等均被拦截。内容错误但取件与恢复证据齐全时可按业务失败关账。|

唯一偏差为 contradictory_missing。故意传入 ArchiveComplete、CleanRestore 均为真，但唯一文件 Missing 为真、HostMatches 为假且磁盘无文件的报告。预期阻止关账，实际返回 task_missing_output，closed、second_claimed、second_admitted 均为真。终态、文件可取、业务正确和环境恢复是四个不同判断。

[宿主归档函数](../../tools/windows-workbench-multiproduct/runner-src/gate/windows/yuanbao_host.ps1)通常会拒绝缺件。[核对函数](../../tools/windows-workbench-multiproduct/runner-src/gate/windows/run_workbuddy_copy_line.py)将明确缺件记为 task_missing_output，[元宝关账函数](../../tools/windows-workbench-multiproduct/runner-src/gate/windows/run_yuanbao_task.py)在结果核查后只拦 collection_incomplete。该模拟检验下游如何处理矛盾输入，未证明实机能自然生成这份报告。

总退出码 0 表示全部符合测试预期，2 表示差异或阻塞。**本版原机预期重现队列差异，整体返回 2。** 核对 first_block 和具体事件，不能用退出码相同代替复现。第二台 Windows 请另记独立机器代号、系统和解释器版本、代码版本、命令、原始日志及首个阻塞点。遇策略阻塞如实记录，保留其余独立步骤。原始错误可能含本机路径，分享前先脱敏。
