# sqlopt 快速入门

哪些客户已付款，各付了多少？[main.mbt](main.mbt) 在内存中创建客户表和订单表，插入 3 位客户、4 笔订单，再用 `ANALYZE` 收集统计信息。无需外部数据库或数据文件。

## 运行

安装 MoonBit 工具链后，在仓库根目录任选一条命令运行。JS 目标还需要 Node.js。

```sh
moon run examples/quickstart --target js
moon run examples/quickstart --target native --release
```

调试时可运行 `moon run examples/quickstart --target native`。在 Apple Silicon 上，若 `moonc 0.10.22` 报 `uninitialized non-null GC ref arrays are not lowered`，可用以下命令为本次调试切换到 C 后端。

```sh
MOONBIT_NEW_NATIVE=0 moon run examples/quickstart --target native
```

## 看懂输出

程序先打印 SQL，再打印两份执行计划。对照其中的连接和过滤位置即可看到优化效果。

- `O0_Baseline` 用 `NestedLoopJoin(LEFT JOIN)` 连接两张表，随后过滤订单。
- `O7_HolisticFusion` 将连接改写为 `INNER JOIN`，并把 `o.status = 'paid'` 下推到 `orders` 扫描（`pushed=1`）。没有订单的 Max 在右表各列都是 `NULL`，无法通过这个条件，因此改写不影响结果。

程序按付款总额降序、客户名升序逐行核对两种计划的结果。Lin 的 90 元待付款订单不计入总额，最终输出如下。

```text
Paid orders (O0 and O7 agree)
customer | paid_orders | total
----+-----+----
Ada | 2 | 50
Lin | 1 | 35
```

## 在自己的项目里复用

在项目根目录运行 `moon add XinOrigin/sqlopt`，将以下导入合并到目标包的 `moon.pkg` 中。

```moonbit
import {
  "XinOrigin/sqlopt",
  "XinOrigin/sqlopt/types",
}
```

用 `@sqlopt.Database::new(level=O7_HolisticFusion)` 创建数据库，把自己的建表和插入语句传给 `db.exec_script(setup)`。用 `db.explain(sql)` 查看计划，调用 `db.query(sql).format_table()` 得到结果文本。若要对照基线，可像示例一样调用 `db.query_with_level(sql, O0_Baseline)`，再用 `@types.results_equiv` 比较结果。
