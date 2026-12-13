unit NeuroLog;

// NeuroFarm: what the BOT does, written the way neuro_rec.txt writes you - for the checks (neuro_learn.py --check).
// The farm script calls:
//   NlStart(Tag)       at its start: data_bot\<char>_<yymmdd_hhnnss>_<n>.jsonl (a new file every NL_CHUNK lines)
//   NlTick()           every loop: the hooks' packets -> lines, the world every NL_SNAP_MS, the file every NL_FLUSH_MS
//   NlBotTarget / NlBotSkill / NlBotMove   at every action of its own: the bot's call ("src": "bot")
//   NlNote(Text)       a short note (a drawn pause, a mob picked): a line with no world
//   NlCli / NlSrv      from its OnCliPacket / OnPacket: the client's packets as they really went ("src": "hook"), the
//                      chat to us
//   NlStop()           at its end: the last lines written
// The lines are those of neuro_rec.txt (plus "src"); the hooks keep numbers only (two threads building strings crash
// PaxScript), the main thread makes the text.

interface

uses SysUtils, Classes;

procedure NlStart(Tag: string);
procedure NlTick();
procedure NlBotTarget(OID: integer);
procedure NlBotSkill(ID: integer);
procedure NlBotMove(X, Y, Z: integer);
procedure NlNote(Text: string);
procedure NlCli(ID1, ID2: Cardinal; Data: Pointer; Size: Word);
procedure NlSrv(ID1, ID2: Cardinal; Data: Pointer; Size: Word);
procedure NlStop();
function NlCantSeeCount(): integer;     // "Cannot see target." (system message 181) messages so far

implementation

const
  NL_SNAP_MS  = 250;      // the world written this often (and at every action)
  NL_FLUSH_MS = 2000;     // the file written this often
  NL_CHUNK    = 3000;     // a new file after this many lines
  NL_SAY_MS   = 60000;    // how many lines / packets: said in the bot window this often
  NL_NPC_R    = 2500;
  NL_PC_R     = 3000;
  NL_DROP_R   = 1500;
  NL_MAX_NPC  = 24;
  NL_MAX_PC   = 16;
  NL_MAX_DROP = 12;
  NL_EV_N     = 256;
  NL_TXT_N    = 96;
  NL_DIR      = 'data_bot\';

  NL_ACTION   = 1;        // 1F: A oid, B x, C y, D z, E shift
  NL_ATTACK   = 2;        // 01
  NL_SKILL    = 3;        // 39: A skill id, B ctrl, E shift
  NL_USEACT   = 4;        // 56
  NL_MOVE     = 5;        // 0F: A x, B y, C z (to), D 1 mouse / 0 keys
  NL_ITEM     = 6;        // 19
  NL_CANCEL   = 7;        // 48
  NL_BYPASS   = 8;        // 23
  NL_SAY      = 9;        // 49

var
  NlOn: boolean;
  // the client hook's queue (numbers only)
  NlEvT: array[0..255] of cardinal;
  NlEvK, NlEvA, NlEvB, NlEvC, NlEvD, NlEvE, NlEvTn: array[0..255] of integer;
  NlEvTx: array[0..24575] of integer;
  NlEvHead, NlEvTail, NlEvLost: integer;
  // the chat to us (the server's hook: its own queue)
  NlChT: array[0..63] of cardinal;
  NlChA, NlChB, NlChTn: array[0..63] of integer;
  NlChTx: array[0..6143] of integer;
  NlChHead, NlChTail: integer;
  // the file
  NlBuf: TStringList;
  NlChunkN, NlLines, NlHookN, NlBotN: integer;
  NlBase: string;
  NlT0, NlSnapAt, NlFlushAt, NlSayAt: cardinal;
  NlMyOID, NlMyClan, NlMyAlly: integer;
  NlClickNpc: integer;
  NlCantSeeN: integer;                 // system message 181 "Cannot see target." so far (the server hook counts)

function NlRdByte(Data: Pointer; Off: integer): integer;
var P: Pointer;
begin
  P := Data;
  Inc(Cardinal(P), Off);
  result := PByte(P)^;
end;

function NlRdInt(Data: Pointer; Off: integer): integer;
begin
  result := NlRdByte(Data, Off) or (NlRdByte(Data, Off + 1) shl 8) or
            (NlRdByte(Data, Off + 2) shl 16) or (NlRdByte(Data, Off + 3) shl 24);
end;

// a slot of the client queue taken (-1: full, the action lost)
function NlEvPush(K, A, B, C, D, E: integer): integer;
var n: integer;
begin
  result := -1;
  n := (NlEvHead + 1) mod NL_EV_N;
  if n = NlEvTail then begin
    NlEvLost := NlEvLost + 1;
    exit;
  end;
  result := NlEvHead;
  NlEvT[NlEvHead] := GetTickCount;
  NlEvK[NlEvHead] := K;
  NlEvA[NlEvHead] := A;
  NlEvB[NlEvHead] := B;
  NlEvC[NlEvHead] := C;
  NlEvD[NlEvHead] := D;
  NlEvE[NlEvHead] := E;
  NlEvTn[NlEvHead] := 0;
  NlEvHead := n;
end;

// a UTF-16 text of a packet (from Off, till a 0) into the slot's codes
procedure NlEvText(Slot: integer; Data: Pointer; Size, Off: integer);
var n, Code: integer;
begin
  if Slot < 0 then exit;
  n := 0;
  while (Off + 1 < Size) and (n < NL_TXT_N) do begin
    Code := NlRdByte(Data, Off) or (NlRdByte(Data, Off + 1) shl 8);
    Off := Off + 2;
    if Code = 0 then break;
    NlEvTx[Slot * NL_TXT_N + n] := Code;
    n := n + 1;
  end;
  NlEvTn[Slot] := n;
end;

// the client's packets (Data without the opcode) - from the farm script's OnCliPacket
procedure NlCli(ID1, ID2: Cardinal; Data: Pointer; Size: Word);
var s: integer;
begin
  if not NlOn then exit;
  if (ID1 = $1F) and (Size >= 17) then
    NlEvPush(NL_ACTION, NlRdInt(Data, 0), NlRdInt(Data, 4), NlRdInt(Data, 8), NlRdInt(Data, 12), NlRdByte(Data, 16))
  else if (ID1 = $01) and (Size >= 17) then
    NlEvPush(NL_ATTACK, NlRdInt(Data, 0), NlRdInt(Data, 4), NlRdInt(Data, 8), NlRdInt(Data, 12), NlRdByte(Data, 16))
  else if (ID1 = $39) and (Size >= 9) then
    NlEvPush(NL_SKILL, NlRdInt(Data, 0), NlRdInt(Data, 4), 0, 0, NlRdByte(Data, 8))
  else if (ID1 = $56) and (Size >= 9) then
    NlEvPush(NL_USEACT, NlRdInt(Data, 0), NlRdInt(Data, 4), 0, 0, NlRdByte(Data, 8))
  else if (ID1 = $0F) and (Size >= 25) then
    NlEvPush(NL_MOVE, NlRdInt(Data, 0), NlRdInt(Data, 4), NlRdInt(Data, 8), NlRdByte(Data, 24), 0)
  else if (ID1 = $19) and (Size >= 4) then
    NlEvPush(NL_ITEM, NlRdInt(Data, 0), 0, 0, 0, 0)
  else if ID1 = $48 then
    NlEvPush(NL_CANCEL, 0, 0, 0, 0, 0)
  else if ID1 = $23 then begin
    s := NlEvPush(NL_BYPASS, 0, 0, 0, 0, 0);
    NlEvText(s, Data, Size, 0);
  end else if ID1 = $49 then begin
    s := 0;
    while (s + 1 < Size) and ((NlRdByte(Data, s) <> 0) or (NlRdByte(Data, s + 1) <> 0)) do s := s + 2;
    if s + 6 <= Size then NlEvPush(NL_SAY, NlRdInt(Data, s + 2), 0, 0, 0, 0);
  end;
end;

// the server's packets: what others say to us (4A: oid, type, the name; not the text); the system message 181
// "Cannot see target." (62: its id in the first 2 bytes) - into the chat queue as oid -1 - from OnPacket
procedure NlSrv(ID1, ID2: Cardinal; Data: Pointer; Size: Word);
var n, s, Off, Code: integer;
begin
  if not NlOn then exit;
  if (ID1 = $62) and (Size >= 2) then begin
    Code := NlRdByte(Data, 0) + NlRdByte(Data, 1) * 256;
    if Code <> 181 then exit;
    NlCantSeeN := NlCantSeeN + 1;
    n := (NlChHead + 1) mod 64;
    if n = NlChTail then exit;
    s := NlChHead;
    NlChT[s] := GetTickCount;
    NlChA[s] := -1;
    NlChB[s] := Code;
    NlChTn[s] := 0;
    NlChHead := n;
    exit;
  end;
  if (ID1 <> $4A) or (Size < 10) then exit;
  n := (NlChHead + 1) mod 64;
  if n = NlChTail then exit;
  s := NlChHead;
  NlChT[s] := GetTickCount;
  NlChA[s] := NlRdInt(Data, 0);
  NlChB[s] := NlRdInt(Data, 4);
  NlChTn[s] := 0;
  Off := 8;
  while (Off + 1 < Size) and (NlChTn[s] < NL_TXT_N) do begin
    Code := NlRdByte(Data, Off) or (NlRdByte(Data, Off + 1) shl 8);
    Off := Off + 2;
    if Code = 0 then break;
    NlChTx[s * NL_TXT_N + NlChTn[s]] := Code;
    NlChTn[s] := NlChTn[s] + 1;
  end;
  NlChHead := n;
end;

function NlPick(B: boolean; A, C: string): string;
begin
  if B then result := A else result := C;
end;

function NlI2S(V: integer): string;
begin
  result := IntToStr(V);
end;

function NlB01(B: boolean): string;
begin
  if B then result := '1' else result := '0';
end;

// a JSON string of a note (the farm's own plain ASCII text: no quotes, no backslashes in it)
function NlStr(S: string): string;
begin
  result := '"' + S + '"';
end;

// a slot's text of the client queue as a JSON string
function NlTxtJson(Slot: integer): string;
var k, Code: integer;
begin
  result := '"';
  for k := 0 to NlEvTn[Slot] - 1 do begin
    Code := NlEvTx[Slot * NL_TXT_N + k];
    if Code = 34 then result := result + '\"'
    else if Code = 92 then result := result + '\\'
    else if (Code < 32) or (Code > 126) then result := result + '\u' + IntToHex(Code, 4)
    else result := result + Chr(Code);
  end;
  result := result + '"';
end;

// a chat slot's sender name as a JSON string
function NlChName(Slot: integer): string;
var k, Code: integer;
begin
  result := '"';
  for k := 0 to NlChTn[Slot] - 1 do begin
    Code := NlChTx[Slot * NL_TXT_N + k];
    if Code = 34 then result := result + '\"'
    else if Code = 92 then result := result + '\\'
    else if (Code < 32) or (Code > 126) then result := result + '\u' + IntToHex(Code, 4)
    else result := result + Chr(Code);
  end;
  result := result + '"';
end;

// ---------- the world now, as JSON (as neuro_rec.txt) ----------

function NlMeJson(): string;
var Hp, Mp, Cp, X, Y, Z, Tg, CastId, CastLeft, Tp: integer;
  Dead, Comb, Sit, Moved: boolean;
  T: TL2Live;
begin
  Hp := User.HP;
  Mp := User.MP;
  Cp := User.CP;
  X := User.X;
  Y := User.Y;
  Z := User.Z;
  Dead := User.Dead;
  Comb := User.InCombat;
  Sit := User.Sitting;
  Moved := User.Moved;
  Tp := User.TeleportTime;
  Tg := 0;
  T := User.Target;
  if T <> nil then Tg := T.OID;
  CastId := 0;
  CastLeft := User.Cast.EndTime;
  if CastLeft > 0 then CastId := User.Cast.ID else CastLeft := 0;
  result := '{"hp": ' + NlI2S(Hp) + ', "mp": ' + NlI2S(Mp) + ', "cp": ' + NlI2S(Cp) + ', "x": ' + NlI2S(X) + ', "y": ' + NlI2S(Y) +
    ', "z": ' + NlI2S(Z) + ', "dead": ' + NlB01(Dead) + ', "comb": ' + NlB01(Comb) + ', "sit": ' + NlB01(Sit) + ', "moved": ' + NlB01(Moved) +
    ', "tg": ' + NlI2S(Tg) + ', "cast": ' + NlI2S(CastId) + ', "castl": ' + NlI2S(CastLeft) + ', "tp": ' + NlI2S(Tp) + '}';
end;

// the mobs within NL_NPC_R: [oid, npc id, dx, dy, dz, hp %, dead, attacks me, attackable, dist]
function NlNpcJson(MyOID, MX, MY, MZ: integer): string;
var i, k, m, n, OID, Id, X, Y, Z, Hp, Atk, D: integer;
  Dead, Att: boolean;
  dx, dy: double;
  Di: array[0..63] of integer;
  S: array[0..63] of string;
begin
  n := 0;
  for i := 0 to NpcList.Count - 1 do if i < NpcList.Count then begin
    if n >= 64 then break;
    X := NpcList(i).X;
    Y := NpcList(i).Y;
    dx := X - MX;
    dy := Y - MY;
    D := Round(Sqrt(dx * dx + dy * dy));
    if D > NL_NPC_R then continue;
    OID := NpcList(i).OID;
    Id := NpcList(i).ID;
    Z := NpcList(i).Z;
    Hp := NpcList(i).HP;
    Dead := NpcList(i).Dead;
    Atk := NpcList(i).AtkOID;
    Att := NpcList(i).Attackable;
    Di[n] := D;
    S[n] := '[' + NlI2S(OID) + ', ' + NlI2S(Id) + ', ' + NlI2S(X - MX) + ', ' + NlI2S(Y - MY) + ', ' + NlI2S(Z - MZ) + ', ' + NlI2S(Hp) +
      ', ' + NlB01(Dead) + ', ' + NlB01(Atk = MyOID) + ', ' + NlB01(Att) + ', ' + NlI2S(D) + ']';
    n := n + 1;
  end;
  result := '';
  m := 0;
  while (m < NL_MAX_NPC) and (n > 0) do begin
    k := 0;
    for i := 1 to n - 1 do
      if Di[i] < Di[k] then k := i;
    if m > 0 then result := result + ', ';
    result := result + S[k];
    m := m + 1;
    n := n - 1;
    Di[k] := Di[n];
    S[k] := S[n];
  end;
  result := '[' + result + ']';
end;

// the players within NL_PC_R: [oid, dx, dy, dz, dist, ours, pk, attacks me, targets me, dead]
function NlPcJson(MyOID, MX, MY, MZ: integer): string;
var i, k, m, n, OID, X, Y, Z, D, Clan, Ally, Atk, Tg: integer;
  Dead, Pk, Mem, Ours: boolean;
  dx, dy: double;
  T: TL2Live;
  Di: array[0..63] of integer;
  S: array[0..63] of string;
begin
  n := 0;
  for i := 0 to CharList.Count - 1 do if i < CharList.Count then begin
    if n >= 64 then break;
    OID := CharList(i).OID;
    if OID = MyOID then continue;
    X := CharList(i).X;
    Y := CharList(i).Y;
    dx := X - MX;
    dy := Y - MY;
    D := Round(Sqrt(dx * dx + dy * dy));
    if D > NL_PC_R then continue;
    Z := CharList(i).Z;
    Clan := CharList(i).ClanID;
    Ally := CharList(i).AllyID;
    Mem := CharList(i).IsMember;
    Pk := CharList(i).PK;
    Dead := CharList(i).Dead;
    Atk := CharList(i).AtkOID;
    Tg := 0;
    T := CharList(i).Target;
    if T <> nil then Tg := T.OID;
    Ours := Mem or ((Clan <> 0) and (Clan = NlMyClan)) or ((Ally <> 0) and (Ally = NlMyAlly));
    Di[n] := D;
    S[n] := '[' + NlI2S(OID) + ', ' + NlI2S(X - MX) + ', ' + NlI2S(Y - MY) + ', ' + NlI2S(Z - MZ) + ', ' + NlI2S(D) + ', ' + NlB01(Ours) +
      ', ' + NlB01(Pk) + ', ' + NlB01(Atk = MyOID) + ', ' + NlB01(Tg = MyOID) + ', ' + NlB01(Dead) + ']';
    n := n + 1;
  end;
  result := '';
  m := 0;
  while (m < NL_MAX_PC) and (n > 0) do begin
    k := 0;
    for i := 1 to n - 1 do
      if Di[i] < Di[k] then k := i;
    if m > 0 then result := result + ', ';
    result := result + S[k];
    m := m + 1;
    n := n - 1;
    Di[k] := Di[n];
    S[k] := S[n];
  end;
  result := '[' + result + ']';
end;

// the items on the ground within NL_DROP_R: [oid, item id, dx, dy, dist]
function NlDropJson(MX, MY: integer): string;
var i, n, OID, Id, X, Y, D: integer;
  dx, dy: double;
begin
  result := '';
  n := 0;
  for i := 0 to DropList.Count - 1 do if i < DropList.Count then begin
    if n >= NL_MAX_DROP then break;
    X := DropList(i).X;
    Y := DropList(i).Y;
    dx := X - MX;
    dy := Y - MY;
    D := Round(Sqrt(dx * dx + dy * dy));
    if D > NL_DROP_R then continue;
    OID := DropList(i).OID;
    Id := DropList(i).ID;
    if n > 0 then result := result + ', ';
    result := result + '[' + NlI2S(OID) + ', ' + NlI2S(Id) + ', ' + NlI2S(X - MX) + ', ' + NlI2S(Y - MY) + ', ' + NlI2S(D) + ']';
    n := n + 1;
  end;
  result := '[' + result + ']';
end;

// the skills: [id, reuse left ms]
function NlSkillJson(): string;
var i, n, Id, Left: integer;
begin
  result := '';
  n := 0;
  for i := 0 to SkillList.Count - 1 do if i < SkillList.Count then begin
    Id := SkillList.Items(i).ID;
    Left := SkillList.Items(i).EndTime;
    if Left < 0 then Left := 0;
    if n > 0 then result := result + ', ';
    result := result + '[' + NlI2S(Id) + ', ' + NlI2S(Left) + ']';
    n := n + 1;
  end;
  result := '[' + result + ']';
end;

function NlBuffJson(): string;
var i, n, Id: integer;
begin
  result := '';
  n := 0;
  for i := 0 to User.Buffs.Count - 1 do if i < User.Buffs.Count then begin
    Id := User.Buffs.Items(i).ID;
    if n > 0 then result := result + ', ';
    result := result + NlI2S(Id);
    n := n + 1;
  end;
  result := '[' + result + ']';
end;

// an item of the bag by its OID: its item id
function NlItemIdOf(OID: integer): integer;
var i, O: integer;
begin
  result := 0;
  for i := 0 to Inventory.User.Count - 1 do if i < Inventory.User.Count then begin
    O := Inventory.User.Items(i).OID;
    if O = OID then begin
      result := Inventory.User.Items(i).ID;
      exit;
    end;
  end;
end;

// what a clicked object is: 1 an npc / a mob (NlClickNpc: its npc id), 2 an item on the ground, 3 a player, 0 not known
function NlKindOf(OID: integer): integer;
var i, O: integer;
begin
  result := 0;
  NlClickNpc := 0;
  for i := 0 to NpcList.Count - 1 do if i < NpcList.Count then begin
    O := NpcList(i).OID;
    if O = OID then begin
      NlClickNpc := NpcList(i).ID;
      result := 1;
      exit;
    end;
  end;
  for i := 0 to DropList.Count - 1 do if i < DropList.Count then begin
    O := DropList(i).OID;
    if O = OID then begin
      result := 2;
      exit;
    end;
  end;
  for i := 0 to CharList.Count - 1 do if i < CharList.Count then begin
    O := CharList(i).OID;
    if O = OID then begin
      result := 3;
      exit;
    end;
  end;
end;

// one line: the time, the action (or none: a plain look), the world
procedure NlWriteLine(Ev: string; When: cardinal);
var MX, MY, MZ: integer;
begin
  MX := User.X;
  MY := User.Y;
  MZ := User.Z;
  NlBuf.Add('{"t": ' + NlI2S(When - NlT0) + ', "ev": ' + Ev + ', "me": ' + NlMeJson() + ', "npc": ' + NlNpcJson(NlMyOID, MX, MY, MZ) +
    ', "pc": ' + NlPcJson(NlMyOID, MX, MY, MZ) + ', "drop": ' + NlDropJson(MX, MY) + ', "sk": ' + NlSkillJson() + ', "buf": ' + NlBuffJson() + '}');
  NlLines := NlLines + 1;
end;

// the hooks' packets -> lines (each with the world now)
procedure NlDrain();
var i, K, W: integer;
  Ev: string;
begin
  while NlEvTail <> NlEvHead do begin
    i := NlEvTail;
    K := NlEvK[i];
    if (K = NL_ACTION) or (K = NL_ATTACK) then begin
      W := NlKindOf(NlEvA[i]);
      Ev := '{"k": "' + NlPick(K = NL_ACTION, 'action', 'attack') + '", "oid": ' + NlI2S(NlEvA[i]) + ', "what": ' + NlI2S(W) +
        ', "npc": ' + NlI2S(NlClickNpc) + ', "shift": ' + NlI2S(NlEvE[i]) + ', "src": "hook"}';
    end else if K = NL_SKILL then
      Ev := '{"k": "skill", "id": ' + NlI2S(NlEvA[i]) + ', "ctrl": ' + NlI2S(NlEvB[i]) + ', "shift": ' + NlI2S(NlEvE[i]) + ', "src": "hook"}'
    else if K = NL_USEACT then
      Ev := '{"k": "useact", "id": ' + NlI2S(NlEvA[i]) + ', "ctrl": ' + NlI2S(NlEvB[i]) + ', "src": "hook"}'
    else if K = NL_MOVE then
      Ev := '{"k": "move", "x": ' + NlI2S(NlEvA[i]) + ', "y": ' + NlI2S(NlEvB[i]) + ', "z": ' + NlI2S(NlEvC[i]) + ', "mouse": ' +
        NlI2S(NlEvD[i]) + ', "src": "hook"}'
    else if K = NL_ITEM then
      Ev := '{"k": "item", "oid": ' + NlI2S(NlEvA[i]) + ', "id": ' + NlI2S(NlItemIdOf(NlEvA[i])) + ', "src": "hook"}'
    else if K = NL_BYPASS then
      Ev := '{"k": "bypass", "txt": ' + NlTxtJson(i) + ', "src": "hook"}'
    else if K = NL_SAY then
      Ev := '{"k": "say", "type": ' + NlI2S(NlEvA[i]) + ', "src": "hook"}'
    else
      Ev := '{"k": "cancel", "src": "hook"}';
    NlWriteLine(Ev, NlEvT[i]);
    NlHookN := NlHookN + 1;
    NlEvTail := (NlEvTail + 1) mod NL_EV_N;
  end;
  while NlChTail <> NlChHead do begin
    i := NlChTail;
    if NlChA[i] = -1 then Ev := '{"k": "sysmsg", "id": ' + NlI2S(NlChB[i]) + '}'
    else Ev := '{"k": "chat", "oid": ' + NlI2S(NlChA[i]) + ', "type": ' + NlI2S(NlChB[i]) + ', "mine": ' + NlB01(NlChA[i] = NlMyOID) +
      ', "name": ' + NlChName(i) + '}';
    NlWriteLine(Ev, NlChT[i]);
    NlChTail := (NlChTail + 1) mod 64;
  end;
end;

procedure NlFlush();
var P: string;
begin
  P := NlBase + '_' + NlI2S(NlChunkN) + '.jsonl';
  try
    NlBuf.SaveToFile(P);
  except
    Engine.Msg('[NeuroFarm]', 'cannot write ' + P + ' - is there a data_bot folder next to the script?', 255);
  end;
  if NlBuf.Count >= NL_CHUNK then begin
    NlChunkN := NlChunkN + 1;
    NlBuf.Clear;
  end;
end;

procedure NlRefreshMe();
begin
  NlMyOID := User.OID;
  NlMyClan := User.ClanID;
  NlMyAlly := User.AllyID;
end;

// ---------- the farm script's calls ----------

procedure NlStart(Tag: string);
begin
  NlEvHead := 0;
  NlEvTail := 0;
  NlEvLost := 0;
  NlChHead := 0;
  NlChTail := 0;
  NlBuf := TStringList.Create;
  NlChunkN := 1;
  NlLines := 0;
  NlHookN := 0;
  NlBotN := 0;
  NlRefreshMe();
  NlBase := Script.Path + NL_DIR + Tag + '_' + FormatDateTime('yymmdd_hhnnss', Now);
  NlT0 := GetTickCount;
  NlSnapAt := 0;
  NlFlushAt := GetTickCount;
  NlSayAt := GetTickCount;
  NlOn := true;
  Engine.Msg('[NeuroFarm]', 'logging what the bot does to ' + NlBase + '_N.jsonl', 0);
end;

procedure NlTick();
begin
  if not NlOn then exit;
  NlDrain();
  if GetTickCount - NlSnapAt >= NL_SNAP_MS then begin
    NlSnapAt := GetTickCount;
    NlRefreshMe();
    NlWriteLine('null', NlSnapAt);
  end;
  if GetTickCount - NlFlushAt >= NL_FLUSH_MS then begin
    NlFlushAt := GetTickCount;
    NlFlush();
  end;
  if GetTickCount - NlSayAt >= NL_SAY_MS then begin
    NlSayAt := GetTickCount;
    Engine.Msg('[NeuroFarm]', 'log: ' + NlI2S(NlBotN) + ' bot actions, ' + NlI2S(NlHookN) + ' client packets seen, ' + NlI2S(NlLines) +
      ' lines' + NlPick(NlEvLost > 0, ', lost ' + NlI2S(NlEvLost), ''), 0);
  end;
end;

procedure NlBotTarget(OID: integer);
var W: integer;
begin
  if not NlOn then exit;
  NlDrain();                                         // the packets before it first (the file in time order)
  W := NlKindOf(OID);
  NlWriteLine('{"k": "action", "oid": ' + NlI2S(OID) + ', "what": ' + NlI2S(W) + ', "npc": ' + NlI2S(NlClickNpc) +
    ', "shift": 0, "src": "bot"}', GetTickCount);
  NlBotN := NlBotN + 1;
end;

procedure NlBotSkill(ID: integer);
begin
  if not NlOn then exit;
  NlDrain();
  NlWriteLine('{"k": "skill", "id": ' + NlI2S(ID) + ', "ctrl": 0, "shift": 0, "src": "bot"}', GetTickCount);
  NlBotN := NlBotN + 1;
end;

procedure NlBotMove(X, Y, Z: integer);
begin
  if not NlOn then exit;
  NlDrain();
  NlWriteLine('{"k": "move", "x": ' + NlI2S(X) + ', "y": ' + NlI2S(Y) + ', "z": ' + NlI2S(Z) + ', "mouse": 1, "src": "bot"}', GetTickCount);
  NlBotN := NlBotN + 1;
end;

// a short note: no world on its line
procedure NlNote(Text: string);
begin
  if not NlOn then exit;
  NlBuf.Add('{"t": ' + NlI2S(GetTickCount - NlT0) + ', "ev": {"k": "note", "txt": ' + NlStr(Text) + '}}');
  NlLines := NlLines + 1;
end;

function NlCantSeeCount(): integer;
begin
  result := NlCantSeeN;
end;

procedure NlStop();
begin
  if not NlOn then exit;
  NlDrain();
  NlFlush();
  NlOn := false;
end;

end.
