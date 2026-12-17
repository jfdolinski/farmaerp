# Gera o instalador do Suri PDV para Windows.
# Uso (em apps/pdv):
#   powershell -ExecutionPolicy Bypass -File tool/build-installer.ps1 -Version 1.2.3 `
#     -ApiUrl https://farmaerp-hom-api.b6nhiy.easypanel.host -AppEnv homologation
# Resultado: build\installer\Suri-PDV-Setup-1.2.3.exe
# Precisa do Inno Setup 6 (ISCC.exe). No CI do GitHub (windows-latest) ele já vem instalado.
param(
  [Parameter(Mandatory = $true)][string]$Version,
  [Parameter(Mandatory = $true)][string]$ApiUrl,
  [ValidateSet('development', 'homologation', 'production')][string]$AppEnv = 'homologation',
  # Chaves públicas de assinatura, separadas por vírgula. Sem valor, valem as do código (teste e
  # homologação). Em produção é obrigatória: a chave de produção é outra.
  [string]$UpdateKeys = ''
)
$ErrorActionPreference = 'Stop'

if ($Version -notmatch '^\d{1,4}\.\d{1,4}\.\d{1,4}$') { throw "Versão inválida: use 1.2.3 (recebido: $Version)." }
if ($AppEnv -ne 'development' -and $ApiUrl -notmatch '^https://') { throw 'Fora do desenvolvimento, a API precisa ser HTTPS.' }

$root = Split-Path $PSScriptRoot -Parent

# Produção tem chave de assinatura própria: sem ela o PDV de produção aceitaria versão assinada
# para a homologação. As chaves informadas precisam estar em "production" de update-keys.json e
# nenhuma pode ser uma das de homologação ("keys").
if ($AppEnv -eq 'production') {
  $given = @($UpdateKeys.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  if ($given.Count -eq 0) { throw 'Instalador de produção precisa da chave pública de produção: informe -UpdateKeys.' }
  $keyFile = Get-Content (Join-Path $root '..\..\scripts\release\update-keys.json') -Raw | ConvertFrom-Json
  foreach ($key in $given) {
    if (@($keyFile.keys) -contains $key) { throw 'A chave informada é a da homologação: a produção usa outro par de chaves.' }
    if (@($keyFile.production) -notcontains $key) { throw 'A chave informada não está em "production" de scripts/release/update-keys.json.' }
  }
}
$iscc = @(
  (Get-Command ISCC.exe -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source),
  "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
  "$env:ProgramFiles\Inno Setup 6\ISCC.exe",
  "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe"
) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
if (-not $iscc) { throw 'Inno Setup 6 não encontrado (ISCC.exe). Instale pelo site oficial: https://jrsoftware.org/isdl.php' }

Push-Location $root
try {
  & powershell -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'fetch_onnxruntime.ps1')
  if ($LASTEXITCODE -ne 0) { throw 'Falha ao preparar o ONNX Runtime.' }

  $parts = $Version.Split('.') | ForEach-Object { [int]$_ }
  $buildNumber = $parts[0] * 1000000 + $parts[1] * 1000 + $parts[2]
  $defines = @(
    "--dart-define=APP_VERSION=$Version",
    "--dart-define=API_URL=$ApiUrl",
    "--dart-define=APP_ENV=$AppEnv"
  )
  if ($UpdateKeys) { $defines += "--dart-define=UPDATE_PUBLIC_KEYS=$UpdateKeys" }
  flutter build windows --release --build-name $Version --build-number $buildNumber @defines
  if ($LASTEXITCODE -ne 0) { throw 'Falha no build do Windows.' }

  $source = Join-Path $root 'build\windows\x64\runner\Release'

  # Bibliotecas do Visual C++ (msvcp140, vcruntime140...) ao lado do executável: num Windows que
  # nunca teve o Visual C++ Redistributable instalado, o PDV nem chega a abrir sem elas. Vão junto
  # porque o instalador é por usuário, sem administrador, e não pode instalar o pacote da Microsoft.
  $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
  if (-not (Test-Path $vswhere)) { throw 'vswhere.exe não encontrado: instale o Visual Studio com o C++ para desktop.' }
  $vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
  if (-not $vs) { throw 'Visual Studio com as ferramentas de C++ não encontrado.' }
  $crt = Get-ChildItem (Join-Path $vs 'VC\Redist\MSVC') -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^\d+\.\d+\.\d+$' } |
    Sort-Object { [version]$_.Name } -Descending |
    ForEach-Object { Get-ChildItem (Join-Path $_.FullName 'x64') -Directory -Filter 'Microsoft.VC*.CRT' -ErrorAction SilentlyContinue } |
    Select-Object -First 1
  if (-not $crt) { throw 'Bibliotecas do Visual C++ (VC\Redist\MSVC\...\x64\Microsoft.VC*.CRT) não encontradas.' }
  Copy-Item (Join-Path $crt.FullName '*.dll') $source -Force
  foreach ($dll in 'msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll') {
    if (-not (Test-Path (Join-Path $source $dll))) { throw "Faltou $dll na pasta do PDV." }
  }
  Write-Host "Bibliotecas do Visual C++: $($crt.FullName)"
  $output = Join-Path $root 'build\installer'
  New-Item -ItemType Directory -Force $output | Out-Null
  & $iscc "/DAppVersion=$Version" "/DSourceDir=$source" "/DOutputDir=$output" (Join-Path $root 'installer\farmaerp-pdv.iss')
  if ($LASTEXITCODE -ne 0) { throw 'Falha ao gerar o instalador.' }
  Write-Host "Instalador: $(Join-Path $output "Suri-PDV-Setup-$Version.exe")"
} finally {
  Pop-Location
}
