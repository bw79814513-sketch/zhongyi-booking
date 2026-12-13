# 在线预约 · 中医预约系统 × Muse

病人在网上自助预约、填症状；医生在 Muse 里问一句就能看日程、看病人报告、封时间、改期。

## 结构

| 路径 | 是什么 |
| --- | --- |
| `/b/<诊所slug>` | 病人预约页（中英双语）：选医生 → 选服务 → 选时间 → 勾症状 → 留电话 |
| `/m/<token>` | 病人的预约管理页：申请改期 / 取消（医生确认后才生效） |
| `/doctor` | 医生工作台：日程+症状报告、一周、待处理申请、候补、消息、账单、设置（床位/出诊时间/时长、二维码、生成 Muse key） |
| `/muse` | Muse 演示：预设几句医生的话，真实调用 `/api/mcp` |
| `/demo` | 给合伙人的演示入口：病人端二维码、Muse 演示、工作台、一键恢复示范数据 |
| `/api/mcp` | Muse 连接（MCP over streamable HTTP，Bearer connector key） |
| `supabase/migrations/` | 数据库结构和全部业务逻辑 |

没有构建步骤、没有 npm 依赖：静态 HTML + 原生 JS，加一个 Vercel Edge Function。

## 安全模型

- 所有表开 RLS、没有任何 policy，匿名用户直接读不到任何一行。
- 唯一的入口是数据库里的 `security definer` 函数：
  - `public_*`：病人端，只能按诊所 slug 或自己预约的管理 token 读写。
  - `mcp_*`：医生端，第一个参数必须是有效的 connector key，函数用 key 的哈希解析出医生，只查这位医生的数据。
  - `admin_*`：匿名不可执行，只在 Supabase SQL 里用。
- 所以 Vercel 上不放 service role key；前端和 `/api/mcp` 都只用公开的 publishable key。
- 病人不勾"同意分享"，症状和自述**不存**。

## 多租户：每位医生是一个客户

- **隔离**：病人、预约、候补、key、消息都挂 `practitioner_id`；`mcp_*` 从 key 解析出医生后只查这一位。一家诊所可以有多位医生（同一个 slug，预约页让病人先选医生），彼此看不到对方的病人。
- **按医生单独的商业参数**（`practitioners` 表）：`plan`（pilot 免费试点 / active 收费 / paused 暂停，暂停后预约页不再列出）、`pilot_ends_on`、`fee_per_visit_cad`（默认 5）、`monthly_cap_cad`（月封顶，空 = 不封顶）。账单、工作台和 Muse 的 `get_summary` 都读这几列。
- **开通**：`select admin_onboard('诊所slug', '诊所中文名', 'Clinic Name', '医生中文名', 'Dr Name');` 一条搞定，返回预约链接和 key。
- **我们看所有客户**：`select * from admin_overview();`（试点到哪天、30 天到诊数、应收、线上占比、Muse 最近一次被用）。
- 以后再加：每位医生自己的症状清单（现在 `symptom_options` 全局共用）、自定义品牌色/Logo、按月出账单和收款（Stripe）、诊所管理员一个账号管多位医生。

## 开通一位医生（上门时做）

推荐直接用 `admin_onboard`（见上）。下面是手动方式：

1. 在 Supabase SQL 编辑器里照 `supabase/seed_demo.sql` 改名字、`capacity`（床位数）、出诊时间、服务时长，执行。
2. 最后一列返回的 `zy_...` 就是 connector key，**只显示这一次**。
3. 医生的 Muse → 添加自定义 connector：
   - 地址：`https://<域名>/api/mcp`
   - 认证：Bearer，填上面的 key
4. 预约链接：`https://<域名>/b/<slug>`，做成二维码放前台。

吊销 key：`update connector_keys set revoked_at = now() where key_prefix = 'zy_xxxxxxx';`

## Muse 工具

get_context · get_schedule · find_appointments · get_open_slots · block_time · unblock_time ·
reschedule_appointment · cancel_appointment · book_appointment · list_change_requests ·
decide_change_request · list_waitlist · remove_from_waitlist · mark_attendance · get_summary

写操作都带 `idempotency_key`，重试不会重复执行。

## 还没做的

- **提醒和通知没有真的发出去。** 确认、提醒、改期、候补推送都写进了 `notifications` 表（`status = 'pending'`），渠道（短信 / 微信 / 邮件）定了之后再接发送服务。发送时按预约的**当前**时间生成内容，不要用 payload 里的旧时间（改期后 payload 不会更新）。
- 月封顶金额未定：按医生设 `monthly_cap_cad` 即生效。
- 症状清单是默认值，需要医生过目（改 `symptom_options` 表即可）。
