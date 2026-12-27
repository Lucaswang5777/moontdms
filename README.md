# MoonTDMS

纯 MoonBit 的 TDMS 2.0 测量数据交换库，模块 `Lucaswang5777/moontdms@0.2.11`。它把内存中的 TDMS 字节转换成有类型的对象、属性和通道，供采集接入、实验室数据整理和报表系统复用。核心库只依赖 MoonBit core，不依赖 Python、NI 运行时或本机动态库。

## 已实现范围

- 读取版本 4713 的 TDMS 2.0 lead-in、对象路径、属性、原始索引和多段数据；检查偏移与数据边界。
- 属性覆盖、缓存索引复用、数据参与状态切换、无元数据追加段、完整重复 chunk、新对象列表和重排。
- 连续与交错布局、大小端；交错布局支持混合宽度但要求各通道等长，字符串只能连续存储。
- I8/I16/I32/I64、U8/U16/U32/U64、F32/F64、Boolean、UTF-8 字符串和 TDMS 时间戳。带单位的单/双精度类型码映射为 F32/F64；保留对象属性。DAQmx 缩放通过显式物理量接口解释，见下文。
- 写出规范完整元数据段和多段文件，支持交错写出；选取/裁剪通道并重写文件。
- 波形相对时间轴、有限数值摘要、长表 CSV、版本化 JSON 协议与命令入口。
- 输入/输出字节、段、对象、属性记录、单字符串 UTF-8 字节、累计样本数预算；错误分为 `Invalid`、`Unsupported`、`Budget`。

这是内存交换库。读取会物化全文件，不提供文件系统、硬件采集或真正的流式处理。`inspect` 仅检查段边界，不替代 `read` 的元数据/内容验证。库不保留原始字节布局；重写保留支持范围内的语义。

## 环境与安装

验证工具链：`moonc v1.0.0-rc3+59b6157b9`，配套 core `1.0.0-rc3+59b6157b9`，`moon` 和 `moonrun` 均为 `0.1.20261218 (6ec65ea)`。CI 固定安装该版本并校验实际工具链。目标为 wasm-gc、wasm、js、native；JS 需要 Node.js，Linux native 需要 C 工具链。

在新 MoonBit 模块中固定版本：

```sh
moon add Lucaswang5777/moontdms@0.2.11
```

在消费者 `moon.pkg` 中导入：

```moonbit
import {
  "Lucaswang5777/moontdms" @tdms,
}

pkgtype(kind: "executable")
```

## 可运行快速开始

消费者 `main.mbt`：

```moonbit
fn main raise {
  let doc : @tdms.Document = {
    objects: [@tdms.DataObject::new(
      @tdms.ObjectPath::channel("run", "voltage"),
      kind=@tdms.F64,
      values=[@tdms.Real(1.25), @tdms.Real(1.5)],
    )],
  }
  let bytes = @tdms.write(doc)
  let restored = @tdms.read(bytes)
  println(restored.csv())
}
```

```sh
moon run . --target js
```

输出 CSV 含 `run, voltage` 通道的两个样本，值为 1.25 和 1.5。路径和字符串字段始终加引号，行结尾为 CRLF。库接收 `Bytes`，读取真实文件的 I/O 由宿主程序处理。

## 三个下游工作流

| 用户与入口 | 输入与处理 | 可断言结果 |
| --- | --- | --- |
| 采集/测试接入作者：`examples/ingest` | 构造带单位的采集文档，写为 TDMS，再读取类型化通道 | 三个电压样本与 V 单位保留 |
| 实验室流水线：`examples/crop` | 选择温度通道样本 `[1,3)`，重算波形偏移，写回 TDMS | 两个样本，对应相对时刻 10.25、10.5 |
| 报表系统：`examples/report` | 对电流通道求摘要并输出 CSV | 均值 4、最小值 2、最大值 6，CSV 含单位和样本 |

```sh
moon run examples/ingest --target js --deny-warn
moon run examples/crop --target js --deny-warn
moon run examples/report --target js --deny-warn
```

这些示例通过公开接口构建，不依赖库的私有测试函数。每个程序对输出执行断言。

## API 和精度约定

- `write`、交错、多段及 DAQmx 写出会在已有对象之后补齐缺少的文件和组对象。它们计入 `max_objects`，读回时可按路径查找，原始对象的相对顺序不变。
- 读取按长度编码的元数据时忽略末尾一个 NUL，保留中间 NUL，拒绝会使逻辑属性仍以 NUL 结尾的重复终止符；传入 API 的逻辑属性名和文本属性值不应自行追加终止符。按偏移表编码的字符串通道样本不作此处理。
- 截短通道时，`select` 和 `crop_raw` 将已有数值型 `wf_samples` 更新为输出点数（空区间为 0），保留类型，不凭空添加计数。类型无法表示新计数时返回错误。
- 浮点负零导出为 `-0.0`；JSON 下游若将其转换为整数，符号仍可能丢失。

公开接口清单见 [pkg.generated.mbti](pkg.generated.mbti)，模型和处理顺序见 [ARCHITECTURE.md](ARCHITECTURE.md)。

- `read(bytes, limits=...)` / `inspect(bytes, limits=...)`：完整解码 / 段边界检查。
- `write(doc, big_endian=false)` / `write_interleaved(doc, ...)` / `write_segments(parts, ...)`：输出 TDMS 字节。多段写出使用每段完整对象列表与元数据。
- `doc.find(path)`、`obj.property(name)`、`doc.channel_paths()`：查询测量文档。
- `doc.select(paths, start=0, end=...)`：每个选中通道使用同一半开样本区间；省略 end 时取各自末尾。保留相关 root/group，复制数组；裁剪非零起点时用 `wf_increment` 调整 `wf_start_offset`。
- `obj.waveform()`、`axis.at(i)`、`axis.values(max_samples=...)`：正有限增量与有限偏移，相对时间为 `offset + i * increment`。接近 Double 上限时，必要时用相邻的可表示起点保留有效时刻与溢出时刻的分界，不改变采样间隔。若单个 Double 起点无法保留该分界，跨越分界的裁剪返回 Invalid，仍可单独裁出有效区间。`wf_start_time` 原始时间戳单独保存。
- `obj.summary()`：有限样本的总体方差、均值、极值与 RMS；统计排除 NaN/Inf 并计数，空集合返回 None。I64/U64 先精确累计整数和与平方和，求出均值、总体方差和均方后再转为 Double，避免相邻的大整数被误判为没有波动。其余类型的均值使用多项补偿求和，计算方差时按偏差量程归一化并修正均值舍入误差，避免大基线掩盖微小波动。无法表示的统计中间量会返回错误。
- `doc.csv(waveform_time=false)`：列为 group、channel、index、value、unit、relative_time。启用波形列时每个通道均须有正的有限数值增量；若提供起点偏移，须为有限数值，布尔属性不能代替数值；单位来自 `unit_string`，时间量纲由调用方属性约定。

I64/U64 与时间戳原字段始终保留整数精度。时间戳为 1904-01-01 纪元有符号秒和 64 位无符号秒小数；大端时间戳按 seconds/fractions 写入，小端按 fractions/seconds 写入。`unix_seconds()`、`as_double()` 和统计摘要是 Double 近似转换，大整数可能损失低位；CSV 整数文本和 JSON 十进制字符串保持精确。CSV 时间戳为 `seconds:fractions`，不冒充 ISO 时间。

`DataObject` / `Document` 含可变数组，调用方须避免并发修改正在处理的数据。`select` 的路径、属性与样本数组复制；值自身不可变。

## DAQmx 原始采样、物理量与裁剪

0.2.0 起提供 `read_acquisition(bytes)`，把元数据/普通通道放在 `Acquisition.metadata`，把 DAQmx 每路精确原始流放在 `daqmx[].scalers`，不把 ADC counts 当成 V。`raw_channel(path)` 可按通道查询。`native_type` 区分 typed DAQmx 与 format-changing raw。

- `a.physical()` 按通道→组→文件的 NI 属性查找缩放图，输出有单位的普通 `Document`；实现 Linear、Polynomial、Table、Add、Subtract、AdvancedAPI 和原始 scaler 节点。`NI_Scaling_Status=scaled` 避免重复换算，规范化输出也标记继承缩放已执行。NI Subtract 为 right−left；Table 按 scaled values 到 pre-scaled values 插值。
- DAQmx 的缓冲区宽度不是样本数。只有当前 scaler 引用的缓冲区占用数据块空间。例如宽度为 `[2, 2]`，仅第二个缓冲区有一个每块 3 个样本的 i16 scaler，则每块 6 字节。12 字节读为连续两块（6 个样本），8 字节因尾块不完整而报错。
- `a.select(paths, start=1, end=3).write()` 同步裁剪各 scaler，保存精确整数、scale id、NI 属性，并按 `wf_increment` 更新 `wf_start_offset`；重写采用 byte-aligned DAQmx 索引，重新组织段与缓冲，不保证原文件逐字节相同。digital bit 解包为 0/1 后规范化写出。
- 显式标记 `NI_Scaling_Status=scaled` 的通道不再继承缩放。为防止外部读取器回退到组或文件级缩放，写出时会将相关父图标为已执行，仍依赖它的原始通道则保留一份完整的有效图。原始采样和非缩放属性不变，缩放属性所在层级可能变化；新增属性也计入 `max_properties`。
- `write(a.physical())` 则生成普通物理值 TDMS；原始 counts 仍在原 `Acquisition`。未知传感器缩放可通过 raw 接口保留和裁剪，但 `physical` 明确报 Unsupported。
- `read(bytes)` 对 DAQmx 调用物理量解释；普通通道保留已有 raw 语义。混合文件中，若组或文件级缩放需标为已执行，仍依赖该图的普通通道会整体继承该图，不与通道上残留的输入源或节点数混用，避免写回后丢失换算或重复缩放。需要解释普通通道缩放时同样显式调用 `read_acquisition(bytes).physical()`。

独立合成文件 [voltage.tdms](fixtures/daqmx/voltage.tdms) 包含 I16 counts `[-100,0,100,200]`、斜率 0.25、截距 1.5、单位 V、间隔 0.01、起点 0.5；物理量为 `[-23.5,1.5,26.5,51.5]` V。裁剪 `[1,3)` 后保存 counts `[0,100]` 与完整缩放属性，外部读取器读得 `[1.5,26.5]` V，起点 0.51。公共 API 演示嵌入同一文件的字节，无需宿主文件系统：

```sh
moon run examples/daqmx --target js --deny-warn
```

详见 [完整操作流程](docs/daqmx-workflow.md) 和 [格式覆盖矩阵](docs/format-coverage.md)。缩放图最多 128 节点，有向图环、缺参数、越界输入返回错误；所有参与换算的通道按节点数 × 样本数累计，共享 `max_samples` 中间结果上限（与输入样本上限分别核算）。Double 物理量可能舍入超过 2^53 的原始整数，raw 接口保留精确值。

## JSON 协议和 CLI

```sh
moon build --target js --deny-warn
node _build/js/debug/build/cmd/main/main.js '{"protocol":"moontdms/1","op":"encode","objects":[{"path":"/\u0027g\u0027/\u0027c\u0027","type":3,"values":["1","2"]}]}'
```

POSIX shell 示例；PowerShell 建议由脚本通过参数数组传递 JSON，避免引号解释差异。返回 `{"protocol":"moontdms/1","result":{"hex":"..."}}`。错误输出含 `error` 字符串并以非零状态退出；库 `process_json` 则抛出 `TdmsError`。命令仅接收一个 JSON 参数，受 OS 命令行长度限制，大文件用库 API。

| op | 字段 | result |
| --- | --- | --- |
| encode | objects，可选 big_endian/interleaved | hex |
| decode | hex | objects |
| raw | hex | objects、daqmx scaler 流 |
| physical | hex | objects、普通物理值 hex |
| crop_raw | hex、paths，可选 start/end/big_endian | 保留原始采样与缩放的 hex |
| inspect | hex | segments |
| select | hex、paths，可选 start/end | hex |
| csv | hex，可选 waveform_time | csv |

对象字段：`path`、`type`（TDMS 数值码，root/group 为 null）、`values`、`properties`。属性为 `{name,type,value}`。所有有/无符号整数值和时间戳字段使用十进制字符串（仅 ASCII 数字，有符号值可带前导负号）；浮点用可表示的有限 JSON number 或 `"NaN"`/`"Infinity"`/`"-Infinity"`；布尔用 JSON boolean；时间戳用 `{"seconds":"...","fractions":"..."}`。`start`、`end` 和非空 `type` 必须是十进制数值精确等于整数的 JSON number（如 `1.0`、`1e0`），范围为 0 至 2147483647，另须符合通道边界和支持的类型码。拒绝重复 JSON key，嵌套深度限 32。默认预算见 `Limits::default()`。

## 预算与已知限制

默认 max_bytes=64 MiB、max_segments=10000、max_objects=10000、max_properties=100000、max_string_bytes=1 MiB、max_samples=4000000。跨段累计样本包含所有通道、所有重复 chunk；属性预算按出现的记录累计，而非最终去重数量。写出/选择会验证调用方构造的类型、路径与字符串预算。

`max_bytes` 约束单次输入或生成的输出字节，不是进程峰值内存保证。数组、JSON、临时缓冲与复制会额外分配；JSON 的请求上限按 UTF-16 code units 检查，hex 与 JSON 响应会膨胀。生产宿主仍须设置请求/并发限制。未提供性能或覆盖率百分比承诺。

当前尚未达到完整 TDMS 2.0 兼容；标准全量支持是目标，不是本版本声明。申报范围以 [格式覆盖矩阵](docs/format-coverage.md) 所列的已验证子集为准。明确不支持 TDMS 1.0（4712）、RTD/应变/热敏电阻/热电偶传感器换算、非零 DAQmx sample-format bitmap、扩展/复数浮点、XML TDM、索引 sidecar、硬件驱动、尾部不完整 chunk 恢复、unfinished segment sentinel、跨段改变同一通道类型或端序、`name` 属性触发的对象重命名。这些输入返回错误。若同一 DAQmx 通道已有采样，而后续段修改 `NI_Scale[...]` 属性，`read_acquisition` 拒绝整个文件，不返回部分数据，也不把新缩放追溯用于旧 counts；无样本的首段不锁定缩放规则。`write_segments` 同样在采样后拒绝更改通道及对应组、文件的缩放规则，按属性实际写出的精度比较；详情与回归场景见格式覆盖矩阵。读取兼容 npTDMS 1.10.0 的字符串长度标记 20，但仍读取并校验其 8 字节总大小；自身字符串索引写出标记 28。

CSV 为数据交换文本，不执行电子表格公式转义；不可信数据导入电子表格时由宿主采用文本列策略。

## 验证与开发

```sh
moon info --target all
moon fmt --check
moon check --target js --deny-warn
moon test --target js --deny-warn
moon build --target js --deny-warn
python -m pip install numpy==2.3.5 npTDMS==1.10.0
python scripts/differential.py
python scripts/daqmx_differential.py
python scripts/measurement_regression.py
python scripts/cli_smoke.py
python scripts/audit.py
```

将 target 分别替换为 wasm-gc、wasm、js、native 进行四后端验证。当前 88 个 MoonBit 测试块含标量边界、大小端、Unicode、重复 chunk、属性覆盖、对象重排、失效后恢复索引、全部前缀截断、预算、JSON 嵌套深度、大偏移数值摘要与恶意偏移/类型/布尔/字符串检查。82 个普通格式独立 Python 差分场景和 99 个 DAQmx 验证场景（包含原始值、物理量、裁剪和拒绝路径）使用 `struct` 自建字节和 npTDMS 1.10.0 写出数据，双向核对通道值和属性。另有跨段测量回归，覆盖混合通道、继承缩放写回、空首段、端序切换、共享缓冲区计数和未引用的缓冲区宽度。npTDMS/numpy 仅为开发测试依赖。

[CI](https://github.com/Lucaswang5777/moontdms/actions) 会运行四后端和四个工作流；实际状态以对应提交的绿色运行记录为准。[查重与选题记录](docs/competition/duplicate-check.md) 说明检索范围与邻近项目边界，不代表生态绝对唯一。

## 许可与参考

MIT，见 [LICENSE](LICENSE)。原创实现依据 NI 公开规范；npTDMS 的 LGPL 代码仅供行为研究/外部测试，没有移植或复制其源码与测试 fixture，详见 [THIRD_PARTY.md](THIRD_PARTY.md)。AI 辅助实现与验证披露见 [AI_USE.md](AI_USE.md)。
