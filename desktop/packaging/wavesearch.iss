; Per-user installer, so no administrator rights are needed.
; ISCC /DVersion=1.2.3 /DSource=<deployed app> /DOutput=<folder> /DName=<file name>
[Setup]
AppId={{7B0C1D52-6C1B-4B0C-9A65-6E1C2B7D8F31}
AppName=WaveSearch
AppVersion={#Version}
AppVerName=WaveSearch {#Version}
AppPublisher=WaveSearch
AppPublisherURL=https://github.com/43curious/wavesearch
DefaultDirName={autopf}\WaveSearch
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763
OutputDir={#Output}
OutputBaseFilename={#Name}
SetupIconFile=wavesearch.ico
UninstallDisplayIcon={app}\bin\WaveSearch.exe
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
CloseApplications=yes

[Languages]
Name: "en"; MessagesFile: "compiler:Default.isl"
Name: "es"; MessagesFile: "compiler:Languages\Spanish.isl"

[InstallDelete]
; Old Qt plugins must not survive an update.
Type: filesandordirs; Name: "{app}\bin"
Type: filesandordirs; Name: "{app}\plugins"
Type: filesandordirs; Name: "{app}\qml"

[Files]
Source: "{#Source}\*"; DestDir: "{app}"; Flags: recursesubdirs ignoreversion

[Icons]
Name: "{autoprograms}\WaveSearch"; Filename: "{app}\bin\WaveSearch.exe"

[Run]
Filename: "{app}\bin\WaveSearch.exe"; Description: "{cm:LaunchProgram,WaveSearch}"; Flags: nowait postinstall skipifsilent
