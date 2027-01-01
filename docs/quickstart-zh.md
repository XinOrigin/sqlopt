# `sqlopt` 快速上手：从 `CREATE TABLE` 到 `EXPLAIN ANALYZE`

本教程带你从零创建一个 MoonBit 项目，接入 `XinOrigin/sqlopt`，依次完成建表、插入数据、`ANALYZE`、查询、对比 `O0` 与 `O8` 优化级别、查看 `EXPLAIN ANALYZE` 执行计划、体验 Round 10 新特性（视图、`INSERT ... SELECT`、窗口函数、外连接、递归 CTE），最后介绍浏览器工作台的使用方法。文中所有代码片段与输出均已在 `XinOrigin/sqlopt@0.15.0`（内容同 GitHub `v1.5.0`）上实际运行验证。

> 版本说明：MoonBit 1.0 正式版之前，mooncakes.io 只接受主版本为 `0` 的包，因此注册表版本为 **`0.15.0`**，与 GitHub 发布 **`v1.5.0`** 内容一致。

---

## 在仓库中运行示例

本教程对应发布版。检出开发源码后，可在仓库根目录执行 `moon test README.mbt.md --deny-warn --target all`。打开[可运行示例](../README.mbt.md#sql-examples-you-can-run)，对照同分的两行，观察下一行的 `RANK` 为 3、`DENSE_RANK` 为 2。后者尚未包含在 `0.15.0`。视图与快照、外连接、集合运算和 Top-K 示例均可单独运行。

开发源码还提供[两笔销售与两天销售的对照测试](../README.mbt.md#two-rows-or-two-days)。第 2 天有两笔销售，`ROWS 1 PRECEDING` 按日期和编号取最近两笔，合计依次为 12 和 10。`RANGE 1 PRECEDING` 只按日期排序，包含当天及前一天的所有销售，两笔都得到 15。第 5 天没有前一天的销售，两个结果分别为 11 和 8。显式窗口帧尚未发布。

## 0. 前置条件

安装 MoonBit 工具链（已安装可跳过）：

```bash
# Linux / macOS
curl -fsSL https://cli.moonbitlang.com/install/unix.sh | bash
```

```powershell
# Windows PowerShell
Set-ExecutionPolicy RemoteSigned -Scope CurrentUser; irm https://cli.moonbitlang.com/install/powershell.ps1 | iex
```

安装完成后确认版本：

```bash
moon version
```

---

## 1. 创建项目并添加依赖

```bash
moon new sqlopt_demo
cd sqlopt_demo
moon add XinOrigin/sqlopt
```

`moon add` 会在 `moon.mod` 末尾写入依赖（当前为 `"XinOrigin/sqlopt@0.15.0"`）。接着编辑 `cmd/main/moon.pkg`，导入 `sqlopt` 与 `types` 包：

```moonbit
import {
  "XinOrigin/sqlopt",
  "XinOrigin/sqlopt/types",
}

pkgtype(kind: "executable")
```

> `O0_Baseline`、`O7_HolisticFusion`、`O8_CompiledPipeline` 等优化级别构造器会根据参数类型自动解析，无需额外导入 `XinOrigin/sqlopt/plan`；`@types.results_equiv` 用于结果等价性校验，因此需要导入 `XinOrigin/sqlopt/types`。

---

## 2. 建表、插入数据并执行 `ANALYZE`

把下面的代码写入 `cmd/main/main.mbt`。`Database::new(level=O7_HolisticFusion)` 创建一个默认使用最高优化级别的内存数据库；`exec_script` 接受以分号分隔的 SQL 脚本，支持 `CREATE TABLE`、`CREATE VIEW`、`INSERT INTO`、`INSERT ... SELECT`、`ANALYZE`、`EXPLAIN` 与 `SELECT`。

```moonbit
let db = @sqlopt.Database::new(level=O7_HolisticFusion)
let _ = db.exec_script(
  "CREATE TABLE departments (id INT NOT NULL, name TEXT NOT NULL);" +
  "CREATE TABLE employees (id INT NOT NULL, dept_id INT, salary FLOAT, bonus FLOAT);" +
  "INSERT INTO departments VALUES (1, 'Optimizer'), (2, 'Storage'), (3, 'Unstaffed');" +
  "INSERT INTO employees VALUES " +
  "  (101, 1, 210.0, 30.0)," +
  "  (102, 1, 190.0, NULL)," +
  "  (103, 2, 175.0, 15.0);" +
  "ANALYZE;",
)
```

`ANALYZE;` 会为所有表收集列式统计信息：精确 NDV、Top-K MCV、16 桶等深直方图、有序标志（`is_sorted_asc`）、64 行块 ZoneMap/Bloom 摘要、每列 `ColIndex`（`DenseIdentityPK` / `UniqueDirect` / `MultiCSR`）、有序 `StrCol` 字典与 `ClusteredCSR` 偏移目录。也可以只分析单表（`ANALYZE employees;`），或在插入后调用 `db.analyze_all()`。

> 建议在批量插入之后、执行查询之前运行 `ANALYZE`，这样 `O3_DPhypCBO` 及之后的代价模型与运行时过滤才能使用真实统计信息。

---

## 3. 执行第一条查询

```moonbit
let sql =
  #|SELECT d.name, COUNT(*) AS staff, SUM(e.salary + COALESCE(e.bonus, 0.0)) AS total_comp
  #|FROM departments d
  #|LEFT JOIN employees e ON d.id = e.dept_id
  #|WHERE e.salary > 100.0
  #|GROUP BY d.name
  #|ORDER BY total_comp DESC

let result = db.query(sql)
println(result.format_table())
```

输出：

```text
name | staff | total_comp
----+-----+----
Optimizer | 2 | 430
Storage | 1 | 190
```

`db.query(sql)` 使用数据库的默认优化级别（这里是 `O7_HolisticFusion`）。`QueryResult` 提供 `columns`、`rows`、`stats` 字段，以及 `format_table()` 文本表格格式化方法。

---

## 4. 对比 `O0` 与 `O8`

`query_with_level(sql, level)` 可以用任意优化级别执行同一条查询。`@types.results_equiv(a, b, ordered=true)` 校验两个结果是否逐位等价：

```moonbit
let r0 = db.query_with_level(sql, O0_Baseline)
let r7 = db.query_with_level(sql, O7_HolisticFusion)
let r8 = db.query_with_level(sql, O8_CompiledPipeline)
println("O0 === O7: " + @types.results_equiv(r0, r7, ordered=true).to_string())
println("O0 === O8: " + @types.results_equiv(r0, r8, ordered=true).to_string())
```

输出：

```text
O0 === O7: true
O0 === O8: true
```

可用的 9 个优化级别为：`O0_Baseline`、`O1_Rewrite`、`O2_Physical`、`O3_DPhypCBO`、`O4_Cascades`、`O5_Vectorized`、`O6_LateMat`、`O7_HolisticFusion`、`O8_CompiledPipeline`。

---

## 5. 查看执行计划与 `EXPLAIN ANALYZE`

### 5.1 `db.explain(...)`

`db.explain(sql, level=..., analyze=true)` 返回逻辑计划、物理计划与执行统计文本：

```moonbit
let report = db.explain(sql, level=O7_HolisticFusion, analyze=true)
println(report)
```

输出（`O7_HolisticFusion`）：

```text
Optimization Level: O7_HolisticFusion
Cascades Memo: 5 groups, 6 expressions
--- Logical Plan ---
Project(arity=3)
  Sort(keys=1)
    Aggregate(groups=1, aggs=2)
      INNER JOIN ON (d.id = e.dept_id)
        Scan(departments AS d, cols=2)
        Scan(employees AS e, cols=3, filters=[(e.salary > 100)])
--- Physical Plan ---
HolisticPushPipeline(tier=O7) [rows=3, cost=6.9]
  ProjectExec(cols=3) [rows=3, cost=16.4]
    SortExec(keys=1) [rows=3, cost=16]
      HashAggregate(groups=1, aggs=2) [rows=3, cost=13]
        MergeJoin(INNER JOIN, keys=1) [rows=3, cost=11.4]
          ColScan(departments AS d, cols=2, pushed=0) [rows=3, cost=2.5]
          SortExec(keys=1) [rows=3, cost=6]
            ColScan(employees AS e, cols=3, pushed=1) [rows=3, cost=3]
--- Execution Stats ---
output_rows=2, rows_scanned=2, join_cmps=0, hash_probes=1, subq_evals=0, total_work=5, logical_work=12
```

注意逻辑计划中的 `LEFT JOIN` 已被 **6 态 `NullAbs`** 重写为 `INNER JOIN`：因为 `WHERE e.salary > 100.0` 会拒绝 `NULL`，外连接中未匹配的行不可能通过该过滤条件，提升为内连接不改变语义。物理计划由 `HolisticPushPipeline(tier=O7)` 全阶段融合推送管线执行。

作为对比，`O0_Baseline` 保留原始 `LEFT JOIN` 与 `NestedLoopJoin`：

```moonbit
println(db.explain(sql, level=O0_Baseline))
```

```text
Optimization Level: O0_Baseline
--- Logical Plan ---
Project(arity=3)
  Sort(keys=1)
    Aggregate(groups=1, aggs=2)
      Filter((e.salary > 100))
        LEFT JOIN ON (d.id = e.dept_id)
          Scan(departments AS d, cols=2)
          Scan(employees AS e, cols=4)
--- Physical Plan ---
ProjectExec(cols=3) [rows=1, cost=17.5]
  SortExec(keys=1) [rows=1, cost=17.4]
    HashAggregate(groups=1, aggs=2) [rows=1, cost=16.4]
      FilterExec [rows=1, cost=15.8]
        NestedLoopJoin(LEFT JOIN) [rows=3, cost=15]
          SeqScan(departments AS d, cols=2, pushed=0) [rows=3, cost=3]
          SeqScan(employees AS e, cols=4, pushed=0) [rows=3, cost=3]
```

### 5.2 SQL 形式的 `EXPLAIN ANALYZE`

也可以直接在 SQL 脚本中使用 `EXPLAIN` / `EXPLAIN ANALYZE`。`exec_script` 会把计划文本作为单列 `plan` 的 `QueryResult` 返回：

```moonbit
let ex = db.exec_script(
  "EXPLAIN ANALYZE SELECT d.name, COUNT(*) AS staff " +
  "FROM departments d JOIN employees e ON d.id = e.dept_id GROUP BY d.name",
)
match ex {
  Some(q) => println(q.format_table())
  None => println("none")
}
```

输出：

```text
plan
---
HolisticPushPipeline(tier=O7) [rows=3, cost=5.3]
  ProjectExec(cols=2) [rows=3, cost=12.7]
    HashAggregate(groups=1, aggs=1) [rows=3, cost=12.5]
      MergeJoin(INNER JOIN, keys=1) [rows=3, cost=10.8]
        ColScan(departments AS d, cols=2, pushed=0) [rows=3, cost=2.5]
        SortExec(keys=1) [rows=3, cost=5.5]
          ColScan(employees AS e, cols=1, pushed=0) [rows=3, cost=2.5]
--- Execution Stats ---
output_rows=2, rows_scanned=2, join_cmps=0, hash_probes=1, subq_evals=0, total_work=4, logical_work=10
```

执行统计字段含义：

| 字段 | 含义 |
| :--- | :--- |
| `output_rows` | 查询最终输出的行数 |
| `rows_scanned` | 扫描/读取的行数 |
| `join_cmps` | 连接比较次数 |
| `hash_probes` | 哈希探测次数 |
| `subq_evals` | 子查询求值次数 |
| `total_work` | 算子级工作量（`Batch Ops`） |
| `logical_work` | 统一元组级逻辑工作量（`Logical Work`） |

`EXPLAIN SELECT ...`（不带 `ANALYZE`）只返回物理计划文本，不执行查询、不附带执行统计。

---

## 6. Round 10 新特性：视图、`INSERT ... SELECT`、窗口函数、外连接与递归 CTE

Round 10（`v1.5.0`）新增了更完整的 SQL 表面与优化器规则。下面用一个综合示例演示 `CREATE VIEW`、`INSERT ... SELECT`、`RIGHT JOIN`、窗口函数、`FULL OUTER JOIN`、`WITH RECURSIVE`、`NATURAL JOIN` 与 `UNION DISTINCT`。

### 6.1 建表、视图与 `INSERT ... SELECT`

```moonbit
let db = @sqlopt.Database::new(level=O8_CompiledPipeline)
let _ = db.exec_script(
  "CREATE TABLE depts (id INT NOT NULL, name TEXT NOT NULL);" +
  "CREATE TABLE staff (id INT NOT NULL, dept_id INT, salary FLOAT);" +
  "INSERT INTO depts VALUES (1, 'Optimizer'), (2, 'Storage'), (3, 'Unstaffed');" +
  "INSERT INTO staff VALUES (10, 1, 210.0), (11, 1, 190.0), (12, 2, 175.0);" +
  "CREATE VIEW staff_view (dept_id, salary) AS SELECT dept_id, salary FROM staff;" +
  "CREATE TABLE staff_copy (id INT NOT NULL, dept_id INT, salary FLOAT);" +
  "INSERT INTO staff_copy (id, dept_id, salary) SELECT id + 100, dept_id, salary FROM staff;" +
  "ANALYZE;",
)
let view_count = db.query("SELECT COUNT(*) AS n FROM staff_view")
println(view_count.format_table())
```

输出：

```text
n
---
3
```

`CREATE VIEW` 支持可选列名表、嵌套视图与实时重求值（每次查询都会重新展开视图定义）；`INSERT ... SELECT` 支持列名表、NULL 默认值、聚合/`GROUP BY`/`UNION ALL` 源、自插入快照物化、0 行无操作，并在约束失败时原子回滚。

### 6.2 `RIGHT JOIN` + 窗口函数

```moonbit
let ranked = db.query(
  "SELECT d.name, s.salary, " +
  "ROW_NUMBER() OVER (PARTITION BY d.name ORDER BY s.salary DESC) AS rn, " +
  "RANK() OVER (PARTITION BY d.name ORDER BY s.salary DESC) AS rk, " +
  "SUM(s.salary) OVER (PARTITION BY d.name ORDER BY s.salary DESC) AS running " +
  "FROM depts d RIGHT JOIN staff s ON d.id = s.dept_id " +
  "ORDER BY d.name ASC, s.salary DESC",
)
println(ranked.format_table())
```

输出：

```text
name | salary | rn | rk | running
----+-----+-----+-----+----
Optimizer | 210 | 1 | 1 | 210
Optimizer | 190 | 2 | 2 | 400
Storage | 175 | 1 | 1 | 175
```

窗口函数支持 `ROW_NUMBER()`、`RANK()` 以及 `SUM`/`AVG`/`COUNT`/`COUNT(*) OVER (PARTITION BY ... ORDER BY ...)`。默认帧为 `RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW`（并列 peers 全部纳入）；NULL 排序约定为 `ASC NULLS LAST` / `DESC NULLS FIRST`。窗口函数只允许出现在 SELECT 列表/ORDER BY（及派生表 SELECT）中，出现在 WHERE/JOIN ON/GROUP BY/HAVING 会报错；不支持窗口嵌套、窗口与 GROUP BY/聚合混用或窗口 `DISTINCT`。

### 6.3 `FULL OUTER JOIN`

```moonbit
let full = db.query(
  "SELECT d.name, COUNT(*) AS n " +
  "FROM depts d FULL OUTER JOIN staff s ON d.id = s.dept_id " +
  "GROUP BY d.name ORDER BY d.name ASC",
)
println(full.format_table())
```

输出：

```text
name | n
----+----
Optimizer | 2
Storage | 1
Unstaffed | 1
```

`RIGHT [OUTER] JOIN`、`FULL [OUTER] JOIN` 与 `NATURAL [INNER | LEFT | RIGHT | FULL] JOIN` 均遵循 ANSI 三值逻辑：`NULL = NULL` 不匹配，`ON` 过滤在匹配前生效，`WHERE` 在连接后生效；`USING`/`NATURAL` 会按左表列顺序合并公共键列。

### 6.4 `WITH RECURSIVE`

```moonbit
let rec = db.query(
  "WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM seq WHERE n < 5) " +
  "SELECT SUM(n) AS total FROM seq",
)
println(rec.format_table())
```

输出：

```text
total
---
15
```

`WITH RECURSIVE` 支持线性 `UNION`/`UNION ALL` 递归、`UNION` 去重终止与多列状态；迭代上限 1,000 次、行数上限 100,000 行，超限会给出清晰错误。非递归 CTE 中的自引用会被拒绝。

### 6.5 `NATURAL JOIN` 与 `UNION DISTINCT`

```moonbit
let natural = db.query(
  "WITH a(k, v) AS (SELECT id, name FROM depts), b(k, w) AS (SELECT id, name FROM depts) " +
  "SELECT COUNT(*) AS n FROM a NATURAL JOIN b",
)
println(natural.format_table())
let un = db.query(
  "SELECT dept_id FROM staff UNION DISTINCT SELECT dept_id FROM staff_copy ORDER BY dept_id",
)
println(un.format_table())
```

输出：

```text
n
---
3
```

```text
dept_id
---
1
2
```

`WITH name(c1, ...) AS (...)` 支持列别名（列数不匹配会报错）；`UNION DISTINCT` 是 `UNION` 的标准别名（去重、NULL 相等）。

> 优化器规则：整数 IN-list ≥ 8 项使用开放寻址哈希集合，字符串 IN-list 使用有序 `StrCol` 字典位图；`LIKE 'prefix%'`（纯字面前缀）改写为 `col >= 'prefix' AND col < succ(prefix)`；`IS NULL`/`IS NOT NULL` 使用有效位图探测 + 64 行 ZoneMap 裁剪；`ORDER BY ... LIMIT` 使用有界 Top-K 堆（容量 `min(ng, offset + limit)` 防溢出）。

---

## 7. 使用内置 TPC-H 数据集

`Database::tpch(scale=..., level=...)` 会构建一个预填充的倾斜 TPC-H 风格 7 表数据库（`scale=1` 约 1,040 行，`scale=2` 约 2,050 行）：

```moonbit
let tpch = @sqlopt.Database::tpch(scale=1, level=O7_HolisticFusion)
let q = tpch.query(
  "SELECT o.o_orderkey, COUNT(*) AS items " +
  "FROM orders o JOIN lineitem l ON o.o_orderkey = l.l_orderkey " +
  "WHERE o.o_orderkey <= 5 GROUP BY o.o_orderkey ORDER BY o.o_orderkey ASC LIMIT 3",
)
println(q.format_table())
```

输出：

```text
o_orderkey | items
----+----
1 | 3
2 | 2
3 | 3
```

---

## 8. 浏览器工作台使用说明

### 8.1 打开方式

- **在线 Demo**：<https://xinorigin.github.io/sqlopt/>
- **本地启动**（在仓库根目录执行）：

  ```bash
  python3 -m http.server 8080 -d web
  ```

  然后访问 <http://localhost:8080/>。

本节说明当前源码中的本地工作台。已发布的在线演示仍使用旧版界面。`web/index.html` 直接加载同目录的 `web/sqlopt_engine.wasm`，不依赖 CDN 或 JS 胶水。需要支持 WasmGC 与 `js-string` 内置的现代浏览器（推荐使用最新版 Chrome / Edge），并且必须通过 HTTP 服务访问（直接双击 `file://` 打开无法加载 `.wasm`）。

### 8.2 界面与操作步骤

1. **等待引擎就绪**：页面右上角徽标从 `Loading WasmGC Engine...` 变为 `WasmGC Engine Ready (xx ms)` 后，按钮才可点击。页面会自动加载第 2 条 TPC-H 预设查询并执行。
2. **选择预设查询与数据规模**：左侧 `12 Canonical TPC-H Queries + Round 10 Feature Presets` 面板列出 `Q01`–`Q12` 与 `R10-01`–`R10-10`（`RIGHT`/`FULL OUTER`/`NATURAL` JOIN、窗口函数、IN-list、`LIKE` 前缀、`IS NULL`、Top-K、CTE 列别名、`UNION DISTINCT`），点击任意卡片即可切换查询并立即运行。右上角 `Scale` 下拉框可切换 `SF=1 (1,040 rows)` / `SF=2 (2,050 rows)` / `SF=3 (3,060 rows)` / `SF=5 (5,080 rows)`；切换 Scale 会重置 TPC-H 目录并重新执行当前查询。
3. **编辑并运行 SQL**：在 `Interactive SQL Editor` 文本框中修改查询，按 `Ctrl+Enter`（macOS 为 `⌘+Enter`）或点击 `Run & Compare O0 → O8` 运行。SQL 出错时，编辑器下方会显示红色错误横幅。
4. **核对结果和工作量**。九张卡片分别显示本档与参考档的对比结果，以及 `Batch Ops`、`Logical Work` 和相对上一实际执行档的工作量变化。通常以 `O0` 为参考。当 `O0`、`O1` 的预计成本超过阈值时，相应卡片会标为 `Skipped`。如果跳过 `O0`，工作台会把 `O7` 标为 `Reference`，并将 `O8` 等实际执行档与它对比。
5. **查看计划与差异**。点击任意卡片可查看该档的逻辑计划和物理计划。复合查询会列出各分支和末尾的排序、截取信息。差异页显示参考档与 `O8` 的物理计划。跳过的档次仍可查看计划与估算成本。
6. **查看查询结果**。`Query Output` 显示 `O7` 结果的前 100 行、总行数与执行耗时。各档之间比较完整结果。有最外层 `ORDER BY` 时按顺序比较，否则忽略行的排列并保留重复次数。
7. **查看 `ANALYZE` 统计**：页面底部 `ANALYZE Catalog Statistics` 面板按表列出每列的 `NDV`、直方图桶数（`H16`）与 `CLUSTERED` 标记；鼠标悬停在列上可查看 Top MCV。
8. **自定义表与数据**：展开 `Custom Schema / DDL & ANALYZE Scratchpad` 折叠面板，其中预置了：

   ```sql
   CREATE TABLE demo_items (id INT NOT NULL, tag TEXT, price FLOAT);
   INSERT INTO demo_items VALUES (1, 'alpha', 42.5), (2, 'beta', 19.0), (3, 'alpha', 88.0);
   ANALYZE;
   ```

   点击 `Execute DDL/DML Script` 执行，成功后显示 `✓ Script executed & catalog updated`，底部目录统计随之更新。草稿区同样支持 `CREATE VIEW` 与 `INSERT ... SELECT`，例如：

   ```sql
   CREATE VIEW demo_alpha AS SELECT tag, price FROM demo_items WHERE tag = 'alpha';
   INSERT INTO demo_items (id, tag, price) SELECT 4, 'gamma', 25.0;
   ANALYZE;
   ```

   随后在 SQL 编辑器中输入下面的查询并运行即可看到结果：

   ```sql
   SELECT tag, COUNT(*) AS cnt, SUM(price) AS total
   FROM demo_items
   GROUP BY tag
   ORDER BY total DESC
   ```

   ```text
   tag | cnt | total
   ----+-----+----
   alpha | 2 | 130.5
   beta | 1 | 19
   ```

   注意：DDL 脚本会追加到当前目录，重复执行同名 `CREATE TABLE` 会报 `Table already exists`；切换 `Scale` 会重置为 TPC-H 目录。

---

## 9. 下一步

- 中文项目总览与 9 阶优化数据：[`README.zh-CN.md`](../README.zh-CN.md)
- 英文主 README（含可运行 doctest）：[`README.mbt.md`](../README.mbt.md)
- 架构与算法深入解析：[`DESIGN.md`](../DESIGN.md)
- 基准测试报告：[`BENCHMARK.md`](../BENCHMARK.md)
- 泛化抗过拟合基线（`G01–G30`）：[`docs/genbench_baseline.md`](genbench_baseline.md)
- SQLite 差分一致性报告：[`CONFORMANCE.md`](../CONFORMANCE.md)
- AI Agent 集成指南：[`SKILL.md`](../SKILL.md)
- 路线图与开放工作项：[`ROADMAP.md`](../ROADMAP.md)
