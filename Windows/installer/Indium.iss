; The installer for Windows (Inno Setup 7): package.ps1 calls ISCC with /DVersion, /DCpu (x64 or arm64), /DProgram (the folder that is packed)
; and /DOut. It installs for the user who starts it, without an administrator.
;
; What is registered (all of it under HKEY_CURRENT_USER, and gone with the program): the program among those a user can choose for the
; links and files below. "indium:" is its own. The others may be another program's already: Windows asks the user then, and an installer may
; not answer in their place.

[Setup]
AppId={{58A62164-3CCA-4788-AB7C-A3757885AF80}
AppName=Indium
AppVersion={#Version}
AppVerName=Indium {#Version}
VersionInfoVersion={#Version}
DefaultDirName={autopf}\Indium
PrivilegesRequired=lowest
DisableProgramGroupPage=yes
DisableDirPage=auto
DisableReadyPage=yes
#if Cpu == "arm64"
ArchitecturesAllowed=arm64
ArchitecturesInstallIn64BitMode=arm64
#else
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
#endif
MinVersion=10.0.17763
OutputDir={#Out}
OutputBaseFilename=Indium-{#Version}-windows-{#Cpu}-setup
SetupIconFile=..\..\Desktop\Core\Windows\Indium.ico
UninstallDisplayIcon={app}\Indium.exe
WizardStyle=modern dynamic
; It takes the system's language, and asks only when it does not speak it.
ShowLanguageDialog=auto
Compression=lzma2/max
SolidCompression=yes
; The program holds it as long as it runs (CIndiumDesktop/windows.c, indium_first).
AppMutex=Indium.app
ChangesAssociations=yes

[Languages]
Name: "en"; MessagesFile: "compiler:Default.isl"
Name: "zh_hant"; MessagesFile: "compiler:Languages\ChineseTraditional.isl"
Name: "zh_hans"; MessagesFile: "compiler:Languages\ChineseSimplified.isl"
Name: "ja"; MessagesFile: "compiler:Languages\Japanese.isl"
Name: "ko"; MessagesFile: "compiler:Languages\Korean.isl"
Name: "de"; MessagesFile: "compiler:Languages\German.isl"
Name: "es"; MessagesFile: "compiler:Languages\Spanish.isl"
Name: "fr"; MessagesFile: "compiler:Languages\French.isl"
Name: "it"; MessagesFile: "compiler:Languages\Italian.isl"
Name: "pt_br"; MessagesFile: "compiler:Languages\BrazilianPortuguese.isl"
Name: "ru"; MessagesFile: "compiler:Languages\Russian.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; Flags: unchecked

[InstallDelete]
; What an older version had and this one has not.
Type: filesandordirs; Name: "{app}\app"
Type: filesandordirs; Name: "{app}\runtime"

[Files]
Source: "{#Program}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[UninstallDelete]
; Microsoft's runtime, which the program got by itself, or the user for it (../starter/Indium.c).
Type: files; Name: "{app}\vcruntime140.dll*"
Type: files; Name: "{app}\vcruntime140_1.dll*"
Type: files; Name: "{app}\msvcp140.dll*"
Type: files; Name: "{app}\Microsoft.VC.*.vsix"

[Icons]
Name: "{autoprograms}\Indium"; Filename: "{app}\Indium.exe"
Name: "{autodesktop}\Indium"; Filename: "{app}\Indium.exe"; Tasks: desktopicon

[Registry]
; What it can open, for the system's settings ("Default apps").
; (Taken away from the last to the first.)
Root: HKA; Subkey: "Software\Indium"; Flags: uninsdeletekeyifempty
Root: HKA; Subkey: "Software\Indium\Capabilities"; ValueType: string; ValueName: "ApplicationName"; ValueData: "Indium"; Flags: uninsdeletekey
Root: HKA; Subkey: "Software\Indium\Capabilities"; ValueType: string; ValueName: "ApplicationIcon"; ValueData: "{app}\Indium.exe,0"
Root: HKA; Subkey: "Software\RegisteredApplications"; ValueType: string; ValueName: "Indium"; ValueData: "Software\Indium\Capabilities"; Flags: uninsdeletevalue
#sub Link
  #define Scheme (I == 0) ? "indium" : (I == 1) ? "magnet" : "ed2k"
Root: HKA; Subkey: "Software\Indium\Capabilities\UrlAssociations"; ValueType: string; ValueName: "{#Scheme}"; ValueData: "Indium.Link"
#endsub
#define I
#for {I = 0; I < 3; I++} Link
#sub File
  #define Ending (I == 0) ? ".torrent" : ".emulecollection"
Root: HKA; Subkey: "Software\Indium\Capabilities\FileAssociations"; ValueType: string; ValueName: "{#Ending}"; ValueData: "Indium.File"
Root: HKA; Subkey: "Software\Classes\{#Ending}\OpenWithProgids"; ValueType: string; ValueName: "Indium.File"; ValueData: ""; Flags: uninsdeletevalue
#endsub
#for {I = 0; I < 2; I++} File
Root: HKA; Subkey: "Software\Classes\Indium.Link"; ValueType: string; ValueName: ""; ValueData: "Indium"; Flags: uninsdeletekey
Root: HKA; Subkey: "Software\Classes\Indium.Link"; ValueType: string; ValueName: "URL Protocol"; ValueData: ""
Root: HKA; Subkey: "Software\Classes\Indium.Link\DefaultIcon"; ValueType: string; ValueName: ""; ValueData: "{app}\Indium.exe,0"
Root: HKA; Subkey: "Software\Classes\Indium.Link\shell\open\command"; ValueType: string; ValueName: ""; ValueData: """{app}\Indium.exe"" ""%1"""
Root: HKA; Subkey: "Software\Classes\Indium.File"; ValueType: string; ValueName: ""; ValueData: "Indium"; Flags: uninsdeletekey
Root: HKA; Subkey: "Software\Classes\Indium.File\DefaultIcon"; ValueType: string; ValueName: ""; ValueData: "{app}\Indium.exe,0"
Root: HKA; Subkey: "Software\Classes\Indium.File\shell\open\command"; ValueType: string; ValueName: ""; ValueData: """{app}\Indium.exe"" ""%1"""
; Windows asks only for kinds of links it has heard of. (What another program wrote there stays as it is.)
Root: HKA; Subkey: "Software\Classes\magnet"; ValueType: string; ValueName: "URL Protocol"; ValueData: ""; Flags: createvalueifdoesntexist
Root: HKA; Subkey: "Software\Classes\ed2k"; ValueType: string; ValueName: "URL Protocol"; ValueData: ""; Flags: createvalueifdoesntexist
; Its own links are nobody else's.
Root: HKA; Subkey: "Software\Classes\indium"; ValueType: string; ValueName: ""; ValueData: "URL:Indium"; Flags: uninsdeletekey
Root: HKA; Subkey: "Software\Classes\indium"; ValueType: string; ValueName: "URL Protocol"; ValueData: ""
Root: HKA; Subkey: "Software\Classes\indium\shell\open\command"; ValueType: string; ValueName: ""; ValueData: """{app}\Indium.exe"" ""%1"""

[Run]
Filename: "{app}\Indium.exe"; Description: "{cm:LaunchProgram,Indium}"; Flags: nowait postinstall skipifsilent

[Code]
{ The kinds of links go too, unless another program opens them. }
procedure Forget(Scheme: String);
begin
  if not RegKeyExists(HKA, 'Software\Classes\' + Scheme + '\shell') then
    RegDeleteKeyIncludingSubkeys(HKA, 'Software\Classes\' + Scheme);
end;

procedure CurUninstallStepChanged(Step: TUninstallStep);
begin
  if Step = usPostUninstall then begin
    Forget('magnet');
    Forget('ed2k');
  end;
end;
