uses SysUtils;
uses SpotFarm in 'spot_farm.pas';

// AoE farm of a warlord WITHOUT fighting in the interface. One cycle:
//   pull: Provoke (286) on each pile from 600, no target, until 20 mobs follow us (4 piles of 5)
//   fight: AoE skills + auto attack until all 20 are dead (the script does it)
//   pick up the drop around -> next 4 piles.
// The interface (SetInterface) stays ON the whole time: junk delete / potions only.
// Only data here, all logic is in spot_farm.pas.

begin
  // account: log in at start and after a disconnect (remove the line = no auto login)
  //SetLogin('login', 'password');

  //SetZone('abg_io.zmap');            // Library\Zones; no line = the zone active in the bot
  // profile from Library\Configurations: AutoAtk (fighting) MUST be OFF in it, pickup better OFF too
  //SetConfig('io_abg.xml');
  SetInterface(true);                  // interface ON while farming: junk delete, potions

  SetTeleport('_bbs_teleport?id=93&fromtown=6');  // Aden gatekeeper -> spot

  // watched buff ID + buff bypasses (sent in this order)
  SetBuff(1204, [
    '_bbs_buffer_show',
    'book_use?name=s&pre=0&target=Player'
  ]);

  // ===== THE MAIN LINE =====
  // pack size 20 = 4 piles of 5 mobs; spoil 0 / sweep 0 = no spoil, no sweep (warlord),
  // [AoE skills] in this order, then auto attack (polearm splash); [mob IDs] ([0] = any mob in the zone)
  // 36 = Whirlwind, 48 = Thunder Storm - check the IDs on your server (skill bar / skill info)
  SetAoeFarm(20, 0, 0, [36, 48], [0]);

  // pull with Provoke (286), cast range 600, NO target: run towards the next pile,
  // within 600 of it cast Provoke -> the pile runs to us -> next pile, until 20 are on us.
  // Provoke in reuse for more than 5 sec -> the pile is pulled by running next to it
  SetPullSkill(286, 600);

  // no mobs in sight while pulling -> run round the zone until the next pile shows up
  SetRoam(true);

  // where to stand while rebuffing (no line = buff where you stand after the mobs are dead)
  // SetSafePoint(x, y, z);

  SetExpOff(true);                     // no XP

  // alerts: private messages + death + champions are ON by default
  // SetPlayerAlert(2000);
  // SetTelegram('api key');

  // supplies: less than min -> buy up to max
  AddSupply(SOULSHOT_A,     8000, 15000);
  AddSupply(MANA_DRUG,       100,   400);
  AddSupply(HEALING_POTION,  150,   500);

  RunFarm();
end.
