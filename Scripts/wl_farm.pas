unit WlFarm;

// Warlord AoE farm library: a spot script only feeds data:
//
//   uses WlFarm in 'wl_farm.pas';
//   begin
//     SetConfig('WL_aoe_parnasus.xml');    // Library\Configurations ('' / no line = do not load)
//     SetInterface(true);                  // interface ON while farming (potions / junk); AutoAtk in it OFF
//     SetBuff(1204, ['_bbs_buffer_show', 'book_use?...']);   // watched buff + buff bypasses (no line = no rebuff)
//     SetProvoke(286, 550);                // pull skill, cast round us with NO target, when the mob is this close
//     SetPackSize(15);                     // mobs on us -> stop pulling, fight
//     SetProvokeClose(300);                // the pile did not aggro after Provoke -> run up to this and Provoke again
//                                          //   (0 = no 2nd try, the mob is skipped)
//     SetPullMaxDist(3000);                // mobs on us and the next free mob farther than this -> fight what we have
//     SetProvokeEvery(5000);               // in the fight: Provoke once every N ms (0 = never in the fight)
//     AddFightSkill(48, 5);                // fight skills in priority order (any number), auto attack in between;
//                                          //   2nd = only when at least N mobs are round us (0 = always)
//     SetFightBuff(130, 0);                // optional: own buff ON when the fight starts (Thrill Fight), taken OFF
//                                          //   (Dispel) when the pack is dead; 2nd = its buff ID (0 = same as the skill)
//     SetSkipForeign(true);                // mobs somebody else fights are never pulled / provoked (default ON)
//     SetFarmRadius(2000);                 // no zone active in the bot -> farm this close to the start point
//     AddIgnoreName('Some Mob');           // optional: never pull / hit this NPC
//     SetRoam(true);                       // no free mobs in sight -> run over the map: to the part of the farm
//                                          //   area not visited longest, stop as soon as a mob shows up
//     AddRoamPoint(x, y, z);               // optional, any number: run over THESE points instead of the auto grid
//     AddSupply(SOULSHOT_S, 5000, 10000);  // optional, any number: less than min -> buy up to max (shop as in
//                                          //   necro_fight / sh_solo: PremShopList -> multisell 7300)
//     SetTownRevive(3, 7);                 // died -> wait 3..7 sec (random) -> "To Village" (no line = wait for a res)
//     SetReturnTeleport('_bbs_teleport?id=NN&fromtown=N');  // after the revive: this bypass teleports us to the spot
//     AddReturnPoint(x, y, z);             // optional, any number: after the teleport run over these points
//     SetPveTeleport(NpcID, 'bypass');     // INSTEAD of SetReturnTeleport: PvE zone - talk to this NPC
//                                          //   (target + dialog) and send the bypass from its dialog
//     SetPveNpcPoint(x, y, z);             // optional: walk here first (the NPC stands at this point)
//     RunFarm();
//   end.
//
// One cycle:
//   PULL : run towards the nearest free mob, stop at the cast distance from it (inside the Provoke
//          radius), press Provoke with NO target -> the pile runs to us -> next pile ...
//          until PackSize mobs are on us
//   FIGHT: Provoke every ProvokeEveryMs, the fight skills in priority order whenever they are out of
//          reuse (pressed with DUseSkill, no waiting), auto attack in between
//   LOOT : pick up the drop around, then the next pull
// Farm area: the zone active in the bot, or (none) FarmRadius around the start point.
// Death: no SetTownRevive = wait for a resurrection. With SetTownRevive: random 3..7 sec ->
// "To Village" -> SetReturnTeleport bypass (or SetPveTeleport: talk to the NPC + its bypass) ->
// run over the AddReturnPoint points -> farm on.

interface

uses SysUtils, Classes;

// supplies for AddSupply (value = inventory item ID), same as necro_fight.pas / spot_farm.pas
const
  SOULSHOT_D                = 1463;
  SOULSHOT_C                = 1464;
  SOULSHOT_B                = 1465;
  SOULSHOT_A                = 1466;
  SOULSHOT_S                = 1467;
  BLESSED_SPIRITSHOT_D      = 3948;
  BLESSED_SPIRITSHOT_C      = 3949;
  BLESSED_SPIRITSHOT_B      = 3950;
  BLESSED_SPIRITSHOT_A      = 3951;
  BLESSED_SPIRITSHOT_S      = 3952;
  BEAST_SOULSHOT            = 6645;
  BEAST_BLESSED_SPIRITSHOT  = 6647;
  SPIRIT_ORE                = 3031;
  CURSED_BONE               = 2508;
  MANA_DRUG                 = 726;
  MANA_POTION               = 728;
  HEALING_POTION            = 1539;

procedure SetConfig(Name: string);
procedure SetInterface(Enabled: boolean);
procedure SetBuff(WatchBuffID: integer; Bypasses: array of string);
procedure SetProvoke(SkillID, CastDist: integer);
procedure SetPackSize(Count: integer);
procedure SetProvokeClose(Dist: integer);
procedure SetPullMaxDist(Dist: integer);
procedure SetProvokeEvery(Ms: integer);
procedure AddFightSkill(ID, MinMobs: integer);
procedure SetFarmRadius(Radius: integer);
procedure SetSkipForeign(Enabled: boolean);
procedure SetFightBuff(SkillID, BuffID: integer);
procedure AddSupply(ItemID: integer; MinCount, MaxCount: integer);
procedure AddIgnoreName(Name: string);
procedure SetRoam(Enabled: boolean);
procedure AddRoamPoint(X, Y, Z: integer);
procedure SetTownRevive(MinSec, MaxSec: integer);
procedure SetReturnTeleport(Bypass: string);
procedure AddReturnPoint(X, Y, Z: integer);
procedure SetPveTeleport(NpcID: integer; Bypass: string);
procedure SetPveNpcPoint(X, Y, Z: integer);
procedure RunFarm();

implementation

const
  REBUFF_TIME      = 600000;  // rebuff when the watched buff has less than this left (ms)
  REBUFF_COMBAT_MS = 30000;   // rebuff: wait at most this long for the combat flag to drop
  REBUFF_MAX_TRIES = 5;       // rebuff: bypass rounds out of combat before giving up for 60 sec
  AGGRO_DIST       = 1500;    // a mob "on us" farther than this is ignored (stuck / far away)
  PULL_MIN_HP      = 50;      // our HP % below this (and mobs on us) -> stop pulling, fight
  PULL_NOGAIN_MS   = 20000;   // no new mob on us this long -> fight what we have
  PULL_MAX_MS      = 120000;  // one pull at most this long
  PULL_RUN_MS      = 15000;   // cannot get into Provoke range of a mob this long -> skip it for a while
  PROVOKE_IN_DIST  = 150;     // outside the zone: Provoke anyway once this close to the mob (it is in the zone)
  PULL_REUSE_WAIT  = 15000;   // at the cast point wait for the Provoke reuse at most this long
  PULL_AGGRO_WAIT  = 1500;    // after Provoke wait this long for the pile to aggro
  MOVE_RESEND_MS   = 1500;    // repeat the run click every N ms (as necro_fight: more often = the server
                              //   rebuilds the path each time and we run back and forth)
  MOVE_BY_CLICK    = true;    // runs as a mouse-click packet (server path round walls / hills, as necro_fight);
                              //   false = the bot's DMoveTo
  CAST_CONFIRM_MS  = 1500;    // a press counts as cast when the skill goes into reuse within this
  SKILL_FAIL_MS    = 3000;    // a skill that did not cast is not pressed again for this long
  SKIP_MS          = 30000;   // a mob we could not reach is not pulled again for this long
  PICKUP_RANGE     = 600;     // pick up drops this close after a fight
  FIGHT_BUFF_WAIT  = 1500;    // SetFightBuff: after the cast wait this long for the buff to show on us
  FIGHT_BUFF_RETRY = 2000;    // SetFightBuff: not on us in the fight -> cast again not more often than this
  FOREIGN_MS       = 30000;   // a mob seen fought by somebody else is left alone this long
  FOREIGN_RANGE    = 650;     // no Provoke while a mob somebody else fights is this close to us (Provoke radius 600)
  MOBS_ROUND_RANGE = 300;
  // supplies (as necro_fight.pas)
  INVENTORY_PACKET = '14';    // RequestItemList: the server resends the inventory
  INVENTORY_WAIT   = 700;     // ms for the inventory to come
  ADENA_ID         = 57;
  BUY_WAIT         = 1200;    // ms after the last purchase before the check
  BUY_GAP          = 300;     // ms between two purchases
  SHOP_WAIT        = 500;     // ms after each shop bypass
  SHOP_OPEN        = 'PremShopList';
  MULTISELL_ID     = 7300;
  MULTISELL_OPEN   = '_bbs_multisell?id=7300';
  SUPPLY_CHECK_MS  = 60000;   // with nobody on us, look at the supplies once a minute     // AddFightSkill min mobs: live mobs this close to us are counted
  CONFIG_DIR       = '..\Configurations\';
  ROAM_STEP        = 400;     // roam: auto grid step
  ROAM_SCAN        = 5000;    // roam: the bot zone is scanned this far round the start point for grid points
  ROAM_SEEN        = 700;     // roam: points this close to us count as seen (visited)
  ROAM_REACHED     = 200;     // roam: "I am at the point"
  ROAM_RUN_MS      = 30000;   // roam: one run at most this long
  ROAM_STUCK_MS    = 3000;    // roam: not moving this long = no way there, take another point
  BACK_RUN_MS      = 30000;
  // death / return (SetTownRevive + SetReturnTeleport / SetPveTeleport)
  RESPAWN_SETTLE   = 4000;    // ms after we got up in town before doing anything
  TP_WAIT_MS       = 12000;   // after the teleport bypass: wait this long for the position to change
  TP_MOVED         = 2500;    // moved farther than this = the teleport happened
  TP_RETRIES       = 3;       // teleport tries in one return
  RETURN_RETRIES   = 5;       // whole returns (teleport + run) before giving up
  RET_REACHED      = 150;     // "I am at the return point"
  RET_POINT_MS     = 60000;   // one return point at most this long
  RET_STEP         = 1500;    // long return stretches are split into pieces of this length (as spot_farm)
  NPC_WALK_MS      = 60000;   // walk to the PvE NPC at most this long
  DLG_WAIT         = 1500;    // ms after the NPC dialog opens
  USE_FINDPATH     = true;    // runs follow the bot's FindPath (it goes round the avoid zones drawn on the
                              //   bot map, as necro_fight); false = one click straight at the goal
  PATH_REBUILD_MS  = 3000;    // FindPath: rebuild the path this often (the mob moves)
  PATH_GOAL_MOVED  = 200;     // FindPath: rebuild at once when the goal moved this far
  PATH_POINT_OK    = 150;     // FindPath: a path point counts as reached this close
  FIGHT_REACH      = 200;     // fight: the target farther than this and we do not move -> stuck
  FIGHT_STUCK_MS   = 2500;    // fight: not moving this long while the target is out of reach = stuck
  FIGHT_UNSTUCK_MS = 3000;    // fight: walk round on a FindPath path at most this long
  FIGHT_SKIP_MS    = 10000;   // fight: a target we got stuck on is left for this long (others first)   // outside the farm area with nobody on us: run back at most this long

var
  // settings (spot script), defaults in RunFarm
  ConfigName: string;
  UseInterface: boolean;
  BuffID: integer;
  BuffBypasses: array of string;
  ProvokeID, PullCastDist, PackSize, ProvokeEveryMs, FarmRadius: integer;
  ProvokeSet, PackSet, EverySet, RadiusSet: boolean;
  ProvokeClose, PullMaxDist: integer;        // SetProvokeClose / SetPullMaxDist
  CloseSet, MaxDistSet: boolean;
  FightSkills: array of integer;
  FightMinMobs: array of integer;            // AddFightSkill 2nd param: min mobs round us (0 = always)
  FailUntil: array of cardinal;
  IgnoreNames: array of string;
  SkipForeign, ForeignSet: boolean;          // SetSkipForeign
  ForeignOID: array[0..31] of integer;       // mobs seen fought by somebody else ...
  ForeignUntil: array[0..31] of cardinal;    // ... left alone until this tick
  ForeignHead: integer;
  OursOID: array[0..63] of integer;          // mobs that were on us (their lost HP is ours, not somebody's)
  OursHead: integer;
  SupplyItems, SupplyMin, SupplyMax: array of integer;   // AddSupply
  LastSupplyCheck: cardinal;
  FightBuffSkill, FightBuffID: integer;      // SetFightBuff (0 = none)
  FightBuffTry: cardinal;
  RoamOn: boolean;
  RoamX, RoamY, RoamZ: array of integer;     // roam points (AddRoamPoint or the auto grid)
  RoamSeenAt: array of cardinal;             // when we were near each point (0 = never)
  RoamUser: boolean;                         // points from AddRoamPoint
  ReviveMinS, ReviveMaxS: integer;           // SetTownRevive (0 = wait for a res, no town)
  ReturnBypass: string;                      // SetReturnTeleport ('' = none)
  RetX, RetY, RetZ: array of integer;        // AddReturnPoint: run after the teleport
  PveNpcID: integer;                         // SetPveTeleport (0 = none)
  PveBypass: string;
  PveNpcX, PveNpcY, PveNpcZ: integer;        // SetPveNpcPoint
  PveNpcPointSet: boolean;

  // state
  SkipOID: array[0..15] of integer;
  SkipUntil: array[0..15] of cardinal;
  SkipHead: integer;
  UseRadius: boolean;
  HomeX, HomeY, HomeZ: integer;
  LastProvoke: cardinal;

// ===================== setters =====================

procedure SetConfig(Name: string);
begin
  ConfigName := Name;
end;

procedure SetInterface(Enabled: boolean);
begin
  UseInterface := Enabled;
end;

procedure SetBuff(WatchBuffID: integer; Bypasses: array of string);
var i: integer;
begin
  BuffID := WatchBuffID;
  SetLength(BuffBypasses, Length(Bypasses));
  for i := 0 to Length(Bypasses) - 1 do BuffBypasses[i] := Bypasses[i];
end;

procedure SetProvoke(SkillID, CastDist: integer);
begin
  ProvokeID := SkillID;
  PullCastDist := CastDist;
  if PullCastDist <= 100 then PullCastDist := 550;
  ProvokeSet := true;
end;

procedure SetPackSize(Count: integer);
begin
  PackSize := Count;
  if PackSize < 1 then PackSize := 1;
  PackSet := true;
end;

procedure SetProvokeClose(Dist: integer);
begin
  ProvokeClose := Dist;
  CloseSet := true;
end;

procedure SetPullMaxDist(Dist: integer);
begin
  PullMaxDist := Dist;
  MaxDistSet := true;
end;

procedure SetProvokeEvery(Ms: integer);
begin
  ProvokeEveryMs := Ms;
  EverySet := true;
end;

procedure AddFightSkill(ID, MinMobs: integer);
var n: integer;
begin
  n := Length(FightSkills);
  SetLength(FightSkills, n + 1);
  SetLength(FailUntil, n + 1);
  SetLength(FightMinMobs, n + 1);
  FightSkills[n] := ID;
  FightMinMobs[n] := MinMobs;
  FailUntil[n] := 0;
end;

procedure AddSupply(ItemID: integer; MinCount, MaxCount: integer);
var n: integer;
begin
  n := Length(SupplyItems);
  SetLength(SupplyItems, n + 1);
  SetLength(SupplyMin, n + 1);
  SetLength(SupplyMax, n + 1);
  SupplyItems[n] := ItemID;
  SupplyMin[n] := MinCount;
  SupplyMax[n] := MaxCount;
end;

procedure SetSkipForeign(Enabled: boolean);
begin
  SkipForeign := Enabled;
  ForeignSet := true;
end;

procedure SetFightBuff(SkillID, BuffID: integer);
begin
  FightBuffSkill := SkillID;
  if BuffID > 0 then FightBuffID := BuffID else FightBuffID := SkillID;
end;

procedure SetFarmRadius(Radius: integer);
begin
  FarmRadius := Radius;
  RadiusSet := true;
end;

procedure AddIgnoreName(Name: string);
var n: integer;
begin
  n := Length(IgnoreNames);
  SetLength(IgnoreNames, n + 1);
  IgnoreNames[n] := LowerCase(Name);
end;

procedure SetRoam(Enabled: boolean);
begin
  RoamOn := Enabled;
end;

procedure AddRoamPoint(X, Y, Z: integer);
var n: integer;
begin
  n := Length(RoamX);
  SetLength(RoamX, n + 1);
  SetLength(RoamY, n + 1);
  SetLength(RoamZ, n + 1);
  SetLength(RoamSeenAt, n + 1);
  RoamX[n] := X;
  RoamY[n] := Y;
  RoamZ[n] := Z;
  RoamSeenAt[n] := 0;
  RoamUser := true;
  RoamOn := true;
end;

// died -> wait MinSec..MaxSec (random) -> "To Village". Without this line the script
// just waits for a resurrection where it lies (old behaviour)
procedure SetTownRevive(MinSec, MaxSec: integer);
begin
  ReviveMinS := MinSec;
  ReviveMaxS := MaxSec;
  if ReviveMinS < 1 then ReviveMinS := 1;
  if ReviveMaxS < ReviveMinS then ReviveMaxS := ReviveMinS;
end;

// after the revive in town: this bypass teleports us to the spot (sent straight to the server,
// as the buff bypasses)
procedure SetReturnTeleport(Bypass: string);
begin
  ReturnBypass := Bypass;
end;

// after the teleport: run over these points (any number) - the last one should be on the spot /
// inside the bot zone. No points = farm from where the teleport dropped us
procedure AddReturnPoint(X, Y, Z: integer);
var n: integer;
begin
  n := Length(RetX);
  SetLength(RetX, n + 1);
  SetLength(RetY, n + 1);
  SetLength(RetZ, n + 1);
  RetX[n] := X;
  RetY[n] := Y;
  RetZ[n] := Z;
end;

// PvE zone INSTEAD of SetReturnTeleport: find this NPC, talk to it (target + dialog) and send
// the bypass from its dialog. SetPveTeleport set = it wins over SetReturnTeleport
procedure SetPveTeleport(NpcID: integer; Bypass: string);
begin
  PveNpcID := NpcID;
  PveBypass := Bypass;
end;

// optional: the PvE NPC stands here - walk to this point first (no line = the NPC must be in sight)
procedure SetPveNpcPoint(X, Y, Z: integer);
begin
  PveNpcX := X;
  PveNpcY := Y;
  PveNpcZ := Z;
  PveNpcPointSet := true;
end;

// other players' summons, chests: never pulled / hit
procedure LoadIgnoreNames();
begin
  AddIgnoreName('Treasure Chest');
  AddIgnoreName('Servitor');
  AddIgnoreName('Shadow');
  AddIgnoreName('Silhouette');
  AddIgnoreName('Soulless');
  AddIgnoreName('Nightshade');
  AddIgnoreName('Reanimated Man');
  AddIgnoreName('Corrupted Man');
  AddIgnoreName('Cursed Man');
  AddIgnoreName('Big Boom');
  AddIgnoreName('Kat the Cat');
  AddIgnoreName('Feline Queen');
  AddIgnoreName('Feline King');
  AddIgnoreName('Merrow the Unicorn');
  AddIgnoreName('Boxer the Unicorn');
  AddIgnoreName('Mirage the Unicorn');
  AddIgnoreName('Magnus the Unicorn');
  AddIgnoreName('Spectral Lord');
  AddIgnoreName('Toy Knight');
  AddIgnoreName('Cougar');
  AddIgnoreName('Soulgazer');
  AddIgnoreName('Dark Panther');
end;

// ===================== helpers =====================

function IsOnline(): boolean;
begin
  result := Engine.Status = lsOnline;
end;

function BuffTime(ID: integer): cardinal;
var i: integer;
begin
  result := 0;
  for i := 0 to User.Buffs.Count - 1 do
    if User.Buffs.Items(i).ID = ID then begin
      result := User.Buffs.Items(i).EndTime;
      exit;
    end;
end;

function HasSkill(ID: integer): boolean;
var i, SID: integer;
begin
  result := false;
  for i := 0 to SkillList.Count - 1 do begin
    SID := SkillList(i).ID;
    if SID = ID then begin
      result := true;
      exit;
    end;
  end;
end;

// skill in reuse or disabled right now (unknown skill -> false)
function SkillBusy(ID: integer): boolean;
var i, SID: integer;
  Left: cardinal;
begin
  result := false;
  for i := 0 to SkillList.Count - 1 do begin
    SID := SkillList(i).ID;
    if SID = ID then begin
      Left := SkillList(i).EndTime;
      result := (Left > 0) or SkillList(i).Disabled;
      exit;
    end;
  end;
end;

// press the skill without waiting for the cast; true = it went into reuse (it was cast)
function TryCast(ID: integer): boolean;
var Waited: integer;
begin
  result := false;
  if SkillBusy(ID) then exit;
  Engine.DUseSkill(ID, false, false);
  Waited := 0;
  while (not SkillBusy(ID)) and (Waited < CAST_CONFIRM_MS) and (not User.Dead) do begin
    Delay(50);
    Waited := Waited + 50;
  end;
  result := SkillBusy(ID);
  if result then
    Engine.Msg('[WL]', 'Skill ' + IntToStr(ID), 0)
  else
    Engine.Msg('[WL]', 'Skill ' + IntToStr(ID) + ' pressed but NOT cast (MP / range / ID?)', 0);
end;

function InFarmArea(X, Y, Z: integer): boolean;
var DX, DY: double;
begin
  if UseRadius then begin
    DX := X - HomeX;
    DY := Y - HomeY;
    result := Sqrt(DX * DX + DY * DY) <= FarmRadius;
  end else
    result := Engine.InZone(X, Y, Z);
end;

// we stand inside the farm area (locals: User.X straight into Engine calls crashed)
function UserInArea(): boolean;
var UX, UY, UZ: integer;
begin
  UX := User.X;
  UY := User.Y;
  UZ := User.Z;
  result := InFarmArea(UX, UY, UZ);
end;

// our pet / summon, or a name on the ignore list
function IsIgnored(i: integer): boolean;
var j, OID, PetOID: integer;
  N: string;
begin
  result := true;
  OID := NpcList(i).OID;
  for j := 0 to PetList.Count - 1 do begin
    PetOID := PetList(j).OID;
    if OID = PetOID then exit;
  end;
  result := false;
  N := LowerCase(NpcList(i).Name);
  for j := 0 to Length(IgnoreNames) - 1 do
    if N = IgnoreNames[j] then begin
      result := true;
      exit;
    end;
end;

// alive mob that attacks / chases us and is not far
function IsAggro(i: integer): boolean;
var Atk, Tgt, NX, NY, NZ: integer;
begin
  result := false;
  if i >= NpcList.Count then exit;
  if NpcList(i).Dead then exit;
  Atk := NpcList(i).AtkOID;
  Tgt := 0;
  try
    Tgt := NpcList(i).Target.OID;
  except
    Tgt := 0;
  end;
  if (Atk <> User.OID) and (Tgt <> User.OID) then exit;
  NX := NpcList(i).X;
  NY := NpcList(i).Y;
  NZ := NpcList(i).Z;
  result := User.DistTo(NX, NY, NZ) < AGGRO_DIST;
end;

// ===================== mobs somebody else fights =====================

function IsOurs(OID: integer): boolean;
var k: integer;
begin
  result := false;
  for k := 0 to 63 do
    if OursOID[k] = OID then begin
      result := true;
      exit;
    end;
end;

procedure MarkOurs(OID: integer);
begin
  if IsOurs(OID) then exit;
  OursOID[OursHead] := OID;
  OursHead := (OursHead + 1) mod 64;
end;

function IsOurPet(OID: integer): boolean;
var j, PetOID: integer;
begin
  result := false;
  if OID = 0 then exit;
  for j := 0 to PetList.Count - 1 do begin
    PetOID := PetList(j).OID;
    if OID = PetOID then begin
      result := true;
      exit;
    end;
  end;
end;

// OID is a player we see (CharList, not us) or another player's summon / pet (an ignored NPC that is
// not ours). Anything else (0, the mob itself, a stale / unknown OID) is NOT somebody fighting it
function IsOtherFighter(OID: integer): boolean;
var j, COID, NOID: integer;
begin
  result := false;
  if (OID = 0) or (OID = User.OID) or IsOurPet(OID) then exit;
  for j := 0 to CharList.Count - 1 do begin
    COID := CharList(j).OID;
    if COID = OID then begin
      result := true;
      exit;
    end;
  end;
  for j := 0 to NpcList.Count - 1 do begin
    NOID := NpcList(j).OID;
    if NOID = OID then begin
      result := IsIgnored(j);          // a summon / pet name from the ignore list
      exit;
    end;
  end;
end;

function InForeignList(OID: integer): boolean;
var k: integer;
begin
  result := false;
  for k := 0 to 31 do
    if (ForeignOID[k] = OID) and (GetTickCount < ForeignUntil[k]) then begin
      result := true;
      exit;
    end;
end;

// somebody else fights this mob: it attacks / targets another player (or his pet). Seen once -> left alone for FOREIGN_MS. A mob on us is never foreign
function IsForeign(i: integer): boolean;
var OID, Atk, Tgt: integer;
begin
  result := false;
  if not SkipForeign then exit;
  if NpcList(i).Dead or IsAggro(i) then exit;
  OID := NpcList(i).OID;
  if InForeignList(OID) then begin
    result := true;
    exit;
  end;
  Atk := NpcList(i).AtkOID;
  Tgt := 0;
  try
    Tgt := NpcList(i).Target.OID;
  except
    Tgt := 0;
  end;
  // only a REAL other player / his summon counts: the bot keeps old / unknown OIDs in AtkOID / Target
  // for idle mobs - with the plain "not us" check every mob looked foreign and nothing was pulled
  if (Atk <> OID) and IsOtherFighter(Atk) then result := true;
  if (not result) and (Tgt <> OID) and IsOtherFighter(Tgt) then result := true;
  // (no "lost HP" check: the bot does not know the HP of a mob that is not targeted - every mob
  // looked hit by somebody and nothing was ever pulled)
  if result then begin
    ForeignOID[ForeignHead] := OID;
    ForeignUntil[ForeignHead] := GetTickCount + FOREIGN_MS;
    ForeignHead := (ForeignHead + 1) mod 32;
  end;
end;

// a mob somebody else fights is within FOREIGN_RANGE of us: Provoke would take it from him
function ForeignNear(): boolean;
var i, NX, NY, NZ: integer;
begin
  result := false;
  if not SkipForeign then exit;
  for i := 0 to NpcList.Count - 1 do begin
    if NpcList(i).Dead or IsIgnored(i) then continue;
    NX := NpcList(i).X;
    NY := NpcList(i).Y;
    NZ := NpcList(i).Z;
    if User.DistTo(NX, NY, NZ) > FOREIGN_RANGE then continue;
    if IsForeign(i) then begin
      result := true;
      exit;
    end;
  end;
end;

function CountAggro(): integer;
var i: integer;
begin
  result := 0;
  for i := 0 to NpcList.Count - 1 do
    if IsAggro(i) then begin
      Inc(result);
      MarkOurs(NpcList(i).OID);      // its lost HP is ours from now on
    end;
end;

function NpcIdx(OID: integer): integer;
var i: integer;
begin
  result := -1;
  for i := 0 to NpcList.Count - 1 do
    if NpcList(i).OID = OID then begin
      result := i;
      exit;
    end;
end;

function Skipped(OID: integer): boolean;
var k: integer;
begin
  result := false;
  for k := 0 to 15 do
    if (SkipOID[k] = OID) and (GetTickCount < SkipUntil[k]) then begin
      result := true;
      exit;
    end;
end;

procedure Skip(OID: integer);
begin
  SkipOID[SkipHead] := OID;
  SkipUntil[SkipHead] := GetTickCount + SKIP_MS;
  SkipHead := (SkipHead + 1) mod 16;
end;

function HexLE32(Value: integer): string;
begin
  result := IntToHex(Value and $FF, 2) + IntToHex((Value shr 8) and $FF, 2) +
            IntToHex((Value shr 16) and $FF, 2) + IntToHex((Value shr 24) and $FF, 2);
end;

// one run order, non-blocking (as necro_fight MoveServer): the packet the client sends on a mouse
// click (MoveBackwardToLocation 0F: target X Y Z, our X Y Z, 1 = by mouse) - the server builds the
// path round walls / hills itself
procedure MoveServer(X, Y, Z: integer);
var UX, UY, UZ: integer;
begin
  if not MOVE_BY_CLICK then begin
    Engine.DMoveTo(X, Y, Z);
    exit;
  end;
  UX := User.X;
  UY := User.Y;
  UZ := User.Z;
  Engine.SendToServer('0F' + HexLE32(X) + HexLE32(Y) + HexLE32(Z) +
    HexLE32(UX) + HexLE32(UY) + HexLE32(UZ) + HexLE32(1));
end;

// stop running: a click where we stand
procedure StopMove();
var UX, UY, UZ: integer;
begin
  UX := User.X;
  UY := User.Y;
  UZ := User.Z;
  MoveServer(UX, UY, UZ);
end;

// ===================== FindPath runs (as necro_fight: round the avoid zones of the bot map) =====================

var
  PathX, PathY: array of integer;     // the path points (FindPath), the goal is the last one
  PathIdx: integer;
  PathTX, PathTY: integer;            // the goal the path was built for
  PathBuilt, PathLastMove: cardinal;
  PathWarned: boolean;

// value of a FindPath list item: the list holds the numbers themselves (not pointers)
function PathVal(L: TList; i: integer): integer;
begin
  result := integer(L[i]);
end;

// a new goal: build the path again on the next PathTo
procedure PathReset();
begin
  SetLength(PathX, 0);
  SetLength(PathY, 0);
  PathIdx := 0;
  PathBuilt := 0;
  PathLastMove := 0;
end;

// FindPath from us to the goal: X, Y, X, Y... checked to be near us; anything odd -> straight
procedure BuildPath(TX, TY: integer);
var L: TList;
  i, n, Cnt, UX, UY, PX, PY: integer;
  Ok, Valid: boolean;
begin
  SetLength(PathX, 0);
  SetLength(PathY, 0);
  PathIdx := 0;
  PathTX := TX;
  PathTY := TY;
  PathBuilt := GetTickCount;
  PathLastMove := 0;
  UX := User.X;
  UY := User.Y;
  L := TList.Create;
  try
    Ok := Engine.FindPath(UX, UY, TX, TY, L);
    Cnt := L.Count;
    if Ok and (Cnt >= 2) and (Cnt mod 2 = 0) then begin
      Valid := true;
      i := 0;
      while i + 1 < Cnt do begin
        PX := PathVal(L, i);
        PY := PathVal(L, i + 1);
        if (Abs(PX - UX) > 10000) or (Abs(PY - UY) > 10000) then begin Valid := false; break; end;
        i := i + 2;
      end;
      if Valid then begin
        i := 0;
        while i + 1 < Cnt do begin
          n := Length(PathX);
          SetLength(PathX, n + 1);
          SetLength(PathY, n + 1);
          PathX[n] := PathVal(L, i);
          PathY[n] := PathVal(L, i + 1);
          i := i + 2;
        end;
      end else if not PathWarned then begin
        Engine.Msg('[WL]', 'FindPath: unexpected numbers, walking straight', 128);
        PathWarned := true;
      end;
    end;
  except
    if not PathWarned then Engine.Msg('[WL]', 'FindPath: could not read the path, walking straight', 128);
    PathWarned := true;
  end;
  L.Free;
end;

// one step towards the goal, non-blocking (call it again and again): the next point of the FindPath
// path by a click (server path between the points), the goal itself after the last point
procedure PathTo(TX, TY, TZ: integer);
var UX, UY, UZ, PZ: integer;
  DX, DY: double;
begin
  if not USE_FINDPATH then begin
    if (PathLastMove = 0) or (GetTickCount - PathLastMove >= MOVE_RESEND_MS) then begin
      MoveServer(TX, TY, TZ);
      PathLastMove := GetTickCount;
    end;
    exit;
  end;
  DX := TX - PathTX;
  DY := TY - PathTY;
  if (PathBuilt = 0) or (GetTickCount - PathBuilt >= PATH_REBUILD_MS) or
     (Sqrt(DX * DX + DY * DY) > PATH_GOAL_MOVED) then BuildPath(TX, TY);

  UX := User.X;
  UY := User.Y;
  UZ := User.Z;
  while PathIdx < Length(PathX) do begin
    DX := PathX[PathIdx] - UX;
    DY := PathY[PathIdx] - UY;
    if Sqrt(DX * DX + DY * DY) >= PATH_POINT_OK then break;
    Inc(PathIdx);
    PathLastMove := 0;               // the next point: click at once
  end;
  if (PathLastMove <> 0) and (GetTickCount - PathLastMove < MOVE_RESEND_MS) then exit;
  if PathIdx >= Length(PathX) - 1 then
    MoveServer(TX, TY, TZ)           // the last stretch: the goal itself, with its own Z
  else begin
    PZ := UZ;
    MoveServer(PathX[PathIdx], PathY[PathIdx], PZ);
  end;
  PathLastMove := GetTickCount;
end;

// ===================== pull =====================

// nearest free mob (not on us, not ignored, not skipped) inside the farm area; 0 = none
function FindFreeMob(): integer;
var i, NX, NY, NZ: integer;
  D, BestD: double;
begin
  result := 0;
  BestD := 999999;
  for i := 0 to NpcList.Count - 1 do begin
    if NpcList(i).Dead then continue;
    if IsIgnored(i) or IsAggro(i) then continue;
    if Skipped(NpcList(i).OID) then continue;
    if IsForeign(i) then continue;        // somebody else fights it
    NX := NpcList(i).X;
    NY := NpcList(i).Y;
    NZ := NpcList(i).Z;
    if not InFarmArea(NX, NY, NZ) then continue;
    D := User.DistTo(NX, NY, NZ);
    if D < BestD then begin
      BestD := D;
      result := NpcList(i).OID;
    end;
  end;
end;

// why no free mob: counts of the visible mobs by the reason they are not taken (written to the bot chat)
procedure ReportMobs();
var i, NX, NY, NZ, Alive, Ign, Aggro, Skip_, OutZone, Foreign, Free: integer;
begin
  Alive := 0; Ign := 0; Aggro := 0; Skip_ := 0; OutZone := 0; Foreign := 0; Free := 0;
  for i := 0 to NpcList.Count - 1 do begin
    if NpcList(i).Dead then continue;
    Inc(Alive);
    if IsIgnored(i) then begin Inc(Ign); continue; end;
    if IsAggro(i) then begin Inc(Aggro); continue; end;
    if Skipped(NpcList(i).OID) then begin Inc(Skip_); continue; end;
    NX := NpcList(i).X;
    NY := NpcList(i).Y;
    NZ := NpcList(i).Z;
    if not InFarmArea(NX, NY, NZ) then begin Inc(OutZone); continue; end;
    if IsForeign(i) then begin Inc(Foreign); continue; end;
    Inc(Free);
  end;
  Engine.Msg('[WL]', 'Mobs: ' + IntToStr(Alive) + ' alive, ' + IntToStr(Ign) + ' ignored, ' + IntToStr(Aggro) +
    ' on us, ' + IntToStr(Skip_) + ' skipped, ' + IntToStr(OutZone) + ' out of the zone, ' + IntToStr(Foreign) +
    ' foreign, ' + IntToStr(Free) + ' free', 0);
end;

// run to the mob by the server path (a click on it, repeated every MOVE_RESEND_MS - as necro_fight)
// and stop as soon as it is within the cast distance: Provoke with NO target. The mob did not aggro
// after it -> run up to ProvokeClose and Provoke once more; still nothing -> skip the mob for a while
procedure PullPile(OID: integer);
var Idx, MX, MY, MZ, Before, Waited, CastDist: integer;
  Started, LastMove: cardinal;
  MName: string;
  Closer: boolean;
begin
  Started := GetTickCount;
  LastMove := 0;
  CastDist := PullCastDist;
  Closer := false;                     // the 2nd, closer try is going on
  PathReset();
  while (not User.Dead) and IsOnline() do begin
    Idx := NpcIdx(OID);
    if (Idx < 0) or NpcList(Idx).Dead or IsAggro(Idx) then exit;   // gone / already on us
    MX := NpcList(Idx).X;
    MY := NpcList(Idx).Y;
    MZ := NpcList(Idx).Z;
    MName := NpcList(Idx).Name;

    // the mob walked out of the farm area: leave it (we never chase out of the zone)
    if not InFarmArea(MX, MY, MZ) then begin
      Engine.Msg('[WL]', MName + ' left the zone, skipping it', 0);
      Skip(OID);
      exit;
    end;

    // Provoke only from INSIDE the farm area (else it pulls the mobs outside the zone): outside ->
    // keep running towards the mob (it is inside), we come into the zone on the way
    if (User.DistTo(MX, MY, MZ) <= CastDist) and (UserInArea() or (User.DistTo(MX, MY, MZ) <= PROVOKE_IN_DIST)) then begin
      StopMove();
      if ForeignNear() then begin
        Engine.Msg('[WL]', 'Somebody fights mobs next to ' + MName + ' - no Provoke here, skipping it', 0);
        Skip(OID);
        exit;
      end;
      Waited := 0;
      while SkillBusy(ProvokeID) and (Waited < PULL_REUSE_WAIT) and (not User.Dead) do begin
        Delay(100);
        Waited := Waited + 100;
      end;
      if User.Dead then exit;
      Before := CountAggro();
      Engine.Msg('[WL]', 'Provoke at ' + MName + ' from ' + IntToStr(Round(User.DistTo(MX, MY, MZ))), 0);
      if TryCast(ProvokeID) then begin
        LastProvoke := GetTickCount;
        Waited := 0;
        while (CountAggro() = Before) and (Waited < PULL_AGGRO_WAIT) do begin
          Delay(100);
          Waited := Waited + 100;
        end;
        Delay(300);                  // the rest of the pile
      end;
      // did OUR mob aggro?
      Idx := NpcIdx(OID);
      if (Idx < 0) or NpcList(Idx).Dead or IsAggro(Idx) then exit;
      if (not Closer) and (ProvokeClose > 0) and (ProvokeClose < CastDist) then begin
        Engine.Msg('[WL]', MName + ' did not aggro, running up to ' + IntToStr(ProvokeClose) + ' for a 2nd Provoke', 0);
        CastDist := ProvokeClose;
        Closer := true;
        Started := GetTickCount;     // a new run
        LastMove := 0;
        continue;
      end;
      Engine.Msg('[WL]', MName + ' did not aggro, skipping it', 0);
      Skip(OID);
      exit;
    end;

    if GetTickCount - Started > PULL_RUN_MS then begin
      Engine.Msg('[WL]', 'Cannot get to ' + MName + ', skipping it', 0);
      Skip(OID);
      exit;
    end;

    PathTo(MX, MY, MZ);               // round the avoid zones; the distance is checked every 100 ms
    Delay(100);
  end;
end;

var
  LastReportMobs: cardinal;

// ReportMobs at most once every 10 sec (while waiting without roam)
procedure ReportMobsOnce();
begin
  if (LastReportMobs > 0) and (GetTickCount - LastReportMobs < 10000) then exit;
  LastReportMobs := GetTickCount;
  Engine.Msg('[WL]', 'No free mobs, waiting here', 0);
  ReportMobs();
end;

// ===================== roam (run over the map) =====================

// no AddRoamPoint: a grid over the farm area (the bot zone / the radius round the start point)
procedure BuildRoamGrid();
var X, Y, Lim, n: integer;
begin
  if RoamUser then exit;
  SetLength(RoamX, 0);
  SetLength(RoamY, 0);
  SetLength(RoamZ, 0);
  SetLength(RoamSeenAt, 0);
  if UseRadius then Lim := FarmRadius else Lim := ROAM_SCAN;
  X := HomeX - Lim;
  while X <= HomeX + Lim do begin
    Y := HomeY - Lim;
    while Y <= HomeY + Lim do begin
      if InFarmArea(X, Y, HomeZ) then begin
        n := Length(RoamX);
        SetLength(RoamX, n + 1);
        SetLength(RoamY, n + 1);
        SetLength(RoamZ, n + 1);
        SetLength(RoamSeenAt, n + 1);
        RoamX[n] := X;
        RoamY[n] := Y;
        RoamZ[n] := HomeZ;
        RoamSeenAt[n] := 0;
      end;
      Y := Y + ROAM_STEP;
    end;
    X := X + ROAM_STEP;
  end;
  if Length(RoamX) = 0 then
    Engine.Msg('[WL]', 'Roam: no grid points in the farm area - roam is OFF (use AddRoamPoint)', 128)
  else
    Engine.Msg('[WL]', 'Roam: ' + IntToStr(Length(RoamX)) + ' points over the farm area', 128);
end;

// points near us are seen now
procedure RoamMarkSeen();
var k, UX, UY: integer;
  DX, DY: double;
begin
  UX := User.X;
  UY := User.Y;
  for k := 0 to Length(RoamX) - 1 do begin
    DX := RoamX[k] - UX;
    DY := RoamY[k] - UY;
    if Sqrt(DX * DX + DY * DY) <= ROAM_SEEN then RoamSeenAt[k] := GetTickCount;
  end;
end;

// the point not seen longest (never seen first); same age -> the nearest. -1 = no points
function RoamPick(): integer;
var k, UX, UY: integer;
  Age, BestAge: cardinal;
  D, BestD, DX, DY: double;
begin
  result := -1;
  BestAge := 0;
  BestD := 999999999;
  UX := User.X;
  UY := User.Y;
  for k := 0 to Length(RoamX) - 1 do begin
    if RoamSeenAt[k] = 0 then Age := $7FFFFFFF else Age := GetTickCount - RoamSeenAt[k];
    DX := RoamX[k] - UX;
    DY := RoamY[k] - UY;
    D := Sqrt(DX * DX + DY * DY);
    if (result < 0) or (Age > BestAge) or ((Age = BestAge) and (D < BestD)) then begin
      BestAge := Age;
      BestD := D;
      result := k;
    end;
  end;
end;

// one run to the roam point; stops as soon as a free mob is in sight or a new mob is on us
procedure RoamStep();
var k, TX, TY, TZ, UX, UY, LastX, LastY, Start: integer;
  Started, MovedAt, LastMove: cardinal;
  DX, DY: double;
begin
  RoamMarkSeen();
  k := RoamPick();
  if k < 0 then begin
    Delay(1000);                       // no roam points: just wait
    exit;
  end;
  TX := RoamX[k];
  TY := RoamY[k];
  TZ := RoamZ[k];
  Engine.Msg('[WL]', 'No mobs in sight, running to ' + IntToStr(TX) + ', ' + IntToStr(TY), 0);
  ReportMobs();
  Start := CountAggro();
  Started := GetTickCount;
  MovedAt := Started;
  LastMove := 0;
  PathReset();
  LastX := User.X;
  LastY := User.Y;
  while (not User.Dead) and IsOnline() do begin
    RoamMarkSeen();
    UX := User.X;
    UY := User.Y;
    DX := TX - UX;
    DY := TY - UY;
    if Sqrt(DX * DX + DY * DY) < ROAM_REACHED then exit;
    if FindFreeMob() <> 0 then exit;              // a mob to pull
    if CountAggro() > Start then exit;            // a new mob is on us
    if GetTickCount - Started > ROAM_RUN_MS then exit;
    DX := UX - LastX;
    DY := UY - LastY;
    if Sqrt(DX * DX + DY * DY) >= 50 then begin
      MovedAt := GetTickCount;
      LastX := UX;
      LastY := UY;
    end else if GetTickCount - MovedAt > ROAM_STUCK_MS then begin
      Engine.Msg('[WL]', 'Roam: cannot get there, another point', 0);
      RoamSeenAt[k] := GetTickCount;              // taken as visited: another point next time
      exit;
    end;
    PathTo(TX, TY, TZ);
    Delay(100);
  end;
end;

// distance from us to the mob; huge if it is gone
function MobDist(OID: integer): integer;
var Idx, NX, NY, NZ: integer;
begin
  result := 999999;
  Idx := NpcIdx(OID);
  if Idx < 0 then exit;
  NX := NpcList(Idx).X;
  NY := NpcList(Idx).Y;
  NZ := NpcList(Idx).Z;
  result := Round(User.DistTo(NX, NY, NZ));
end;

// outside the farm area with nobody on us (after a fight / a chase): run back in - to the start point,
// stop as soon as we are inside
var
  LastBackTry: cardinal;

procedure BackToArea();
var Started, LastMove: cardinal;
begin
  if UserInArea() then begin
    LastBackTry := 0;
    exit;
  end;
  Engine.Msg('[WL]', 'Outside the zone, running back in', 0);
  Started := GetTickCount;
  LastMove := 0;
  PathReset();
  while (not User.Dead) and IsOnline() and (not UserInArea()) do begin
    if CountAggro() > 0 then exit;     // somebody hits us: fight first
    if GetTickCount - Started > BACK_RUN_MS then begin
      Engine.Msg('[WL]', 'Could not get back into the zone in ' + IntToStr(BACK_RUN_MS div 1000) + ' sec', 128);
      exit;
    end;
    PathTo(HomeX, HomeY, HomeZ);
    Delay(100);
  end;
  StopMove();
  if UserInArea() then LastBackTry := 0;   // back in: next time again at once
end;

// pull piles until PackSize mobs are on us (or HP low / nothing more / too long)
procedure Pull();
var Cnt, Prev, OID: integer;
  Started, LastGain: cardinal;
begin
  Started := GetTickCount;
  LastGain := GetTickCount;
  Prev := -1;
  while (not User.Dead) and IsOnline() do begin
    Cnt := CountAggro();
    if Cnt <> Prev then begin
      if Cnt > Prev then LastGain := GetTickCount;
      Engine.Msg('[WL]', 'On us ' + IntToStr(Cnt) + '/' + IntToStr(PackSize), 0);
      Prev := Cnt;
    end;
    if Cnt >= PackSize then exit;
    if (Cnt = 0) and (not UserInArea()) and ((LastBackTry = 0) or (GetTickCount - LastBackTry > 60000)) then begin
      LastBackTry := GetTickCount;     // could not get in: pull from here, try again in a minute
      BackToArea();
      continue;
    end;
    if Cnt > 0 then begin
      if User.HP < PULL_MIN_HP then begin
        Engine.Msg('[WL]', 'HP low, fighting ' + IntToStr(Cnt), 0);
        exit;
      end;
      if GetTickCount - LastGain > PULL_NOGAIN_MS then begin
        Engine.Msg('[WL]', 'No new mobs ' + IntToStr(PULL_NOGAIN_MS div 1000) + ' sec, fighting ' + IntToStr(Cnt), 0);
        exit;
      end;
      if GetTickCount - Started > PULL_MAX_MS then begin
        Engine.Msg('[WL]', 'Pull time is over, fighting ' + IntToStr(Cnt), 0);
        exit;
      end;
    end;

    OID := FindFreeMob();

    // mobs on us and the next pile is far (or none in sight) -> fight what we have
    if (Cnt > 0) and (OID <> 0) and (PullMaxDist > 0) and (MobDist(OID) > PullMaxDist) then begin
      Engine.Msg('[WL]', 'Next mobs farther than ' + IntToStr(PullMaxDist) + ', fighting ' + IntToStr(Cnt), 0);
      exit;
    end;

    if OID = 0 then begin
      if Cnt > 0 then begin
        Engine.Msg('[WL]', 'No more free mobs in sight, fighting ' + IntToStr(Cnt), 0);
        exit;
      end;
      if RoamOn then begin
        RoamStep();                     // nothing around: run over the map
      end else begin
        // nothing around: stand where we are and wait for the respawn (no run anywhere)
        ReportMobsOnce();
        Delay(1000);
      end;
      Started := GetTickCount;
      LastGain := GetTickCount;
      continue;
    end;
    PullPile(OID);
  end;
end;

// ===================== fight =====================

// the nearest mob on us; 0 = none
var
  FSkipOID: array[0..7] of integer;   // fight: targets we got stuck on (a rock) ...
  FSkipUntil: array[0..7] of cardinal; // ... left for a while
  FSkipHead: integer;

function FightSkipped(OID: integer): boolean;
var k: integer;
begin
  result := false;
  for k := 0 to 7 do
    if (FSkipOID[k] = OID) and (GetTickCount < FSkipUntil[k]) then begin
      result := true;
      exit;
    end;
end;

procedure FightSkip(OID: integer);
begin
  FSkipOID[FSkipHead] := OID;
  FSkipUntil[FSkipHead] := GetTickCount + FIGHT_SKIP_MS;
  FSkipHead := (FSkipHead + 1) mod 8;
end;

// the nearest mob on us (a target we got stuck on only if there is nobody else); 0 = none
function NearestAggro(): integer;
var i, NX, NY, NZ, Pass: integer;
  D, BestD: double;
begin
  result := 0;
  for Pass := 0 to 1 do begin
    BestD := 999999;
    for i := 0 to NpcList.Count - 1 do begin
      if not IsAggro(i) then continue;
      if IsIgnored(i) then continue;
      if (Pass = 0) and FightSkipped(NpcList(i).OID) then continue;
      NX := NpcList(i).X;
      NY := NpcList(i).Y;
      NZ := NpcList(i).Z;
      D := User.DistTo(NX, NY, NZ);
      if D < BestD then begin
        BestD := D;
        result := NpcList(i).OID;
      end;
    end;
    if result <> 0 then exit;
  end;
end;

// live mobs (not ignored) within MOBS_ROUND_RANGE of us
function MobsRoundUs(): integer;
var i, NX, NY, NZ: integer;
begin
  result := 0;
  for i := 0 to NpcList.Count - 1 do begin
    if NpcList(i).Dead or IsIgnored(i) then continue;
    NX := NpcList(i).X;
    NY := NpcList(i).Y;
    NZ := NpcList(i).Z;
    if User.DistTo(NX, NY, NZ) <= MOBS_ROUND_RANGE then Inc(result);
  end;
end;

// one fight step: Provoke when its 5 sec are up, else the first fight skill out of reuse,
// else auto attack
procedure FightStep();
var k, MobsNear: integer;
  Cast: boolean;
begin
  if (ProvokeEveryMs > 0) and (GetTickCount - LastProvoke >= cardinal(ProvokeEveryMs)) and (not SkillBusy(ProvokeID)) then begin
    if ForeignNear() then begin
      LastProvoke := GetTickCount;   // somebody else's mob within the Provoke radius: skip this one
      exit;
    end;
    TryCast(ProvokeID);
    LastProvoke := GetTickCount;     // even if it failed: no spam, next try in 5 sec
    exit;
  end;

  Cast := false;
  MobsNear := MobsRoundUs();
  for k := 0 to Length(FightSkills) - 1 do begin
    if GetTickCount < FailUntil[k] then continue;
    if (FightMinMobs[k] > 0) and (MobsNear < FightMinMobs[k]) then continue;   // too few mobs round us
    if SkillBusy(FightSkills[k]) then continue;
    if TryCast(FightSkills[k]) then begin
      Cast := true;
      break;
    end;
    FailUntil[k] := GetTickCount + SKILL_FAIL_MS;   // did not cast: let the others go first
  end;

  if not Cast then Engine.Attack(300);   // every skill in reuse: auto attack
end;

// ===================== fight buff (SetFightBuff) =====================

function HasBuff(ID: integer): boolean;
var i: integer;
begin
  result := false;
  for i := 0 to User.Buffs.Count - 1 do
    if User.Buffs.Items(i).ID = ID then begin
      result := true;
      exit;
    end;
end;

// the fight buff is not on us -> cast it (not more often than FIGHT_BUFF_RETRY), wait until it shows
procedure FightBuffOn();
var Waited: integer;
begin
  if FightBuffSkill <= 0 then exit;
  if HasBuff(FightBuffID) then exit;
  if (FightBuffTry > 0) and (GetTickCount - FightBuffTry < FIGHT_BUFF_RETRY) then exit;
  if SkillBusy(FightBuffSkill) then exit;
  FightBuffTry := GetTickCount;
  Engine.DUseSkill(FightBuffSkill, false, false);
  Waited := 0;
  while (not HasBuff(FightBuffID)) and (Waited < FIGHT_BUFF_WAIT) and (not User.Dead) do begin
    Delay(50);
    Waited := Waited + 50;
  end;
  if HasBuff(FightBuffID) then
    Engine.Msg('[WL]', 'Fight buff ' + IntToStr(FightBuffSkill) + ' ON', 0)
  else
    Engine.Msg('[WL]', 'Fight buff ' + IntToStr(FightBuffSkill) + ' did NOT come on (MP / reuse / ID?)', 0);
end;

// the pack is dead: take the fight buff off (Dispel by its name, as a click on its icon)
procedure FightBuffOff();
var B: TL2Buff;
  Nm: string;
  Tries, Waited: integer;
begin
  if FightBuffSkill <= 0 then exit;
  FightBuffTry := 0;
  for Tries := 1 to 3 do begin
    if User.Dead then exit;
    if not User.Buffs.ByID(FightBuffID, B) then exit;   // not on us (any more)
    Nm := B.Name;                      // read at once: the bot may free the buff object
    Engine.Msg('[WL]', 'Fight over, taking off ' + Nm, 0);
    if not Engine.Dispel(Nm) then
      Engine.Msg('[WL]', 'Dispel refused for ' + Nm, 0);
    Waited := 0;
    while HasBuff(FightBuffID) and (Waited < 1000) do begin
      Delay(100);
      Waited := Waited + 100;
    end;
  end;
end;

// the auto attack runs STRAIGHT at the target and gets stuck on a rock: walk round it on a FindPath
// path (it knows the avoid zones), max FIGHT_UNSTUCK_MS; still out of reach -> leave that target a while
procedure Unstick(OID: integer);
var Idx, MX, MY, MZ: integer;
  Started: cardinal;
  MName: string;
begin
  Idx := NpcIdx(OID);
  if Idx < 0 then exit;
  MName := NpcList(Idx).Name;
  Engine.Msg('[WL]', 'Stuck on the way to ' + MName + ', walking round (FindPath)', 0);
  PathReset();
  Started := GetTickCount;
  while (not User.Dead) and (GetTickCount - Started < FIGHT_UNSTUCK_MS) do begin
    Idx := NpcIdx(OID);
    if (Idx < 0) or NpcList(Idx).Dead then exit;
    MX := NpcList(Idx).X;
    MY := NpcList(Idx).Y;
    MZ := NpcList(Idx).Z;
    if User.DistTo(MX, MY, MZ) <= FIGHT_REACH then exit;   // there
    PathTo(MX, MY, MZ);
    Delay(100);
  end;
  Idx := NpcIdx(OID);
  if (Idx >= 0) and (not NpcList(Idx).Dead) then begin
    MX := NpcList(Idx).X;
    MY := NpcList(Idx).Y;
    MZ := NpcList(Idx).Z;
    if User.DistTo(MX, MY, MZ) > FIGHT_REACH then begin
      Engine.Msg('[WL]', 'Cannot get to ' + MName + ', other mobs first', 0);
      FightSkip(OID);
    end;
  end;
end;

procedure Fight();
var OID, Target, Idx, MX, MY, MZ, UX, UY, LastX, LastY: integer;
  MovedAt: cardinal;
  DX, DY: double;
begin
  Engine.Msg('[WL]', 'Fight: ' + IntToStr(CountAggro()) + ' mobs', 0);
  Target := 0;
  FightBuffTry := 0;
  LastX := User.X;
  LastY := User.Y;
  MovedAt := GetTickCount;
  while (CountAggro() > 0) and (not User.Dead) and IsOnline() do begin
    OID := NearestAggro();
    if OID = 0 then break;
    if OID <> Target then begin
      Engine.SetTarget(OID);
      Target := OID;
      MovedAt := GetTickCount;
      Delay(50);
    end;

    // stuck check: the target out of reach and we do not move (a rock in the way)
    UX := User.X;
    UY := User.Y;
    DX := UX - LastX;
    DY := UY - LastY;
    if Sqrt(DX * DX + DY * DY) >= 30 then begin
      LastX := UX;
      LastY := UY;
      MovedAt := GetTickCount;
    end;
    Idx := NpcIdx(OID);
    if Idx >= 0 then begin
      MX := NpcList(Idx).X;
      MY := NpcList(Idx).Y;
      MZ := NpcList(Idx).Z;
      if User.DistTo(MX, MY, MZ) <= FIGHT_REACH then MovedAt := GetTickCount
      else if GetTickCount - MovedAt >= FIGHT_STUCK_MS then begin
        Unstick(OID);
        Target := 0;                   // target again after the walk
        LastX := User.X;
        LastY := User.Y;
        MovedAt := GetTickCount;
        continue;
      end;
    end;

    FightBuffOn();                     // SetFightBuff: on at the start, again if it fell off
    FightStep();
    Delay(50);
  end;
  FightBuffOff();                      // the pack is dead: buff off
end;

// ===================== loot / buff =====================

procedure Pickup();
var i, DX, DY, DZ: integer;
begin
  for i := DropList.Count - 1 downto 0 do begin
    if User.Dead or (CountAggro() > 0) then exit;
    if i >= DropList.Count then continue;   // the list shrinks while we pick up
    DX := DropList(i).X;
    DY := DropList(i).Y;
    DZ := DropList(i).Z;
    if User.DistTo(DX, DY, DZ) > PICKUP_RANGE then continue;
    if not InFarmArea(DX, DY, DZ) then continue;   // never out of the zone for a drop
    Engine.MoveTo(DX, DY, DZ);
    Engine.Pickup;
    Delay(300);
  end;
end;

var
  RebuffTries: integer;                // bypass rounds sent out of combat for this rebuff
  RebuffWaitSince: cardinal;           // since when we wait for the combat flag to drop (0 = not waiting)
  RebuffPauseUntil: cardinal;          // rebuff failed REBUFF_MAX_TRIES times: farm until this tick
  RebuffWaitMsg: boolean;

// Rebuff step, called with nobody on us. true = the rebuff is going on: NO new pull now.
// The buffer does not buff in combat: we stand and wait for the combat flag to drop (a mob that
// comes is fought by the main loop), then send the bypasses; not buffed -> again (max REBUFF_MAX_TRIES)
function RebuffPending(): boolean;
var i: integer;
begin
  result := false;
  if (BuffID = 0) or (BuffTime(BuffID) >= REBUFF_TIME) then begin
    RebuffTries := 0;
    RebuffWaitSince := 0;
    RebuffWaitMsg := false;
    exit;
  end;
  if (RebuffPauseUntil > 0) and (GetTickCount < RebuffPauseUntil) then exit;   // failed: farm a while
  result := true;

  // still in combat: stand here and wait (max REBUFF_COMBAT_MS, a far mob may keep the flag up)
  if User.InCombat then begin
    if RebuffWaitSince = 0 then RebuffWaitSince := GetTickCount;
    if not RebuffWaitMsg then begin
      Engine.Msg('[WL]', 'Buff is low: no new pull, waiting to leave combat for the rebuff', 0);
      RebuffWaitMsg := true;
    end;
    if GetTickCount - RebuffWaitSince < REBUFF_COMBAT_MS then begin
      StopMove();
      Delay(300);
      exit;
    end;
    Engine.Msg('[WL]', 'Still in combat after ' + IntToStr(REBUFF_COMBAT_MS div 1000) + ' sec, trying the buff anyway', 0);
  end;

  // out of combat: one round of the buff bypasses
  Inc(RebuffTries);
  Engine.Msg('[WL]', 'Rebuff (try ' + IntToStr(RebuffTries) + ')', 0);
  for i := 0 to Length(BuffBypasses) - 1 do
    if Engine.BypassToServer(BuffBypasses[i]) then Delay(555);
  Delay(2000);
  if BuffTime(BuffID) >= REBUFF_TIME then begin
    Engine.Msg('[WL]', 'Buff received', 0);
    RebuffTries := 0;
    RebuffWaitSince := 0;
    RebuffWaitMsg := false;
    LastSupplyCheck := 0;              // supplies on every rebuff (as necro_fight)
    result := false;
    exit;
  end;
  RebuffWaitSince := 0;
  if RebuffTries >= REBUFF_MAX_TRIES then begin
    Engine.Msg('[WL]', 'Buff NOT received after ' + IntToStr(REBUFF_MAX_TRIES) + ' tries, farming, next try in 60 sec', 128);
    RebuffTries := 0;
    RebuffWaitMsg := false;
    RebuffPauseUntil := GetTickCount + 60000;
    result := false;
  end;
end;

// ===================== supplies (as necro_fight.pas) =====================

function SupplyCatalog(ItemID: integer; var EntryID: integer; var Price: integer; var Name: string): boolean;
begin
  result := true;
  case ItemID of
    SOULSHOT_D:               begin EntryID := 1;   Price := 14;    Name := 'Soulshot D';               end;
    SOULSHOT_C:               begin EntryID := 3;   Price := 22;    Name := 'Soulshot C';               end;
    SOULSHOT_B:               begin EntryID := 5;   Price := 50;    Name := 'Soulshot B';               end;
    SOULSHOT_A:               begin EntryID := 7;   Price := 120;   Name := 'Soulshot A';               end;
    SOULSHOT_S:               begin EntryID := 9;   Price := 200;   Name := 'Soulshot S';               end;
    BLESSED_SPIRITSHOT_D:     begin EntryID := 21;  Price := 28;    Name := 'Blessed Spiritshot D';     end;
    BLESSED_SPIRITSHOT_C:     begin EntryID := 23;  Price := 42;    Name := 'Blessed Spiritshot C';     end;
    BLESSED_SPIRITSHOT_B:     begin EntryID := 25;  Price := 245;   Name := 'Blessed Spiritshot B';     end;
    BLESSED_SPIRITSHOT_A:     begin EntryID := 27;  Price := 440;   Name := 'Blessed Spiritshot A';     end;
    BLESSED_SPIRITSHOT_S:     begin EntryID := 29;  Price := 720;   Name := 'Blessed Spiritshot S';     end;
    BEAST_SOULSHOT:           begin EntryID := 31;  Price := 24;    Name := 'Beast Soulshot';           end;
    BEAST_BLESSED_SPIRITSHOT: begin EntryID := 35;  Price := 120;   Name := 'Beast Blessed Spiritshot'; end;
    SPIRIT_ORE:               begin EntryID := 59;  Price := 540;   Name := 'Spirit Ore';               end;
    CURSED_BONE:              begin EntryID := 47;  Price := 360;   Name := 'Cursed Bone';              end;
    MANA_DRUG:                begin EntryID := 103; Price := 35000; Name := 'Mana Drug';                end;
    MANA_POTION:              begin EntryID := 101; Price := 40000; Name := 'Mana Potion';              end;
    HEALING_POTION:           begin EntryID := 99;  Price := 20000; Name := 'Healing Potion';           end;
  else
    result := false;
  end;
end;

procedure OpenShop();
begin
  Engine.BypassToServer(SHOP_OPEN);
  Delay(SHOP_WAIT);
  Engine.BypassToServer(MULTISELL_OPEN);
  Delay(SHOP_WAIT);
end;

// RequestMultiSellChoose (B0), copied from a manual purchase
procedure MultisellBuy(EntryID, Amount: integer);
begin
  Engine.SendToServer('B0' + HexLE32(MULTISELL_ID) + HexLE32(EntryID) +
    HexLE32(Amount) + '00000000' +
    '00000000000000000000' + 'FEFF' + '00000000000000000000000000000000');
end;

procedure RefreshInventory();
begin
  Engine.SendToServer(INVENTORY_PACKET);
  Delay(INVENTORY_WAIT);
end;

function ItemCount(ItemID: integer): Int64;
var i, ID: integer;
  Cnt: Int64;
begin
  result := 0;
  for i := 0 to Inventory.User.Count - 1 do begin
    ID := Inventory.User.Items(i).ID;
    if ID = ItemID then begin
      Cnt := Inventory.User.Items(i).Count;
      result := result + Cnt;
    end;
  end;
end;

// something is below its min (by the inventory the bot keeps - no request to the server)
function SupplyLow(): boolean;
var i: integer;
begin
  result := false;
  for i := 0 to Length(SupplyItems) - 1 do
    if ItemCount(SupplyItems[i]) < SupplyMin[i] then begin
      result := true;
      exit;
    end;
end;

// as necro_fight: ONE inventory refresh -> what is missing (adena budget for all) -> the shop ONCE ->
// every purchase in a row -> ONE wait + refresh to check
procedure BuySupplies();
var
  i, n, ItemID, EntryID, Price: integer;
  Have, After, Adena, Need, CanPay: Int64;
  Name: string;
  BuyIdx, BuyEntry, BuyNeed: array of integer;
  BuyHave: array of Int64;
  BuyName: array of string;
begin
  if Length(SupplyItems) = 0 then exit;
  RefreshInventory();
  Adena := ItemCount(ADENA_ID);

  SetLength(BuyIdx, 0);
  for i := 0 to Length(SupplyItems) - 1 do begin
    ItemID := SupplyItems[i];
    if not SupplyCatalog(ItemID, EntryID, Price, Name) then begin
      Engine.Msg('[Supplies]', 'Unknown item ID ' + IntToStr(ItemID), 128);
      continue;
    end;
    Have := ItemCount(ItemID);
    if Have >= SupplyMin[i] then continue;
    Need := SupplyMax[i] - Have;
    CanPay := Adena div Price;
    if Need > CanPay then Need := CanPay;
    if Need <= 0 then begin
      Engine.Msg('[Supplies]', Name + ': not enough adena', 128);
      continue;
    end;
    Adena := Adena - Need * Price;   // what is left for the next items
    n := Length(BuyIdx);
    SetLength(BuyIdx, n + 1);
    SetLength(BuyEntry, n + 1);
    SetLength(BuyNeed, n + 1);
    SetLength(BuyHave, n + 1);
    SetLength(BuyName, n + 1);
    BuyIdx[n] := i;
    BuyEntry[n] := EntryID;
    BuyNeed[n] := Need;
    BuyHave[n] := Have;
    BuyName[n] := Name;
  end;
  if Length(BuyIdx) = 0 then exit;   // everything is there

  OpenShop();
  for n := 0 to Length(BuyIdx) - 1 do begin
    if User.Dead then exit;
    Engine.Msg('[Supplies]', BuyName[n] + ': ' + IntToStr(BuyHave[n]) + ' -> buying ' + IntToStr(BuyNeed[n]), 128);
    MultisellBuy(BuyEntry[n], BuyNeed[n]);
    Delay(BUY_GAP);
  end;

  Delay(BUY_WAIT);
  RefreshInventory();
  for n := 0 to Length(BuyIdx) - 1 do begin
    After := ItemCount(SupplyItems[BuyIdx[n]]);
    if After > BuyHave[n] then
      Engine.Msg('[Supplies]', BuyName[n] + ': now ' + IntToStr(After), 0)
    else
      Engine.Msg('[Supplies]', BuyName[n] + ': purchase NOT confirmed', 128);
  end;
end;

// nobody on us and out of combat: buy if something is low (looked at once a minute)
procedure SupplyTick();
begin
  if Length(SupplyItems) = 0 then exit;
  if (LastSupplyCheck > 0) and (GetTickCount - LastSupplyCheck < SUPPLY_CHECK_MS) then exit;
  if User.InCombat or (CountAggro() > 0) then exit;
  LastSupplyCheck := GetTickCount;
  if SupplyLow() then BuySupplies();
end;

// ===================== death: town revive + teleport back =====================

// blocking walk to one point: MoveTo repeated until we are there (one MoveTo can stop half
// way on a long run, as spot_farm) or the timeout passes
function WalkPoint(X, Y, Z: integer; TimeoutMs: integer): boolean;
var Started: cardinal;
begin
  result := false;
  Started := GetTickCount;
  while (not User.Dead) and IsOnline() do begin
    if User.DistTo(X, Y, Z) < RET_REACHED then begin
      result := true;
      exit;
    end;
    if GetTickCount - Started > cardinal(TimeoutMs) then begin
      Engine.Msg('[Return]', 'Could not reach ' + IntToStr(X) + ', ' + IntToStr(Y) + ' in ' +
        IntToStr(TimeoutMs div 1000) + ' sec', 128);
      exit;
    end;
    Engine.MoveTo(X, Y, Z);
    Delay(300);
  end;
end;

// a long stretch is split into RET_STEP pieces (the client refuses very long MoveTo runs)
function WalkStretch(X, Y, Z: integer): boolean;
var FX, FY, FZ, Steps, s: integer;
  Dist: double;
begin
  result := false;
  FX := User.X;
  FY := User.Y;
  FZ := User.Z;
  Dist := User.DistTo(X, Y, Z);
  Steps := Trunc(Dist / RET_STEP) + 1;
  for s := 1 to Steps - 1 do begin
    // intermediate points do not have to be reached exactly
    WalkPoint(FX + (X - FX) * s div Steps, FY + (Y - FY) * s div Steps, FZ + (Z - FZ) * s div Steps, RET_POINT_MS);
    if User.Dead or (not IsOnline()) then exit;
  end;
  result := WalkPoint(X, Y, Z, RET_POINT_MS);
end;

// first live NPC with this template ID; 0 = not in sight
function FindNpcByID(NpcID: integer): integer;
var i: integer;
begin
  result := 0;
  for i := 0 to NpcList.Count - 1 do
    if (NpcList(i).ID = NpcID) and (not NpcList(i).Dead) then begin
      result := NpcList(i).OID;
      exit;
    end;
end;

// the bypass was sent: wait until we land somewhere else; true = we really moved
function WaitTeleported(FromX, FromY, FromZ: integer): boolean;
var Waited: integer;
begin
  Waited := 0;
  while (Waited < TP_WAIT_MS) and (not User.Dead) and IsOnline() do begin
    if User.DistTo(FromX, FromY, FromZ) > TP_MOVED then begin
      Delay(2000);                     // let the world load
      result := true;
      exit;
    end;
    Delay(500);
    Waited := Waited + 500;
  end;
  result := User.DistTo(FromX, FromY, FromZ) > TP_MOVED;
end;

// SetReturnTeleport: the bypass straight to the server (as the buff bypasses), with a confirm
// in case the server shows a teleport dialog
function TeleportByBypass(): boolean;
var Try_, FromX, FromY, FromZ: integer;
begin
  result := false;
  for Try_ := 1 to TP_RETRIES do begin
    if User.Dead or (not IsOnline()) then exit;
    FromX := User.X;
    FromY := User.Y;
    FromZ := User.Z;
    Engine.Msg('[Return]', 'Teleport to the spot (try ' + IntToStr(Try_) + '): ' + ReturnBypass, 0);
    Engine.BypassToServer(ReturnBypass);
    Delay(1000);
    Engine.ConfirmDialog(true);
    if WaitTeleported(FromX, FromY, FromZ) then begin
      Engine.Msg('[Return]', 'Teleported', 128);
      result := true;
      exit;
    end;
    Engine.Msg('[Return]', 'Teleport did not happen, retry', 128);
    Delay(2000);
  end;
end;

// SetPveTeleport: walk to the NPC (SetPveNpcPoint), target it, open its dialog, send the bypass
function TeleportByNpc(): boolean;
var Try_, OID, FromX, FromY, FromZ: integer;
begin
  result := false;
  if PveNpcPointSet and (User.DistTo(PveNpcX, PveNpcY, PveNpcZ) > 600) then begin
    Engine.Msg('[Return]', 'Walking to the PvE NPC', 0);
    if not WalkStretch(PveNpcX, PveNpcY, PveNpcZ) then
      WalkPoint(PveNpcX, PveNpcY, PveNpcZ, NPC_WALK_MS);   // one more plain try
    if User.Dead or (not IsOnline()) then exit;
  end;

  for Try_ := 1 to TP_RETRIES do begin
    if User.Dead or (not IsOnline()) then exit;
    OID := FindNpcByID(PveNpcID);
    if OID = 0 then begin
      Engine.Msg('[Return]', 'PvE NPC ' + IntToStr(PveNpcID) + ' is not in sight (SetPveNpcPoint?)', 128);
      Delay(2000);
      continue;
    end;
    FromX := User.X;
    FromY := User.Y;
    FromZ := User.Z;
    Engine.Msg('[Return]', 'Talking to the PvE NPC (try ' + IntToStr(Try_) + ')', 0);
    Engine.SetTarget(OID);
    Delay(800);
    if Engine.DlgOpen(PveNpcID) then begin
      Delay(DLG_WAIT);
      Engine.BypassToServer(PveBypass);
      Delay(1000);
      Engine.ConfirmDialog(true);
      if WaitTeleported(FromX, FromY, FromZ) then begin
        Engine.Msg('[Return]', 'Teleported to the PvE zone', 128);
        result := true;
        exit;
      end;
    end else
      Engine.Msg('[Return]', 'Could not open the NPC dialog', 128);
    Delay(2000);
  end;
end;

// the AddReturnPoint points one after another (a missed point is reported, we still try the next)
procedure RunReturnPoints();
var i: integer;
begin
  if Length(RetX) = 0 then exit;
  Engine.Msg('[Return]', 'Running to the spot (' + IntToStr(Length(RetX)) + ' points)', 0);
  for i := 0 to Length(RetX) - 1 do begin
    if User.Dead or (not IsOnline()) then exit;
    WalkStretch(RetX[i], RetY[i], RetZ[i]);
  end;
  StopMove();
end;

// one full return: teleport (PvE NPC wins when both are set) + the run. false = nothing worked
function ReturnToSpot(): boolean;
begin
  result := false;
  if PveNpcID > 0 then begin
    if not TeleportByNpc() then exit;
  end else if ReturnBypass <> '' then begin
    if not TeleportByBypass() then exit;
  end;
  if User.Dead or (not IsOnline()) then exit;
  RunReturnPoints();
  result := not User.Dead;
end;

// died: wait the random 3..7 sec -> "To Village" -> back to the spot. Without SetTownRevive
// the old behaviour: lie there and wait for a resurrection
procedure HandleDeath();
var WaitS, Try_: integer;
begin
  if ReviveMinS <= 0 then begin
    Engine.Msg('[WL]', 'Died, waiting for a resurrection', 128);
    while User.Dead do Delay(1000);
    Delay(3000);
    exit;
  end;

  WaitS := ReviveMinS + Random(ReviveMaxS - ReviveMinS + 1);
  Engine.Msg('[WL]', 'Died, "To Village" in ' + IntToStr(WaitS) + ' sec', 128);
  while (WaitS > 0) and User.Dead do begin
    Delay(1000);
    Dec(WaitS);
  end;

  while User.Dead and IsOnline() do begin
    Engine.Msg('[WL]', 'Pressing "To Village"', 128);
    Engine.GoHome;
    Delay(2000);
  end;
  if not IsOnline() then exit;
  Delay(RESPAWN_SETTLE);

  if (ReturnBypass = '') and (PveNpcID = 0) and (Length(RetX) = 0) then exit;   // nothing to return by

  for Try_ := 1 to RETURN_RETRIES do begin
    if User.Dead or (not IsOnline()) then exit;   // died again: the main loop calls us once more
    if ReturnToSpot() then begin
      Engine.Msg('[WL]', 'Back on the spot, farming on', 128);
      exit;
    end;
    Engine.Msg('[Return]', 'Return failed, retry in 10 sec (' + IntToStr(Try_) + '/' +
      IntToStr(RETURN_RETRIES) + ')', 128);
    Delay(10000);
  end;
  Engine.Msg('[Return]', 'Could not get back to the spot after ' + IntToStr(RETURN_RETRIES) +
    ' tries - farming from where we stand', 128);
end;

// ===================== start =====================

procedure LoadArea();
var UX, UY, UZ: integer;
begin
  UX := User.X;
  UY := User.Y;
  UZ := User.Z;
  HomeX := UX;
  HomeY := UY;
  HomeZ := UZ;
  if ConfigName <> '' then begin
    Engine.Msg('[WL]', 'LoadConfig: ' + ConfigName, 0);
    Engine.LoadConfig(Script.Path + CONFIG_DIR + ConfigName);
    Delay(1000);
  end;
  UseRadius := not Engine.InZone(UX, UY, UZ);
  if UseRadius then
    Engine.Msg('[WL]', 'No zone in the bot: farming within ' + IntToStr(FarmRadius) + ' of the start point', 128)
  else
    Engine.Msg('[WL]', 'Using the zone that is active in the bot', 128);
end;

procedure CheckSkills();
var k: integer;
begin
  if not HasSkill(ProvokeID) then Engine.Msg('[WL]', 'NO skill ' + IntToStr(ProvokeID) + ' (Provoke) on this character!', 128);
  if Length(FightSkills) = 0 then Engine.Msg('[WL]', 'No AddFightSkill lines: auto attack only', 128);
  for k := 0 to Length(FightSkills) - 1 do
    if not HasSkill(FightSkills[k]) then
      Engine.Msg('[WL]', 'NO skill ' + IntToStr(FightSkills[k]) + ' on this character - check the ID', 128);
end;

procedure RunFarm();
begin
  Engine.Msg('[WL]', 'Warlord Provoke AoE farm started (wl_farm.pas)', 128);
  // defaults for everything the spot script did not set
  if not ProvokeSet then begin ProvokeID := 286; PullCastDist := 550; end;
  if not PackSet then PackSize := 15;
  if not EverySet then ProvokeEveryMs := 5000;
  if not RadiusSet then FarmRadius := 2000;
  if not CloseSet then ProvokeClose := 300;
  if not ForeignSet then SkipForeign := true;
  if not MaxDistSet then PullMaxDist := 3000;
  Randomize;
  LoadIgnoreNames();
  LoadArea();
  if RoamOn then BuildRoamGrid();
  CheckSkills();
  Engine.FaceControl(0, UseInterface);
  LastProvoke := 0;
  LastSupplyCheck := 0;
  if not User.InCombat then BuySupplies();   // as necro_fight: supplies at start

  while Delay(200) do begin
    if not IsOnline() then continue;

    if User.Dead then begin
      HandleDeath();                   // SetTownRevive: town + teleport back; else wait for a res
      continue;
    end;

    if CountAggro() = 0 then begin
      if RebuffPending() then continue;   // buff low: wait out of combat + buff, no new pull meanwhile
      SupplyTick();
    end;

    // buff low and a mob came while we wait for the rebuff: just kill it, no new pull
    if not ((BuffID <> 0) and (BuffTime(BuffID) < REBUFF_TIME) and
            ((RebuffPauseUntil = 0) or (GetTickCount >= RebuffPauseUntil))) then
      Pull();
    if User.Dead or (not IsOnline()) then continue;

    if CountAggro() > 0 then begin
      Fight();
      Pickup();
    end;
  end;
end;

end.
