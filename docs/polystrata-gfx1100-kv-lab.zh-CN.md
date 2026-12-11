# RX 7900 XT：PolyStrata 混合 4-bit KV 实验

这份实验在源码仓库内的独立目录构建。已有安装的服务、预设、模型和缓存不参与构建。以下以 **Q8 KV / 96K（98,304）** 作为对照。

## 做了什么

- 现版 PolyStrata 与 KVMem 组合会拒绝完整的 `--kv q4_0`。实验分支增加 **Q8 键 + Q4_0 值**，仍使用原有 Q8 键进行历史召回打分。值以 4-bit 格式保存在设备及 KVMem 历史中。稀疏注意力直接读 4-bit，密集路径则用一块共享临时显存展开。模型权重继续用同一个 GGUF（现有 IQ3_XXS）；这一项不用换模型文件。
- `--qwen4-kv-v4` 默认关闭。启用要求 Qwen4、HIP、KVMem、`KvType=q8_0` 和 `--no-graphs`。关闭图执行和密集路径解包都可能抵消减少显存读写的收益。以这份 GGUF 的 10 个主模型注意力层、可选 1 个 MTP 注意力层、96K + 4K 预留估算，缓存分配到满时扣除共享临时区大约少 **200–220 MiB**（只算这些缓存缓冲区，显存峰值未实测）。
- `gfx1100` 已在 WSL 中完整编译和链接；历史及会话测试通过。Windows PowerShell 5.1/7 不加载模型的启动测试、Linux 启动测试通过。WSL 当前未识别到可用的 HIP 设备，跳过了 Qwen4 GPU 数值测试。还没有可验证的 Windows `.exe`，也没有 Windows 上的速度或质量数据。

## Windows 构建和试用门槛

准备能编译 Windows HIP 的 CMake/Ninja、Git、Python、Visual Studio C++ Build Tools（含 Windows SDK）和 ROCm **开发** SDK。原发行包里的运行库不能替代 SDK。可见上游的 `build/polystrata-q4-gfx1100/source/terminal/tools/hip/build_windows.bat`，它使用 AMD TheRock 开发包和 Visual Studio 的链接器。我们的构建脚本沿用同一 SDK 布局，只编目标显卡并将输出留在实验目录。

在 x64 Visual Studio Developer PowerShell 中执行（`$rocm` 填实际 SDK 根目录；此命令不会加载模型）：

```powershell
Set-Location <KVMem 源码目录>
.\scripts\windows\build-polystrata-gfx1100-lab.ps1 -RocmRoot $rocm
```

实验目录为 `build\polystrata-q4-gfx1100\hip-windows`。在同一个 PowerShell 中，等显卡空闲再执行脚本打印的 `ctest` 命令。`poly_qwen4_test` 要**实际运行并通过**；跳过不算。之后再用独立端口、独立状态与缓存目录测同一份模型，确认日志出现 `KVMEM_QWEN4_KV keys=q8_0 values=q4_0`。现用服务在同一张卡上时，不做需要加载第二份模型的测试。实验配置只在实验实例生效；回退时继续使用原实例的 96K Q8 配置即可。混合格式的实验缓存不要与 Q8 基线共用。

## 本机对照：先看工具回合，再决定是否值得换

固定 GGUF、现有 MTP 设置、提示词、采样、召回参数与历史预算。除了两个短任务，再用一段会跨过 96K 历史预算的真实代码任务，比如反复调用工具后查找函数签名、错误码和字段名，并验证实际修复。过去的约 64.6K 合成样本仅用于复现旧数据，不能代表这次的真实 96K 使用。

| 对照 | 历史 KV | 只改变什么 |
|---|---:|---|
| 日常基线 | 96K | 现用后端与原配置 |
| 新版基线 | 96K | 实验后端、仍用普通 Q8，记录默认的 `KVMEM_POLY_TOOL_REFRESH=prefill` 效果 |
| 工具回合刷新对照 | 96K | 同一新版后端，对比 `KVMEM_POLY_TOOL_REFRESH=off` 与 `prefill` |
| 混合 KV 对照 | 96K | 两组都用 `--no-graphs`，其中一组加 `--qwen4-kv-v4`，两组 `KvType` 都是 `q8_0` |
| 输入处理速度对照 | 96K | 普通 Q8 下从现用 `Prefill` 出发，再对照 512 / 1024，测大工具输出到首字的时间 |

优先看任务是否做对、是否重复读取、整单耗时，再看首字时间、生成速度、专家命中率、显存峰值与主机剩余内存。测试覆盖初次填充、历史换入换出、续接和当前 MTP 模式。新版的工具回合刷新是更贴近“反复读文件”的候选项；它还没有在本机真实任务上跑过。源码的 Windows 图形内存预算预留中，有分支明确排除了 AMD HIP，所以不把 NVIDIA 的预留收益计入这台 7900 XT。

## 在 GitHub fork 打包与发版

将修改提交到基于同一份 KVMem 源码的 fork，保留其原来的 Git 子模块记录；不要把当前 ZIP 解压目录下的 `build/`、模型、运行中的配置或日志上传。推送到 `codex/polystrata-gfx1100-v4` 会自动试跑，仅生成产物。此 workflow 必须已出现在 fork 的默认分支，GitHub 才会显示手动运行与填写 `release_tag` 的入口。

1. 打开 fork 的 **Actions → Package experimental Windows HIP (gfx1100) → Run workflow**。第一次把 `release_tag` 留空。GitHub 会在 Linux 上生成控制台页面，在 Windows 上编译 `gfx1100` 后端、封装 ROCm DLL、可搬迁 Python 和控制台、验证启动入口，然后上传带 SHA-256 校验文件的 ZIP。包针对单卡推理，自带 CPU 和 HIP 视觉程序，打包时检查两个程序能否启动。模型和视觉投影器（`mmproj`）仍需自行提供。
2. 在该次运行的 **Artifacts** 下载 ZIP 和校验文件，解压到新目录。先用同一份 GGUF 测普通 Q8，再用实验参数测混合 KV。Actions 不加载模型；工作流成功只说明包能构建、归档并通过无 GPU 的加载检查。
3. 需要发版时重跑，填一个没用过的标签，例如 `v0.20.0-gfx1100-v4.1`。只有打包和校验都成功后，才会在 **Releases** 创建带 ZIP 和校验文件的草稿预发布；发布按钮留给仓库所有者。想让试用包和发版包源代码相同，选同一个提交所在的分支，期间不要改动该分支。工作流依赖 fork 允许执行 Actions，并允许发版任务使用 `GITHUB_TOKEN` 写入 Releases。
