library pveagent;

{ PveAgent built with Free Pascal (no Delphi needed) - the bridge between the PvE panel and
  the windows of this Adrenaline. Turn it on in ONE window (the bot's Plugins menu) - the ONLY
  manual step: it writes the list of all windows into Library\PvePanel\agent.json every second
  and executes the panel's clicks from Library\PvePanel\agent.cmd ("seq|start|hwnd" /
  "seq|stop|hwnd"). It starts NOTHING by itself. It does not occupy a script slot: pve.txt can
  run in its window. All host work happens inside the host's OWN callbacks (OnPacket and co,
  throttled to one tick a second) - a private thread poking the Delphi host crashed the process,
  so there is none; the ticks (and so agent.json) flow while the window is in the game.

  The ABI care (the host is 32-bit Delphi, we are FPC):
  - interface calls use the Borland register convention, which FPC's own `register` matches on i386;
  - only the vtable SLOTS of the methods we call are declared; the rest are pads, so the method
    order below must match plugins\PluginAPI.pas exactly;
  - a Delphi `function: string/interface` returns through a hidden var parameter - declared here
    explicitly as `var Res: Pointer`, Res MUST be nil before the call (the host releases the old value);
  - host strings are never freed here (wrong memory manager): read in place, cached, the few
    extra refcounts stay on strings that live for the whole session anyway;
  - strings PASSED to the host are fake literals with refCount = -1: Delphi copies a literal on
    assignment and never frees it, so the host never touches our memory manager.

  Build (Free Pascal 3.2.x, win32): fpc -B -O2 -Twin32 pveagent.lpr -oPveAgent.dll
  Put PveAgent.dll into Library\plugins. }

{$mode delphi}
{$H+}

uses
  Windows, SysUtils, Classes;

// ===================== the host interfaces: pads keep the vtable slots in PluginAPI.pas order =====================

type
  IBotList = interface;

  IBot = interface
  ['{F5E3C797-E244-40F3-BE07-67889BB2836E}']
    procedure Pad01; procedure Pad02; procedure Pad03; procedure Pad04;    // SetAutoAttack..SetAutoEvent
    procedure Pad05; procedure Pad06; procedure Pad07; procedure Pad08;    // SetAutoScript..SetActive
    procedure Pad09; procedure Pad10;                                      // GetAutoScript, GetAutoScriptPath
    procedure GetUserName(var Res: Pointer);                               // 11  function GetUserName: string
    procedure Pad12; procedure Pad13; procedure Pad14; procedure Pad15;    // GetAutoAttack..GetAutoEvent
    function GetGameWindow: LongWord;                                      // 16  function GetGameWindow: HWND
    procedure Pad17; procedure Pad18;                                      // GetGamePath, GetNewName
    procedure iGetBotList(var Res: Pointer);                               // 19  function iGetBotList: IBotList
    procedure Pad20; procedure Pad21; procedure Pad22; procedure Pad23;    // iGetControl, iGetMessages, GetActive, GetConnected
    function GetStatus: Byte;                                              // 24  function GetStatus: TL2Status (byte enum)
    procedure Pad25; procedure Pad26; procedure Pad27; procedure Pad28;    // LoadConfig, SetGameWindow, LoadConfigMain, LoadZoneMain
    procedure Pad29; procedure Pad30; procedure Pad31; procedure Pad32;    // ClearZoneMain, FaceControlMain, ShowMain, ActivateSingle
    procedure Pad33; procedure Pad34; procedure Pad35; procedure Pad36;    // ActivateGroup, ShowBot, ExePath, GETHWID
    procedure Pad37; procedure Pad38; procedure Pad39; procedure Pad40;    // GetScriptHWID, GetHardwareID, GetControl, GetControlByIndex
    procedure Pad41;                                                       // LanguageID
    procedure ScriptRun;                                                   // 42
    procedure ScriptStop;                                                  // 43
    function ScriptStatus: Byte;                                           // 44  TScriptStatus (byte enum)
    function ScriptLoad(Name: Pointer): Boolean;                           // 45  function ScriptLoad(const Name: string): Boolean
    function ScriptReplace(Name: Pointer): Boolean;                        // 46  function ScriptReplace(const Name: string): Boolean
    procedure ScriptPath(var Res: Pointer);                                // 47  function ScriptPath: string
    procedure Pad48; procedure Pad49; procedure Pad50; procedure Pad51;    // StartPlugin..GetPluginStatus
    function MainProc(Proc: Pointer; Parameter: Pointer): Integer;         // 52  MainProc(Proc: TThreadFunc; Parameter: Pointer)
  end;

  IBotList = interface
  ['{D35C3BC7-5C5F-4533-A602-11CDB3A08B2B}']
    procedure iGetBot(Index: Integer; var Res: Pointer);                   // 1  function iGetBot(Index): IBot
    function GetCount: Integer;                                            // 2
  end;

  IL2Control = interface
  ['{5D626A2C-377F-4C1D-A640-D52C29C71179}']
    procedure Pad01;                                                       // WaitAction
    procedure Msg(Sender, Text: Pointer; Color: Integer);                  // 2  Msg(const Sender, Text: string; Color: Integer)
    procedure Pad03;                                                       // WaitAction2
    procedure Pad04; procedure Pad05; procedure Pad06; procedure Pad07;    // IGetUser..IGetInventory
    procedure Pad08; procedure Pad09; procedure Pad10; procedure Pad11;    // IGetDropList..IGetPetList
    procedure Pad12; procedure Pad13; procedure Pad14; procedure Pad15;    // IGetAuction..IGetChatMessage
    procedure Pad16; procedure Pad17; procedure Pad18; procedure Pad19;    // IGetLearnList..IGetStaticList
    procedure IGetBot(var Res: Pointer);                                   // 20  function IGetBot: IBot
    procedure IGetBotList(var Res: Pointer);                               // 21  function IGetBotList: IBotList
  end;

// Release = vtable slot 2 (after QueryInterface, AddRef), stdcall - for pointers that came
// through a hidden result parameter with the host's +1 reference on them
type
  TComRelease = function(Self: Pointer): LongInt; stdcall;

procedure RelIntf(P: Pointer);
begin
  if P <> nil then
    TComRelease(PPointer(PByte(PPointer(P)^) + 8)^)(P);
end;

// ===================== host strings =====================
// Delphi 2009+ header: [-12 codepage:2][-10 elemSize:2][-8 refCnt:4][-4 len:4][data]
// Delphi 7 AnsiString: [-8 refCnt:4][-4 len:4][data]

type
  TStrFlavor = (sfUnknown, sfUnicode, sfAnsi, sfAnsiOld);

var
  StrFlavor: TStrFlavor = sfUnknown;

function ReadHostStr(P: Pointer): UnicodeString;
var
  len, i: Integer;
  es: Word;
  A: PAnsiChar;
begin
  Result := '';
  if P = nil then Exit;                       // an empty Delphi string IS nil
  if StrFlavor = sfUnknown then begin
    es := PWord(PByte(P) - 10)^;
    if es = 2 then StrFlavor := sfUnicode
    else if es = 1 then StrFlavor := sfAnsi
    else StrFlavor := sfAnsiOld;
  end;
  len := PInteger(PByte(P) - 4)^;
  if (len <= 0) or (len > 2000) then Exit;
  if StrFlavor = sfUnicode then
    SetString(Result, PWideChar(P), len)
  else begin
    A := PAnsiChar(P);
    SetLength(Result, len);
    for i := 1 to len do Result[i] := WideChar(Ord(A[i - 1])); // ASCII is enough for paths and nicks
  end;
end;

// a fake Delphi literal: refCnt = -1, so the host copies it on assignment and never frees it
type
  TFakeU = packed record
    cp, elemSize: Word;
    refCnt, len: Integer;
    data: array[0..511] of WideChar;
  end;
  TFakeA = packed record
    refCnt, len: Integer;
    data: array[0..1023] of AnsiChar;
  end;

var
  FkU: array[0..1] of TFakeU;                 // two slots: Msg takes two strings in one call
  FkA: array[0..1] of TFakeA;

function HostStr(const S: UnicodeString; Slot: Integer): Pointer;
var
  i, n: Integer;
begin
  n := Length(S);
  if n > 500 then n := 500;
  if StrFlavor <> sfAnsi then begin            // unknown yet: modern Delphi (UTF-16) is the safe default
    if StrFlavor = sfAnsiOld then begin
      FkA[Slot].refCnt := -1;
      FkA[Slot].len := n;
      for i := 1 to n do FkA[Slot].data[i - 1] := AnsiChar(Ord(S[i]) and $FF);
      FkA[Slot].data[n] := #0;
      Exit(@FkA[Slot].data[0]);
    end;
    FkU[Slot].cp := 1200;
    FkU[Slot].elemSize := 2;
    FkU[Slot].refCnt := -1;
    FkU[Slot].len := n;
    for i := 1 to n do FkU[Slot].data[i - 1] := S[i];
    FkU[Slot].data[n] := #0;
    Result := @FkU[Slot].data[0];
  end else begin
    FkA[Slot].refCnt := -1;
    FkA[Slot].len := n;
    for i := 1 to n do FkA[Slot].data[i - 1] := AnsiChar(Ord(S[i]) and $FF);
    FkA[Slot].data[n] := #0;
    Result := @FkA[Slot].data[0];
  end;
end;

// ===================== the agent =====================
// No thread of our own: the host's objects are touched ONLY inside the host's own callbacks
// (OnPacket / OnAction / OnCliPacket fire while the game runs) - a private thread poking the
// Delphi host crashed the whole process. The tick throttles itself to once a second.

var
  GEngine: Pointer = nil;                     // IL2Control of the window the plugin is on (host-owned)
  AgentHwnd: LongWord = 0;
  StopFlag: Boolean = True;
  DoneSeq: UnicodeString = '';
  SaidHello: Boolean = False;
  _PluginProc: Pointer = nil;
  InTick: LongInt = 0;                        // the callbacks come from several host threads
  LastTick: Cardinal = 0;
  GTicks: Cardinal = 0;                       // agent ticks done (the ShowPlugin diagnostics)
  GTimer: UINT_PTR = 0;                       // the host-main-thread timer that drives the ticks

  // the nick / script path per window, re-read rarely (host strings are only referenced, never freed)
  CcHwnd: array[0..63] of LongWord;
  CcNick, CcPath: array[0..63] of UnicodeString;
  CcNickAt, CcPathAt: array[0..63] of Cardinal;
  CcScript: array[0..63] of Byte;

function PluginDir: UnicodeString;
var
  Buf: array[0..MAX_PATH] of WideChar;
begin
  GetModuleFileNameW(HInstance, Buf, MAX_PATH);
  Result := ExtractFilePath(UnicodeString(Buf));
end;

function PanelDir: UnicodeString;
begin
  Result := ExpandFileName(PluginDir + '..\PvePanel\');
  if not FileExists(Result + 'pve.txt') then
    Result := ExpandFileName(PluginDir + '..\..\PvePanel\');   // the dll left in plugins\PveAgent\
end;

procedure SayMsg(const A, B: UnicodeString);
begin
  if (GEngine = nil) or (StrFlavor = sfUnknown) then Exit;     // no flavor known: no strings to the host yet
  IL2Control(GEngine).Msg(HostStr(A, 0), HostStr(B, 1), 128);
end;

function JStr(const S: UnicodeString): AnsiString;             // UTF-8, escaped, quoted
var
  U: AnsiString;
  i: Integer;
begin
  U := UTF8Encode(S);
  Result := '"';
  for i := 1 to Length(U) do
    if (U[i] = '"') or (U[i] = '\') then Result := Result + '\' + U[i]
    else if U[i] < ' ' then Result := Result + ' '
    else Result := Result + U[i];
  Result := Result + '"';
end;

function CacheIdx(H: LongWord): Integer;
var
  i: Integer;
begin
  for i := 0 to 63 do
    if CcHwnd[i] = H then Exit(i);
  for i := 0 to 63 do
    if CcHwnd[i] = 0 then begin
      CcHwnd[i] := H;
      Exit(i);
    end;
  Result := 0;
end;

function BaseName(const S: UnicodeString): UnicodeString;
begin
  Result := ExtractFileName(S);
end;

// one pass over the windows; WithJson: write agent.json
procedure Scan(WithJson: Boolean);
var
  LP, BP, SP: Pointer;
  n, i, k: Integer;
  H: LongWord;
  St, Sc: Byte;
  S: AnsiString;
  FS: TFileStream;
  Now32: Cardinal;
begin
  if GEngine = nil then Exit;
  if AgentHwnd = 0 then begin
    BP := nil;
    IL2Control(GEngine).IGetBot(BP);           // the bot of the window the plugin is on
    if BP <> nil then begin
      AgentHwnd := IBot(BP).GetGameWindow;
      RelIntf(BP);
    end;
  end;
  LP := nil;
  IL2Control(GEngine).IGetBotList(LP);
  if LP = nil then Exit;
  n := IBotList(LP).GetCount;                  // direct calls on the cast: no hidden refcounting
  if n > 64 then n := 64;
  Now32 := GetTickCount;
  S := '{"agent": ' + IntToStr(AgentHwnd) + ', "windows": [';
  for i := 0 to n - 1 do begin
    BP := nil;
    IBotList(LP).iGetBot(i, BP);
    if BP = nil then Continue;
    H := IBot(BP).GetGameWindow;
    St := IBot(BP).GetStatus;
    Sc := IBot(BP).ScriptStatus;
    k := CacheIdx(H);
    CcScript[k] := Sc;
    if (CcNickAt[k] = 0) or (Now32 - CcNickAt[k] > 5000) then begin
      CcNickAt[k] := Now32;
      SP := nil;
      IBot(BP).GetUserName(SP);
      CcNick[k] := ReadHostStr(SP);            // the host's +1 ref stays: the nick string lives on anyway
    end;
    if (CcPathAt[k] = 0) or (Now32 - CcPathAt[k] > 10000) then begin
      CcPathAt[k] := Now32;
      SP := nil;
      IBot(BP).ScriptPath(SP);
      CcPath[k] := BaseName(ReadHostStr(SP));
    end;
    if i > 0 then S := S + ', ';
    S := S + '{"hwnd": ' + IntToStr(H) + ', "nick": ' + JStr(CcNick[k]) +
      ', "status": ' + IntToStr(St) + ', "script": ' + IntToStr(Sc) +
      ', "path": ' + JStr(CcPath[k]) + '}';
    RelIntf(BP);
  end;
  RelIntf(LP);
  S := S + ']}';
  if not WithJson then Exit;
  try
    FS := TFileStream.Create(PanelDir + 'agent.json', fmCreate or fmShareDenyNone);
    try
      if Length(S) > 0 then FS.WriteBuffer(S[1], Length(S));
    finally
      FS.Free;
    end;
  except
  end;
end;

function ReadFirstLine(const Path: UnicodeString): UnicodeString;
var
  FS: TFileStream;
  B: AnsiString;
  p: Integer;
begin
  Result := '';
  if not FileExists(Path) then Exit;
  try
    FS := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
    try
      SetLength(B, FS.Size);
      if FS.Size > 0 then FS.ReadBuffer(B[1], FS.Size);
    finally
      FS.Free;
    end;
  except
    Exit;
  end;
  p := Pos(#10, B);
  if p > 0 then B := Copy(B, 1, p - 1);
  Result := Trim(UnicodeString(B));
end;

function Fld(const S: UnicodeString; N: Integer): UnicodeString;
var
  i, k, start: Integer;
begin
  Result := '';
  k := 0;
  start := 1;
  for i := 1 to Length(S) + 1 do
    if (i > Length(S)) or (S[i] = '|') then begin
      if k = N then begin
        Result := Copy(S, start, i - start);
        Exit;
      end;
      Inc(k);
      start := i + 1;
    end;
end;

// ----- starting a script: the load compiles in the background, so the run is PRESSED on the
// following ticks until the status moves (an instant Run right after Load hit a not-yet script) -----

var
  PendHwnd: LongWord = 0;                     // the start in progress rides the ticks (no Sleep in a host thread):
  PendPhase: Integer = 0;                     // 1 = waiting for the old script to stop, 2 = pressing Run
  PendSince: Cardinal = 0;
  PendTries: Integer = 0;
  PendFile: UnicodeString = 'pve.txt';        // what the ride loads: pve.txt (start) or sniffer.txt (sniff)

function UnixMs: Int64;
var
  ft: TFileTime;
  v: Int64;
begin
  GetSystemTimeAsFileTime(ft);
  v := (Int64(ft.dwHighDateTime) shl 32) or ft.dwLowDateTime;
  Result := (v - 116444736000000000) div 10000;
end;

// no Sleep here, ever: this runs inside the host's own callback thread
procedure RunCmd;
var
  S, Seq, Act: UnicodeString;
  HW: LongWord;
  LP, BP: Pointer;
  n, i: Integer;
  Found: Boolean;
begin
  if GEngine = nil then Exit;
  S := ReadFirstLine(PanelDir + 'agent.cmd');
  Act := '';
  HW := 0;
  if S <> '' then begin
    Seq := Fld(S, 0);
    if (Seq <> '') and (Seq <> DoneSeq) then begin
      DoneSeq := Seq;
      // the seq is the panel's unix ms: an old command must NEVER replay (a re-initialized
      // agent that lost its baseline once re-ran a start and killed a travelling script)
      if UnixMs - StrToInt64Def(string(Seq), 0) <= 60000 then begin
        Act := Fld(S, 1);
        HW := StrToIntDef(string(Fld(S, 2)), 0);
      end;
    end;
  end;
  if (Act = '') and (PendHwnd <> 0) then begin               // the start in progress from a tick ago
    if GetTickCount - PendSince > 20000 then begin
      SayMsg('PveAgent', 'pve.txt did not come up in 20 s - start dropped');
      PendHwnd := 0;
      PendPhase := 0;
      Exit;
    end;
    Act := 'start';
    HW := PendHwnd;
  end;
  if (Act = '') or (HW = 0) then Exit;
  LP := nil;
  IL2Control(GEngine).IGetBotList(LP);
  if LP = nil then Exit;
  n := IBotList(LP).GetCount;
  Found := False;
  for i := 0 to n - 1 do begin
    BP := nil;
    IBotList(LP).iGetBot(i, BP);
    if BP = nil then Continue;
    if (not Found) and (IBot(BP).GetGameWindow = HW) then begin
      Found := True;
      if (Act = 'start') or (Act = 'sniff') then begin
        if PendHwnd = 0 then begin                           // a fresh click: the ride begins
          PendHwnd := HW;
          PendPhase := 1;
          PendSince := GetTickCount;
          PendTries := 0;
          if Act = 'sniff' then PendFile := 'sniffer.txt' else PendFile := 'pve.txt';
        end;
        if PendPhase = 1 then begin
          if IBot(BP).ScriptStatus <> 0 then IBot(BP).ScriptStop   // ssStopped = 0
          else begin
            IBot(BP).ScriptLoad(HostStr(PanelDir + PendFile, 0));
            SayMsg('PveAgent', PendFile + ' loaded on ' + CcNick[CacheIdx(HW)] + ' - compiling');
            PendPhase := 2;
          end;
        end else if PendPhase = 2 then begin
          if IBot(BP).ScriptStatus <> 0 then begin           // compiling / running: it took
            SayMsg('PveAgent', PendFile + ' is ON (' + CcNick[CacheIdx(HW)] + ', status ' +
              IntToStr(IBot(BP).ScriptStatus) + ')');
            PendHwnd := 0;
            PendPhase := 0;
          end else begin
            IBot(BP).ScriptRun;                              // pressed every tick until it moves
            Inc(PendTries);
          end;
        end;
      end else if Act = 'stop' then begin
        PendHwnd := 0;
        PendPhase := 0;
        IBot(BP).ScriptStop;
        SayMsg('PveAgent', 'script stopped on ' + CcNick[CacheIdx(HW)]);
      end;
    end;
    RelIntf(BP);
  end;
  RelIntf(LP);
end;

// one agent tick, at most once a second, never two at once; called from the host's callbacks
// (packets flow while the game runs) - the host's objects are only ever touched on its threads
procedure TryTick;
begin
  if StopFlag or (GEngine = nil) then Exit;
  if GetTickCount - LastTick < 1000 then Exit;
  if InterlockedExchange(InTick, 1) <> 0 then Exit;
  LastTick := GetTickCount;
  Inc(GTicks);
  try
    try
      Scan(True);
      RunCmd;
      if (not SaidHello) and (StrFlavor <> sfUnknown) then begin
        SaidHello := True;
        SayMsg('PveAgent', 'watching the windows for the PvE panel (' + PanelDir + ')');
      end;
    except
    end;
  finally
    InterlockedExchange(InTick, 0);
  end;
end;

// the driver: a plain Windows timer made in StartPlugin - the host calls that from its UI
// thread, so the VCL message loop fires this in the HOST MAIN THREAD once a second (the
// OnPacket callbacks may never come to a plugin; this one always ticks)
procedure TimerProc(Wnd: HWND; Msg: UINT; Id: UINT_PTR; Time: DWORD); stdcall;
begin
  TryTick;
end;

// ===================== the plugin exports =====================

function StartPlugin(AppHandle: Cardinal; PProc: Pointer): Cardinal; stdcall;
begin
  _PluginProc := PProc;
  DoneSeq := Fld(ReadFirstLine(PanelDir + 'agent.cmd'), 0);   // an old command is not executed
  PendHwnd := 0;
  StopFlag := False;
  if GTimer = 0 then GTimer := SetTimer(0, 0, 1000, @TimerProc);
  Result := 1;
end;

function StopPlugin: Boolean; stdcall;
begin
  StopFlag := True;
  if GTimer <> 0 then begin
    KillTimer(0, GTimer);
    GTimer := 0;
  end;
  Result := True;
end;

procedure ShowPlugin; stdcall;
var
  S: UnicodeString;
begin
  // the diagnostics that need nothing from the host: a double click always answers
  S := 'PveAgent v3.1' + #13#10 +
    'ticks: ' + IntToStr(GTicks) + ' (timer ' + IntToStr(Ord(GTimer <> 0)) + ')' + #13#10 +
    'engine: ' + IntToStr(Ord(GEngine <> nil)) + ', stopped: ' + IntToStr(Ord(StopFlag)) + #13#10 +
    'panel: ' + PanelDir;
  MessageBoxW(0, PWideChar(S), 'PveAgent', MB_OK);
  SayMsg('PveAgent', 'the bridge for the PvE panel: ' + PanelDir + 'agent.json');
end;

function InitControl(AEngine: Pointer): THandle; stdcall;
begin
  GEngine := AEngine;
  Result := 1;
end;

procedure OnAction(Action: Integer; P1, P2: Pointer); stdcall;
begin
  TryTick;
end;

procedure OnPacket(ID1, ID2: Cardinal; Data: Pointer; Size: Word); stdcall;
begin
  TryTick;
end;

procedure OnCliPacket(ID1, ID2: Cardinal; Data: Pointer; Size: Word); stdcall;
begin
  TryTick;
end;

function OnEntry(var prm): Boolean;
begin
  Result := True;
end;

exports
  OnEntry,
  StartPlugin,
  StopPlugin,
  ShowPlugin,
  InitControl,
  OnAction,
  OnPacket,
  OnCliPacket;

begin
end.
