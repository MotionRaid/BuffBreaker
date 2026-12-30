# BuffBreaker

A WoW Forever addon that logs the players you kill and the world buffs you take from them.

## Addon

Copy the `BuffBreaker` folder to `World of Warcraft\_forever_\Interface\AddOns\`.

| Command | What it does |
|---|---|
| `/bb` | Open the kill log |
| `/bb hud` | Show or hide the counter box |
| `/bb chat` | Turn kill messages in chat on or off |
| `/bb log` | Turn auto combat logging on or off |
| `/bb lock`, `/bb unlock` | Lock or unlock the counter box |

Kills show up the moment they happen, from the honorable kill message and from enemy players you see die after you hit them. Each one records the player's full name, level, class, race, guild, subzone, coordinates and any world buffs seen on them. The addon keeps combat logging on so every kill is also written to your combat log.

## Combat log counter

Addons on Forever can't read the combat log, so the killing blow, the spell, your damage and the confirmed world buffs come from `tools/wbkills.py`, which reads the `WoWCombatLog-*.txt` files:

```
python3 tools/wbkills.py world_buff_kills.json WoWCombatLog-*.txt --prev world_buff_kills.json --lua BuffBreaker/Data.lua --rows wb_kills.json
```

It writes `Data.lua`, which the addon loads after a `/reload`. `BuffBreaker/Data.lua` in this repo is the empty starting file.

World buffs it looks for: Rallying Cry of the Dragonslayer, Warchief's Blessing, Might of Stormwind, Fengus' Ferocity, Mol'dar's Moxie, Slip'kik's Savvy, Songflower Serenade, Spirit of Zandalar and every Sayge's Dark Fortune.
