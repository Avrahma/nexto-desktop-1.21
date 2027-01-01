; Nexto Windows 安装包脚本（Inno Setup）
#define MyAppName "Nexto"
#define MyAppVersion "1.21.11"
#define MyAppExeName "Nexto.exe"
#define MyCoreExeName "NextoCore.exe"
#define MyHelperExeName "NextoHelperService.exe"
#define MyHelperServiceName "NextoHelperService"

[Setup]
AppId={{6F1B2C7A-9D34-4E58-9C21-7A5E3B8D4F10}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppName}
DefaultDirName={autopf}\{#MyAppName}
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
OutputDir=..\dist
OutputBaseFilename=Nexto-{#MyAppVersion}-windows-amd64-setup
Compression=lzma
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
UninstallDisplayIcon={app}\{#MyAppExeName}
SetupIconFile=runner\resources\app_icon.ico
PrivilegesRequired=admin
; 覆盖安装时由 [Code] 的 PrepareToInstall 主动停服务并强杀进程，
; 不再依赖 Restart Manager（旧版后台进程/服务占用文件时会报“错误代码 5”）。
CloseApplications=no

[Languages]
Name: "chinesesimplified"; MessagesFile: "ChineseSimplified.isl"

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式"; GroupDescription: "附加任务:"

[Files]
Source: "..\build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs restartreplace

[Icons]
Name: "{autoprograms}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "启动 {#MyAppName}"; Flags: nowait postinstall skipifsilent

[UninstallDelete]
; 完整卸载：连同用户数据目录一并删除，避免重装后自动恢复上次登录态。
; path_provider 在 Windows 上返回 %APPDATA%\<CompanyName>\<ProductName>。
Type: filesandordirs; Name: "{userappdata}\com.appshub\{#MyAppName}"
Type: filesandordirs; Name: "{localappdata}\com.appshub\{#MyAppName}"
Type: filesandordirs; Name: "{userappdata}\{#MyAppName}"
Type: filesandordirs; Name: "{localappdata}\{#MyAppName}"
Type: filesandordirs; Name: "{userappdata}\com.appshub.bettbox"
Type: filesandordirs; Name: "{localappdata}\com.appshub.bettbox"
Type: filesandordirs; Name: "{userappdata}\com.appshub\Bettbox"
Type: filesandordirs; Name: "{localappdata}\com.appshub\Bettbox"
Type: filesandordirs; Name: "{tmp}\{#MyAppName}"

[Code]
procedure KillProcessByName(const FileName: String);
var
  ResultCode: Integer;
begin
  Exec(ExpandConstant('{sys}\taskkill.exe'), '/F /T /IM "' + FileName + '"', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
end;

{ 判断进程是否仍在运行：tasklist 过滤后交给 find 匹配进程名，
  找到返回 0、未找到返回 1，直接用退出码判断，避免解析本地化输出。 }
function IsProcessRunning(const FileName: String): Boolean;
var
  ResultCode: Integer;
begin
  Exec(ExpandConstant('{cmd}'), '/C tasklist /FI "IMAGENAME eq ' + FileName + '" /NH | find /I "' + FileName + '" >NUL', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  Result := (ResultCode = 0);
end;

{ 停后台服务并强杀主程序/核心/助手进程，轮询等待句柄释放。
  进程已退出则立即返回，不再固定等待，避免安装/卸载卡顿。 }
procedure StopAndKillAll;
var
  ResultCode: Integer;
  I: Integer;
begin
  Exec('sc', 'stop {#MyHelperServiceName}', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);

  KillProcessByName('{#MyAppExeName}');
  KillProcessByName('{#MyCoreExeName}');
  KillProcessByName('{#MyHelperExeName}');

  { 最多等 3 秒（20 × 150ms），三个进程都退出就提前结束 }
  for I := 1 to 20 do
  begin
    if (not IsProcessRunning('{#MyAppExeName}')) and
       (not IsProcessRunning('{#MyCoreExeName}')) and
       (not IsProcessRunning('{#MyHelperExeName}')) then
      Break;
    Sleep(150);
  end;
end;

{ 覆盖安装前：停后台服务并强杀主程序/核心/助手进程，等待文件句柄释放。
  旧版本后台进程或服务占用 exe 时，直接覆盖会报“尝试替换文件时出错，错误代码 5”。 }
function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  Result := '';
  NeedsRestart := False;
  StopAndKillAll;
end;

function GenerateAuthKey: String;
var
  i: Integer;
  HexChars: String;
begin
  HexChars := '0123456789abcdef';
  Result := '';
  for i := 1 to 64 do
  begin
    Result := Result + Copy(HexChars, Random(16) + 1, 1);
  end;
end;

procedure RegisterHelperService;
var
  ResultCode: Integer;
  HelperPath: String;
  ServiceName: String;
  PipeName: String;
  AuthKey: String;
  ExistingEnv: String;
  EnvData: String;
  P: Integer;
begin
  ServiceName := '{#MyHelperServiceName}';
  PipeName := '\\.\pipe\Nexto.Helper';
  HelperPath := ExpandConstant('{app}\{#MyHelperExeName}');

  Exec('sc', 'stop ' + ServiceName, '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  Exec('sc', 'config ' + ServiceName + ' binPath= "' + HelperPath + '" start= auto', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  if ResultCode <> 0 then
  begin
    Exec('sc', 'create ' + ServiceName + ' binPath= "' + HelperPath + '" start= auto', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  end;

  AuthKey := '';
  if RegQueryMultiStringValue(HKEY_LOCAL_MACHINE, 'SYSTEM\CurrentControlSet\Services\' + ServiceName, 'Environment', ExistingEnv) then
  begin
    P := Pos('HELPER_AUTH_KEY=', ExistingEnv);
    if P > 0 then
    begin
      AuthKey := Copy(ExistingEnv, P + Length('HELPER_AUTH_KEY='), 64);
    end;
  end;

  if Length(AuthKey) <> 64 then
  begin
    AuthKey := GenerateAuthKey;
  end;

  EnvData := 'HELPER_AUTH_KEY=' + AuthKey + #0 +
             'HELPER_SERVICE_NAME=' + ServiceName + #0 +
             'HELPER_PIPE_NAME=' + PipeName;

  RegWriteMultiStringValue(HKEY_LOCAL_MACHINE, 'SYSTEM\CurrentControlSet\Services\' + ServiceName, 'Environment', EnvData);

  Exec('sc', 'start ' + ServiceName, '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
end;

procedure UnregisterHelperService;
var
  ResultCode: Integer;
  ServiceName: String;
begin
  ServiceName := '{#MyHelperServiceName}';
  Exec('sc', 'stop ' + ServiceName, '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  Exec('sc', 'delete ' + ServiceName, '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
end;

function CoreFirewallRuleArgs: String;
begin
  Result := 'name="{#MyAppName} Core" program="' + ExpandConstant('{app}\{#MyCoreExeName}') + '"';
end;

procedure UnregisterCoreFirewallRule;
var
  ResultCode: Integer;
begin
  Exec('netsh', 'advfirewall firewall delete rule ' + CoreFirewallRuleArgs, '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
end;

procedure RegisterCoreFirewallRule;
var
  ResultCode: Integer;
begin
  UnregisterCoreFirewallRule;
  Exec('netsh', 'advfirewall firewall add rule ' + CoreFirewallRuleArgs + ' dir=in action=allow enable=yes profile=any', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssPostInstall then
  begin
    RegisterHelperService;
    RegisterCoreFirewallRule;
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  ResultCode: Integer;
begin
  if CurUninstallStep = usUninstall then
  begin
    { 必须在删文件之前停服务、杀进程：旧逻辑放在 usPostUninstall，
      文件删除时 exe 仍被占用，导致安装目录残留、卸载后还能打开。 }
    StopAndKillAll;
    UnregisterHelperService;
    UnregisterCoreFirewallRule;

    { 清理开机自启计划任务（AutoLaunch 在 Windows 上通过 schtasks 注册） }
    Exec('schtasks', '/Delete /TN "{#MyAppName}" /F', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
    Exec('schtasks', '/Delete /TN "{#MyAppName} Portable" /F', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);

    { 清理注册表：应用配置、自启项、窗口状态等 }
    RegDeleteKeyIncludingSubkeys(HKCU, 'Software\com.appshub\{#MyAppName}');
    RegDeleteKeyIncludingSubkeys(HKCU, 'Software\com.appshub.bettbox');
    RegDeleteKeyIncludingSubkeys(HKCU, 'Software\com.appshub\Bettbox');
    RegDeleteKeyIncludingSubkeys(HKCU, 'Software\{#MyAppName}');
    RegDeleteKeyIncludingSubkeys(HKLM, 'Software\com.appshub\{#MyAppName}');
  end;

  if CurUninstallStep = usPostUninstall then
  begin
    { 兜底清空安装目录：配置、日志、以及未被卸载程序删除的残留文件 }
    DelTree(ExpandConstant('{app}'), True, True, True);

    { 兜底清空用户数据目录（[UninstallDelete] 已声明，此处防止进程占用导致漏删） }
    DelTree(ExpandConstant('{userappdata}\com.appshub\{#MyAppName}'), True, True, True);
    DelTree(ExpandConstant('{localappdata}\com.appshub\{#MyAppName}'), True, True, True);
    DelTree(ExpandConstant('{userappdata}\{#MyAppName}'), True, True, True);
    DelTree(ExpandConstant('{localappdata}\{#MyAppName}'), True, True, True);
    DelTree(ExpandConstant('{userappdata}\com.appshub.bettbox'), True, True, True);
    DelTree(ExpandConstant('{localappdata}\com.appshub.bettbox'), True, True, True);
    DelTree(ExpandConstant('{userappdata}\com.appshub\Bettbox'), True, True, True);
    DelTree(ExpandConstant('{localappdata}\com.appshub\Bettbox'), True, True, True);
    { 父目录为空时一并移除 }
    RemoveDir(ExpandConstant('{userappdata}\com.appshub'));
    RemoveDir(ExpandConstant('{localappdata}\com.appshub'));
  end;
end;