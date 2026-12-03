; Instalador do Suri PDV para Windows (Inno Setup 6).
; Gerado por tool/build-installer.ps1, que passa a versão e as pastas:
;   ISCC /DAppVersion=1.2.3 /DSourceDir=...\Release /DOutputDir=...\installer farmaerp-pdv.iss
;
; - Instala por usuário (%LOCALAPPDATA%\Programs\Suri PDV), sem pedir administrador: é o que
;   permite a atualização automática silenciosa.
; - Guarda uma cópia de si mesmo em {app}\installer: é com ela que o PDV volta para esta versão se a
;   próxima falhar.
; - A cada instalação e a cada atualização, o nome e o ícone dos atalhos são refeitos: os atalhos do
;   menu Iniciar e da área de trabalho são recriados com o nome atual, e o ícone vem de um arquivo
;   com a versão no nome ({app}\icons\suri-pdv-1.2.3.ico). O caminho novo a cada versão é o que
;   impede o Windows de continuar mostrando o desenho antigo que ele guardou.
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
; Avisa o Windows ao terminar, para ele redesenhar os ícones na hora.
ChangesAssociations=yes
; Assinatura do instalador (Authenticode): quando houver certificado, configure o SignTool no CI.
; SignTool=farmaerp

[Languages]
Name: "ptbr"; MessagesFile: "compiler:Languages\BrazilianPortuguese.isl"

[Tasks]
Name: "desktopicon"; Description: "Criar um atalho na área de trabalho"; GroupDescription: "Atalhos:"

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
; Ícone dos atalhos, com a versão no nome (ver o cabeçalho).
Source: "..\windows\runner\resources\app_icon.ico"; DestDir: "{app}\icons"; DestName: "suri-pdv-{#AppVersion}.ico"; Flags: ignoreversion
; Cópia deste instalador, para o PDV voltar a esta versão se a próxima falhar.
Source: "{srcexe}"; DestDir: "{app}\installer"; DestName: "Suri-PDV-Setup.exe"; Flags: external ignoreversion

[InstallDelete]
; Sobras do nome antigo (FarmaERP): atalhos e a cópia do instalador.
Type: files; Name: "{userprograms}\FarmaERP PDV\FarmaERP PDV.lnk"
Type: dirifempty; Name: "{userprograms}\FarmaERP PDV"
Type: files; Name: "{userdesktop}\FarmaERP PDV.lnk"
Type: files; Name: "{app}\installer\FarmaERP-PDV-Setup.exe"
; Ícones das versões anteriores.
Type: files; Name: "{app}\icons\*.ico"

[Icons]
Name: "{group}\Suri PDV"; Filename: "{app}\farmaerp_pdv.exe"; IconFilename: "{app}\icons\suri-pdv-{#AppVersion}.ico"; Comment: "Suri PDV"
; Na área de trabalho: se foi pedido na instalação ou se já havia um atalho do PDV lá (com qualquer nome).
Name: "{userdesktop}\Suri PDV"; Filename: "{app}\farmaerp_pdv.exe"; IconFilename: "{app}\icons\suri-pdv-{#AppVersion}.ico"; Comment: "Suri PDV"; Check: WantsDesktopShortcut

[Run]
; Também roda na instalação silenciosa da atualização: o PDV reabre sozinho.
Filename: "{app}\farmaerp_pdv.exe"; Description: "Abrir o Suri PDV"; Flags: nowait postinstall

[UninstallDelete]
Type: filesandordirs; Name: "{app}\installer"

[Code]
const
  ShortcutName = 'Suri PDV.lnk';

var
  HadDesktopShortcut: Boolean;

{ Atalhos da pasta que abrem o PDV. Com Rename, o que tiver outro nome é apagado (o atalho com o
  nome atual é recriado pela seção [Icons]) e a função diz se havia algum. Sem Rename, só troca o
  ícone e a descrição, sem mexer no arquivo: é o caso dos atalhos fixados na barra de tarefas, que o
  Windows localiza pelo nome do arquivo. Qualquer falha aqui é ignorada: atalho não pode impedir a
  instalação. }
function FixShortcuts(const Folder: String; const Rename: Boolean): Boolean;
var
  FindRec: TFindRec;
  Shell, Link: Variant;
  Exe, Icon, Path: String;
begin
  Result := False;
  Exe := ExpandConstant('{app}\farmaerp_pdv.exe');
  Icon := ExpandConstant('{app}\icons\suri-pdv-{#AppVersion}.ico');
  try
    if not FindFirst(Folder + '\*.lnk', FindRec) then
      Exit;
    try
      Shell := CreateOleObject('WScript.Shell');
      repeat
        Path := Folder + '\' + FindRec.Name;
        try
          Link := Shell.CreateShortcut(Path);
          if CompareText(Link.TargetPath, Exe) = 0 then
          begin
            Result := True;
            if Rename then
            begin
              if CompareText(FindRec.Name, ShortcutName) <> 0 then
                DeleteFile(Path);
            end
            else
            begin
              Link.IconLocation := Icon + ',0';
              Link.Description := 'Suri PDV';
              Link.Save;
            end;
          end;
        except
        end;
      until not FindNext(FindRec);
    finally
      FindClose(FindRec);
    end;
  except
  end;
end;

function WantsDesktopShortcut(): Boolean;
begin
  Result := HadDesktopShortcut or WizardIsTaskSelected('desktopicon');
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssInstall then
    { Antes de copiar os arquivos: atalho do PDV na área de trabalho com nome antigo ou trocado. }
    HadDesktopShortcut := FixShortcuts(ExpandConstant('{userdesktop}'), True)
  else if CurStep = ssPostInstall then
    { Depois de instalar: os fixados na barra de tarefas passam a usar o ícone desta versão. }
    FixShortcuts(ExpandConstant('{userappdata}\Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar'), False);
end;

