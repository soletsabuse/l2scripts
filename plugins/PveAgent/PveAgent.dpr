library PveAgent;

{ PveAgent - the same bridge as Library\PvePanel\winagent.txt, as a plugin DLL.

  Needed only if winagent.txt does not compile in the bot (the script engine without the
  BotList API). Turn the plugin on in ONE window (the bot's Plugins menu): it writes the
  list of all windows into Library\PvePanel\agent.json every second and executes the PvE
  panel's clicks from Library\PvePanel\agent.cmd ("seq|start|hwnd" / "seq|stop|hwnd" -
  start pve.txt in that window / stop its script). It starts NOTHING by itself.

  Build: open this file in Delphi, target Win32 Release, Build; put PveAgent.dll into
  Library\plugins. }

uses
  Windows,
  SysUtils,
  Classes,
  PluginAPI in '..\PluginAPI.pas';

var
  Engine: IL2Control;
  _PluginProc: function(Code: Cardinal; p1, p2, p3: WideString): WideString; stdcall;
  Worker: THandle = 0;
  WorkerId: Cardinal;
  StopFlag: Boolean;
  DoneSeq: string;

function LibDir: string;             // ...\Library\, from the dll in Library\plugins\
var
  Buf: array[0..MAX_PATH] of Char;
begin
  GetModuleFileName(HInstance, Buf, MAX_PATH);
  Result := ExpandFileName(ExtractFilePath(Buf) + '..\');
end;

function JStr(const S: string): string;
var
  i: Integer;
begin
  Result := '"';
  for i := 1 to Length(S) do
    if (S[i] = '"') or (S[i] = '\') then Result := Result + '\' + S[i]
    else if S[i] < ' ' then Result := Result + ' '
    else Result := Result + S[i];
  Result := Result + '"';
end;

function Fld(const S: string; N: Integer): string;
var
  i, k, start: Integer;
begin
  Result := '';
  k := 0;
  start := 1;
  for i := 1 to Length(S) + 1 do
    if (i > Length(S)) or (S[i] = '|') then
    begin
      if k = N then
      begin
        Result := Copy(S, start, i - start);
        Exit;
      end;
      Inc(k);
      start := i + 1;
    end;
end;

function ReadFirstLine(const Path: string): string;
var
  L: TStringList;
  FS: TFileStream;
begin
  Result := '';
  if not FileExists(Path) then Exit;
  L := TStringList.Create;
  try
    try
      FS := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
      try
        L.LoadFromStream(FS);
      finally
        FS.Free;
      end;
      if L.Count > 0 then Result := Trim(L[0]);
    except
    end;
  finally
    L.Free;
  end;
end;

procedure WriteWindows;
var
  L: TStringList;
  FS: TFileStream;
  i: Integer;
  B: IBot;
  S: string;
begin
  S := '{"agent": ' + IntToStr(Engine.GameWindow) + ', "windows": [';
  for i := 0 to Engine.Bot.BotList.Count - 1 do
  begin
    B := Engine.Bot.BotList.Items[i];
    if B = nil then Continue;
    if i > 0 then S := S + ', ';
    S := S + '{"hwnd": ' + IntToStr(B.GameWindow) + ', "nick": ' + JStr(B.UserName) +
      ', "status": ' + IntToStr(Ord(B.Status)) + ', "script": ' + IntToStr(Ord(B.ScriptStatus)) +
      ', "path": ' + JStr(ExtractFileName(B.ScriptPath)) + '}';
  end;
  S := S + ']}';
  L := TStringList.Create;
  try
    L.Add(S);
    try
      FS := TFileStream.Create(LibDir + 'PvePanel\agent.json', fmCreate or fmShareDenyNone);
      try
        L.SaveToStream(FS);
      finally
        FS.Free;
      end;
    except
    end;
  finally
    L.Free;
  end;
end;

procedure RunCmd;
var
  S, Seq, Act: string;
  HW, i: Integer;
  B: IBot;
begin
  S := ReadFirstLine(LibDir + 'PvePanel\agent.cmd');
  if S = '' then Exit;
  Seq := Fld(S, 0);
  if (Seq = '') or (Seq = DoneSeq) then Exit;
  DoneSeq := Seq;
  Act := Fld(S, 1);
  HW := StrToIntDef(Fld(S, 2), 0);
  if HW = 0 then Exit;
  for i := 0 to Engine.Bot.BotList.Count - 1 do
  begin
    B := Engine.Bot.BotList.Items[i];
    if (B = nil) or (Integer(B.GameWindow) <> HW) then Continue;
    if Act = 'start' then
    begin
      Engine.Msg('PveAgent', 'starting pve.txt on ' + B.UserName);
      if B.ScriptLoad(LibDir + 'PvePanel\pve.txt') then B.ScriptRun;
    end
    else if Act = 'stop' then
    begin
      Engine.Msg('PveAgent', 'stopping the script of ' + B.UserName);
      B.ScriptStop;
    end;
    Exit;
  end;
end;

function WorkThread(P: Pointer): Integer;
var
  Waited: Cardinal;
begin
  Result := 0;
  while not StopFlag do
  begin
    try
      if Engine <> nil then
      begin
        WriteWindows;
        RunCmd;
      end;
    except
    end;
    Waited := 0;
    while (Waited < 1000) and not StopFlag do
    begin
      Sleep(100);
      Inc(Waited, 100);
    end;
  end;
end;

function StartPlugin(AppHandle: Cardinal; PProc: Pointer): Cardinal; stdcall;
begin
  @_PluginProc := PProc;
  if Worker = 0 then
  begin
    StopFlag := False;
    DoneSeq := Fld(ReadFirstLine(LibDir + 'PvePanel\agent.cmd'), 0);   // an old command is not executed
    Worker := BeginThread(nil, 0, @WorkThread, nil, 0, WorkerId);
  end;
  Result := 1;
end;

function StopPlugin: Boolean; stdcall;
begin
  StopFlag := True;
  if Worker <> 0 then
  begin
    WaitForSingleObject(Worker, 5000);
    CloseHandle(Worker);
    Worker := 0;
  end;
  Result := True;
end;

procedure ShowPlugin; stdcall;
begin
  if Engine <> nil then
    Engine.Msg('PveAgent', 'the bridge for the PvE panel: ' + LibDir + 'PvePanel\agent.json');
end;

function InitControl(AEngine: IL2Control): THandle; stdcall;
begin
  Engine := AEngine;
  Result := WorkerId;
end;

exports
  StartPlugin,
  StopPlugin,
  ShowPlugin,
  InitControl;

end.
