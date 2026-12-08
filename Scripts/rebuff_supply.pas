unit RebuffSupply;

// Rebuff + resupply ONLY. A script only feeds data:
//
//   uses RebuffSupply in 'rebuff_supply.pas';
//   begin
//     SetBuff(1204, ['_bbs_buffer_show', 'book_use?name=s&pre=0&target=Player']);
//     AddSupply(SOULSHOT_S, 5000, 10000);   // less than min -> buy up to max
//     AddSupply(MANA_DRUG,   250,   500);
//     RunFarm();
//   end.
//
// The interface farms. When the buff gets low (or a supply runs below its min) a SERVICE starts:
//   mobs on us     -> interface ON: it kills them (we never stand still under hits)
//   nobody on us   -> interface OFF: no new pulls, wait until the combat flag drops
//   out of combat  -> buff bypasses (the buffer does not buff in combat) + supplies
//   done           -> interface ON again, farm on
// Never moves the character, does nothing on death (a service is just dropped, interface back ON).

interface

uses SysUtils;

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

procedure SetBuff(WatchBuffID: integer; Bypasses: array of string);
procedure AddSupply(ItemID, MinCount, MaxCount: integer);
procedure RunFarm();

implementation

const
  REBUFF_TIME      = 600000;   // rebuff when the watched buff has less than this left (ms)
  COMBAT_WAIT_MS   = 30000;    // nobody on us but still "in combat" this long -> try the buff anyway
  BUFF_TRIES       = 5;        // buff rounds out of combat before giving up for FAIL_PAUSE_MS
  FAIL_PAUSE_MS    = 60000;    // service failed -> farm this long before the next one
  AGGRO_DIST       = 1500;     // a mob hitting us farther than this does not count
  SUPPLY_CHECK_MS  = 60000;    // a supply below its min starts a service at most once a minute
  INVENTORY_PACKET = '14';     // RequestItemList: the server resends the inventory
  INVENTORY_WAIT   = 700;
  ADENA_ID         = 57;
  BUY_WAIT         = 1200;
  BUY_GAP          = 300;
  SHOP_WAIT        = 500;
  SHOP_OPEN        = 'PremShopList';
  MULTISELL_ID     = 7300;
  MULTISELL_OPEN   = '_bbs_multisell?id=7300';

var
  BuffID: integer;
  BuffBypasses: array of string;
  SupplyItems, SupplyMin, SupplyMax: array of integer;
  LastSupplyCheck: cardinal;
  InService: boolean;          // a service is going on (the interface is ours meanwhile)
  ServiceIfaceOn: boolean;     // what we last told the interface during the service
  CalmSince: cardinal;         // since when nobody is on us during the service (0 = mobs on us)
  BuffTries: integer;
  PauseUntil: cardinal;

procedure SetBuff(WatchBuffID: integer; Bypasses: array of string);
var i: integer;
begin
  BuffID := WatchBuffID;
  SetLength(BuffBypasses, Length(Bypasses));
  for i := 0 to Length(Bypasses) - 1 do BuffBypasses[i] := Bypasses[i];
end;

procedure AddSupply(ItemID, MinCount, MaxCount: integer);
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

function HexLE32(Value: integer): string;
begin
  result := IntToHex(Value and $FF, 2) + IntToHex((Value shr 8) and $FF, 2) +
            IntToHex((Value shr 16) and $FF, 2) + IntToHex((Value shr 24) and $FF, 2);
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
    Adena := Adena - Need * Price;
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
  if Length(BuyIdx) = 0 then exit;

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

// ===================== service: rebuff + supplies =====================

function BuffLow(): boolean;
begin
  result := (BuffID <> 0) and (BuffTime(BuffID) < REBUFF_TIME);
end;

// alive mobs that hit / chase us and are close
function MobsOnUs(): integer;
var i, Atk, Tgt, NX, NY, NZ: integer;
begin
  result := 0;
  for i := 0 to NpcList.Count - 1 do begin
    if NpcList(i).Dead then continue;
    Atk := NpcList(i).AtkOID;
    Tgt := 0;
    try
      Tgt := NpcList(i).Target.OID;
    except
      Tgt := 0;
    end;
    if (Atk <> User.OID) and (Tgt <> User.OID) then continue;
    NX := NpcList(i).X;
    NY := NpcList(i).Y;
    NZ := NpcList(i).Z;
    if User.DistTo(NX, NY, NZ) < AGGRO_DIST then Inc(result);
  end;
end;

procedure Iface(OnOff: boolean);
begin
  if OnOff = ServiceIfaceOn then exit;
  Engine.FaceControl(0, OnOff);
  ServiceIfaceOn := OnOff;
end;

// the service is over (done / failed / died): interface ON, farm on
procedure EndService(Pause: boolean);
begin
  InService := false;
  Engine.FaceControl(0, true);
  ServiceIfaceOn := true;
  CalmSince := 0;
  BuffTries := 0;
  if Pause then PauseUntil := GetTickCount + FAIL_PAUSE_MS;
end;

// out of combat (interface OFF): buff (if low) + supplies; true = all done
function DoService(): boolean;
var i: integer;
begin
  result := true;
  if BuffLow() then begin
    Inc(BuffTries);
    Engine.Msg('[Rebuff]', 'Rebuff (try ' + IntToStr(BuffTries) + ')', 0);
    for i := 0 to Length(BuffBypasses) - 1 do
      if Engine.BypassToServer(BuffBypasses[i]) then Delay(555);
    Delay(2000);
    if BuffLow() then begin
      result := false;
      exit;
    end;
    Engine.Msg('[Rebuff]', 'Buff received', 0);
  end;
  LastSupplyCheck := GetTickCount;
  if SupplyLow() then BuySupplies();
end;

// one step, every second
procedure ServiceTick();
var Need: boolean;
begin
  if not InService then begin
    if (PauseUntil > 0) and (GetTickCount < PauseUntil) then exit;
    Need := BuffLow();
    if (not Need) and (Length(SupplyItems) > 0) and
       ((LastSupplyCheck = 0) or (GetTickCount - LastSupplyCheck >= SUPPLY_CHECK_MS)) then begin
      LastSupplyCheck := GetTickCount;
      Need := SupplyLow();
    end;
    if not Need then exit;
    if BuffLow() then Engine.Msg('[Rebuff]', 'Buff is low: no new pulls, killing what is on us, then rebuff', 0)
    else Engine.Msg('[Rebuff]', 'Supplies are low: no new pulls, killing what is on us, then buying', 0);
    InService := true;
    ServiceIfaceOn := true;          // the interface farms right now
    CalmSince := 0;
    BuffTries := 0;
  end;

  // mobs on us: the interface kills them
  if MobsOnUs() > 0 then begin
    Iface(true);
    CalmSince := 0;
    exit;
  end;

  // nobody on us: interface OFF (no new pulls), wait for the combat flag to drop
  Iface(false);
  if CalmSince = 0 then CalmSince := GetTickCount;
  if User.InCombat and (GetTickCount - CalmSince < COMBAT_WAIT_MS) then exit;

  if DoService() then begin
    Engine.Msg('[Rebuff]', 'Done, interface ON', 0);
    EndService(false);
    exit;
  end;
  if BuffTries >= BUFF_TRIES then begin
    Engine.Msg('[Rebuff]', 'Buff NOT received after ' + IntToStr(BUFF_TRIES) + ' tries, interface ON, next try in ' +
      IntToStr(FAIL_PAUSE_MS div 1000) + ' sec', 128);
    EndService(true);
  end;
end;

// ===================== main =====================

procedure RunFarm();
begin
  Engine.Msg('[Rebuff]', 'Rebuff + supplies started', 128);
  LastSupplyCheck := 0;
  InService := false;
  PauseUntil := 0;
  while Delay(1000) do begin
    if not IsOnline() then continue;
    if User.Dead then begin
      if InService then EndService(false);   // died: drop the service, interface back ON
      continue;
    end;
    ServiceTick();
  end;
end;

end.
