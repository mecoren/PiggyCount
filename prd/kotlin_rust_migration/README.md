# PiggyCount → Kotlin + Rust 迁移计划（导航）

> 状态：**规划中（未开工）**。开工前需完成 Q-01 ~ Q-11 决策；周期为规划估算，M0 结束时校准。
> 本目录只做规划，未改动任何生产代码。

## 文档职责

| 文件 | 回答什么 | 何时更新 |
|---|---|---|
| [requirements.md](requirements.md) | 做什么、什么算完成：动机与方案取舍、范围、不变量、验收标准、待决问题 | 范围 / 验收 / 决策变化时 |
| [design.md](design.md) | 终态长什么样：分层与归属、桥接、数据兼容、一致性策略、选型清单、降级路径 | 架构 / 选型 / ADR 变化时 |
| [execution_plan.md](execution_plan.md) | 怎么迁：全量范围清单、阶段 M0–M7 的步骤 / 交付物 / 验收 / 回滚、风险登记册、跟踪机制 | 每阶段评审与双周更新 |

## 编号图例

| 前缀 | 含义 | 位置 |
|---|---|---|
| `INV-xx` | 迁移期不变量（违反即阻塞） | requirements §5 |
| `ACC-xx` | 终态验收项 | requirements §6.2 |
| `Q-xx` | 待决问题（需决策后回填） | requirements §7 |
| `ADR-xx` | 关键架构决策 | design §12 |
| `S-xx` | 代码迁移范围 | execution_plan §2.1 |
| `D-xx` | 数据与状态迁移范围 | execution_plan §2.2 |
| `T-xx` | 测试迁移范围 | execution_plan §2.3 |
| `E-xx` | 工程 / 发布 / 文档迁移范围 | execution_plan §2.4 |
| `M0`–`M7` | 迁移阶段 | execution_plan §3 |
| `Rxx` | 风险登记册条目 | execution_plan §5 |

## 关键章节速查

| 想查什么 | 去哪看 |
|---|---|
| 为什么迁 / 三方案取舍 / 止损原则 | requirements §2 |
| 迁移期不能违反的硬约束 | requirements §5（INV-01 ~ INV-10） |
| 什么算迁移完成 | requirements §6.2（ACC-01 ~ ACC-12） |
| 还没定的事 | requirements §7（Q-01 ~ Q-11） |
| 终态架构与分层归属 | design §2 ~ §8 |
| 选型候选与最晚决策时点 | design §14 |
| 关键决策与降级路径 | design §12、§15 |
| 迁移范围清单（代码 / 数据 / 测试 / 工程） | execution_plan §2 |
| 阶段步骤、交付物、验收、回滚 | execution_plan §3（M0 ~ M7） |
| 风险与应对 | execution_plan §5（R01 ~ R18） |
| 双轨期谁写数据、怎么切 | execution_plan §7 |
| 分支、发布、灰度 | execution_plan §8 |
| 什么情况下止损降级 | execution_plan §9 |
| 每阶段要留哪些证据 | execution_plan §10 |
| 进度与指标 | execution_plan §6 |

## 当前状态

- 已确认（2026-12-27）：目标形态 = Kotlin Multiplatform（Compose Multiplatform）共享 UI + Rust 内核，Android / iOS 多端一致；过渡策略 = 渐进绞杀者；计划存放于本目录。
- 待确认：Q-01 ~ Q-11，其中 Q-01（iOS 是否用 Compose Multiplatform）、Q-02（iOS 是否引入 SQLCipher）、Q-03（小组件是否改原生渲染）直接决定架构与工作量。
- 进度：M0 未开始；里程碑表与指标看板见 execution_plan §6。

## 更新流程

1. 任何范围 / 架构 / 验收变更：先记 ADR（design §12）→ 同步修改三份文档 → 评审通过后执行。
2. 每阶段结束：更新 execution_plan §6.1 里程碑表、§6.3 指标看板、§5 风险状态，并把证据归档到 `docs/evidence/<阶段>/`。
3. 决策落地：把 Q-xx 结论回填到 requirements §7 与 design §12，并标注日期。
