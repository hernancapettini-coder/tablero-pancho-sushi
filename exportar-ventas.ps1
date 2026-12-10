# Exporta las ventas del Punto de Venta de Odoo (Pancho Sushi Gessel) para el tablero.
# SOLO LEE datos de Odoo: no crea, cambia ni borra nada.
# La clave de API se toma de la variable de entorno de Windows 0000_API_KEY (no se guarda en ningún archivo).
# Las fechas se pasan a hora de Argentina (UTC-3).
# Uso: powershell -ExecutionPolicy Bypass -File exportar-ventas.ps1

$ErrorActionPreference = "Stop"
$url = "https://pancho-sushi-gessel.odoo.com/jsonrpc"
$db  = "pancho-sushi-gessel"
$uid = 2
# En GitHub la clave llega como ODOO_API_KEY; en Windows está en la variable 0000_API_KEY.
$key = $env:ODOO_API_KEY
if (-not $key) { $key = [Environment]::GetEnvironmentVariable("0000_API_KEY", "Process") }
if (-not $key) { $key = [Environment]::GetEnvironmentVariable("0000_API_KEY", "Machine") }
if (-not $key) { $key = [Environment]::GetEnvironmentVariable("0000_API_KEY", "User") }
if (-not $key) { throw "No encuentro la clave de Odoo (ODOO_API_KEY o 0000_API_KEY)" }
$key = $key.Trim()  # por si al pegarla quedó un espacio o un salto de línea

function Invoke-Odoo($model, $method, $argsList, $kw = @{}) {
  $body = @{ jsonrpc = "2.0"; method = "call"; id = 1; params = @{ service = "object"; method = "execute_kw"; args = @($db, $uid, $key, $model, $method, $argsList, $kw) } } | ConvertTo-Json -Depth 20 -Compress
  $r = Invoke-RestMethod -Uri $url -Method Post -ContentType "application/json; charset=utf-8" -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 120
  if ($r.error) { throw ($r.error.data.message) }
  return $r.result
}

function Convert-Fecha($utc) {
  # "2026-12-02 21:15:00" (UTC) -> hora de Argentina
  $d = [datetime]::ParseExact($utc, "yyyy-MM-dd HH:mm:ss", [Globalization.CultureInfo]::InvariantCulture).AddHours(-3)
  return $d
}

$desde = (Get-Date).ToUniversalTime().AddDays(-400).ToString("yyyy-MM-dd 00:00:00")
$dominio = @(@("state", "in", @("paid", "done")), @("date_order", ">=", $desde))

$pedidos = @(Invoke-Odoo "pos.order" "search_read" @(, $dominio) @{ fields = @("name", "date_order", "config_id", "amount_total", "margin", "employee_id", "state"); order = "date_order asc" })
$ids = @($pedidos | ForEach-Object { $_.id })

$infoPedido = @{}
$filasPedidos = New-Object System.Collections.ArrayList
foreach ($p in $pedidos) {
  $d = Convert-Fecha $p.date_order
  $local = if ($p.config_id) { $p.config_id[1] } else { "" }
  $cajero = if ($p.employee_id) { $p.employee_id[1] } else { "" }
  $info = @{ fecha = $d.ToString("yyyy-MM-dd"); hora = $d.Hour; local = $local }
  $infoPedido[[string]$p.id] = $info
  [void]$filasPedidos.Add([ordered]@{
    pedido = $p.name; fecha = $info.fecha; hora = $d.Hour; local = $local; cajero = $cajero
    total = [double]$p.amount_total; margen = [double]$p.margin
  })
}

$filasLineas = New-Object System.Collections.ArrayList
$filasPagos = New-Object System.Collections.ArrayList
if ($ids.Count -gt 0) {
  $lineas = @(Invoke-Odoo "pos.order.line" "search_read" @(, @(, @("order_id", "in", $ids))) @{ fields = @("order_id", "product_id", "full_product_name", "qty", "price_subtotal_incl", "total_cost") })
  # Categoría del Punto de Venta de cada producto (por ejemplo "Pancho Sushi", "Bebidas", "Combos")
  $nombresCateg = @{}
  foreach ($c in @(Invoke-Odoo "pos.category" "search_read" @(, @()) @{ fields = @("name") })) { $nombresCateg[[string]$c.id] = $c.name }
  $idsProd = @($lineas | Where-Object { $_.product_id } | ForEach-Object { $_.product_id[0] } | Sort-Object -Unique)
  $categProd = @{}
  if ($idsProd.Count -gt 0) {
    foreach ($pr in @(Invoke-Odoo "product.product" "search_read" @(, @(, @("id", "in", $idsProd))) @{ fields = @("pos_categ_ids"); context = @{ active_test = $false } })) {
      $categProd[[string]$pr.id] = (@($pr.pos_categ_ids) | ForEach-Object { $nombresCateg[[string]$_] }) -join ", "
    }
  }
  foreach ($l in $lineas) {
    $info = $infoPedido[[string]$l.order_id[0]]
    $prod = if ($l.product_id) { $l.product_id[1] } else { $l.full_product_name }
    [void]$filasLineas.Add([ordered]@{
      pedido = $l.order_id[1]; fecha = $info.fecha; hora = $info.hora; local = $info.local; producto = $prod
      categoria = if ($l.product_id) { [string]$categProd[[string]$l.product_id[0]] } else { "" }
      cantidad = [double]$l.qty; total = [double]$l.price_subtotal_incl; costo = [double]$l.total_cost
    })
  }
  $pagos = @(Invoke-Odoo "pos.payment" "search_read" @(, @(, @("pos_order_id", "in", $ids))) @{ fields = @("pos_order_id", "payment_method_id", "amount") })
  foreach ($g in $pagos) {
    $info = $infoPedido[[string]$g.pos_order_id[0]]
    [void]$filasPagos.Add([ordered]@{
      pedido = $g.pos_order_id[1]; fecha = $info.fecha; local = $info.local
      medio = $g.payment_method_id[1]; monto = [double]$g.amount
    })
  }
}

$salida = Join-Path $PSScriptRoot "datos"
New-Item -ItemType Directory -Force $salida | Out-Null
$codigo = [IO.File]::ReadAllText($MyInvocation.MyCommand.Path)
$ahora = (Get-Date).ToUniversalTime().AddHours(-3).ToString("yyyy-MM-dd HH:mm")
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Save-Archivo($nombre, $filas, $modelo) {
  $doc = [ordered]@{
    rows = @($filas)
    meta = @(
      [ordered]@{ label = "Origen"; value = "Odoo pancho-sushi-gessel, modelo $modelo (pedidos pagados o contabilizados, últimos 400 días)" },
      [ordered]@{ label = "Exportado (hora Argentina)"; value = $ahora },
      [ordered]@{ label = "exportar-ventas.ps1"; value = $codigo; type = "code"; lang = "powershell" }
    )
  }
  [IO.File]::WriteAllText((Join-Path $salida $nombre), ($doc | ConvertTo-Json -Depth 6 -Compress), $utf8)
}
Save-Archivo "pedidos.json" $filasPedidos "pos.order"
Save-Archivo "lineas.json" $filasLineas "pos.order.line"
Save-Archivo "pagos.json" $filasPagos "pos.payment"
"Listo: $($filasPedidos.Count) pedidos, $($filasLineas.Count) líneas, $($filasPagos.Count) pagos ($ahora)"
