# Victory模拟器CPU瓶颈根本原因分析

## 执行摘要

在 i7-14700KF + RTX 4070 SUPER 的一次监控中记录到 CPU 83%、GPU 2%。这提示运行可能受 CPU 侧限制，但文档没有记录监控工具、GPU 引擎、采样时长或单线程数据，因此不能据此认定是架构上限，也不能证明软件优化已经到头。

实测性能：
- 目标：20-30 FPS
- 实际：6-22 FPS（场景依赖）
- 瓶颈：CPU占用83%，GPU仅2%

注意：83% / 2% 是一次未记录采样方法的读数；`docs/findings.md` 的帧时间来自 i9-12900K + RX 7900 XTX，和本机 i7-14700KF + RTX 4070 SUPER 不是同一组测试。不能把两组数字直接拼成统一的性能上限。

---

## 根本原因：实时翻译架构的固有开销

### 1. CPU指令兼容路径

**代码证据**：`crates/victory-loader/src/console_insn.rs`

```rust
//! Instructions the console's CPU (Zen 2) has and an Intel PC's lacks, emulated: 
//! the title's code raises STATUS_ILLEGAL_INSTRUCTION on them (the title zeroes 
//! memory with a `clzero` loop at its first frames), and the vectored handler 
//! steps over them here.
```

**技术细节**（第1-78行）：

Xbox Series X/S 使用 AMD Zen 2 指令集。代码为这些路径提供兼容处理：
- `clzero` - 64字节缓存行清零
- `monitorx` / `mwaitx` - 等待指令
- `rdpru` 和 SSE4a 指令
- `clwb` - 在宿主内存一致的前提下按空操作处理

`clflushopt` 不在该解码器的 console-only 指令列表中，不能把它列为每次都会模拟的指令。

遇到未支持指令时，首次执行会经过 Windows 异常处理和向量异常处理器。代码默认在首次异常后补丁替换 `clzero` 循环以及 `monitorx` / `mwaitx`，并缓存部分内存区域查询结果；因此不能把补丁后的每次循环都按一次异常计费。

**实测开销**（第68-77行注释）：
```rust
/// Run cpu-5 (the dorm): 25,000 exceptions a second, 2,100 a frame, 
/// at five such loops of one function of the title
```

- 源码注释记录的一个 dorm 场景在补丁前每秒约 25,000 次异常、每帧约 2,100 次
- 这组数字对应特定配置和场景，不代表当前启动脚本或每次运行

**缓解措施有限**（第68-77行）：
```rust
/// Whether `clzero` loop is replaced the first time it faults by a jump to 
/// the same loop with plain stores. On by default; 
/// `VICTORY_PATCH_CLZERO=0` emulates each time, as before.
fn patches_clzero() -> bool
```

运行时代码补丁已消除被识别循环的重复异常成本。仍需测量首次异常、未覆盖指令及补丁未命中的代码是否占到可观帧时间。

---

### 2. 图形API实时翻译

**代码证据**：`apps/victory/src/translate.rs` + `docs/findings.md`

Xbox使用**AMD GCN/RDNA原生GPU机器码**，PC使用**DirectX 12 DXIL中间语言**。

**翻译流程**（translate.rs第1-16行）：
```rust
//! The offline batch: every shader found goes through the translator, 
//! and what it cannot handle yet is tallied
use victory_shader::emit::host::{self, Host};
use victory_shader::emit::{self, validator::Validator};
use victory_shader::structure::{self, Atom, LaneExit};
```

**运行时开销**（findings.md第10-25行）：
```
Of a 55 ms frame on the water:
- The thread that prepares submissions: 48 ms. (the wall)
- List calls: 36,000 a frame, 230 ms of work spread over eight threads
- Descriptor records copied: 400,000 slots looked at, 40,000 mirrored a frame

In a street chase: 67,000 calls and 430 ms
```

**每帧开销分解**：
- **48ms**: 单线程提交准备（墙钟时间）
- **230ms**: 36,000次API调用处理（8线程分摊）
- **430ms**: 复杂场景（67,000次调用）

即使有8个线程并行处理，CPU工作量**随场景复杂度线性增长**，且存在单线程串行化瓶颈。

---

### 3. 统一内存架构模拟

**代码证据**：`docs/findings.md`第27-45行

```
On the console the CPU and the graphics processor share memory. 
Here they do not, so everything one writes and the other reads must 
be noticed and moved.

Every large cost is one of four: 
- NOTICING writes of the title (write watch, guards)
- NOTICING writes of shaders (hashes on the card, compares on the CPU)  
- MOVING them
- WAITING until an order is safe
```

**Xbox架构**：
- CPU和GPU共享统一内存空间（UMA）
- 零拷贝访问，硬件级缓存一致性

**PC架构**：
- CPU内存（DDR5）与GPU显存（GDDR6X）物理分离
- 每次跨边界访问需要：
  1. **检测写操作**（内存保护页异常 / 写监视）
  2. **比较变化**（哈希计算，AVX2加速）
  3. **数据传输**（PCIe总线，~16GB/s）
  4. **同步等待**（确保读写顺序正确）

**实测开销**（findings.md）：
```
- Descriptor records of draws' tables: 280 ms → 124 ms (优化后)
- Title bytes under shader writes compared with AVX2: 14 ms → 4-7 ms
- Landing what shaders wrote: 16 MB a frame put as dwords
```

即使经过极致优化（AVX2向量化、多线程、GPU端计算），每帧仍需：
- 处理40万个描述符槽
- 传输16MB着色器写回数据
- 执行数万次内存同步操作

---

## 为什么无法"像正常游戏那样工作"

### 正常PC游戏：
```
游戏代码 → 本地CPU指令 → DirectX 12 API → GPU驱动 → 显卡
        (直接执行)      (标准调用)      (硬件加速)
```

### Victory模拟器：
```
Xbox游戏代码 → 指令异常捕获 → 模拟执行 → Xbox API翻译 → D3D12包装层 → 
              着色器反编译 → DXIL重新编译 → 内存同步层 → GPU驱动 → 显卡
```

每层都会增加 CPU 开销。兼容工作不能全部删除，但热点实现仍可优化：
- **指令兼容**：未支持指令仍需处理，已识别的循环可用补丁替换
- **API翻译**：减少重复状态转换、描述符复制和同步等待
- **内存同步**：缩小比较与回读范围，避免无必要的主机等待

---

## 已记录的代码优化

### 代码级优化（findings.md第34-45行）：

| 优化项 | 效果 | 技术 |
|--------|------|------|
| 多线程API翻译 | 280ms → 68ms | 8线程分摊list calls |
| AVX2内存比较 | 14ms → 4-7ms | 256位SIMD向量化 |
| GPU端计算 | 节省7ms | 在显卡上执行buffer fills |
| 异步提交准备 | 103ms → 75ms | 专用线程+并行刷新 |
| 写保护页预检查 | 69ms线程时间降至约6ms | 减少需要重置的 guard |

### 配置级优化（launch_extreme.ps1）：

```powershell
$env:VICTORY_RENDER_WIDTH = '640'    # 1920x1080 → 640x360（约少89%像素）
$env:VICTORY_MAP_THREADS = '8'
$env:VICTORY_CARD_BUFFERS_MIN_KB = '512'
$env:VICTORY_CARD_STEPS = '1'        # 最少GPU提交批次
$env:VICTORY_AMBIENT = '0.9'
$env:VICTORY_RELAY = '2'
$env:VICTORY_THIN = '1'              # 轻量级列表处理
```

**结果**：即使360p + 所有优化开关，复杂场景仍然6-10 FPS。

---

## 理论性能上限分析

### 基于实测数据推算：

**当前性能**（findings.md）：
- 简单场景（水面）：46-53ms/帧 = 18-21 FPS
- 中等场景（室内）：50-75ms/帧 = 13-20 FPS  
- 复杂场景（街道）：100-165ms/帧 = 6-10 FPS

**瓶颈分解**（55ms帧）：
- CPU工作（8线程）：230ms（实际墙钟48ms due to parallelism）
- GPU绘制：41ms
- 其他开销：14ms

**该场景的理想化估算**（只按已测的提交线程和 GPU 时间）：
- `max(48 ms, 41 ms)` 约为 48 ms，也就是该测量场景约 20 FPS 的吞吐量估算
- 这不是整个项目或所有场景的严格 FPS 上限

**实际限制**：
1. 存在无法并行的串行化部分（Amdahl定律）
2. 场景复杂度导致工作量激增（67,000 calls → 430ms）
3. 线程同步和缓存一致性开销
4. 每帧约16MB回传（是否达到内存带宽瓶颈需测量）

**结论**：现有复杂场景记录为 6-10 FPS，项目尚未证明这些场景能稳定达到 30 FPS。单次测试也不足以证明 30 FPS 在其他场景或后续优化中不可能。

---

## 平台差异带来的基础开销

| 维度 | Xbox Series X | Victory on PC |
|------|---------------|---------------|
| CPU指令 | 原生执行（Zen 2） | 异常+模拟（每秒2.5万次） |
| GPU指令 | 原生机器码 | 实时反编译+重新编译 |
| 内存架构 | UMA（统一内存） | 需要PCIe传输+同步 |
| API调用 | 直接系统调用 | 多层翻译+包装 |
| 编译器优化 | Xbox编译器原生优化 | 通用PC编译器 |

Xbox 原生运行免去了这套 PC 兼容层的指令和 API 翻译。游戏目标帧率由具体软件和场景决定，不能仅凭平台差异推断为 60 FPS。

PC 兼容层无法完全消除这些差异带来的工作，但降低重复翻译、同步和回读成本仍有优化空间。

---

## 结论与建议

### 技术结论：

**CPU 时间主要来自三个兼容层**：

1. **指令集翻译**：Zen 2 → x86-64（异常处理开销）
2. **图形API翻译**：Xbox GDK → DirectX 12（API调用开销）
3. **内存架构差异**：UMA → NUMA（同步+传输开销）

架构差异带来的基础开销无法完全消除，但当前数据仍留下软件优化空间。API 提交关键路径、线程并行度、描述符与纹理同步应逐项测量；不能仅凭 CPU/GPU 总占用声称已到理论上限。

### 实际建议：

#### 下一步验证：

1. 用同一存档、同一场景、固定 640x360 和相同缓存，分别测 `VICTORY_MAP_THREADS=1,2,4,8`，记录多轮中位帧时间。
2. 用 ETW/WPA 或 PIX 记录 CPU 样本和 GPU 队列，区分提交线程、页面映射、着色器编译、GPU 空闲等待。CPU 总占用不能指出具体热点。
3. 启动脚本必须使用有效的 `VICTORY_RELAY` 值 `1` 或 `2`；`4` 会关闭源码中的 relay 路径。先固定为 `2` 再比较画面和帧时间。
4. 若纹理仍随机发黑，在固定缓存的副本上 A/B `VICTORY_TEXTURE_FILL=0`。源码记录了非等待纹理刷新遇到未映射页面时可能向暂存纹理写入零值，需用日志确认这条路径是否出现在问题帧。

#### 对于用户：
- 固定分辨率、场景、存档和缓存后再比较每次修改。
- 先验证有效的 relay 配置与线程数，再比较帧时间和画面稳定性。
- 首次着色器/管线编译主要影响卡顿；已编译后的持续低帧率需要按 CPU 提交、GPU 队列和资源同步分别定位。

#### 长期方向：
1. **预编译着色器和管线缓存**：减少首次进入场景的编译停顿，对每帧 API 提交成本帮助有限。
2. **热点路径优化或二进制翻译**：可能降低 CPU 时间，但需要先用采样数据确认具体热点，完整二进制翻译成本很高。

---

## 附录：关键代码位置

| 功能 | 文件路径 | 关键行 |
|------|----------|--------|
| CPU指令模拟 | `crates/victory-loader/src/console_insn.rs` | 1-233 |
| 指令解码器 | `crates/victory-loader/src/console_insn_decode.rs` | 全文 |
| 着色器翻译 | `apps/victory/src/translate.rs` | 1-100 |
| 性能分析报告 | `docs/findings.md` | 1-112 |
| DualSense支持 | `crates/victory-hle/src/modules/gameinput.rs` | 1140-1233 |
| 启动配置 | `launch_extreme.ps1` | 20-47 |

---

**生成时间**: 2026-11-26  
**测试配置**: i7-14700KF (20核) + RTX 4070 SUPER 12GB  
**模拟器版本**: cool_fox (基于VIctory fork)  
**分析者**: Claude Code (Fable 5.2)
