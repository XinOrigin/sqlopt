///|
fn main {
  try {
    let db = @sqlopt.Database::new(level=O7_HolisticFusion)
    let setup =
      #|CREATE TABLE customers (id INT NOT NULL, name TEXT NOT NULL);
      #|CREATE TABLE orders (customer_id INT, status TEXT, amount INT);
      #|INSERT INTO customers VALUES (1, 'Ada'), (2, 'Lin'), (3, 'Max');
      #|INSERT INTO orders VALUES
      #|  (1, 'paid', 30), (1, 'paid', 20),
      #|  (2, 'paid', 35), (2, 'pending', 90);
      #|ANALYZE;
    let _ = db.exec_script(setup)
    let sql =
      #|SELECT c.name AS customer, COUNT(*) AS paid_orders, SUM(o.amount) AS total
      #|FROM customers c
      #|LEFT JOIN orders o ON c.id = o.customer_id
      #|WHERE o.status = 'paid'
      #|GROUP BY c.id, c.name
      #|ORDER BY total DESC, customer
    println(sql)
    println(db.explain(sql, level=O0_Baseline))
    println(db.explain(sql))
    let baseline = db.query_with_level(sql, O0_Baseline)
    let optimized = db.query(sql)
    if !@types.results_equiv(baseline, optimized, ordered=true) {
      abort("O0 and O7 returned different rows")
    }
    println("Paid orders (O0 and O7 agree)")
    println(optimized.format_table())
  } catch {
    e => abort(e.message())
  }
}
