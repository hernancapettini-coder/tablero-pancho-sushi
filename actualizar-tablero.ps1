# Arma el tablero de ventas de Pancho Sushi. No usa Claude.
# Lo corre GitHub (.github/workflows/actualizar-tablero.yml), que después publica la carpeta sitio en GitHub Pages.
# 1. Saca las ventas de Odoo con exportar-ventas.ps1 (solo lectura).
# 2. Arma la página (sitio\index.html) a partir de plantilla.html, con los datos cifrados con TABLERO_CLAVE.
# Corrido en la computadora solo arma la página: no publica nada.
# El repositorio es público: nunca publicar datos sin cifrar ni mostrar cifras de ventas en los mensajes.
# Las claves NO se guardan en ningún archivo.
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
  $clave = Get-Variable2 "TABLERO_CLAVE"
  if ($clave) { $clave = $clave.Trim() }
  if (-not $clave) { throw "Falta TABLERO_CLAVE: no se arma la página sin contraseña." }
  if ($env:GITHUB_ACTIONS -and $clave.Length -lt 14) { throw "TABLERO_CLAVE es muy corta: usar 14 caracteres o más." }
  $plantilla = [IO.File]::ReadAllText((Join-Path $carpeta "plantilla.html"), [Text.Encoding]::UTF8)
  $ahora = (Get-Date).ToUniversalTime().AddHours(-3).ToString("yyyy-MM-dd HH:mm")
  $json = '{"exportado":"' + $ahora + '","pedidos":' + $partes.pedidos + ',"lineas":' + $partes.lineas + ',"pagos":' + $partes.pagos + '}'

  if ($clave) {
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $salt = New-Object byte[] 16; $rng.GetBytes($salt)
    $iter = 600000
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

  # En GitHub los mensajes son públicos: ahí no se muestran las cantidades.
  if ($env:GITHUB_ACTIONS) { Write-Registro "Página armada" } else { Write-Registro "Página armada en sitio\index.html ($res)" }
} catch {
  Write-Registro ("ERROR: " + $_.Exception.Message)
  exit 1
}
