# 更新日志

## v1.7.18+28 — 2027-01-01

### 收掉「元数据读-改-写在串行链之外」这条边界

上一版把 `__projects.json` 的落盘接进了串行链，但**读**还在链外：`registerProject` / `forgetProject` / `renameProject` 都是「先读 meta → 改 → 再排队写」。两个并发调用会各自读到同一份旧快照，后落盘的把先落盘的整份覆盖掉，条目直接消失——文件还在，列表里没了。

最危险的是 `forget(X)` 撞 `rename(X→Y)`：rename 存完 `Y.json`、删掉 `X.json`、把 meta 改成 `{Y}`；forget 拿着「还有 X」的旧快照写回 `{}`，`Y` 条目丢了，磁盘上却有 `Y.json`。用户在列表里看不到自己刚改名的工程。

### 改了什么

- `lib/storage/project_store.dart`：三个入口的**整段读-改-写**收进既有 `_serialize` 串行链，与 `saveSetting` 同一范式——**没有另起一套互斥**。`_serialize` 的令牌（`_writeSeq`）、空闲直执行、排队分支、链尾 `onError` 吞错、`whenComplete` 只在末位令牌复位 `_writePending`，一条都没改。
- 拆出两个**非序列化**助手：`_persistMeta(meta)`（原先的 `_writeProjectMeta` 就是「序列化 + 持久化」绑在一起，链内再调会二次排队）、`_saveUnserialized(name, graph)`（`save` 的链内版本）。链内只允许调这两个，`load` / `delete` / `uniqueFileName` 已核全都不含 `_serialize`——所以不会出现「当前 op 等自己排的队」这种自死锁。
- `forgetProject` 把文件删除也放进了临界区（原来是删文件在链外、改 meta 在链内）。
- `renameProject` 的早返回口径不变：`trimmed` 为空、读盘损坏、图不存在仍返回 `null`；成功仍返回新文件名。
- 写失败口径**与旧实现完全一致**：`_persistMeta` 抛错由各入口闭包内的 `catch (_)` 静默吞掉，不向调用方抛（旧 `_writeProjectMeta` 就是这个口径）。用例 C 用临时写抛错的 seam 实测过：`registerProject` 不抛、紧随其后的第二个 op 正常落盘。
- **`__projects.json` 的原子写：维持不变**。它本来就调 `_atomicWrite(_metaStem, …)`，临时文件名 `.___projects.json.tmp` 命中既有的 `._` 前缀 + `.json.tmp` 后缀清理规则，内层 `__projects` 非空不会被误删；一致性问题不存在，本轮没有新增第二条写路径。

### 怎么验证

- `flutter test --concurrency=1` → **+165 All tests passed**，exit 0；`flutter test` 默认并行 ×3 均 165 绿（我另在主管侧独立复跑过串行与并行）。
- `flutter analyze` → **21 info / 0 warning / 0 error**，exit 1（info-only 是基线行为，21 条全是 material import 弃用）。
- 测试 **162 → 165**（robustness 33 → 36），逐文件 `grep -c "test(\|testWidgets("` 求和 165 与实跑一致。
- 新增三条（`test/robustness_test.dart`）：
  - T18-A「并发：register + forget 串行临界区不丢条目」——屏障卡在「读完 meta、改之前」，两个调用同时发起；断言 `__projects.json` 只剩 `['Y']` 且 `Y` 的展示名正确、无 `.tmp` 残留。
  - T18-B「并发：rename(X→Y) + forget(X) 交错不丢 Y」——断言返回 `Y`、列表只剩 `Y`、`Y.json` 在、`X.json` 已删、无 `.tmp`。
  - T18-C「并发：元数据落盘失败不堵后续写入，且不向调用方抛错」——注入临时写抛错，断言不抛、后续 op 正常落盘、`flushPendingWrites()` 正常完成。
- **反证（这条是关键）**：把三个入口的方法体单独回退成「链外读、只排队落盘」的旧语义（保留新 seam 与助手，否则只是编译不过，证明不了丢数据），在同一个测试文件上跑：T18-A 红（期望 `['Y']`，实际 `[]`）、T18-B 红（期望 `'Y'`，实际 `null`）。**这两条是真的会在旧语义下丢条目/丢结果的用例，不是「跑两次没出错」的伪并发测试。** 实验后已恢复新实现，恢复件与备份 `diff` 一致。

### 已知边界与未验证

- 串行链只保证**同一个 `ProjectStore` 实例**内的顺序；两个实例同时写同一目录**仍然没有全局锁**（最后完成者胜）。这是上一版就在 CHANGELOG 里写明的边界，本轮没有扩大，也没有被本轮修掉。
- `flushPendingWrites()` 等的是「调用那一刻的链尾」，调用之后才入队的写不在等待集内——它作为「读盘前排水」的语义如此，不是通用屏障。
- **未验证**：Windows 真机 / 桌面端并发落盘时序；两个 `ProjectStore` 实例同目录竞争；>2 并发 op 的压测；en 文案；打包产物（APK / Windows zip 未打）；`File.rename` 覆盖语义沿用 v1.7.17 时的 SDK 3.14.3 源码结论，本轮未重核。

## v1.7.17+27 — 2026-12-31

**工程文件改成原子写：先写同目录临时文件并 flush，再 rename 覆盖目标。**

挂了十几轮的非原子写盘这轮做完了。之前 `save` / `__projects.json` / `__settings.json` 三处都是直接 `writeAsString` 盖在原文件上——写到一半断电或进程被杀，就是一个半截 JSON，用户的工程直接变成「损坏」。

### 改了什么

- **`lib/storage/project_store.dart`**（`+151 / -10`）：
  - `_atomicWrite(name, content)`：写 `._<safe>.json.tmp`（与目标同目录同卷）→ `flush: true` → `rename` 覆盖目标。**rename 生效前目标文件完全不被触碰**，写一半崩了旧档还在、还能读。
  - rename 失败退化为直接覆盖写（老路径）并删临时文件；**兜底成功则正常返回**（留一条 `debugPrint`），兜底也失败才把兜底那次异常上抛，不隐瞒。
  - `_cleanupTempFiles`：首次访问目录时懒清理一次，**只认 `._` 前缀 + `.json.tmp` 后缀、且去前后缀后非空**的文件；用户的 `*.json`、`__projects.json`、`__settings.json`、`__autosave.json` 一律不碰。
  - `_serialize`：写操作串行链 + 在途令牌。空闲时直接执行、不额外跳 microtask；有在途写才排队；只有最后一个完成才清 pending，并发入队仍严格串行。链上某次失败不污染后续。
  - 三处落盘全部接入：`save`、`_writeProjectMeta`、`saveSetting`（读-改-写整体进链，避免并发时后写者用旧值覆盖）。
- **`lib/ai/ai_session_store.dart`**（`+3 / 0`）：`load()` 前先 `await store.flushPendingWrites()`。这是本轮抓出来的**真实产品竞态**：页面 `dispose()` 触发的会话落盘不能 await，紧接着重新进入 AI 对话页时，一次性 `initState` 读盘会读到上一次写的旧值——表现为「上次的对话没恢复」。先排水再读，比「读空就重试」的猜时间做法确定。
- 未新增依赖、未改工程 JSON 格式与公开 API 语义、未动 golden / LICENSE / NOTICE。

### Dart `File.rename` 在 Windows 上的覆盖语义（先查清再动手）

- `dart:io` 的 `File.rename` 最终走 `runtime/bin/file_win.cc` 的 `RenameHelper`，flags 是 `MOVEFILE_WRITE_THROUGH | MOVEFILE_REPLACE_EXISTING`（源码核过 dart-lang/sdk tag `3.14.3` 该文件 `:781-820`）——**覆盖已存在文件是 WinAPI 的显式语义**，不是「先删后改」。
- 边界如实记：NTFS 同卷是元数据级原子替换；FAT/exFAT 不保证；跨卷 rename 会失败（本仓临时文件与目标同目录，不跨卷）。**Windows 真机没跑过**，所以代码带失败兜底。

### 怎么验证

- `flutter test`（默认并行）连跑 3 次：`+162: All tests passed!`，三次 exit 0；`flutter test --concurrency=1`：`+162` exit 0。
- `flutter analyze`：0 error / 0 warning / **21 info**（全部是基线既有的 material import 弃用提示），退出码 1 是 info-only 的基线行为。
- 测试数双对：`grep -c "test(\|testWidgets(" test/*.dart` 逐文件求和 **= 162**，与实跑 `+162` 相等（基线 155 + 7）。
- 新增用例（`test/robustness_test.dart` 26 → 33）：
  1. 正常保存往返、目录无 `.tmp` 残留；
  2. 写入中断（seam 抛错）后旧档仍完整可读、无残留；
  3. 启动清理只删自家 `._*.json.tmp`，用户 `other.json` 与工程文件保留；
  4. 并发两个 `save` 串行不叠、最终为后写者内容；
  5. 元数据 / 设置往返；
  6. rename 失败兜底覆盖写成功：`save` 不抛、新档可读、无 `.tmp`；
  7. rename 与兜底写都失败：上抛兜底异常、无 `.tmp`。
- `ai_test.dart:296` / `:439` 两条既有 AI widget 用例的等待方式从「固定泵 N 轮」改成条件等待 `pumpUntilFound`（交替 `runAsync` + `pump`，命中即返回、8s 超时 `fail`）——**断言与场景一行未改**，只是不再用固定轮次猜异步完成时间。

### 行为边界

- 原子承诺的边界是 **rename**：崩溃发生在 rename 之前 → 目标仍是旧档；rename 之后 → 目标是新档。临时文件可能残留，下次启动按规则清掉。
- `flush: true` 保证 tmp 内容在 rename 前落到介质（这是 PLAN17 明确要求的，也是本轮坚持不放宽的点）。
- 串行链只保证**同一 `ProjectStore` 实例**内的写顺序；两个实例同时写同一目录**没有全局锁**（已知限制，写入同一目标时最后完成者胜）。
- `flushPendingWrites()` 等的是「调用那一刻的链尾」；调用之后才入队的写不在等待集内（这是它作为「读盘前排水」的语义，不是通用屏障）。
- 工程元数据（`__projects.json` 的 register / forget / rename）的读-改-写**仍在串行链之外**：并发两次登记理论上可能后写覆盖先写。这是上一版就有的边界，本轮没动；记在这里免得下次当新发现。

### 本轮没验证什么

- **Windows 真机 rename 覆盖行为**（源码已核，真机未跑）；真实断电 / 杀进程留下半截临时文件的现场；FAT/exFAT 上的原子性；目录项 fsync（Dart 无此 API）。
- 跨 `ProjectStore` 实例并发写同一目录的互斥未做。
- 1MB 以上工程在真机上的写盘耗时未测。
- en 模式文案排版、`检查中…` 禁用态对比度仍未走查（上轮遗留）。
- rename 失败兜底路径只有 seam 注入用例，没在只读目录 / 真实写失败现场验过。
- 未打 APK / Windows 包。

## v1.7.16（补丁版，build 26）

> **未验证说明**：本版通过 `flutter analyze`（0 error / 0 warning / 21 info，info 为基线既有弃用提示）与 `flutter test`（**155 个用例全绿**）。**Android / 桌面真机未验证**：`Isolate.run` 在真机上的启动开销、1MB 以上存档在真机上的解析时间、`检查中…` 文案的排版与禁用态对比度，全部没走查。下面的耗时数字全部来自 **Linux x86 host 的 `flutter test` VM**，不是手机。

### 这一版把上轮那个「没实测的尾巴」收了

v1.7.15 为了判断存档能不能恢复，对 `__autosave.json` 做了一次全量解析，而这一步跑在**主 isolate** 上（首页 `_reload`）。当时自己标了「MB 级存档的阻塞时长未实测」。这一版先量，再改。

### 先量：卡的是 `fromJson`，不是 `jsonDecode`

方法：合成「端口全部合法、链接不会被剪掉」的图（节点全 `assign`，执行链 `out→in`，外加每条节点 2 条数据链），warmup 后跑 3 次取中位，`flutter test` VM / x86 host：

| 节点 | 保留链接 | JSON 大小 | `jsonDecode` | `fromJson`（含 `pruneDanglingLinks`） | 合计 |
|---|---|---|---|---|---|
| 200 | 599 | 61 KB | 0.92 ms | 3.22 ms | **4.09 ms** |
| 1000 | 2999 | 310 KB | 4.83 ms | 16.17 ms | **22.43 ms** |
| 2000 | 5999 | 629 KB | 17.62 ms | 57.01 ms | **68.98 ms** |
| 4000 | 11999 | 1.27 MB | 23.51 ms | 202.98 ms | **230.34 ms** |
| 6000 | 17999 | 1.91 MB | 45.90 ms | 487.98 ms | **547.72 ms** |

结论：**大头是 `pruneDanglingLinks` 的 O(L·N)**（`byId` 是线性扫，每条链接两次 `spec` 查表），`jsonDecode` 只占两三成。所以「只把 decode 挪走」没用，必须把**读盘 + 解析整段**挪出去。

> 顺带记一个踩坑：合成器里链接字段若写成 `fromNode`/`toNode`（模型实际是 `from`/`to`），链接会被静默丢掉，`pruneDanglingLinks` 无事可做，测出来的耗时能小一档——第一版数字就是这么来的。

### 再改：`autosaveStatus()` 整体搬到后台 isolate

- 主 isolate 只做两件事：用既有 `_file('__autosave')` 算出**完整文件路径**（文件名净化与扩展名规则仍只有一处），把路径字符串交给 `Isolate.run`。
- isolate 内：`existsSync` → `readAsStringSync` → `jsonDecode` → `NodeGraph.fromJson` → 判断 `nodes.isNotEmpty`，**只回传一个 int**（0 missing / 1 usable / 2 corrupted）。不跨 isolate 传 `NodeGraph`、不传枚举对象。
- 任何异常都收敛到 `corrupted`：isolate 内读盘/解析抛错、主 isolate 侧目录解析失败、isolate 派发或结果回传失败，统一「现在恢复不了」。文案沿用 v1.7.15 的**「自动保存不可用，无法继续」**，不写「损坏」。
- 三态语义不变：`usable` 仍要求 `nodes.isNotEmpty`，与编辑器 `restoreAutosave()` 的守护同口径（那层守护原样未动，两层防御都在）。

### 首页新增「检查中」态

`_autosaveStatus` 改成可空：`null` = 检查中。首帧渲染一张**不可点**的卡片，副标题 `检查中…` / `Checking…`，图标与箭头用 `theme.disabledColor`；解析回来后才切成 `usable`（可点、蓝色）/ `corrupted`（禁用、红色）/ `missing`（不显示卡片）。检查中与「损坏」是两条分支，不会闪成不可用。

### 验证

- `flutter analyze` → 退出码 1（info-only 基线行为，非缺陷），**0 error / 0 warning / 21 info**，与基线条数相同。
- `flutter test` → 退出码 **0**，**155 个用例全绿**（基线 153 + 新增 2）。新增用例：①「加载中：卡片先显示『检查中…』且不可点，解析完再切三态」；②「工程列表读取失败：存档卡片不停在『检查中…』，而是判为不可用」（REVIEW16 P2-2 补的回归）（首帧断言卡片在 + `检查中…` 可见 + `InkWell.onTap == null`；推进后断言切到可用文案 + `onTap != null`）。
- 既有 7 条存档用例语义不变，本轮全部走 isolate 路径：usable widget 1 条（可点 + 导航进 `EditorPage`）、corrupted widget 3 条（半截 JSON / 0 节点 / 非对象，均断言 `onTap == null` 且点按无导航）、store 层 3 条（missing / usable / corrupted，corrupted 内覆盖三种坏形状）。

### 行为边界

- **不变**：编辑器 `restoreAutosave()` 守护、图模型与工程 JSON 格式、写盘逻辑（仍非原子写）、golden 图、`listProjects` 的实现。
- **变化**：`autosaveStatus()` 不再占用主 isolate；首页多一个「检查中」中间态；未加任何依赖（`dart:isolate` 随 SDK）。

### 本轮没验证什么

- **真机 isolate 开销**：`Isolate.run` 每次要起一个 isolate，Android 上启动/通信成本未测——如果它比解析本身还贵，小存档（几十 KB）反而可能比同步解析慢。这一点没有量过，不声称「一律更快」。
- 1MB 以上存档在真机 / 桌面端的解析表现未测；上表是 x86 host 的 JIT 数字，真机 AOT + ARM 会不一样。
- `检查中…` / `Checking…` 的排版、禁用态对比度未走查。
- isolate 派发失败、结果回传失败两条路径只由代码 `catch` 覆盖，没有单独构造用例打穿。
- 未打 APK / Windows zip；真机 / 桌面运行态未验。

### 发布后订正（REVIEW16）

tag `v1.7.16` 已推不改，以下两处以新 commit 更正，Release 正文同步：

1. **P2-2 `_reload` 异常分支把卡片卡在「检查中…」**：`listProjects()` 先抛错时 `_autosaveStatus` 停在 `null`，检查中卡片与错误横幅并存且永远不可点。改为在 catch 里单独再问一次 `autosaveStatus()`（再失败才落 `corrupted`），并用「目录路径挂在普通文件下」构造真实抛错场景补 1 条 widget 用例；测试总数 154 → **155**。
2. **P2-1 官网中文 `dlVersionNote` 漏跟 v1.7.16**：英文已写 isolate / 检查中态，中文仍停在 v1.7.15 的旧文案，而 `applyLang` 初始化会用字典覆盖内联 HTML——中文访客首屏看到的是旧说明。已同步为 v1.7.16 文案。

## v1.7.15（补丁版，build 25）

> **未验证说明**：本版通过 `flutter analyze`（0 error / 0 warning / 21 info，info 为基线既有弃用提示）与 `flutter test`（**153 个用例全绿**）自动化回归；**真机 / 桌面端运行态未人工验证**。`en` 损坏文案的真机排版、禁用态红色对比度未走查；**MB 级大存档的解析耗时未实测**（只说成本类别与「项目列表」相同，不声称不卡）。

### 这一版改的是「首页入口的判断口径」

上一版守住的是「坏档别覆盖当前画布」（在编辑器恢复时拦）。但首页那个「继续上次编辑」卡片，判断依据一直是 `hasAutosave()`——**只看文件在不在**（O(1) 的 `exists()`，不读内容）。所以存档已经坏了，首页照样显示一张能点的卡片，点进去才在编辑器里被拦一次。这一版把判断前移到首页。

### 改了什么

- **`ProjectStore`**：`hasAutosave()`（返回 `bool`，只 `stat` 文件）替换为 `autosaveStatus()`（返回三态枚举 `AutosaveStatus`）：
  - `missing`：`__autosave.json` 不存在；
  - `usable`：文件存在，`load()` 解析成功且 `nodes.isNotEmpty`（与上版控制器的守护口径对齐：0 节点也算不可用）；
  - `corrupted`：**其余一切「打不开」**——非法 JSON / 非对象 / 解析后 0 节点，以及读盘本身失败。
  - 实现**复用既有 `load()` 全量解析**，不另写一套解析器。这是 O(n)：异步读盘 + `jsonDecode` + `fromJson` + `pruneDanglingLinks`，其中 `jsonDecode` 在主 isolate 上同步跑。
- **首页 `project_manager_page.dart`**：`_hasAutosave`（bool）换成 `_autosaveStatus`（三态）。渲染条件由 `if (_hasAutosave)` 改为 `if (_autosaveStatus != AutosaveStatus.missing)`——坏档**卡片照常出现**，但：
  - `onTap` 置 `null`（真正禁用，不依赖回调里判断）；
  - 副标题改红色 `自动保存不可用，无法继续`（`colorScheme.error`，不硬编码色值）——**写「不可用」不写「损坏」**，因为 `corrupted` 也包含瞬时读盘失败，断言文件内容坏了就是撒谎；
  - 图标用 `colorScheme.error` 同色、右箭头转灰；`InkWell.onTap = null` 不会自动给 Material 子组件上置灰，禁用视觉是自绘的；
  - 好档行为完全不变。
- **加载期不会闪成「损坏」**：字段初值 `missing`，三态只在 `_reload()` 里 `await autosaveStatus()` 返回后写入；加载中转圈覆盖；`catch` 分支保持 `missing`。

### 为什么不用「启发式」判定

方案阶段比过另一条路：先看文件大小上限 + 首尾字节，便宜（O(1) 量级）。否掉的理由是**假阴性不可接受**——`jsonDecode` 没法只解前 N KB，所以「合法 JSON 但 0 节点」这种坏档一定漏判；而自设大小阈值会误伤「大而合法」的存档。选择全量解析的代价是每个工程多一次读盘解析，但这与首页 `listProjects` 本来对**每个工程**完整 `load()` 一遍属于同一成本类别——首页早就接受了这个量级的开销，不是新引入的成本。

### 验证

- `flutter analyze`：退出码 1（info-only 基线行为，非缺陷），**0 error / 0 warning / 21 info**（与基线同为 21 条，无新增）。
- `flutter test`：退出码 **0**，**153 个用例全绿**（基线 147 + 新增 6）。
  - widget 层 3 条：半截 JSON / 合法对象但 0 节点 / 非对象 JSON → 均断言卡片在、`InkWell.onTap` 为 `null`、点按后 `find.byType(EditorPage)` 为空（不导航）；
  - store 层 3 条：`missing` / `usable` / `corrupted` 三分支，`corrupted` 一条覆盖半截、0 节点、非对象三种形状；
  - 改写既有「存在自动保存时显示继续上次编辑」用例，补 `usable` 副标题与 `onTap` 非空断言。
- 改动文件单独 analyze 无新增 lint；`test/robustness_test.dart` 同步新增 36 行（半截存档 / 0 节点存档两种坏档的端到端回归）。

### 发布后订正（REVIEW15 P2）

tag `v1.7.15` 已推不改，以下三处以新 commit 更正：

1. **文案口径**：`corrupted` 的分支里原本 `await _file()` 与 `exists()` 在 `try` 之外，读盘 IO 失败会直接把异常抛到首页 `_reload` 的 catch（整页报错），而「文件内容坏」才走 `corrupted` 卡片——两条「都打不开」的路径处理不一致，且卡片文案断言「存档损坏」。现改为：整个判定包在同一个 `try` 内，任何「现在读不出来」统一落到 `corrupted`，文案改成 `自动保存不可用，无法继续` / `Auto-save is unavailable; cannot resume`。这是表述准确性修正，不是判定逻辑变化（损坏文件仍判 corrupted）。
2. **CHANGELOG 表述**：原文写「图标与右箭头转灰」，实际图标是 `colorScheme.error` 红色、只有右箭头是灰，已改正。
3. **README 残留版本**：「v1.7.13 安装包需按构建说明自行打包」改为 v1.7.15。

### 行为边界

- **不变**：编辑器内 `restoreAutosave()` 的守护（v1.7.14 加的，两层防御都在）、图模型、golden 图、工程文件格式、写盘逻辑（仍是非原子写，本轮未动）。
- **唯一对外可见变化**：`ProjectStore.hasAutosave()` 被 `autosaveStatus()` 取代（仓内无其他调用方，全仓 grep `hasAutosave` 已无匹配）；首页坏档卡片从「可点、进去才报错」变为「灰掉、明说损坏」。

### 本轮没验证什么

- MB 级大存档上 `jsonDecode` 主 isolate 的阻塞时长——**未实测**，只声明与项目列表解析同成本类别。
- `en` 长文案在窄屏的排版、红色副标题在深色/浅色主题下的对比度，未走查。
- 真机 / 桌面端运行态未验，未打 APK / Windows zip（与历次一致，产物命名见 README）。
- 项目列表里「0 节点工程」仍走 `corrupted` 以外的判定路径（方案 §1.2 记录，本轮范围外）。

## v1.7.14（补丁版，build 24）

> **未验证说明**：本版通过 `flutter analyze`（0 error / 0 warning / 21 info，info 为基线既有弃用提示）与 `flutter test`（**147 个用例全绿**）自动化回归；**真机 / 桌面端运行态未人工验证**，`en` 提示文案未交互核对，SnackBar 在手机端的遮挡与停留时长未走查，降级图（部分合法节点恢复后）的画布渲染未走查。

### 这一版改的是「行为」，不是只补测试

上一版（v1.7.13）只补了坏输入的回归用例，并记录了「结构错乱存档被恢复后会用空图替换当前画布」这条既有行为，当时口径标注为「待定」。**本版把口径定下来并落地：默认不替换。**

- 依据：用坏档换掉好档，在数据安全上是明显更差的结果。空图（0 节点）本身就是「这份存档没有可用内容」的最强信号。
- 规则：**解析成功但节点表为空、且当前画布非空** → 拒绝这次恢复，保留现有内容，状态栏给提示、界面弹一次 SnackBar。
- 反例边界：**部分合法节点**（哪怕其余节点坏了）仍照常接收，属可接受的降级恢复，不拦。

### 改了什么

1. **`lib/state/graph_controller.dart`（18+/3−）· `restoreAutosave` 加「坏空图守护」并返回值化**
   - 签名 `Future<void>` → `Future<bool>`。口径：`true` = 真正完成换图；`false` = 未换图（文件不存在 / 解析抛错 / 被守护拒绝）。
   - 守护条件 `g.nodes.isEmpty && _graph.nodes.isNotEmpty`：拒绝时**不清撤销/重做栈、不动 `dirty`、不换图、不 `_regenerate`**，只置 `statusMessage` 并通知。
   - 为什么放这一层而不是 `replaceGraph`：`replaceGraph` 的另外两个调用方是 `loadFile`（用户主动打开，已过损坏 catch）和测试；在那里加守护会改变「用户主动选择整图替换」的语义。
2. **`lib/ui/editor_page.dart`（18+/1−）· 可见提示**
   - 只在「被守护拒绝」时弹 SnackBar：先比对 `c.statusMessage` 是否等于该损坏文案，是才弹。无存档 / 解析失败这类正常静默路径**不弹**。
   - 用 `ScaffoldMessenger.maybeOf` 兜底，拿不到 messenger 直接返回，不抛。
   - 为什么不在所有 `false` 上弹：widget 测试里裸 `pumpWidget(EditorPage())` 也会走到 `false`，无条件弹会把 golden 快照的底部改掉（本轮实测：无条件弹时 golden 用例直接变红；差异产物当时没有留档，这里只记结论不报具体百分比）——这也说明「只在真拒绝时提示」是更准确的口径，不是为了迁就测试。
3. **文案**：`自动保存损坏，已保留当前内容` / `Auto-save is corrupted; current work kept`。走既有 `L10n.t(zh, en)` 内联，仓库没有 key 注册表。

### 测试

- `test/autosave_robustness_test.dart`（48+/12−）：第 4 条从「空图替换当前画布」**改写为「坏空图被拒绝」**——断言当前图节点 id 集合与连线数不变、栈空、`statusMessage` 等于损坏文案、`dirty` 仍为 false、返回 `false`；新增第 5 条「部分合法节点降级恢复被接受」（返回 `true`、`nodes.length >= 1`、栈空）；第 1–3 条补 `false` 断言。
- `test/robustness_test.dart`（15+/4−）：`restoreAutosave 后 dirty 归位 false` 的 fixture 原来落盘的是 **0 节点空图**，新口径下会被拒、`dirty` 不动，测试意图（恢复成功后清脏）就测不到了——已给 fixture 补 1 个 `start` 节点；同组「恢复自动保存也清空栈」那条同样补节点并加 `restored == true` 断言，确保真的走到「换图成功→清栈」路径，而不是被守护拦住后"栈本来就没动"。

### 验证（本轮实跑）

- `flutter test` → 退出码 **0**，**147 个用例全绿**（基线 146 + 新增 1），golden 两张 PNG 零 diff（未改 golden、未改 golden 测试）。
- `flutter analyze` → 退出码 1（info-only 基线行为），**0 error / 0 warning / 21 info**，全部为基线既有 `deprecated_member_use`。
- `git diff --numstat`（发布提交实测）：`lib/state/graph_controller.dart` 18+/3−、`lib/ui/editor_page.dart` 18+/1−、`test/autosave_robustness_test.dart` 48+/12−、`test/robustness_test.dart` 15+/4−、`pubspec.yaml` 1/1。

### 本轮没做什么 / 没验证什么

- 首页「继续上次编辑」入口对坏档仍可见（`hasAutosave` 只判文件存在，不解析），本版不改入口可见性。
- 「当前图本身为空 → 空图照常接收」这一分支公开 API 不可直达（`newGraph`/`loadGraph` 都会补 `start` 节点），只有代码推演，无用例。
- 工程文件非原子写盘（`project_store.dart` 三处 `writeAsString`）继续顺延。
- 真机 / 桌面端运行态、`en` 文案排版、SnackBar 手机端遮挡、降级图画布渲染均未走查；未打 APK / Windows zip。

## v1.7.13（补丁版，build 23）

> **未验证说明**：本版本仅通过 `flutter analyze`（0 error / 0 warning / 21 info，info 为基线既有弃用提示）与 `flutter test`（**146 个用例全绿**）自动化回归；**真机 / 桌面端运行态未经人工手动验证**，`en` 模式警告文案未交互核对，降级图（解析失败回退 / 防御式裁剪后）的画布渲染未走查。本轮 `lib/` 0 行改动，仅补自动保存坏输入容错的回归用例。

### 改了什么
- **复核两条候选问题，结论均为「既有防御已覆盖，不是缺陷」**：
  - **`replaceGraph` 后撤销 / 重做栈残留**：`_undo` / `_redo` 双栈在 `lib/state/graph_controller.dart:63-64`；`replaceGraph`（`:351`）入口先调 `_clearHistory()`（`:102-105`）双栈清空，既有 `test/robustness_test.dart:285-287` 已钉死替换后 `canUndo` / `canRedo` 为 false。不构成缺陷，本轮不改。
  - **`restoreAutosave` 吃到坏输入崩溃**：`restoreAutosave`（`lib/state/graph_controller.dart:427-440`）对 `store.load` 有宽 `catch (_)`（`:429-431`），解析失败直接回退、不动当前图；`store.load`（`lib/storage/project_store.dart:48-57`）对非对象 JSON 抛 `FormatException`；`NodeGraph.fromJson`（`lib/models/graph.dart:313-343`）对坏节点 / 坏条目防御式跳过，`pruneDanglingLinks`（`:291-297`）剔除指向不存在节点的悬空连线。不构成缺陷，本轮不改。
- **本轮唯一缺口：坏输入链路此前没有回归用例**，现补 4 条（`test/autosave_robustness_test.dart`，group `P13-A 自动保存坏输入容错`）：
  1. 空文件（0 字节）：不抛异常，当前图原样保留，`canUndo` / `canRedo` 为 false；
  2. 半截 JSON（`{"nodes": [{"id":`）：同上；
  3. 非对象 JSON（数组 `[1,2,3]`、字符串 `"hello"`）：同上；
  4. 结构错乱对象（`id: null` 节点、空对象节点、指向不存在节点的悬空连线、未被读取的 `edges` 键）：不抛异常，坏节点跳过、悬空连线被剔除，最终图 0 节点 0 连线。
- **注意两条路径不一样，别混读**：1–3 类是 `store.load` / `jsonDecode` **抛异常**，走宽 `catch (_)` 回退，**当前画布原样保留**；第 4 类是**解析成功但内部节点被判无效**，`fromJson` 照常返回一个空图，于是**这个空图会替换掉当前画布**（实测 0 节点 0 连线），并非保留原图。用例断言按实测写成「空图」而非「基线保留」。这条是既有行为，本轮只锁回归、不改语义。

### 验证
- `flutter analyze`：21 issues，全部 info 级 `deprecated_member_use`（基线遗留），0 error / 0 warning；退出码 1（info-only 基线行为）。
- `flutter test`：**146 个用例全绿**（基线 142 + 新增 4），退出码 0；golden 两张 PNG 零 diff。
- 4 条新用例在既有生产代码上首跑即绿（容错行为既有，属回归锁定快照）；动手前先以临时探针实测真实观测，断言按实测结果定稿。

### 本轮没做什么 / 没验证什么
- 工程文件非原子写盘（`project_store.dart` 三处 `writeAsString`）继续顺延：Windows 上 rename 覆盖语义仍未查清，留待带 Windows 复核结论再合入。
- **「裁剪为空图后是否应回退保留原画布」未立题**：第 4 类现在会把当前画布换成空图（数据已坏到判无效，可争论回退保留更安全）。本轮只做回归锁定，是否改成「空图则回退」留作下一轮候选，需先定产品口径再动代码。
- 真机 / 桌面端运行态未走查；`en` 模式警告文案未交互核对；解析失败回退图、防御式裁剪后降级图的画布渲染未走查；未打 APK / Windows zip 包。

## v1.7.12（补丁版，build 22）

> **未验证说明**：本版本仅通过 `flutter analyze`（0 error / 0 warning / 21 info，info 为基线既有弃用提示）与 `flutter test`（**142 个用例全绿**）自动化回归；**真机 / 桌面端运行态未经人工手动验证**，`en` 模式警告文案未交互核对。本轮 `lib/` 0 行改动，仅补设计决策锁定用例并订正本说明。

### 改了什么
- **把 `var` 节点名 / `expr` 表达式文本从「缺口」订正为「设计决策」，并用用例钉死当前落点**：这两条不再是待补的漏检，而是经评估后有意保留的边界；新增 4 条用例（`test/selftest_test.dart`）：
  - `var` 点号名（如 `math.fooo`）：过不了 `_ident` 的标识符正则，输出回退成 `x`，只记 **1 条**「非法标识符」警告，不叠加成员笔误提示；合法名（如 `total`）原样出码、0 警告。
  - `expr` 字符串字面量内的点号名（`"math.fooo"`）：表达式文本不做点号名扫描，字符串内容原样保留、不误报笔误；占位符 `a/b/c` 端口仍走值位置检查，填 `math.fooo` 仍记 1 条成员笔误提示。
- **两条决策的可验收理由**：
  - **`var`**：硬约束在语法层面——Lua 的局部变量声明左侧只能是一个标识符（或表字段 / 下标形式），`local math.fooo` 不是合法写法，所以点号名在这里没有可生成的正确输出，生成器只能退化为 `x`。`_ident` 已兜底并给 1 条警告；若再叠一条成员笔误提示，会出现「提示说 `math.fooo` 不在册、生成的却是 `x`」的提示/输出不一致——这是叠加后果，不是主因。要让点号名原样出码，等于改 `_ident` 的调用语义（红线）。
  - **`expr`**：**「复制状态机属红线」是项目自维护的约定，不是技术不可能**。技术上说，复制一份引号 / `\ddd` 转义状态机是可行的，代价是两份转义口径要长期保持一致（一处改动漏改就产生静默分歧），因此定为红线。在原文上正则直扫会误报字符串字面量内容——这一条已由本轮用例反向证明。占位符端口本轮实测的是 `a`，`b` / `c` 按同构分支推断，未逐条实测。

### 验证
- `flutter analyze`：21 issues，全部 info 级 `deprecated_member_use`（基线遗留），0 error / 0 warning。
- `flutter test`：**142 个用例全绿**（基线 138 + 新增 4），退出码 0；golden 两张 PNG 零 diff。
- 新增 4 条在既有生产代码上首跑即绿（行为既有，属决策锁定快照）；既有「内置示例清单」样本图 `warnings` 为空断言保持通过。

### 本轮没做什么 / 没验证什么
- 工程文件非原子写盘（`project_store.dart` 三处 `writeAsString`）继续顺延：Windows 上 rename 覆盖语义仍未查清，留待带 Windows 复核结论再合入。
- 真机 / 桌面端运行态未走查；`en` 模式警告文案未交互核对；未打 APK / Windows zip 包。

## v1.7.11（补丁版，build 21）

> **未验证说明**：本版本仅通过 `flutter analyze`（0 error / 0 warning / 21 info，info 为基线既有弃用提示）与 `flutter test`（**138 个用例全绿**）自动化回归；**真机 / 桌面端运行态未经人工手动验证**，`en` 模式警告文案未交互核对。本轮生产代码 0 改动，仅补回归用例。

### 改了什么
- **补齐 `_expr` 未连线分支共用端口的回归用例（生产代码 0 行改动）**：上轮值位置成员笔误提示只挂在「赋值值端口 / 调用实参字面量」两处用例上，但 `_expr` 的未连线分支是多个语句 / 数据节点共用的。本轮把共用端口穷举清楚后逐条钉回归：语句级 7 个端口（`print/value`、`stop/value`、`if/cond`、`for/from`、`for/to`、`for/step`、`while/cond`）× 正反两向；嵌套数据节点 4 组代表例（`math/a`、`logic/a`、`m_sum/n`、`expr/a`）× 正反两向，共 22 条。每条笔误用例断言原名直出、不出现 `myFunc`、笔误提示恰 1 条、不含未定义函数警告；在册成员（`math.max`）反向用例断言 0 条提示。
- **本轮不单列用例的嵌套端口（同一未连线分支，行为由上面的代表例锁定，明列不留「等」；这些端口按同一分支同构推断覆盖，未逐条实测）**：`math/b`、`compare/a`、`compare/b`、`logic/b`（and/or）；`add/sub/mul/div/mod/pow` 六种算术节点的 `a`、`b`；`mathfn` 的 `a`、`b`（三种形态同上表）；`m_fact/n`、`m_fib/n`、`m_gcd/a`、`m_gcd/b`、`m_prime/n`；`expr` 占位符 `b`、`c`。

### 验证
- `flutter analyze`：21 issues，全部 info 级 `deprecated_member_use`（基线遗留），0 error / 0 warning。
- `flutter test`：**138 个用例全绿**（基线 116 + 新增 22），退出码 0；golden 两张 PNG 零 diff。
- 新增 22 条在既有生产代码上首跑即绿（笔误钩子上轮已就位，属回归锁定，不是失败驱动的新断言）；逐端口核过生成器 16 处既有 `_warnings.add`，本批用例不并存旧警告，笔误用例的警告总数按「恰 1 条」钉死。
- 既有「内置示例清单」用例（样本图 `warnings` 必须为空）保持通过。
- `git diff --numstat`：`test/selftest_test.dart` 228+/0−，`lib/` 0+/0−。

### 本轮没做什么 / 没验证什么
- **未覆盖的两条值位置缺口（既有行为，未被本轮改动波及）**：`var` 节点名仍走既有 `_ident` 回退，点号名按非法标识符替换为 `x`——注意 `_ident` 本身已抛一条「非法标识符」警告（不是静默通过），只是不复用成员笔误提示；`expr` 节点表达式文本含字符串字面量与转义序列，本轮不做点号名扫描，占位符 `a/b/c` 端口除外（已走值位置检查）。两条缺口留待后续轮次，需先解决「提示与输出一致」（var：若在 `_ident` 之前拦截成员，拦截后输出仍是回退的 `x`——提示说 `math.fooo` 不在册、生成的却是 `x`，提示与输出不一致；且为点号名单独放行输出属于改动 `_ident` 调用语义，撞红线）与「转义状态机内扫描」（expr：准确识别点号名必须复用既有 `\ddd` / 引号转义状态机，直接在原文上正则扫会误伤字符串内容，而改 `_substituteExpression` 是红线）两个前置问题。
- 工程文件非原子写盘（`project_store.dart` 三处 `writeAsString`）继续顺延：Windows 上 rename 覆盖语义仍未查清，留待带 Windows 复核结论再合入。
- 真机 / 桌面端运行态未走查；`en` 模式警告文案未交互核对；未打 APK / Windows zip 包。

## v1.7.10（补丁版，build 20）

> **未验证说明**：本版本仅通过 `flutter analyze`（0 error / 0 warning / 21 info，info 为基线既有弃用提示）与 `flutter test`（**116 个用例全绿**）自动化回归；**真机 / 桌面端运行态未经人工手动验证**，`en` 模式警告文案未交互核对。

### 改了什么
- **值位置的内置表成员笔误现在会提示**：过去成员检查只挂在调用节点上——把 `math.fooo` 当值填进未连线端口、或填成调用的实参字面量，一律静默出码，用户只能等运行期报错。现在这两条字面量透传路径会复用既有的 `_unknownBuiltinMember` 与既有双语文案补一条笔误提示，**只提示、不改名、不回退**：`math.fooo` 仍然原样出码，不会被改写成 `myFunc` 之类。（`lib/codegen/lua_generator.dart`）
- **实际扫描面比"只改两处"要宽一点，如实说清**：`_expr` 的未连线分支不是赋值节点专用——`print` / `return` / `if` / `for` / `while` 等节点把端口当真值用时都会走到它，所以这些位置填 `math.fooo` 也会得到同一条提示。这是同一套语义（值位置写错成员名就该提示），但不是只影响赋值节点；本轮没有为这些端口逐一补回归用例。（`lib/codegen/lua_generator.dart`）
- 明确划出的边界（本轮不做，属既有缺口）：`var` 节点名走 `_ident`，点号名仍按既有规则回退成 `x`；`expr` 节点的表达式文本含转义、不做成员扫描。两者行为与上一版一致，没有被本轮改动波及。（`lib/codegen/lua_generator.dart`）
- 反向约束写进用例钉死：在册成员当值（如 `math.max`）、非内置前缀（`foo.bar`）、带引号的字符串字面量（`"math.fooo"`）都**不得**触发这条新提示。

### 验证
- `flutter analyze`：21 issues，全部 info 级 `deprecated_member_use`（基线遗留），0 error / 0 warning。
- `flutter test`：**116 个用例全绿**（基线 110，新增 6 条；`selftest_test.dart` 30 → 36），退出码 0，golden 比对无 diff。
- 新增 6 条用例中，前两条在改动前的旧代码上实测为红（`warnings` 为空、期望 1 条），后四条是反向与边界快照，旧码本就绿，未把快照说成新锁定的失败路径。
- 既有「内置示例清单」用例（样本图 `warnings` 必须为空）保持通过。
- `git diff --numstat`：`lib/codegen/lua_generator.dart` 16+/1−、`test/selftest_test.dart` 107+/0−。

### 本轮没做什么 / 没验证什么
- **没做**：工程文件非原子写盘（`project_store.dart:40 / :104 / :289` 改临时文件 + rename）。阻塞点是 **Windows 上 `File.rename` 对已存在目标的覆盖语义没查清**——公开文档承诺覆盖，但本机 Linux 侧的 SDK 里没有 `file_win.cc` 源码，二进制里的 `MoveFileExW` 标志也没核到；且新实现的失败回退会改变既有「目标文件被截断成半截」的表现。留待带 Windows 复核结论再合入。
- 值位置只覆盖两条字面量透传路径；`var` 节点名与 `expr` 节点表达式文本内的点号名仍不走成员检查（既有缺口，未声称已覆盖）。赋值节点的**值端口字面量**本轮**已覆盖**（它就是 `_expr` 未连线分支），别把两者混为一谈。
- 未打 APK / Windows zip 包（`installer/` 内仍是 v1.7.0 的旧包），产物命名规则已按 1.7.10 / versionCode 20 更新。

## v1.7.9（补丁版，build 19）

> **未验证说明**：本版本仅通过 `flutter analyze`（0 error / 0 warning / 21 info，info 为基线既有弃用提示）与 `flutter test`（**110 个用例全绿**）自动化回归；**真机 / 桌面端运行态未经人工手动验证**。

### 改了什么
- **`replaceGraph` 自己负责清脏，`restoreAutosave` 补上漏掉的一次**：`replaceGraph()` 换掉整张图后从不碰 `dirty`，靠调用方 `loadFile()` 在它之后补一句 `dirty = false;` 蒙对——这是调用方替它擦屁股，语义本该由 `replaceGraph` 自己保证。`restoreAutosave()` 则是直接给 `_graph` 赋值、根本不走 `replaceGraph`，于是漏清，恢复自动保存后 `dirty` 会停在 `true`。现在两处都在 `_regenerate()` 之后、`notifyListeners()` 之前清脏；`loadFile()` 那句既有的显式清脏保留（防御性冗余，不动）。**如实说清**：生产路径上控制器是新建的、`dirty` 初值为 `false`，所以这个漏清目前属于隐患与契约缺失，不是已经可见的线上故障。置真路径（`_afterStructureChange`、`endNodeDrag`、`renameGraph`）都不经过 `replaceGraph`，编辑后仍然会脏。（`lib/state/graph_controller.dart`）
- **`package.cpath` 不再被当成「已注册成员」放行**：上一版把 `cpath` 抄进了 package 成员表，但引擎里它只是 `package_lib.dart:26` 的一个 `null` 占位，全引擎再无赋值——用户把 `package.path` 误写成 `package.cpat` 时反而不报警，正是成员表要拦的那种笔误。现在从表里删掉 `cpath`，保留 6 个真有赋值的键（`searchpath` 注册函数；`preload` / `path` / `searchers` / `loaded` 经 `setField` 写入；`config` 是 `setField` 字符串）。同时把集合上方注释里的引擎行号从 `:22-30,38-49` 订正为 `:22-30,35-49,57-67`——原范围漏了 `searchers` 实际的建表方法 `:57-67`（`setField` 在 `:66`）。（`lib/codegen/lua_generator.dart`）

### 验证
- `flutter analyze`：21 issues，全部 info 级 `deprecated_member_use`（基线遗留），0 error / 0 warning。
- `flutter test`：**110 个用例全绿**（基线 104 + 新增 6）。
- 新增 6 条用例：`replaceGraph` 后 `dirty == false`、`restoreAutosave` 后 `dirty == false`（这两条在改动前的旧代码上是**红**的，实测报 `Expected false, Actual true`）；`replaceGraph` 之后再编辑仍置脏、`loadFile` 后 `dirty == false` 两条（旧代码本就绿，属行为快照，锁定既有路径不回退）；`package.path` 0 警告、`package.cpath` 恰 1 条「不在注册成员中，可能是笔误」警告（名字原样直出、不出现 `myFunc`、不含「未定义」「非法标识符」字样）。
- `math` 27 / `string` 17 / `table` 7 / `os` 11 / `coroutine` 6 五组成员一个键未动；判定逻辑与警告文案零改动；golden 两张 PNG 未变。

### 本轮没做什么 / 没验证什么
- 工程文件非原子写盘（`project_store.dart:40` / `:104` / `:289` 三处）按范围顺延：改法要引入临时文件 + rename，Windows 上的 rename 覆盖行为得真机验证，成本比这一版大，单列下轮。
- 值位置（变量 / 赋值 / 表达式里的点号名）仍不走成员检查，是既有缺口。
- 真机 / 桌面端运行态未走查；英文界面（`en` 模式）未做交互渲染验证，新警告文案的英文分支排版没人工看过。
- 没打包 APK、也没出 Windows zip：`installer/` 下仍是 v1.7.0 的旧产物。

## v1.7.8（补丁版，build 18）

> **未验证说明**：本版本仅通过 `flutter analyze`（0 error / 0 warning / 21 info，info 为基线既有弃用提示）与 `flutter test`（**104 个用例全绿**）自动化回归；**真机 / 桌面端运行态未经人工手动验证**，发布前需在设备上走查一次交互、生成代码与运行结果。

### 改了什么
- **四张库表的成员笔误不再静默通过**：v1.7.7 只给 `math` / `string` 建了成员表，`table` / `os` / `coroutine` / `package` 仍按首段放行——`table.fooo`、`os.execut`、`coroutine.creat` 这类笔误一声不吭直出，要等运行到那一行才炸。现在成员表补齐：`table` 7 个、`os` 11 个、`coroutine` 6 个、`package` 7 个在册键（逐个从 `lua_dardo_plus-0.3.1` 的 `table_lib.dart:15-23`、`os_lib.dart:5-17`、`coroutine_lib.dart:6-13`、`package_lib.dart:22-30,38-49` 抄全）。判定逻辑与警告文案一行未改：首段命中但成员不在表里 → **名字原样直出、不回退 `myFunc`**，只追加一条「不在注册成员中，可能是笔误」。
- **`package.require` 的口径**：引擎把 `require` 注册进**全局表**（`package_lib.dart:32,50-52`），`package.require` 在引擎里并不存在，所以它被判为未注册成员并给出笔误警告——这是有意为之，不是误报，代码注释与用例里都写清了。
- `_ident` 本体、`\ddd` 转义、22 个裸全局白名单、`math` / `string` 两组成员均未改动；工程文件格式与公开 API 语义未动。

### 验证
- `flutter analyze`：21 issues，全部 info 级 `deprecated_member_use`（基线遗留），0 error / 0 warning。
- `flutter test`：**104 个用例全绿**（基线 99 + 新增 5）。
- 新增 5 条用例：`table.fooo`、`os.execut`、`coroutine.creat`（原名直出、不出现 `myFunc`、警告恰 1 条且为笔误提示、不含「未定义」「非法标识符」字样）、`package.searchpath`（已注册，静默 0 警告）、`package.require`（按未注册成员给 1 条笔误警告）。原 `os.execute` 用例里「os 本轮不收成员表」的过时 reason 已改为准确描述。
- golden 两张 PNG 未变（本轮未触碰渲染路径）。

### 本轮没做什么 / 没验证什么
- `replaceGraph` 不清 `dirty`（`restoreAutosave` 漏清那一侧）、工程文件非原子写盘，两条按范围顺延；值位置（变量 / 赋值 / 表达式里的点号名）仍不走成员检查，也是既有缺口。
- 英文界面（`en` 模式）没做交互渲染验证：新增的笔误提示文案只在中文界面下走过一次，`en` 分支的实际绘制与排版没有人工看过。
- 没打包 APK、也没出 Windows zip：仓库 `installer/` 下仍是 v1.7.0 的旧产物，本版没有重新出包。

## v1.7.7（补丁版，build 17）

> **未验证说明**：本版本仅通过 `flutter analyze`（0 error / 0 warning / 21 info，info 为基线既有弃用提示）与 `flutter test`（**99 个用例全绿**）自动化回归；**真机 / 桌面端运行态未经人工手动验证**，发布前需在设备上走查一次交互、生成代码与运行结果。

### 改了什么
- **补上 `io.` / `debug.` 回退的落地用例**：v1.7.6 的说明里写了「`io.` / `debug.` 不在白名单（引擎未开这两个库），带这两个前缀的调用照旧回退并警告」，但仓库里其实没有对应的测试，这条边界只是口头承诺。现在补两条：`io.write`、`debug.traceback` 各生成一条用例，断言代码里出现 `myFunc(...)`、不出现原名，且 `warnings` 恰为两条（非法标识符 + 未定义）。这两条在旧生成器上同样通过，属行为快照、不是回归护具；本轮 generator 的改动全在下面那条 `math`/`string` 上，这两条回退路径的行为一行未动。
- **`math.` / `string.` 的未注册成员不再静默通过**：v1.7.6 的点号名放行只按首段判断，`math.floor` 放行是对的，但 `math.fooo` 这种笔误也一路静默直出、生成代码在运行时才炸。现在新增成员表 `_builtinTableMembers`，只收引擎注册的两个库：`math` 27 个成员（`math_lib.dart:10-37`）、`string` 17 个（`string_lib.dart:11-27`，均按 `lua_dardo_plus-0.3.1` 的 pub 缓存放全）。首段是 `math` / `string` 而成员不在表里时，**名字仍原样直出、不改写成 `myFunc`**，只追加一条双语警告「「math.foo」不在引擎 math 库的注册成员中，可能是笔误」；已注册成员照旧静默。
- `table` / `os` / `package` / `coroutine` 四张表本轮不收成员表，维持「首段命中即静默放行」的现状；`io` / `debug` 不在白名单，继续走原来的 `_ident` 回退。`_ident` 本体与 `\ddd` 转义处理未动。

### 验证
- `flutter analyze`：21 issues，全部 info 级 `deprecated_member_use`（基线遗留），0 error / 0 warning；info-only 时退出码 1 属基线。
- `flutter test`：**99 个用例全绿**（基线 93 + 新增 6）。
- 新增 6 条用例：`io.write` 回退（`myFunc(3)`、无原名、警告恰 2 条）、`debug.traceback` 回退（`myFunc()`、警告恰 2 条）、`math.foo` 原名直出且只 1 条笔误警告（且不得出现「未定义」「非法标识符」字样）、`math.floor` 静默、`string.rep` 静默、`os.execute` 维持静默放行。
- 回归零变化：既有 8 个内置示例的**运行输出**与各自 `expectOutput` 逐字一致、`warnings` 为空；`test/goldens/` 两张 PNG 与基线零 diff。（仓库内没有生成代码的文本快照夹具，「逐字一致」指运行输出，不是生成的 Lua 源码逐字比对。）

### 本轮没做什么
- `table` / `os` / `package` / `coroutine` 的未知成员仍是假阴性（本轮明确不做，补丁版不做行为收紧）；`replaceGraph` 不清 `dirty`、工程文件非原子写盘两条继续顺延。

## v1.7.6（补丁版，build 16）

> **未验证说明**：本版本仅通过 `flutter analyze`（0 error / 0 warning / 21 info，info 为基线既有弃用提示）与 `flutter test`（**93 个用例全绿**）自动化回归；**真机 / 桌面端运行态未经人工手动验证**，发布前需在设备上走查一次交互、生成代码与运行结果。

### 改了什么
- **调用节点写内置 / 库函数不再报「未定义」**：v1.7.5 加的未定义函数警告只看图内 `func` 节点，`print`、`tonumber`、`math.floor` 这类引擎自带的名字全被当成漏定义，噪声把真正的漏定义淹了。现在按引擎 `lua_dardo_plus-0.3.1` 的真实注册表收两个白名单：裸全局 22 个（`print`/`assert`/`error`/`select`/`ipairs`/`pairs`/`next`/`load`/`loadfile`/`dofile`/`pcall`/`xpcall`/`getmetatable`/`setmetatable`/`rawequal`/`rawlen`/`rawget`/`rawset`/`type`/`tostring`/`tonumber`/`require`），库表前缀 6 个（`package`/`table`/`string`/`math`/`os`/`coroutine`）。判定顺序是**先看图内 func 定义，再看白名单**，两边都没有才警告。
- **点号调用名不再被改写成 `myFunc`**：call 节点写 `math.floor` 时，通用标识符校验判它非法，直接替换成 `myFunc`，生成代码功能丢失、还多一条「不是合法 Lua 标识符」警告。现在 call 路径有专用解析：合法裸内置与「首段命中库前缀的点号名」原样直出、不报警；其余非法名仍走原来的 `_ident` 回退（文案与行为一字未改）。
- **损坏工程重命名失败后刷新列表**：失败分支弹完提示直接返回，文件若已被外部删除/改名，列表会一直挂着一个不存在的工程。现在失败后按同一口径 `_reload()` 一次，不新增第二条提示，`renameProject` 返回契约与异常类型未动。

### 验证
- `flutter analyze`：21 issues，全部 info 级 `deprecated_member_use`（基线遗留），0 error / 0 warning；info-only 时退出码 1 属基线。
- `flutter test`：**93 个用例全绿**（基线 89 + 新增 4）。
- 新增用例都先在旧实现取到红再转绿：`print(...)` 被记「调用的函数未定义：print」、`math.floor(3)` 生成 `myFunc(3)` 并携带两条警告、损坏工程重命名后列表残留幽灵条目（widget 断言打到 `pm-project-幽灵工程`）。
- 回归零变化：8 个内置示例生成代码与预期输出逐字一致、`warnings` 为空；`test/goldens/` 两张 PNG 零 diff。
- 边界锁定：`io.` / `debug.` 不在白名单（该引擎未开这两个库），带这两个前缀的调用照旧回退并警告。

### 本轮没做什么
- `replaceGraph` 不清 `dirty` 的脏标记口径不统一、工程文件非原子写盘，两条按范围留在下轮。
- 白名单只按「引擎注册进全局表/库表」收口，未逐一验证运行期可执行性：例如 `xpcall` 在引擎 `basic_lib.dart:243` 仍是 `throw Exception("todo!")`，生成期不报警但真调用会失败，属引擎既有残留。
- 引擎 `\ddd` 数字转义缺陷（P4-04）保持撤回状态，本轮未碰。
- **没有新的安装包**：`installer/` 内仍是 v1.7.0 的构建，本版为源码级更新。

## v1.7.5（补丁版，build 15）

> **未验证说明**：本版本仅通过 `flutter analyze`（0 error / 0 warning / 21 info，info 为基线既有弃用提示）与 `flutter test`（**89 个用例全绿**）自动化回归；**真机 / 桌面端运行态未经人工手动验证**，发布前需在设备上走查一次交互、生成代码与运行结果。

- **整图替换后清空撤销重做栈（P5-01）**：打开 / 切换到另一张图、新建、载入示例、恢复自动保存这四条整图替换路径，原先会把「出图」压进撤销栈或干脆不清栈，点撤销能把自己撤到上一张内存图，而标题与文件名已经是新工程。现在替换前统一清空 `_undo` / `_redo`；单步编辑（增删节点、改字段、连线、拖拽、重命名）的撤销记录一条不少。
- **零位移拖拽不再置脏（P5-02）**：按下后没拖动就松开（或拖回原位）原先会置脏标记并触发一次写 `__autosave` 的自动保存。现在只有确有位移才置脏并排程保存，纯按下 / 松开不写盘。
- **损坏工程重命名给出提示（P5-03）**：损坏条目点重命名，`renameProject` 加载失败返回 `null`，页面原先直接忽略、看起来像成功了。现在弹与「创建副本」同形态的双语提示「工程文件损坏，无法重命名」。
- **表达式里转义引号不再被误判为闭合（P5-04）**：`_substituteExpression` 的扫描器原先在引号内遇到 `"` 就当成字符串结束，后面的内容被当作标识符去做占位符替换，字符串被截断或内容被改写。现在引号内识别反斜杠转义（单双引号同规则），串外替换逻辑不变。
- **调用未定义函数在生成期给警告（P5-05）**：`call` 节点的函数名在图上没有同名 `func` 节点时，原先要到运行期才报「attempt to call global」，生成侧毫无提示。现在生成期记一条双语警告「调用的函数未定义：$name」，生成的调用语句保持原样。

测试：新增 7 个用例（整图替换五条路径后栈为空、零位移不置脏、损坏工程重命名 store 返回 null、未定义函数记警告、已定义函数不记警告、字符串内转义引号、损坏工程重命名弹提示），`flutter test` 由 82 增至 **89** 全绿；内置示例与两张 golden 快照均未变化。

## v1.7.4（补丁版，build 14）

> **未验证说明**：本版本仅通过 `flutter analyze`（0 error / 0 warning / 21 info，info 为基线既有弃用提示）与 `flutter test`（**82 个用例全绿**）自动化回归；**真机 / 桌面端运行态未经人工手动验证**，发布前需在设备上走查一次交互、生成代码与运行结果。

- **另存成功提示显示实际落盘文件名（P4-01）**：重名另存经 `uniqueFileName()` 避让成 `demo-2` 后，控制器新增只读字段 `lastSavedFileName` 回传避让结果，编辑器 SnackBar 改用它（未回传时回退用户输入），不再提示一个目录里不存在的名字。`saveAs` 签名仍为 `Future<bool>`，`registerProject` 入参与工程 JSON 结构未改。
- **导入失败给出可读原因（P4-02）**：导入非法 JSON 时错误提示原先固定为「JSON 格式不正确」，异常里的位置信息被丢弃。现把异常原因去掉换行、截到 ≤120 个 UTF-16 单元后拼进提示（截断点落在代理对中间时少截一个单元，不会留下半个 emoji），SnackBar 不会被撑成多行；store 层的抛错类型与解析规则未变。
- **AI 蓝图 `links` 类型错位时记警告（P4-03）**：`nodes` 非数组会直接判失败，但 `links` 如果回成字符串或数字，原先整段静默跳过、连线全部丢弃且界面无任何提示。现补一条双语警告「连线字段格式不正确，已忽略」/「Links field is not a list; ignored」；`links` 缺省（null）与合法数组的行为不变。

测试：新增 6 个用例（importJson 非法输入抛 `FormatException`、`links` 非数组记警告、`links` 缺省不记格式警告、导入非法 JSON 时 SnackBar 带异常原因、异常原因去换行并截到 120 单元、截断点不切在代理对中间），`flutter test` 由 76 增至 **82** 全绿。

**本轮未做**：字符串字面量里剩余 C0 控制字符的 `\ddd` 数字转义。最小复现确认内置运行时（`lua_dardo_plus` 0.3.1）词法器在执行 `\ddd` 分支时抛 `NoSuchMethodError: Class 'String' has no instance method '-'`，属引擎既有词法缺陷；修它需要改引擎词法，超出补丁版范围，留待专门一轮处理。

## v1.7.3（补丁版，build 13）

> **未验证说明**：本版本仅通过 `flutter analyze`（0 error / 0 warning / 21 info，info 为基线既有弃用提示）与 `flutter test`（**76 个用例全绿**）自动化回归；**真机 / 桌面端运行态未经人工手动验证**，发布前需在设备上走查一次交互、生成代码与运行结果。

- **运行入口兜底引擎异常（P3-01）**：`GraphController.run` 里 `await engine.run(code)` 原先没有 try/catch，运行期抛错会导致 `running` 不复位、按钮永久置灰。现包 try/catch：复位 `running`、把失败写进 `runNotifier`，状态栏显示「运行出错」，界面不再卡死。
- **另存失败可见 + 重名避让（P3-02）**：另外存同名工程时先走 `store.uniqueFileName()` 避让（`demo-2`…）不再静默覆盖；写盘抛错时给出「保存失败，请重试」并保留 dirty 标记与当前文件名，不再弹假的「已保存」。`saveAs` 返回值改为 `bool`，唯一调用方已同步；**工程 JSON 结构未改**。
- **数字节点拦截 NaN / Infinity（P3-03）**：`double.tryParse` 会放过 `nan` / `inf` / `1e999` 并原样拼进 Lua 源码。现 `!isFinite` 时回退 `0` 并记 warning；负数、零与普通小数行为不变。
- **AI 失败气泡补「重试」（P3-04）**：请求失败的错误气泡新增「重试」按钮，复用原提问文本再次发起请求，受 `_sending` 守卫保护不会重复并发。重试用的请求串只存在内存里，**会话持久化格式未改**（恢复出来的旧错误气泡不带按钮）。
- **`m_sum` 副标题双语（P3-05）**：模块副标题由硬编码中文改为 `t('1..n 求和', 'sum 1..n')`，英文界面不再显示中文。

测试：新增 6 个用例（引擎抛错兜底、另存重名避让、写盘失败不清 dirty、NaN/Infinity 拦截、AI 重试二次请求、m_sum 双语），`flutter test` 由 70 增至 **76** 全绿。

## v1.7.2（补丁版）

> **未验证说明**：本版本仅通过 `flutter analyze`（0 error）与 `flutter test`（70 个用例全绿）自动化回归；**真机 / 桌面端运行态未经人工手动验证**，发布前需在设备上走查一次交互、生成代码与运行结果。

### 修复 / 加固

- **连线数据类型校验（L2-01）**：控制器连线补齐与蓝图侧一致的类型兼容规则（`any` 通配，number / string / boolean 严格相等）；不兼容时拒绝连线并给出可读 SnackBar 提示，按「方向反了 / 执行流与数据流混连 / 数据类型不匹配」三类区分，中英文双语。
- **AI 蓝图防御（L2-02）**：解析层拦截节点自连、裁剪多余的重复 `start` 节点，被丢弃的连线 / 节点记入 warning。
- **撤销栈空快照清理（L2-03）**：字段 / 字面量写回原值、删除不存在的节点、断开本就没有连线的节点、重复建立完全相同的连线，都不再压入空快照。
- **悬空连线清理（L2-04）**：func 参数收缩后指向已消失 `pN` 端口的旧连线，以及载入工程中指向未知节点 / 未知端口的连线，在内存层剔除，不再随保存写回。

### 测试

- 新增 11 个自动化用例：连线类型校验 2、撤销栈空快照 4、悬空连线 3、蓝图防御 2；测试总数 59 → 70。

### 未做 / 顺延

- L2-05（载入缺 start 只补节点、不接到执行流）顺延：会改变缺 start 工程载入后的图结构，行为面偏宽，留待下一轮与裁剪逻辑一起评审并补 golden 核对。
- 更早版本历史见 README.md「更新日志」。
