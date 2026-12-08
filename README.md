# 光谱仪扫描中查询校准表：ADC 与校准表共用 SPI 的单时钟控制器

一个**单时钟、可综合**的 Verilog 控制器：在光谱仪 ADC 每 10 µs 准时采样 16 位样本的同时，
允许随时查询校准表（`0x03` + 8 位地址 + 读回 1 字节，共 24 个 SPI 时钟）。
ADC 与校准表共用同一条 SPI（SCK/MOSI/MISO），各用一路低有效片选，**两路 CS 互斥**。
配套内置从机夹具、500 相位逐拍扫描、Icarus Verilog 真实波形/样本/回执输出、
Yosys 可综合与锁存器检查，以及 Docker Compose 启动的 Python 网页验证台。

---

## 1. 需求与实现对照

| 需求 | 实现 | 实测 |
|---|---|---|
| 单时钟可综合 Verilog | `rtl/calib_spi_ctrl.v` + `rtl/spi_engine.v`，仅一个 `clk` 域、同步复位、无锁存 | Yosys `synth` 通过，网表 167 个触发器、0 个 `$latch` |
| 系统 50 MHz / SPI 5 MHz / 模式 0 / MSB first | SCK 半周期 = `50 MHz/(2·5 MHz)=5` 拍，每 bit 10 拍；SCK 空闲低，上升沿采样 MISO、下降沿换 MOSI | 监控测得帧内 SCK 上升间隔恒为 200 ns |
| ADC 退出复位后第一拍起每 10 µs 拉低 CS 读 16 位 | 自由运行 500 拍槽位计数器，首个非复位沿 `slot_cnt==0` 即启动 ADC；启动决策沿严格相距 500 拍 | 三次相邻 ADC CS 下降间隔均为 **10000 ns**（误差 0） |
| 读表发 `0x03`+8 位地址，读回 1 字节 | 24 位帧 `{8'h03, accept_addr, 8'h00}`；第 3 字节即 `rx_frame[7:0]` | 从机实际收到 `0x035a00` / `0x035b00`，回执数据与表内存一致 |
| 无待回请求当拍受理，回传受理时地址的值 | `tbl_accept = tbl_req && !tbl_pending`（组合输出，同拍有效）；受理沿锁存 `accept_addr`，SPI 帧与回执都用该锁存地址 | phase=450 受理事件 `addr=0x5a phase=450`；延迟后读到 `mem[0x5a]=0xFF` |
| 逐拍扫过一个采样周期的请求相位；采样前 1 µs（phase 450）接单不能挤掉采样 | 受理只锁存；启动前做“整帧能否在下一个 ADC 槽前完成”的适配判断，不够就推迟到本次 ADC 之后 | 500/500 相位通过；phase 450 的 ADC 第二次 CS 仍准时在受理后 10000 ns 边界 |
| 各相位受理→回传延迟 ≤ 16 µs | 仲裁+槽位调度（见 §3） | 500 相位实测最大 **671 拍 = 13.42 µs**（phase 247），全部 ≤ 800 拍 |
| 复位中止传输、释放 CS、恢复后只回传新结果 | 同步复位把引擎/FSM/CS/待答标志/回执脉冲全部清零；TB 在复位后自动发一个新地址请求 | `RST_CYCLE=790` 落在 phase450 推迟表读的传输中途：`accept=2 rsp=1`，旧 `0x5A` 无回执，复位后新请求 `0x5B→0xFE` 正确 |
| Docker Compose 启动 Python 网页，可调请求拍/地址/复位拍，跑 Icarus 看真实 CS 波形、样本、回执 | `Dockerfile` + `docker-compose.yml` + 纯标准库 `web/app.py` +  canvas 波形/扫描图 | 本机用 python3 直接起服务，`/api/run`、`/api/sweep`、VCD 下载、jsdom UI 冒烟均通过；并以 Debian bookworm 同款 iverilog 11 解包验证编译运行一致 |
| Yosys 检查可综合且无意外锁存器 | `tools/yosys_check.sh` | `YOSYS_CHECK: PASS`（统计与网表均无 latch，含 167 个 `$_SDFF*`） |
| 完工核对改动并自测关键功能 | `tools/selftest.sh` 一键五阶段 | `ALL SELFTEST STAGES PASSED` |

---

## 2. 工程结构

```
/workspace
├── rtl/                         # 综合集（Yosys 只综合这两个文件）
│   ├── spi_engine.v             # 通用 MSB-first 模式0 SPI 位引擎（16/24 位帧）
│   └── calib_spi_ctrl.v         # 顶层：500 拍 ADC 槽调度 + 优先级仲裁 + 受理/回执接口
├── tb/
│   ├── spi_slave_fixture.v      # 内置从机夹具：16 位 ADC 模型 + 256B 校准表模型（三态共享 MISO）
│   └── tb_calib_spi.v           # 参数化 TB：plusargs、周期监控、CHECK、trace.csv、wave.vcd、results.txt
├── web/
│   ├── app.py                   # 纯标准库 HTTP 服务（/api/run /api/sweep /api/health /api/vcd）
│   ├── runner.py                # Icarus 编译/运行、results/trace 解析、500 相位并行扫描
│   └── static/
│       ├── index.html          # 中文验证台页面
│       ├── app.js               # 波形 canvas 渲染、延迟扫描图（可点击相位）、表格/自检清单
│       └── style.css
├── tools/
│   ├── selftest.sh              # 一键自测：编译→临界场景→复位→500扫描+模型→Yosys
│   ├── sweep.py                 # CLI 扫描入口（调用 web/runner.py）
│   ├── timing_model.py          # 周期精确调度模型，逐相位比对实测延迟
│   ├── yosys_check.sh           # Yosys 综合 + $latch/网表锁存器/触发器检查
│   └── ui_smoke.js              # jsdom 前端冒烟（用真实 API 响应做夹具）
├── sim/build/                   # 构建产物：tb_calib_spi.vvp、sweep_results.json、yosys 日志/网表
├── runs/                        # 每次网页/命令行仿真的 results.txt、trace.csv、wave.vcd、stdout.log
├── Dockerfile                   # debian:bookworm-slim + iverilog + yosys + python3，构建时预编译
├── docker-compose.yml           # 宿主 8080 → 容器 8000，带 healthcheck
├── Makefile                     # build / run-critical / run-reset / sweep / yosys / selftest / web
└── README.md
```

### 顶层接口

```verilog
calib_spi_ctrl #(
  .CLK_HZ(50_000_000), .SPI_HZ(5_000_000), .ADC_PERIOD_US(10)
)(
  clk, rst,                 // 50 MHz 单时钟；同步高有效复位
  spi_sck, spi_mosi, spi_miso,   // 共享 SPI
  adc_cs_n, calib_cs_n,     // 两路低有效片选，互斥
  adc_sample[15:0], adc_valid,   // 每 10 µs 一个样本 + 1 拍有效
  tbl_req, tbl_addr[7:0],   // 读表请求脉冲 + 地址
  tbl_accept,               // 当拍受理指示（组合）
  tbl_rsp_addr[7:0], tbl_rsp_data[7:0], tbl_rsp_valid, // 回执
  tbl_pending,              // 有已受理未回传请求
  dbg_phase[9:0], dbg_state[2:0] // 观察/调试
);
```

请求语义：`tbl_req` 为一拍脉冲；仅当 `tbl_pending=0` 时当拍受理（`tbl_accept` 同拍为高），
地址在受理沿锁存。若已有未完成请求，新请求不被受理（本任务的扫描/网页每次只发一个请求；
复位后 TB 会自动发第二个新请求以验证“只回新结果”）。

---

## 3. 仲裁与时序（为什么 phase 450 不会挤掉 ADC）

ADC 槽位计数器 `slot_cnt` 在复位释放后的第一个非复位时钟沿为 0，FSM 据此启动第一次 ADC；
之后每 500 拍回绕，ADC 启动决策沿严格相隔 500 拍（=10 µs）。ADC 事务占用约 169 拍
（CS 建立 2 + 16×10 位 + 保持 2 + 状态同步），远小于 500 拍。

表事务（24 位）从 IDLE 决策沿到重新可仲裁共 **TBL_OCC = 2+2+24×10+5 = 249 拍**。
为留 4 拍安全余量，只有当决策时槽相位 `slot_cnt ≤ 500-249-4 = 247` 才立即开表；
否则保持已受理状态等待——若下一个槽位边界到了，ADC 凭最高优先级先跑，
表在该次 ADC 结束后的相位 169 空隙启动。

以“请求在相位 P 被采样”为坐标（E0 = 首个 ADC 决策沿），测试平台测得的
受理→回传延迟（拍）与 `tools/timing_model.py` 的周期模型**逐相位完全一致**：

| 请求相位 P | 表启动沿 s | 实测延迟 | 说明 |
|---|---|---|---|
| 0 | 169（等首次 ADC） | 418（8.36 µs） | 与首次 ADC 同拍受理，ADC 优先 |
| 1–168 | 169（首次 ADC 后） | 418−P | ADC 进行中接单 |
| 169–246 | P+1（下一仲裁沿） | 250（5.00 µs） | 空隙内立即读表 |
| **247（最坏）** | 669（让过 P=500 的 ADC） | **671（13.42 µs）** | 恰好不能在下次采样前完成 |
| 248–499 | 669 | 918−P | 全部让过下一次 ADC |
| **450（题目临界）** | 669 | **468（9.36 µs）** | 采样前 1 µs 接单，读表推迟到采样后，ADC 准时 |
| 499 | 669 | 419（8.38 µs） | 采样前 2 ns 级相位也安全 |

最坏 13.42 µs < 16 µs 限值，余量约 2.6 µs。若在 phase 450 直接开读，
249 拍的表事务会越过 P=500 的 ADC 槽（CS 冲突/采样迟到）；本设计通过“先受理、后调度”
避免了这一点，且 500 个相位的严格监控中 ADC 间隔始终精确 10000 ns、CS 零重叠。

---

## 4. 怎么运行

### 方式 A：Docker Compose（题目指定方式）

```bash
cd /workspace
docker compose up --build        # 构建镜像并启动
# 浏览器打开 http://localhost:8080
```

页面可调：**请求拍**（默认 450，支持“采样相位 0–499”或“TB 绝对周期”两种坐标）、
**地址 HEX**（默认 5A）、**复位拍**（留空不注入；填 `790` 可复现复位中止演示）。
点击“运行 Icarus 仿真”后，后端在容器内执行 Icarus，页面展示：

- 真实 `trace.csv` 渲染的片选/SCK/MOSI/MISO/请求/回执/样本有效波形（带时间网格、事件标记、悬停读数）；
- ADC 样本表、校准表回执表（地址/数据/期望值/延迟）、逐项 CHECK 自检清单、完整日志；
- `wave.vcd` 与 `results.txt` 下载（可用 GTKWave 打开 VCD）；
- “逐拍扫描 0–499 相位”按钮：容器内 8 并行跑 500 个独立 vvp，绘出延迟-相位曲线
  （含 16 µs 限值线、phase 450 与最坏点标记），点击图上任意相位即载入主仿真。

> 本沙箱环境没有 Docker 守护进程/CLI（无 `/var/run/docker.sock`），因此 Compose 未能在此实际拉起；
> 已用系统 python3 直接运行同一个 `web/app.py` 完成全部 API/UI 验证，并用 Debian bookworm
> 官方 `iverilog 11.0-1.1`（与 Dockerfile 基础镜像同版本）解包编译运行，结果与本机 Icarus 12 一致。
> 见 §6 余项。

### 方式 B：本机 Make / 命令行

```bash
make build            # iverilog -g2012 -Wall 编译
make run-critical     # phase=450 -> runs/critical/results.txt、trace.csv、wave.vcd
make run-reset        # RST_CYCLE=790 复位中止场景 -> runs/reset_demo/
make sweep            # 500 相位并行扫描 + timing_model 比对 -> sim/build/sweep_results.json
make yosys            # Yosys 综合 + 锁存器检查 -> sim/build/calib_spi_synth.v、yosys.log
make selftest         # 以上五阶段一键全跑（已验证 ALL SELFTEST STAGES PASSED）
make web              # python3 web/app.py --host 0.0.0.0 --port 8000
```

单独跑一个参数化仿真：

```bash
iverilog -g2012 -Wall -o sim/build/tb_calib_spi.vvp \
  rtl/spi_engine.v rtl/calib_spi_ctrl.v \
  tb/spi_slave_fixture.v tb/tb_calib_spi.v
mkdir -p runs/demo && cd runs/demo
vvp ../../sim/build/tb_calib_spi.vvp \
  +REQ_PHASE=450 +REQ_ADDR=90 +RST_CYCLE=790 +RST_PULSE=12
# 产物：results.txt（PARAM/EVENT/CHECK/SUMMARY）、trace.csv、wave.vcd
```

plusargs：`+REQ_PHASE=<0..499>`、`+REQ_CYCLE=<n>`（二选一）、`+REQ_ADDR=<十进制>`、
`+RST_CYCLE=<n>`、`+RST_PULSE=<n>`、`+INIT_RST=<n>`、`+NO_VCD`、`+NO_TRACE`、`+QUIET`（只输出 `SWEEP_RESULT`）。

---

## 5. 实测结果（本环境真实运行记录）

工具：Icarus Verilog 12.0（conda-forge，沙箱自测）；另用 Debian bookworm 官方
**iverilog 11.0-1.1+b1** 复跑同一用例结果一致；Yosys **0.71**（脚本命令兼容 bookworm 的 yosys 0.23）；
Python 3.11 标准库网页；Node `--check` 与 jsdom 冒烟通过。

1. **临界相位 phase=450（`runs/critical/results.txt`）**：
   - 首次 ADC CS 下降 `t=270 ns`；第二次 `t=10270 ns`（间隔 10000 ns）；第三次 `t=20270 ns`；
   - 受理 `t=9270 ns cyc=463 phase=450 addr=0x5a`；
   - 第二次 ADC 样本 `0x1101` 准时于 `t=13650 ns` 回传 DUT 并与从机驱动一致（每帧恰好 16 个 SCK 上升沿）；
   - 表事务在 ADC 之后启动，从机线上帧 `0x035a00`，回执 `addr=0x5a data=0xff expected=0xff`；
   - 回传 `t=18630 ns`，**延迟 468 拍 = 9360 ns = 9.36 µs**；
   - 全部 13 项 CHECK PASS，`SUMMARY fail=0`（CS 重叠 0、ADC 间隔异常 0、SCK 周期异常 0、数据/帧错误 0）。
2. **500 相位逐拍扫描（`sim/build/sweep_results.json`、`sweep_latency.csv`）**：
   - **500/500 通过**；每个相位的 `adc_intervals_ok/cs_excl_ok/sck_ok/data_ok=1`、`fail=0`；
   - 实测延迟与 `tools/timing_model.py` 预测**全部 500 点精确相等**；
   - 最大延迟 **671 拍 = 13420 ns = 13.42 µs（phase=247）**，距 16 µs 限值有余量；phase 450 为 468 拍。
   - 网页 `POST /api/sweep` 端到端跑完整扫描耗时约 **11 s**（8 并行 vvp）。
3. **复位中止（`runs/reset_demo/results.txt`，`RST_CYCLE=790`）**：
   - 复位在约 `t=15.8 µs`（表帧第 ~10 个 bit 附近）生效；`reset_release` CHECK PASS：
     两个 CS 均为高、FSM=IDLE、SPI 引擎 `busy=0`；
   - 复位后 ADC 新纪元从 `t=16070 ns` 重新开始，样本序列从 `0x1000` 重新计数，间隔仍精确 10 µs；
   - 主请求 `0x5A` 被中止，**无任何 `0x5A` 回执**（`accept=2 rsp=1`）；
   - TB 在恢复后 150 拍自动发新请求 `addr=0x5B`（受理 phase=149，时逢 ADC 事务，再次自动让位），
     回执 `0x5B→0xFE`（=0x5B^0xA5）正确，延迟 269 拍；`post_reset_new_result`、
     `no_stale_primary_after_reset` 均 PASS。
4. **Yosys（`sim/build/yosys.log`、`calib_spi_synth.v`）**：
   - `read_verilog → hierarchy → proc → opt → stat → check → synth → check → write_verilog` 全程无 ERROR；
   - 统计与网表均**无 `$latch`/`$_DLATCH`**；网表含 167 个触发器单元
     （`$_SDFFE_PP0P_`×150、`$_SDFF_PP0_`×15、`$_SDFFE_PP1P_`×2，均为同步复位/使能 FF，与设计一致）；
   - 脚本输出 `YOSYS_CHECK: PASS (synthesizable, no unexpected latches)`。
5. **网页/API 自测**：`GET /` 与 `/static/app.js|style.css` 200；`GET /api/health` 返回工具版本与扫描摘要；
   `POST /api/run`（phase 450 / 复位 790 / 最坏 phase247+addr0）均 `ok=true`；
   `GET /api/vcd/<id>` 下载到真实 VCD；`tools/ui_smoke.js`（jsdom + 桩 canvas + 真实 API 响应）
   验证首屏渲染、13/24 项 CHECK、卡片、样本/回执表、波形 canvas 尺寸与链接，输出 `UI_SMOKE PASS`。

---

## 6. 设计说明与余项

**设计要点**

- 仲裁不抢占：SPI 帧一旦开始不可中途打断（除复位），因此用“可完成窗口”准入 + ADC 固定槽优先级，
  从机制上保证 ADC 采样沿准时；表请求的受理与传输解耦，满足“当拍受理、回传受理地址的值”。
- 片选互斥由单一 FSM 顺序发出（CS 建立/保持计数），并有 TB 连续监控与每相位扫描双重检查。
- 时钟分频全部用参数表达式推导（`SCK_HALF_CYCLES = CLK_HZ/(2·SPI_HZ)=5`），改频率只需改参数。
- RTL 全部寄存器在复位分支和各分支有明确赋值，Yosys 已实证无锁存；`initial` 仅用于仿真初值，
  同步复位是权威复位路径。

**已知限制 / 余项**

1. **本沙箱无 Docker 守护进程**，`docker compose up` 未在本机实际执行；Dockerfile/compose 已通过
   YAML 解析、包名核对（bookworm 仓库确有 `iverilog 11.0-1.1`、`yosys 0.23-6`、`python3 3.11`），
   且应用与 Icarus 11 均已在主机直接验证。在有 Docker 的环境执行
   `docker compose up --build` 后访问 `http://localhost:8080` 即可（若宿主 8080 被占用，改 compose 端口映射）。
2. 验证基于**行为级从机夹具**（时序按模式 0 建模：上升沿采样 MOSI、下降沿驱动 MISO、CS 三态），
   未接真实 ADC/校准表器件的 datasheet 时序（如 CS 建立/保持、MISO 访问时间、ADC 输出格式/通道命令）。
   当前 ADC 按“CS 后 16 个时钟移出 16 位样本”的通用模型实现；若实际 ADC 有配置字/通道序列要求，
   只需调整 `calib_spi_ctrl.v` 中 `S_ADC_SETUP` 装载的 `eng_tx` 与位宽。
3. Yosys 检查为通用 `synth`（门级网表），未做目标 FPGA 厂商综合/时序收敛（如 Vivado/Quartus、
   50 MHz 时序约束与 SCK 5 MHz 的实际 I/O 约束）；RTL 为标准可综合 Verilog-2001，
   上板前建议补 SDC/厂商工具时序报告。
4. 网页波形由 TB 每拍 `trace.csv` 驱动（1 行=1 拍，足够看清 CS/SCK 时序），另提供完整 VCD 供 GTKWave；
   未做 VCD 的浏览器内解析。
5. 请求接口为单 outstanding（符合题意“无待回请求才受理”）；若未来需要请求队列/多请求流水，
   需扩展 pending 队列与调度策略，并重新校验 16 µs 延迟上界。
