; Instalador do Suri Impressão para Windows (Inno Setup 6): o servidor de impressão da loja.
; Gerado por tool/build-installer.ps1, que passa a versão e as pastas:
;   ISCC /DAppVersion=1.2.3 /DSourceDir=...\Release /DOutputDir=...\installer suri-impressao.iss
;
; - Instala por usuário (%LOCALAPPDATA%\Programs\Suri Impressao), sem pedir administrador: é o que
;   permite a atualização automática silenciosa.
; - Abre junto com o Windows, só no ícone perto do relógio (o app também liga e desliga isso).
; - Na primeira vez que o app abre, o Windows pergunta se libera a rede para ele: é preciso
;   permitir na rede privada, senão os PDVs não o encontram.
; - Os dados (impressoras escolhidas, PDVs pareados) ficam em %APPDATA% e não são apagados na
;   desinstalação nem na atualização.

#ifndef AppVersion
  #error Informe a versão: /DAppVersion=1.2.3
#endif
#ifndef SourceDir
  #error Informe a pasta do build: /DSourceDir=...
#endif
#ifndef OutputDir
  #define OutputDir "..\build\installer"
#endif

[Setup]
; Identificador fixo: nunca mude, é o que faz a nova versão substituir a anterior.
AppId={{BECEF738-92CA-489F-B3EB-B06DD3B4F168}
AppName=Suri Impressão
AppVersion={#AppVersion}
AppVerName=Suri Impressão {#AppVersion}
AppPublisher=Suri
VersionInfoVersion={#AppVersion}
DefaultDirName={localappdata}\Programs\Suri Impressao
DefaultGroupName=Suri Impressão
PrivilegesRequired=lowest
DisableDirPage=yes
DisableProgramGroupPage=yes
DisableReadyPage=yes
DisableWelcomePage=no
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir={#OutputDir}
OutputBaseFilename=Suri-Impressao-Setup-{#AppVersion}
SetupIconFile=..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\print_server.exe
UninstallDisplayName=Suri Impressão
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
; Fecha o app aberto (inclusive só no ícone) antes de trocar os arquivos.
CloseApplications=force
RestartApplications=no

[Languages]
Name: "ptbr"; MessagesFile: "compiler:Languages\BrazilianPortuguese.isl"

[Tasks]
Name: "desktopicon"; Description: "Criar um atalho na área de trabalho"; GroupDescription: "Atalhos:"
Name: "autostart"; Description: "Abrir junto com o Windows (recomendado: os PDVs só imprimem com ele aberto)"; GroupDescription: "Ao ligar o computador:"

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\Suri Impressão"; Filename: "{app}\print_server.exe"; Comment: "Compartilha as impressoras com os PDVs"
Name: "{userdesktop}\Suri Impressão"; Filename: "{app}\print_server.exe"; Comment: "Compartilha as impressoras com os PDVs"; Tasks: desktopicon

[Registry]
; O mesmo valor que o app grava em "Abrir junto com o Windows". Só na instalação com janela: a
; atualização silenciosa não religa o que a pessoa desligou no app.
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "Suri Impressao"; ValueData: """{app}\print_server.exe"" --minimizado"; Tasks: autostart; Flags: uninsdeletevalue; Check: not WizardSilent

[Run]
; Na instalação normal, abre com a janela; na atualização silenciosa, volta só no ícone.
Filename: "{app}\print_server.exe"; Description: "Abrir o Suri Impressão"; Flags: nowait postinstall skipifsilent
Filename: "{app}\print_server.exe"; Parameters: "--minimizado"; Flags: nowait; Check: WizardSilent

[UninstallRun]
; Para o app antes de apagar os arquivos.
Filename: "{sys}\taskkill.exe"; Parameters: "/F /IM print_server.exe"; Flags: runhidden; RunOnceId: "StopSuriImpressao"
