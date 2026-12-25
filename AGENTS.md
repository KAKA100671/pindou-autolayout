# AGENTS.md · 拼豆自动排板

> 用途：东东智能拼豆每日自动排板（订单各款数量 → 满板 / 零头合板 → 放进三台机的拼板库，人工开打）｜状态：开发中（测试机验证）｜档位：D 档 个人项目（王维 2026-12-25 定「个人」，不记工作量）｜本机路径：`/Users/wydd/Project/拼豆自动排板`｜远端：`KAKA100671/pindou-autolayout`（私有，直接提交 main）

## 是什么

见 `README.md`。只做到「生成拼板」：不打印、不下豆、不碰待拼池、不改图纸。执行机脚本是 Windows PowerShell 5（执行机没装 Python）。

## 怎么验

- 测试机 `printpc-test`（ssh 经 wsdhn 跳；1号机用桌面上真软件目录，2/3号机用 `C:\pindou-test\fake2`、`fake3` 两个只有排板程序和 config 的假目录）：
  `ssh printpc-test 'powershell -NoProfile -ExecutionPolicy Bypass -File C:\pindou-auto\pindou-autolayout.ps1 -Config C:\pindou-test\test-config.json -Orders C:\pindou-test\test-orders.json -DryRun'`
- 看日志里的「自检」不报错、各款排进份数 = 订单份数；看 `当日排板清单.csv`；1号机界面「拼板任务」切页能看到新板。
- 改完脚本要保持**带 BOM 的 UTF-8**（PowerShell 5 读无 BOM 的中文会乱码）。

## 红线

- 不往生产机写待拼池、不动生产机图纸；生产机上第一次跑先 `-DryRun`。
- 测试机上不点旺店通打印（同一台机另有面单项目在用）。

## 已知坑

- PowerShell 变量名不分大小写：`$p` 会覆盖 `$P`（12-25 首跑因此排板参数全空，`--board_size: expected one argument`）。
- 排板程序是窗口程序，必须 `Start-Process -Wait/-PassThru` 加重定向才拿得到 `RESULT_JSON=` 输出；直接 `&` 调用会立刻返回。
- 拼板码按秒生成，只能串行排，两次之间至少隔一秒。

## 改动记录（新的在上）

| 日期 | 谁 | 改了什么 | 验收证据 |
|---|---|---|---|
| 2026-12-25 | Claude | 建仓：执行机脚本 `pindou-autolayout.ps1`（款号→图纸、单款满板、零头合板、份数自检、按豆数分机台、放入拼板库、当日清单、防重复）、配置与订单样例、README | 测试机北京 12-25 10:46～10:51 实跑：A 150 份 → 满板 64×2 + 零头 22，B 30 份进合板，合板 A22+B30（5080 豆）；3 块板分到 3 台、各机拼板库与显示名正确、1号机界面可见；合板 5080 点无重叠不出界；各款份数自检通过；图库没有的款列出、退出码 3；同日重跑拒绝（≥2）。豆数相同时按配置顺序分机台（10:53 补；10:55 -DryRun 小订单 A70+B5 复跑：满板 64→1号机、合板 A6+B5→2号机，已有 done.json 时试排照常） |
