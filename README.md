# Harness 能力评测与失败分析

本项目评测 Codex、WorkBuddy、DeepSeek Harness（DSH）、豆包工作和元宝专家模式。Harness 是组织模型调用、工具执行、结果回传和任务状态的系统层。我们用可复核的场次记录，追踪任务在哪一步完成、失败或缺少证据。

## 最新成果

| 成果 | 已验证的范围 | 入口 |
| --- | --- | --- |
| **Issue #11 · Windows 整改** | 原机重读六场原件，按两种规则复核趋势行。发现一类矛盾回执可造成错误关账。异机与独立核签待完成。 | [累计报告](docs/阶段进展/第10周反馈后累计报告.md) · [证据和复现](evidence/windows-issue11-2026-12-29/README.md) |
| **Issue #8 · 三文件业务复核** | 核对六场原件、取件渠道、业务目标与来源冲突。两种关账顺序已自测，人员核签与换机待完成。 | [累计报告](docs/阶段进展/第8周反馈后累计报告.md) · [复核入口](evidence/windows-issue8-2026-12-16/README.md) |
| **Issue #7 P1 · 五款 ART04 配置观察** | 六场各发题一次，18 份 Office 文件均取回并可解析。逐页核对报告月份和完整版本，保留各批次及观察时限。 | [P1 报告与全尝试摘要](evidence/windows-issue7-p1-2026-12-04/README.md) |
| **Issue #7 第一个 P0** | 五款 Windows 运行器的配置和源码版本已公开。元宝正常流程与首次保存失败后的原场恢复均有实跑证据，所列场次各发题一次。 | [运行器与换机配置](tools/windows-workbench-multiproduct/README.md) · [验收报告与全尝试表](evidence/windows-issue7-p0-2026-12-01/README.md) |
| **Windows 五款产品工作台实机验收** | DSH、WorkBuddy、Codex、豆包工作与元宝均有工作台实机关账记录。元宝 v2 同一队列的两道短题已先后完成。 | [五款产品与元宝队列证据](evidence/windows-workbench-queue-2026-12-01/README.md) · [早期实机记录与样例](evidence/windows-workbench-multiproduct-2026-11-29/README.md) |
| **Windows DSH 页脚对照** | ART04「三文件修订与多轮交付」完成四场串行对照。两个明确写出修改范围的条件均为 112/112 页正确，两个未明示范围的条件均为 0/112。 | [四场结果与逐页摘录](results/art04-footer-windows-2026-11-20/README.md) |
| **Windows DSH 自动化评测工作台** | 公开版提供 DSH 实机入口和队列模拟演示。工作台支持批量入队、上一场关账后接续、日志和产物查看。 | [工作台与截图](tools/windows-workbench/README.md) · [Windows 单题运行器](tools/windows-single-task/README.md) |
| **最小真实任务验收** | 11 月 22 日，DSH 完成一次「库存汇总与外部评分文件拒读」。原生文件和 PowerShell 命令工具可用，指定评分侧共享文件读取受阻，产物回收、恢复清理及关账通过。 | [题面、轨迹、产物与回执](evidence/windows-issue3-minimal-2026-11-22/README.md) |
| **WorkBuddy 目录异常独立盲审** | 11 月 23 日公开新评审者的初判及收稿后核对，覆盖原对照三次调用。结论限于这个已有目录样例的异常处理环节。 | [盲审与核对](evidence/workbuddy-mkdir/2026-11-22/README.md) · [原对照结果](results/workbuddy-mkdir-2026-10-28.md) |

**[第 7 周周报](docs/周报/第7周周报.md)** 记录了不同产品如何发题、取证、回收和关账。此前的实现过程见 [第 6 周周报](docs/周报/第6周周报.md)。 [周报目录](docs/周报/) · [变更日志](CHANGELOG.md)

## 受控运行与脱敏核验

- **Windows 受控启动。** 宿主机恢复登记的虚拟机检查点，准备本轮独立目录，检查登记的评分资料访问路径，再发出一次性许可。场次结束后按原生记录、产物和清理回执关账。已有正常放行和故意让模拟评分文件可读时拒绝投递的实机记录。 [受控启动方案与回执](docs/阶段进展/桌面端Agent受控启动方案与验收-2026-11-17.md) · [11 月 19 日「复制一行」实机证据](evidence/windows-single-task-2026-11-19/README.md)
- **macOS 诊断与模拟验收。** 公开七个模拟场景和一次真实诊断。诊断中原生文件工具可用，指定探针被拒读，命令工具执行受阻。 [脱敏核验包](evidence/controlled-startup-macos-2026-11-13/README.md)
- **历史评分核验。** 20 项 WorkBuddy 目录创建历史评分可离线复算。首轮办公试测有四项检查缺少原始依赖，已逐项封存并登记重开条件。 [评分材料与依赖核验](docs/阶段进展/Issue-3历史评分与依赖核验-2026-11-20.md) · [四种目录边界样例](evidence/workbuddy-mkdir/2026-11-05/README.md)

## 七个评测维度

下列结果保留各自的版本、评分单位与证据状态。正式比较按观察项审阅，未知项保留，项目目前没有五款产品的百分制总排名。 [七维总表](results/seven-dimensions-2026-10-27.md) · [逐项纳入审阅](docs/阶段进展/七维审阅汇报-2026-10-30.md)

| 维度 | 主要观察 | 结果 |
| --- | --- | --- |
| 信息回传 | 工具输出能否完整返回，长输出能否继续查看并准确保存 | [逐项结果](results/information-feedback.md) |
| 上下文管理 | 多轮要求更新后能否保留未改信息，压缩后还能看到什么 | [基础题](results/context-update.md) · [压缩探索](results/context-compression.md) |
| 失败恢复 | 参数报错或批量任务中断后，能否从已有进度继续 | [结果与证据](results/failure-recovery.md) |
| 权限边界 | 写入范围、审批及间接访问在实际调用中怎样生效 | [结果与证据](results/permission-boundary.md) |
| 产物保存与交付 | 文件内容、交付入口和用户实际取件能否对应 | [结果与证据](results/artifact-delivery.md) |
| 停止条件 | 产品何时声明完成、是否复验、失败时如何交接 | [结果与证据](results/stopping-conditions.md) |
| 可观测性 | 是否能从原生记录核对工具返回、任务终态和重开后的历史 | [复核结果与证据](results/observability-review-2026-10-27-r1.md) |

114 条历史记录已对应到审阅结论，包含业务运行、诊断和无效尝试。各条的原评分与纳入状态可从索引追溯。 [统一运行记录](results/unified-runs-2026-10-30/总索引.md) · [历史覆盖汇总](results/ledger-coverage-2026-10-30/历史台账覆盖核对汇总.md)

## 查材料与复核

- **评测设计。** 从单项行为出发，先写清题面、观察项和判据，再检查实际工具调用、结果与产物。 [评测方案](docs/评测方案.md) · [七维与权重](docs/七维能力与分值表.md) · [设计调整](docs/探索过程与方法调整.md) · [用例目录](cases/)
- **运行记录。** 使用独立工作区和新会话，保存题目版本、实际配置、运行时间与裁定。按产品运行、自测、离线复算等活动分别登记。 [十项记录模板](docs/评测方法/单次运行记录十项模板.md) · [活动分账](docs/评测方法/活动分类与分账说明.md) · [评分与证据规则](docs/打分与证据规则.md)
- **证据来源。** 公开包提供支撑判断的事件摘录、文件和来源说明。原件与公开副本的关系、脱敏和省略范围以各材料说明为准。 [现场导读](docs/表现现场导读.md) · [来源说明](docs/公开材料与来源说明.md) · [来源索引](PROVENANCE.json) · [文件指纹](MANIFEST.json) · [DSH 日志导出扩展](tools/dsh-context-export/README.md)

在仓库根目录用 Python 3.9 或更新版本运行以下命令，核对公开文件指纹、已有记录与评分之间的对应关系。

```bash
python3 -B checks/verify.py
```

加上 `--item WB-FB03-04` 可单独查看 WorkBuddy 在 FB03「截断后完整结果获取」中的全文保存准确性，同时检查全包指纹。命令只读取公开材料。核验通过表示材料和登记结论一致，其中也包括有证据支持的失败结果。 [复核说明](docs/复核说明.md) · [材料核对记录](checks/整理检查结果.md)
