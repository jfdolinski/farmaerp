# Gera o instalador do Suri Impressão (servidor de impressão da loja) para Windows.
# Uso (em apps/print_server):
#   powershell -ExecutionPolicy Bypass -File tool/build-installer.ps1 -Version 1.2.3 `
#     -ApiUrl https://farmaerp-hom-api.b6nhiy.easypanel.host -AppEnv homologation
# Resultado: build\installer\Suri-Impressao-Setup-1.2.3.exe
# Precisa do Inno Setup 6 (ISCC.exe). No CI do GitHub (windows-latest) ele já vem instalado.
param(
  [Parameter(Mandatory = $true)][string]$Version,
  [Parameter(Mandatory = $true)][string]$ApiUrl,
  [ValidateSet('development', 'homologation', 'production')][string]$AppEnv = 'homologation'
)
$ErrorActionPreference = 'Stop'

if ($Version -notmatch '^\d{1,4}\.\d{1,4}\.\d{1,4}$') { throw "Versão inválida: use 1.2.3 (recebido: $Version)." }
if ($AppEnv -ne 'development' -and $ApiUrl -notmatch '^https://') { throw 'Fora do desenvolvimento, a API precisa ser HTTPS.' }

$root = Split-Path $PSScriptRoot -Parent
$iscc = @(
  (Get-Command ISCC.exe -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source),
  "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
  "$env:ProgramFiles\Inno Setup 6\ISCC.exe",
  "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe"
) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
if (-not $iscc) { throw 'Inno Setup 6 não encontrado (ISCC.exe). Instale pelo site oficial: https://jrsoftware.org/isdl.php' }

Push-Location $root
try {
  $parts = $Version.Split('.') | ForEach-Object { [int]$_ }
  $buildNumber = $parts[0] * 1000000 + $parts[1] * 1000 + $parts[2]
  $defines = @(
    "--dart-define=APP_VERSION=$Version",
    "--dart-define=API_URL=$ApiUrl",
    "--dart-define=APP_ENV=$AppEnv"
  )
  flutter pub get
  if ($LASTEXITCODE -ne 0) { throw 'Falha ao baixar as dependências.' }
  flutter build windows --release --build-name $Version --build-number $buildNumber @defines
  if ($LASTEXITCODE -ne 0) { throw 'Falha no build do Windows.' }

  $source = Join-Path $root 'build\windows\x64\runner\Release'

  # Bibliotecas do Visual C++ (msvcp140, vcruntime140...) ao lado do executável: num Windows que
  # nunca teve o Visual C++ Redistributable instalado, o app nem chega a abrir sem elas. Vão junto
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
    if (-not (Test-Path (Join-Path $source $dll))) { throw "Faltou $dll na pasta do app." }
  }
  Write-Host "Bibliotecas do Visual C++: $($crt.FullName)"
  $output = Join-Path $root 'build\installer'
  New-Item -ItemType Directory -Force $output | Out-Null
  & $iscc "/DAppVersion=$Version" "/DSourceDir=$source" "/DOutputDir=$output" (Join-Path $root 'installer\suri-impressao.iss')
  if ($LASTEXITCODE -ne 0) { throw 'Falha ao gerar o instalador.' }
  Write-Host "Instalador: $(Join-Path $output "Suri-Impressao-Setup-$Version.exe")"
} finally {
  Pop-Location
}
