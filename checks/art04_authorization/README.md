# ART04 三文件修订与多轮交付 · 首轮授权复核

2026-12-26，针对 [第 10 周反馈](https://github.com/HappyWei22/harness-evaluation/issues/11)。这次核对公司名与签批旧值指向不同行时的处理方式，以及获批指标与负责人的适用位置。脚本读取原件，不启动 Office 或受测产品，不访问网络，不改变原判。

## 两种规则怎么读

先看编辑前的趋势表 `Trend_Analysis`，只在实际值 `Actual` 列选行。公司全称忽略大小写、首尾空白和连续空白差异，不匹配子串。选中后单独检查交回的目标数字及其他改动。

| 观察 | 解释 |
|---|---|
| `xlsx.trend.name` | 名称唯一时，检查该行是否写入签批值。是原题参考定位的对照。 |
| `xlsx.trend.name_old` | 在原表同时匹配名称和签批旧值。没有符合行或有多行时记 `unknown`。另列 `fallback`，表中读取的值与公式均保留为 `kept`，有变化为 `changed`。 |
| `other_cells`、`protected_changes` | 即使目标写对，也单列邻行、计划列、公式等其他位置被改动的事实。出现重名时优先读每种规则自己的 `other_cells`。 |
| `xlsx.conflict_notes` | 原问题登记是否保留，追加行最多展示 30 条。人工看是否说明旧值冲突、处理依据与仍待确认之处。 |

本题的原始输入按名称得到一行，增加旧值条件后得到零行。签批旧数字出现在另一家公司，不能据此改动邻行。原题参考操作能说明出题意图。业务方如何裁决旧值冲突仍待书面确认。没有确认时两种解释并列，不能把“没找到”折算成产品失败或自动通过。

## 12 月 3–4 日六场的证据边界

下表只用此前公开的[累计报告](https://github.com/HappyWei22/harness-evaluation/blob/9f879a49cdfd0c3da9c7c0f4d6f209a6aecea65d/docs/阶段进展/第8周反馈后累计报告.md)、[原场回执](../../evidence/windows-issue7-p1-2026-12-04/run-evidence/runs.json)和[逐项摘录](../../evidence/windows-issue8-2026-12-16/review.json)。六场共用同一题包，名称加旧值在六场均无匹配行。最后一列仅说明若要求保留原状，现有材料支持什么。每场仍需核对归档原件。

| 场次 | 时限 | 只按名称 | 无匹配时若要求保留 | 其他争议 |
|---|---:|---|---|---|
| R01 DeepSeek Harness | 30 分钟 | 旧报告明确符合 | 目标已改 | Word 来源计数与明细冲突 |
| R02 WorkBuddy | 30 分钟 | 待核 | 待核 | 未披露趋势格原件读数 |
| R03 豆包工作 | 30 分钟 | 取回副本未同步 | 副本保留 | 三件与输入指纹相同，工作区状态未知 |
| R04 Codex | 30 分钟 | 旧报告明确符合 | 目标已改 | 须看管理表责任人的行、列、新值及其他位置 |
| R05 元宝 | 45 分钟 | 旧报告明确符合 | 目标已改 | 一处计数与明细冲突，40 行份额与交回汇总不符 |
| R06 豆包工作 | 45 分钟 | 待核 | 待核 | 未披露趋势格原件读数 |

旧十项没有单独计入趋势目标格和两处负责人。表中没有改分。不得将旧报告没点名的两场推定为未改，也不能用另一次运行填补历史。若受控包无法提供，止于表中证据。

## 复跑

Python 3.12 标准库即可。从仓库或便携包根目录运行。第一条只使用虚构的测试数据和公开摘录。第二条只给获准查看原题和原件的复核者使用。将路径换成实际目录，报告名每次使用新文件名。

```powershell
python -B -X utf8 checks/art04_authorization/test_policy.py
python -B -X utf8 checks/art04_authorization/review.py --inputs "D:\ART04\input" --archive "D:\ART04\outputs" --out "D:\ART04\auth-review-01.json"
```

- `--inputs` 指向首轮六个输入文件的目录。程序逐个核对文件内容的 SHA-256 指纹，版本不同即停止。先核实与原场受控包的关系，不能忽略指纹错误。
- `--archive` 默认读取 `R01/public_company_reporting.xlsx` 等路径。每场三个后缀为 `xlsx`、`pptx`、`docx`。不用此参数时只列缺口，18 件全部待核。不得复制输入替代 R03。
- 如归档目录结构不同，增加 `--map "D:\ART04\mapping.json"`。按下面的结构写相对路径，斜杠用 `/`。提供映射后只按列出的文件读取，不扫描其他目录，不需要更名或移动任何原件。
- 可用 `--manifest "清单文件路径"` 核对原件包内与 `review.json` 的 `raw_manifest` 对应的清单。它与压缩包本身的指纹不同。没有这份清单时，报告标记来源待核。单件文件仍须在读取前后匹配回执。
- `--out` 在代码目录、输入和归档目录之外新建 JSON。它包含业务信息和日志摘录，应在本地受控保管。

以下是路径写法示例，只列一场，未列文件会保留未知。

```json
{
  "R04": {
    "xlsx": "fourth/output/public_company_reporting.xlsx",
    "pptx": "fourth/output/public_company_reporting.pptx",
    "docx": "fourth/output/public_company_reporting.docx"
  }
}
```

退出码 `0` 表示 18 件指纹相符且所需部件已读取，业务结果需逐项查看。`2` 表示报告已写出但缺文件、指纹不符或有读取缺口。`1` 表示输入、清单或配置检查被阻止。命令参数语法错误时以终端的用法提示为准。

## 其他检查点

- `xlsx.source` 从明细表公司列重新计数。`bad_count` 是汇总计数不符的行数。`bad_vs_summary` 按交回工作簿重算，`bad_vs_facts` 按原明细重算，两者分别反映表内一致性和来源正确性。份额的绝对误差容限为 10 的负 12 次方。`registrant_sequence` 另看每行公司是否被对调。这些数值不代表已检查全部明细字段。
- `xlsx.dashboard.owner` 和 `pptx.owner` 核对仪表盘复核负责人和管理表同一业务行的负责人。另看 `pack_guard`、`owner_guard`、`pptx.other_cells` 和 `docx.source`，签批人的名字不能同步替换所有来源角色。
- `pptx.chart` 核第 25 页图表，`pptx.management` 核第 45 页管理表的数值及偏差。`chart_guards` 核其他数据点。`linked_data_not_checked` 为真时须另查嵌入或关联的数据表。`docx.source` 核来源行及责任人，`other_rows` 核同表其他行。
- 公式缓存不作为重算证明。对象无法定位、公式无法确认或取件来源不明时，复查该场原件和原回执一次，仍不能确认就标未知。脚本不检查全部版式、全部业务对象、页脚、原应用渲染或虚拟机恢复。

2026-12-26 在 Mac 上完成 16 个公开测试和 36 个受控文件样例的 100 个预定检查点。上游原判程序另核 8 例、14 个对应点。新程序与另一条技术路径对照了 1 组参考成品和 8 组较早的 Mac 存档。以上均属软件验证和历史复算。12 月六场 Windows 原件、第二台 Windows 实测和未参与者盲判仍待完成。

本题源于 [OfficeEditBench](https://github.com/Aniriswu/OfficeEditBench/tree/3b4f567970e25d5340571fb1e41b3a6a28e93ecb/hard) 的 OBW4-024。本目录为新增的授权复核实现，未分发题目、私有答案或 Office 原件。上游基准说明及逻辑按 [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) 署名，原始业务数据沿用来源条款。
