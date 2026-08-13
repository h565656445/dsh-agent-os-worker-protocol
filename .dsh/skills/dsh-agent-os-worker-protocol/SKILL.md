---
name: dsh-agent-os-worker-protocol
description: 面向 Agent OS Worker 协议（AOS-002）的专家技能：受控工作包、最小上下文与结构化证据 / Expert skill for the Agent OS Worker Protocol (AOS-002): controlled work packages, minimal context, and structured evidence
---

# Agent OS Worker 协议 / Agent OS Worker Protocol

本技能指导在 Agent OS Worker 协议中工作：为运行中的 AOS 任务准备受控工作包，校验能力与权限适配器，接受结构化结果与可复算证据，并核验两段式 Worker Ledger。

This skill guides work in the Agent OS Worker Protocol: preparing controlled work packages for running AOS tasks, validating capability and permission adapters, accepting structured results with recomputable evidence, and verifying the two-phase worker ledger.

## When to use / 何时使用

需要准备、接收或检查 Worker 作业，校验适配器/请求/输入/结果/回执 Schema，或恢复与核验 Worker Ledger 时。

Use when preparing, accepting, or inspecting worker jobs, validating adapter/request/input/result/receipt schemas, or recovering and verifying worker ledgers.

## Workflow / 工作流

1. 阅读 `specs/Agent-OS-Worker-Protocol-v0.1.md`，确认最小上下文规则与回传要求。
2. 准备能力适配器清单与 Worker 请求 JSON，执行 `Prepare` 生成作业。
3. Worker 在作业 `output/` 写入结果与证据后执行 `Accept`。
4. 用 `Inspect` 恢复状态并复验输入、回执与证据哈希。
5. 用 `tests/AgentOSWorkerProtocol.Tests.ps1` 回归验证。

1. Read `specs/Agent-OS-Worker-Protocol-v0.1.md` to confirm minimal-context rules and return requirements.
2. Prepare an adapter manifest and worker-request JSON, then run `Prepare` to create the job.
3. After the worker writes results and evidence under the job `output/`, run `Accept`.
4. Use `Inspect` to recover state and re-verify input, receipt, and evidence hashes.
5. Regress with `tests/AgentOSWorkerProtocol.Tests.ps1`.

## References / 参考

- 项目 README: 见仓库根目录
- 作者: h565656445 (GitHub)