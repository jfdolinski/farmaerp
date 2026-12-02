; Instalador do Suri PDV para Windows (Inno Setup 6).
; Gerado por tool/build-installer.ps1, que passa a versão e as pastas:
;   ISCC /DAppVersion=1.2.3 /DSourceDir=...\Release /DOutputDir=...\installer farmaerp-pdv.iss
;
; - Instala por usuário (%LOCALAPPDATA%\Programs\Suri PDV), sem pedir administrador: é o que
;   permite a atualização automática silenciosa.
; - Guarda uma cópia de si mesmo em {app}\installer: é com ela que o PDV volta para esta versão se a
;   próxima falhar.
; - Os dados do PDV (banco local, chave do terminal) ficam em %APPDATA% e não são apagados na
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
AppId={{220A7BDC-ACA9-471C-BD9E-2A4D20653878}
AppName=Suri PDV
AppVersion={#AppVersion}
AppVerName=Suri PDV {#AppVersion}
AppPublisher=Suri
VersionInfoVersion={#AppVersion}
DefaultDirName={localappdata}\Programs\Suri PDV
DefaultGroupName=Suri PDV
; O produto se chamava FarmaERP: o grupo do menu Iniciar passa a ser o novo (a pasta de instalação
; de quem já tem o PDV continua a mesma, pelo AppId).
UsePreviousGroup=no
PrivilegesRequired=lowest
DisableDirPage=yes
DisableProgramGroupPage=yes
DisableReadyPage=yes
DisableWelcomePage=no
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir={#OutputDir}
OutputBaseFilename=Suri-PDV-Setup-{#AppVersion}
SetupIconFile=..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\farmaerp_pdv.exe
UninstallDisplayName=Suri PDV
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
CloseApplications=yes
RestartApplications=no
; Assinatura do instalador (Authenticode): quando houver certificado, configure o SignTool no CI.
; SignTool=farmaerp

[Languages]
Name: "ptbr"; MessagesFile: "compiler:Languages\BrazilianPortuguese.isl"

[Tasks]
Name: "desktopicon"; Description: "Criar um atalho na área de trabalho"; GroupDescription: "Atalhos:"

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
; Cópia deste instalador, para o PDV voltar a esta versão se a próxima falhar.
Source: "{srcexe}"; DestDir: "{app}\installer"; DestName: "Suri-PDV-Setup.exe"; Flags: external ignoreversion

[InstallDelete]
; Sobras do nome antigo (FarmaERP): atalhos e a cópia do instalador.
Type: files; Name: "{userprograms}\FarmaERP PDV\FarmaERP PDV.lnk"
Type: dirifempty; Name: "{userprograms}\FarmaERP PDV"
Type: files; Name: "{userdesktop}\FarmaERP PDV.lnk"
Type: files; Name: "{app}\installer\FarmaERP-PDV-Setup.exe"

[Icons]
Name: "{group}\Suri PDV"; Filename: "{app}\farmaerp_pdv.exe"
Name: "{userdesktop}\Suri PDV"; Filename: "{app}\farmaerp_pdv.exe"; Tasks: desktopicon

[Run]
; Também roda na instalação silenciosa da atualização: o PDV reabre sozinho.
Filename: "{app}\farmaerp_pdv.exe"; Description: "Abrir o Suri PDV"; Flags: nowait postinstall

[UninstallDelete]
Type: filesandordirs; Name: "{app}\installer"
