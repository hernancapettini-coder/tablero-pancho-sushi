# Actualiza el tablero de ventas de Pancho Sushi publicado en Netlify. No usa Claude.
# Lo corre la tarea programada de Windows "Actualizar tablero Pancho Sushi" (cada hora de 12 a 2 h).
# 1. Saca las ventas de Odoo con exportar-ventas.ps1 (solo lectura).
# 2. Arma la página (sitio\index.html) a partir de plantilla.html con los datos adentro.
#    Si existe la variable de Windows TABLERO_CLAVE, los datos van cifrados con esa contraseña.
# 3. Si hubo ventas nuevas, sube la página a Netlify con la clave de la variable NETLIFY_TOKEN.
# Las claves NO se guardan en ningún archivo. Todo queda anotado en registro.log.

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# En Windows el programa se llama powershell; en los servidores de GitHub (Linux), pwsh.
$ps = if ($PSVersionTable.PSEdition -eq "Core") { "pwsh" } else { "powershell" }

# Si falla (por ejemplo, un corte de internet), se reintenta hasta 3 veces con 3 minutos de espera.
if (-not $env:TABLERO_INTENTO) {
  for ($n = 1; $n -le 3; $n++) {
    $env:TABLERO_INTENTO = "$n"
    & $ps -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath
    if ($LASTEXITCODE -eq 0) { exit 0 }
    if ($n -lt 3) { Start-Sleep -Seconds 180 }
  }
  exit 1
}
$carpeta = $PSScriptRoot
$datos = Join-Path $carpeta "datos"
$sitio = Join-Path $carpeta "sitio"
$registro = Join-Path $carpeta "registro.log"
$firmaArchivo = Join-Path $carpeta "ultima-subida.txt"
$sitioArchivo = Join-Path $carpeta "netlify-sitio.txt"
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Write-Registro($texto) {
  $linea = (Get-Date).ToUniversalTime().AddHours(-3).ToString("yyyy-MM-dd HH:mm") + "  " + $texto
  Write-Host $linea
  Add-Content -Path $registro -Value $linea -Encoding UTF8
}
function Get-Variable2($nombre) {
  $v = [Environment]::GetEnvironmentVariable($nombre, "Process")
  if (-not $v) { $v = [Environment]::GetEnvironmentVariable($nombre, "User") }
  if (-not $v) { $v = [Environment]::GetEnvironmentVariable($nombre, "Machine") }
  return $v
}

try {
  # 1. Exportar de Odoo
  $res = & $ps -NoProfile -ExecutionPolicy Bypass -File (Join-Path $carpeta "exportar-ventas.ps1") 2>&1 | Out-String
  if ($LASTEXITCODE -ne 0) { throw "Falló la exportación de Odoo: $res" }
  $res = $res.Trim()

  # 2. Armar la página
  $partes = @{}
  foreach ($n in "pedidos", "lineas", "pagos") {
    $t = [IO.File]::ReadAllText((Join-Path $datos "$n.json"), [Text.Encoding]::UTF8)
    $i = $t.IndexOf('"rows":') + 7
    $partes[$n] = $t.Substring($i, $t.IndexOf(',"meta":') - $i)
  }
  $filas = $partes.pedidos + $partes.lineas + $partes.pagos
  $sha = [Security.Cryptography.SHA256]::Create()
  $clave = Get-Variable2 "TABLERO_CLAVE"
  $plantilla = [IO.File]::ReadAllText((Join-Path $carpeta "plantilla.html"), [Text.Encoding]::UTF8)
  # La firma cambia si hay ventas nuevas, si cambia la contraseña o si cambia el diseño de la página.
  $firma = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($filas + [string]$clave + $plantilla))).Replace("-", "")
  $publicado = Test-Path $sitioArchivo
  if ($publicado -and (Test-Path $firmaArchivo) -and ((Get-Content $firmaArchivo -Raw).Trim() -eq $firma)) {
    Write-Registro "Sin ventas nuevas: no se subió nada ($res)"
    exit 0
  }

  $ahora = (Get-Date).ToUniversalTime().AddHours(-3).ToString("yyyy-MM-dd HH:mm")
  $json = '{"exportado":"' + $ahora + '","pedidos":' + $partes.pedidos + ',"lineas":' + $partes.lineas + ',"pagos":' + $partes.pagos + '}'

  if ($clave) {
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $salt = New-Object byte[] 16; $rng.GetBytes($salt)
    $iter = 200000
    $kdf = New-Object Security.Cryptography.Rfc2898DeriveBytes($clave, $salt, $iter, [Security.Cryptography.HashAlgorithmName]::SHA256)
    $aes = [Security.Cryptography.Aes]::Create()
    $aes.KeySize = 256; $aes.Mode = "CBC"; $aes.Padding = "PKCS7"
    $aes.Key = $kdf.GetBytes(32); $aes.GenerateIV()
    $plano = [Text.Encoding]::UTF8.GetBytes($json)
    $ct = $aes.CreateEncryptor().TransformFinalBlock($plano, 0, $plano.Length)
    $json = '{"cifrado":{"salt":"' + [Convert]::ToBase64String($salt) + '","iv":"' + [Convert]::ToBase64String($aes.IV) + '","ct":"' + [Convert]::ToBase64String($ct) + '","iter":' + $iter + '}}'
  }

  $html =$plantilla.Replace("/*__DATOS__*/null", $json.Replace("</", "<\/"))
  New-Item -ItemType Directory -Force $sitio | Out-Null
  [IO.File]::WriteAllText((Join-Path $sitio "index.html"), $html, $utf8)

  # 3. Subir a Netlify
  $token = Get-Variable2 "NETLIFY_TOKEN"
  if ($token) { $token = $token.Trim() }
  if (-not $token) { Write-Registro "Página armada en sitio\index.html, pero no se subió: falta la variable NETLIFY_TOKEN ($res)"; exit 0 }
  $h = @{ Authorization = "Bearer $token" }
  if (-not $publicado) {
    $nombre = "pancho-sushi-ventas-" + -join ((48..57) + (97..122) | Get-Random -Count 6 | ForEach-Object { [char]$_ })
    $s = Invoke-RestMethod -Method Post -Uri "https://api.netlify.com/api/v1/sites" -Headers $h -ContentType "application/json" -Body ('{"name":"' + $nombre + '"}')
    Set-Content -Path $sitioArchivo -Value ($s.id + "`r`n" + $s.ssl_url) -Encoding ASCII
    Write-Registro "Sitio creado en Netlify: $($s.ssl_url)"
  }
  $idSitio = (Get-Content $sitioArchivo)[0].Trim()
  # Se avisa a Netlify qué archivo va (por su huella SHA1) y después se sube solo si lo pide.
  $bytes = [IO.File]::ReadAllBytes((Join-Path $sitio "index.html"))
  $sha1 = ([BitConverter]::ToString([Security.Cryptography.SHA1]::Create().ComputeHash($bytes))).Replace("-", "").ToLower()
  $d = Invoke-RestMethod -Method Post -Uri "https://api.netlify.com/api/v1/sites/$idSitio/deploys" -Headers $h -ContentType "application/json" -Body ('{"files":{"/index.html":"' + $sha1 + '"}}')
  if (@($d.required) -contains $sha1) {
    Invoke-RestMethod -Method Put -Uri "https://api.netlify.com/api/v1/deploys/$($d.id)/files/index.html" -Headers $h -ContentType "application/octet-stream" -Body $bytes | Out-Null
  }
  Set-Content -Path $firmaArchivo -Value $firma -Encoding ASCII
  Write-Registro "Tablero subido a Netlify (estado: $($d.state)) ($res)"
} catch {
  Write-Registro ("ERROR: " + $_.Exception.Message)
  exit 1
}
