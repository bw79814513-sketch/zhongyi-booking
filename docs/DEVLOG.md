# DEVLOG

## 2026-12-13 · v0.1 第一版

**做了什么**
- 数据库（Supabase 项目 `fjdoesonldjfihfxpcxn`，原先停用的那个，恢复用；为腾免费额度暂停了 Epb-prod）：13 张表 + 全部业务逻辑在 security definer 函数里。这个库里还有 ai-trivia-rush 的空表和函数，没动它们；权限回收只针对本项目的函数名前缀。
- 病人端：`/b/<slug>` 预约、`/m/<token>` 申请改期/取消、候补名单。中英双语，默认中文，大字号。
- 医生端：`/api/mcp`（15 个工具，照 Clody `api/mcp.ts` 的协议处理）+ `/today` 网页版名单。
- 症状清单按针灸 / 中药分开（用户决定），`both` 取并集。

**业务规则的落地方式**
- 容量 = 每位医生 `capacity`（床位数）；某时间窗剩余 = capacity − 与之重叠的 booked 预约数。
- 网上预约：至少提前 60 分钟、30 天内、必须落在时间格子上；同一电话最多 2 个未来预约。
- 病人改期/取消 → `change_requests` 待医生确认；医生经 Muse 改期/取消直接生效。
- 取消或改期空出的位置：推给同项目、日期匹配的前 3 位候补（写进通知表）。
- 到诊默认算完成：过了结束时间的 booked 预约按"已到诊"统计和计费，医生只需标 no_show。这是对 PRD 待定问题"到诊由谁标记"的默认假设。

**验证过的**（全部以 anon 角色在真实库里跑）
- 时间格子：周二 45 分钟针灸 = 上午 5 个 + 下午 7 个；周日 0 个；09:00 温哥华 = 17:00 UTC。
- 容量：同一时段第三位被 `slot_full` 拒绝。
- 权限：anon 读 `appointments` → 42501；调 `admin_mint_key` → 42501；错 key → `invalid_key`。
- 同意分享：不勾 → 症状为空；针灸预约里混入中药症状代码 `digestion` → 被过滤。
- 改期"王阿姨→周五 10:00"成功；同一 idempotency_key 重试返回 `replayed: true`，没有重复执行。
- 封时间 15:00 起 → 当天 14:30 以后的 45 分钟格子全部消失。
- 取消 → 推送给候补张先生；他用同一电话预约后 `from_waitlist = true`，候补状态变 booked。
- 病人申请改期 → 医生批准 → 病人页看到 approved。
- 15 个 MCP 工具的参数与数据库函数签名逐个比对一致；协议层（initialize 版本协商、401、缺参、错误透传、notifications 202）用桩数据库测过。

**遗留问题 / 下一步**
- 通知只进了发件箱，没有任何消息真的发出。渠道待定。
- `/api/mcp` 部署后要用真实 key 打一发，再去库里看 `connector_keys.last_used_at` 有没有变。
- 示范诊所 `demo` 和测试 key `test-key-claude` 上线给真医生前要删掉 / 吊销。
- 月封顶、谁拉医生谁做产品：待 partner 定。

## 2026-12-13 · 上线 zhongyi-booking.vercel.app

**做了什么**
- 代码推到 GitHub `bw79814513-sketch/zhongyi-booking`，Vercel 项目 `zhongyi-booking` 从这个仓库部署。
- 修路由：`cleanUrls` 打开后转发目标要写 `/book` 而不是 `/book.html`，第一次部署 `/b/demo` 是 404。
- 改文案：去掉"预约前一天会提醒您""确认后会通知您"。通知还没真的发出，页面不能先承诺。候补改成"诊所会联系您"（医生在名单里能看到电话）。

**线上验证**
- 云浏览器走了一遍：`/b/demo` 选针灸 → 周一 14:00 → 勾疼痛 + 同意分享 → 预约成功；库里那一行和填的一字不差。
- 同一位病人打开管理链接申请改到 15:30 → 页面显示"等待医生确认"。
- 从 Vercel Sandbox 对线上 `/api/mcp` 发真实 JSON-RPC：initialize 200；错 key 401；get_schedule 看到这位病人和症状；list_change_requests 看到申请；decide_change_request 批准 → 库里预约变 15:30、申请 approved、`connector_keys.last_used_at` 更新。

**下一步**
- 在真实的 Muse 里加 custom connector 实测一次（地址 `https://zhongyi-booking.vercel.app/api/mcp`）。
- 推 GitHub 不会自动部署（项目没连 Git 集成），要在 Vercel 后台 Connect Git Repository，或每次手动部署。

## 2026-12-13 · 演示版 + 多租户

**为什么**：合伙人要拿去给医生演示；每位医生是一个 B 端客户。

**做了什么**
- `/doctor` 医生工作台（替代 `/today`）：日程和症状报告、一周、待处理申请、候补、消息记录、账单、设置。不用 Muse 也能改期、取消、帮病人约、封时间、标没来。设置里能改床位/出诊时间/服务时长、生成和吊销 Muse key、生成并打印前台二维码。
- `/muse` Muse 演示：五句医生的话，每一步真的调 `/api/mcp`，回答措辞是模板（页面上写明了）。
- `/demo` 演示入口；示范诊所 `public_demo_reset()` 一键恢复成"今天 9 位病人 + 王阿姨明天 15:00 + 两条申请 + 两位候补 + 过去 6 天的数据"。示范诊所每天都开门，哪天演示都有东西。公开演示 key 只能动示范诊所。
- 病人预约成功后可以"加到手机日历"（.ics，提前 1 天和 2 小时提醒）——短信接通前的提醒替代。
- 多租户：`plan / pilot_ends_on / fee_per_visit_cad / monthly_cap_cad` 按医生配置；`admin_onboard` 一条开通；`admin_overview` 看所有客户。
- 修：`find_appointments("王阿姨")` 会把王建国也找出来（称呼→姓的宽松规则和名字匹配并列）。现在先按名字找，找不到才用宽松规则；过了的预约不再返回。

**验证**
- 示范数据任何 5 分钟时刻同时在约 ≤ 2（床位数）。
- 用 `admin_onboard` 开了一个临时客户，约了一位病人：示范医生的 key 找不到他，临时客户的 key 也找不到示范诊所的王阿姨；试点客户账单显示"试点期免费"，示范诊所显示 $5。anon 调 `admin_onboard` → 42501。
- 临时客户"隔离测试诊所"（slug isolation-test）的删除需要在 Supabase 确认，没等到确认，还在库里，待删。
- 修：候补推送会推被封掉的时间（0006）。演示里先封明天 15:00 以后、再把王阿姨从 15:00 改走，结果把 15:00 推给了林女士。现在只推出诊时间内、没被封的空位。
- 修：工作台日程卡片显示成 "[object HTMLDivElement]"（嵌套数组没展开），截图才发现，语法检查和构建都看不出来。

## 2026-12-13 · 医生申请开通 + 月结扣款

**为什么**：医生看完演示觉得好，需要一个能自己去的地方；每位医生是一个 B 端客户，要能对账、收钱。决定：申请后我们审核再开通；Stripe 自动扣卡；先不设月封顶；新申请邮件发 bw79814513@gmail.com。

**做了什么**
- `/join` 申请页 → `/api/apply` → `public_apply`（同一电话一天最多 3 次）→ 有 `RESEND_API_KEY` 就发邮件提醒。入口：首页、`/demo`（带二维码）、`/muse`、工作台登录页。
- `/admin` 后台（管理员 key 登录，库里只存哈希；key 由你们自己在 SQL 编辑器跑 `select admin_mint_admin_key('名字')` 生成）：
  - 开通申请：填预约链接名 + 试点天数 → `adm_approve` 调 `admin_onboard`，页面上显示一次预约链接和医生 key。
  - 客户：方案、试点到期、单价、本月到诊/应收、是否绑卡、Muse 最近使用时间。
  - 月结对账：选月份、出账/重新出账、标记已收/免收。
- 月结单 `statements` + `statement_lines`：到诊明细的快照（病人名只留姓）。试点期内的到诊照样列，金额 0。已开票/已收/已免/扣款失败的不会被重新出账覆盖。
- 工作台「账单」：本月或往月的总额、逐条明细、状态，"绑定银行卡"走 Stripe Checkout（setup 模式），卡号只在 Stripe 页上填。
- `/api/billing`、`/api/stripe-webhook`（签名校验，处理绑卡/已付/扣款失败，其余事件回包写 `ignored`）、`/api/cron-billing`（每月 1 号出账，5 号开票自动扣卡；中间 4 天给医生核对）。
- 写回数据库用服务密钥（`svc_*` 函数，库里存哈希，Vercel 环境变量 `SERVICE_SECRET`）。依然不用 service-role key。

**遇到的问题**
- `_close_month` 返回 `[null, null]`：`_statement_json` 是 stable，和 `_lock_statement` 写在同一个表达式里，用的是插入前的快照，看不到刚插的账单。拆成两条语句（0008）。
- 申请时勾了针灸和中药，开通后"针灸＋中药"被关了。0008 改成两样都勾就开着。

**验证**
- anon：`adm_*` 错 key → not_admin；`svc_*` 错密钥 → not_service；`admin_mint_admin_key`、读 applications 表、调 `_close_month` → 42501。
- 在回滚的事务里：申请 → 开通 → 重复开通被拒 → 客户列表出现 → 当月出账被拒（month_open）。0008 之后的完整出账/开票/已付链路测试，Supabase 在等用户确认，没跑成。
- webhook 签名：正确签名 true；改一个字节、超过 5 分钟、没配密钥都 false。
- 示范诊所本月账单：19 个到诊、$95，明细 19 行（线上截图核对过）。
- 修：账单上英文名打成 "L*********"（按长度打星，还泄露名字长度），0009 改成首字 + 两星。

**下一步 / 需要人做的**
- Stripe：注册、拿 secret key 和 webhook secret，**自己**填进 Vercel 环境变量 `STRIPE_SECRET_KEY`、`STRIPE_WEBHOOK_SECRET`；webhook 地址 `/api/stripe-webhook`，事件选 `checkout.session.completed`、`invoice.paid`、`invoice.payment_failed`。
- Resend：注册，`RESEND_API_KEY` 填进 Vercel。没配之前，申请照样进库，只是不发邮件，去 `/admin` 看。
- 测试申请（测试申请诊所 / 测试医生）还在 applications 里，状态 new，可以在 `/admin` 点"不开通"。
