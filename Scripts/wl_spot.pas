uses SysUtils;
uses WlFarm in 'wl_farm.pas';

// Warlord: Provoke pull of 15 mobs -> 3 AoE skills + auto attack -> loot. Only data here,
// all logic is in wl_farm.pas. Start the script standing on the spot (inside the bot zone).

begin
  // interface profile (Library\Configurations): AutoAtk MUST be OFF in it - the script fights
  SetConfig('WL_aoe_parnasus.xml');
  SetInterface(true);                  // interface ON: potions, junk delete

  // watched buff ID + buff bypasses (sent in this order)
  SetBuff(1204, [
    '_bbs_buffer_show',
    'book_use?name=s&pre=0&target=Player'
  ]);

  // pull: Provoke 286 with NO target, pressed when the pile is within 550 (radius 600 - margin)
  SetProvoke(286, 550);
  SetPackSize(15);                     // 15 mobs on us -> fight

  // fight: Provoke once every 5 sec (weapon resist -30%, keeps the aggro)
  SetProvokeEvery(5000);

  // fight skills in priority order, auto attack while all of them are in reuse
  AddFightSkill(48);                   // Thunder Storm
  AddFightSkill(361);
  AddFightSkill(36);                   // put your 3rd skill ID here

  // no zone active in the bot -> farm this close to the start point
  SetFarmRadius(2000);

  RunFarm();
end.
