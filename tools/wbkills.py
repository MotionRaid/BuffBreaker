"""Count world buffs on enemy players at the moment they died, from WoWCombatLog files.

Usage: python3 wbkills.py OUT.json LOG [LOG ...] [--prev PREV.json] [--lua Data.lua] [--rows rows.json] [--test-friendly]

A kill is a hostile player who died within 15 s of taking damage from you or your pet.
For each kill it records when and where, the player, their class (guessed from what they cast)
and item level, the world buffs they lost, who landed the killing blow and with what, and how
much damage you did to them. Results for files whose size has not changed since --prev are reused.
"""
import csv, json, os, re, sys
from datetime import datetime
from zoneinfo import ZoneInfo

WORLD_BUFFS = [
    "Rallying Cry of the Dragonslayer", "Warchief's Blessing", "Might of Stormwind",
    "Fengus' Ferocity", "Mol'dar's Moxie", "Slip'kik's Savvy", "Songflower Serenade",
    "Spirit of Zandalar", "Sayge's Dark Fortune",  # prefix: all Sayge fortunes
]
ASSIST_WINDOW = 15.0   # seconds between your last hit and their death
DEATH_WINDOW = 1.5     # seconds around death to catch buffs falling off
KEEP_OTHER = 300       # kills without world buffs kept in the lists

CLASS_SPELLS = {
    "Warrior": "Heroic Strike,Mortal Strike,Bloodthirst,Charge,Intercept,Hamstring,Execute,Battle Shout,Whirlwind,"
               "Overpower,Sunder Armor,Shield Slam,Pummel,Rend,Cleave,Revenge,Intimidating Shout,Berserker Rage,"
               "Shield Bash,Piercing Howl,Recklessness,Retaliation,Shield Wall,Bloodrage,Demoralizing Shout,Slam",
    "Rogue": "Sinister Strike,Backstab,Eviscerate,Kidney Shot,Cheap Shot,Gouge,Kick,Sprint,Vanish,Stealth,Ambush,"
             "Garrote,Slice and Dice,Blind,Hemorrhage,Sap,Evasion,Rupture,Expose Armor,Adrenaline Rush,Blade Flurry,"
             "Cold Blood,Preparation,Premeditation,Ghostly Strike,Riposte,Deadly Poison,Instant Poison,Crippling Poison",
    "Mage": "Frostbolt,Fireball,Arcane Missiles,Polymorph,Blink,Frost Nova,Cone of Cold,Ice Block,Counterspell,"
            "Arcane Explosion,Fire Blast,Scorch,Pyroblast,Arcane Intellect,Ice Barrier,Blizzard,Flamestrike,Frost Armor,"
            "Ice Armor,Mage Armor,Mana Shield,Evocation,Presence of Mind,Arcane Power,Combustion,Blast Wave,Cold Snap",
    "Priest": "Power Word: Shield,Shadow Word: Pain,Mind Blast,Mind Flay,Psychic Scream,Flash Heal,Greater Heal,Renew,"
              "Power Word: Fortitude,Inner Fire,Prayer of Healing,Heal,Smite,Holy Fire,Fade,Devouring Plague,"
              "Vampiric Embrace,Silence,Shadow Word: Death,Shadowform,Power Infusion,Inner Focus,Dispel Magic,Mana Burn",
    "Warlock": "Shadow Bolt,Corruption,Curse of Agony,Immolate,Fear,Death Coil,Drain Life,Life Tap,Howl of Terror,"
               "Searing Pain,Soul Fire,Curse of Exhaustion,Curse of Tongues,Siphon Life,Shadowburn,Demon Armor,"
               "Summon Felhunter,Summon Succubus,Summon Imp,Summon Voidwalker,Conflagrate,Drain Mana,Health Funnel,"
               "Curse of Recklessness,Curse of the Elements,Curse of Shadow,Spell Lock,Seduction,Hellfire,Rain of Fire",
    "Hunter": "Auto Shot,Arcane Shot,Multi-Shot,Aimed Shot,Serpent Sting,Concussive Shot,Freezing Trap,Feign Death,"
              "Hunter's Mark,Wing Clip,Raptor Strike,Scatter Shot,Viper Sting,Rapid Fire,Aspect of the Hawk,"
              "Aspect of the Cheetah,Aspect of the Pack,Trueshot Aura,Volley,Mongoose Bite,Deterrence,Intimidation,"
              "Bestial Wrath,Wyvern Sting,Counterattack,Frost Trap,Immolation Trap,Explosive Trap,Tranquilizing Shot",
    "Paladin": "Holy Light,Flash of Light,Hammer of Justice,Divine Shield,Blessing of Freedom,Blessing of Protection,"
               "Consecration,Judgement,Seal of Righteousness,Seal of Command,Seal of the Crusader,Holy Shock,Cleanse,"
               "Lay on Hands,Exorcism,Hammer of Wrath,Blessing of Might,Blessing of Kings,Blessing of Wisdom,"
               "Devotion Aura,Retribution Aura,Concentration Aura,Repentance,Seal of Justice,Seal of Light,"
               "Seal of Wisdom,Divine Protection,Blessing of Sacrifice,Holy Shield,Divine Favor,Crusader Strike",
    "Shaman": "Lightning Bolt,Chain Lightning,Earth Shock,Frost Shock,Flame Shock,Healing Wave,Lesser Healing Wave,"
              "Chain Heal,Windfury Weapon,Grounding Totem,Tremor Totem,Stormstrike,Ghost Wolf,Purge,Searing Totem,"
              "Windfury Totem,Mana Tide Totem,Earthbind Totem,Lightning Shield,Rockbiter Weapon,Flametongue Weapon,"
              "Frostbrand Weapon,Elemental Mastery,Nature's Swiftness,Strength of Earth Totem,Grace of Air Totem",
    "Druid": "Moonfire,Wrath,Starfire,Entangling Roots,Rejuvenation,Regrowth,Healing Touch,Cat Form,Bear Form,"
             "Dire Bear Form,Travel Form,Aquatic Form,Shred,Claw,Rake,Rip,Ferocious Bite,Maul,Swipe,Bash,Feral Charge,"
             "Mark of the Wild,Innervate,Barkskin,Hurricane,Insect Swarm,Swiftmend,Faerie Fire,Faerie Fire (Feral),"
             "Moonkin Form,Dash,Prowl,Ravage,Pounce,Tiger's Fury,Frenzied Regeneration,Nature's Grasp,Abolish Poison",
}
SPELL_CLASS = {s: c for c, names in CLASS_SPELLS.items() for s in names.split(",")}

MINE, HOSTILE, PLAYER = 0x1, 0x40, 0x400
LINE = re.compile(r'^(\d+)/(\d+)/(\d+) (\d+):(\d+):(\d+)\.(\d+)\S*\s+(.*)$')


def wb_name(name):
    for w in WORLD_BUFFS:
        if name == w or name.startswith(w):
            return name if w == "Sayge's Dark Fortune" else w
    return None


def pname(n):
    return n.rsplit("-", 2)[0].replace("-", " ") if n.count("-") >= 2 else n


def flags(x):
    try:
        return int(x, 16)
    except (TypeError, ValueError):
        return 0


def num(x):
    try:
        return int(float(x))
    except (TypeError, ValueError):
        return None


def t_iso(t):
    return datetime.fromtimestamp(t).strftime("%Y-%m-%d %H:%M:%S")


def parse_file(path, test_friendly=False):
    want = (lambda f: f & PLAYER and not f & MINE) if test_friendly else \
           (lambda f: f & PLAYER and f & HOSTILE)
    active = {}        # guid -> set(world buffs known up)
    gone = {}          # guid -> [(time, buff)] world buffs that just fell off
    last_hit = {}      # victim guid -> time of my last damage
    my_dmg = {}        # victim guid -> damage I did since my first hit
    party_kill = {}    # victim guid -> (time, killer name, mine?)
    last_blow = {}     # victim guid -> (source name, spell, mine?)
    info = {}          # player guid -> {"ilvl", "hp", "power", "class"}
    deaths = []        # kills waiting for the buff removal window
    me, my_now, zone = {}, None, None
    out = {"kb": 0, "assist": 0, "buffs": {}, "kills": []}

    def close(k):
        if k["kind"] == "kb":
            out["kb"] += 1
        else:
            out["assist"] += 1
        k["buffs"] = sorted(k["buffs"])
        for b in k["buffs"]:
            out["buffs"][b] = out["buffs"].get(b, 0) + 1
        out["kills"].append(k)

    def note_info(guid, block, fields):
        # advanced fields: guid, owner, hp, maxhp, ap, sp, armor, absorb, ?, ?, powertype, power, maxpower,
        # cost, x, y, map, facing, item level
        if len(fields) > block + 18 and fields[block] == guid:
            d = info.setdefault(guid, {})
            d["hp"] = num(fields[block + 3]) or d.get("hp")
            d["power"] = num(fields[block + 10])
            il = num(fields[block + 18])
            if il:
                d["ilvl"] = il

    with open(path, encoding="utf-8", errors="replace") as fh:
        for raw in fh:
            m = LINE.match(raw)
            if not m:
                continue
            mo, dd, yy, hh, mi, ss, ms, rest = m.groups()
            yy = int(yy)
            yy = yy + 2000 if yy < 100 else yy
            t = datetime(yy, int(mo), int(dd), int(hh), int(mi), int(ss)).timestamp() + int(ms) / 1000
            while deaths and t - deaths[0]["_t"] > DEATH_WINDOW:
                d = deaths.pop(0)
                d.pop("_t")
                d.pop("_g")
                close(d)
            ev = rest.split(",", 1)[0]
            if ev == "ZONE_CHANGE":
                z = next(csv.reader([rest]))
                zone = z[2] if len(z) > 2 else zone
                continue
            if ev not in ("PARTY_KILL", "UNIT_DIED", "SPELL_AURA_APPLIED", "SPELL_AURA_REFRESH",
                          "SPELL_AURA_REMOVED", "SPELL_CAST_SUCCESS", "SPELL_HEAL") and not ev.endswith("_DAMAGE"):
                continue
            f = next(csv.reader([rest]))
            if len(f) < 9:
                continue
            sg, sn, sfl, dg, dn, dfl = f[1], f[2], flags(f[3]), f[5], f[6], flags(f[7])
            if sfl & MINE and sfl & PLAYER and sn != "nil":
                me[sg] = my_now = pname(sn)
            spell = f[10] if ev.startswith(("SPELL", "RANGE")) and len(f) > 10 else None
            # class from what a player casts
            if want(sfl) and spell and spell in SPELL_CLASS:
                info.setdefault(sg, {})["class"] = SPELL_CLASS[spell]
            # item level and health: swing events describe the source, spell events the target
            if ev.startswith("SWING"):
                if want(sfl):
                    note_info(sg, 9, f)
            elif ev in ("SPELL_DAMAGE", "SPELL_PERIODIC_DAMAGE", "RANGE_DAMAGE", "SPELL_HEAL"):
                if want(dfl):
                    note_info(dg, 12, f)
            if ev.endswith("_DAMAGE") and want(dfl):
                mine = bool(sfl & MINE)
                last_blow[dg] = (pname(sn) if sn != "nil" else None, spell or "Melee", mine)
                if mine:
                    last_hit[dg] = t
                    amt = num(f[31] if ev.startswith(("SPELL", "RANGE")) and len(f) > 31 else
                              f[28] if ev.startswith("SWING") and len(f) > 28 else None)
                    my_dmg[dg] = my_dmg.get(dg, 0) + (amt or 0)
            elif ev == "PARTY_KILL" and want(dfl):
                party_kill[dg] = (t, pname(sn), bool(sfl & MINE))
            elif ev == "UNIT_DIED" and want(dfl):
                if f[-1].strip() == "1":   # Feign Death and other fake deaths
                    continue
                pk = party_kill.pop(dg, None)
                kind = None
                if pk and t - pk[0] < 2 and pk[2]:
                    kind = "kb"
                elif dg in last_hit and t - last_hit[dg] <= ASSIST_WINDOW:
                    kind = "assist"
                if test_friendly and not kind:
                    kind = "assist"
                if kind:
                    buffs = set(active.get(dg, ()))
                    buffs |= {b for (bt, b) in gone.get(dg, ()) if t - bt <= DEATH_WINDOW}
                    blow = last_blow.get(dg, (None, None, False))
                    killer = pk[1] if pk and t - pk[0] < 2 else blow[0]
                    inf = info.get(dg, {})
                    cls = inf.get("class") or {1: "Warrior", 3: "Rogue"}.get(inf.get("power"))
                    deaths.append({"_t": t, "_g": dg, "t": t_iso(t), "victim": pname(dn), "kind": kind,
                                   "buffs": buffs, "zone": zone, "class": cls, "ilvl": inf.get("ilvl"),
                                   "hp": inf.get("hp"), "killer": killer, "spell": blow[1],
                                   "dmg": my_dmg.get(dg, 0), "me": my_now})
                for dct in (last_hit, my_dmg, last_blow, active, gone):
                    dct.pop(dg, None)
            elif ev.startswith("SPELL_AURA") and len(f) > 12 and f[12] == "BUFF":
                b = wb_name(f[10])
                if not b or not want(dfl):
                    continue
                if ev == "SPELL_AURA_REMOVED":
                    active.get(dg, set()).discard(b)
                    g = gone.setdefault(dg, [])
                    g.append((t, b))
                    del g[:-12]
                    for d in deaths:
                        if d["_g"] == dg and 0 <= t - d["_t"] <= DEATH_WINDOW:
                            d["buffs"].add(b)
                else:
                    active.setdefault(dg, set()).add(b)
    for d in deaths:
        d.pop("_t")
        d.pop("_g")
        close(d)
    out["chars"] = sorted(set(me.values()))
    return out


def lua_str(x):
    if x is None:
        return "nil"
    if isinstance(x, (int, float)):
        return str(x)
    return '"' + str(x).replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ") + '"'


def main():
    args = sys.argv[1:]
    test = "--test-friendly" in args
    args = [a for a in args if a != "--test-friendly"]
    opts = {}
    for key in ("--prev", "--rows", "--lua"):
        if key in args:
            i = args.index(key)
            opts[key] = args[i + 1]
            del args[i:i + 2]
    prev = {}
    if opts.get("--prev") and os.path.exists(opts["--prev"]):
        prev = json.load(open(opts["--prev"])).get("files", {})
    outp, logs = args[0], args[1:]
    files = dict(prev)
    for lp in logs:
        name, size = os.path.basename(lp), os.path.getsize(lp)
        if name in files and files[name].get("size") == size and files[name].get("v") == 2:
            continue
        r = parse_file(lp, test)
        r["size"], r["v"] = size, 2
        # keep every kill with world buffs and the newest others
        wb = [k for k in r["kills"] if k["buffs"]]
        other = [k for k in r["kills"] if not k["buffs"]][-KEEP_OTHER:]
        r["kills"] = sorted(wb + other, key=lambda k: k["t"])
        files[name] = r
    tot = {"kb": 0, "assist": 0, "buffs_kb": 0, "buffs_all": 0, "kills_wb": 0, "by_buff": {}}
    kills = []
    for name, r in files.items():
        tot["kb"] += r["kb"]
        tot["assist"] += r["assist"]
        for b, n in r["buffs"].items():
            tot["by_buff"][b] = tot["by_buff"].get(b, 0) + n
            tot["buffs_all"] += n
        for k in r["kills"]:
            if k["buffs"]:
                tot["kills_wb"] += 1
                if k["kind"] == "kb":
                    tot["buffs_kb"] += len(k["buffs"])
            kills.append(k)
    kills.sort(key=lambda k: k["t"], reverse=True)
    wb = [k for k in kills if k["buffs"]]
    other = [k for k in kills if not k["buffs"]][:KEEP_OTHER]
    kills = sorted(wb + other, key=lambda k: k["t"], reverse=True)
    tot["kills_total"] = tot["kb"] + tot["assist"]
    updated = datetime.now(ZoneInfo("America/New_York")).strftime("%Y-%m-%d %H:%M")
    json.dump({"updated": updated, "totals": tot, "files": files}, open(outp, "w"), indent=1)
    if opts.get("--rows"):
        rows = [{"type": "summary", "buffs": tot["buffs_all"], "buffs_kb": tot["buffs_kb"],
                 "kills": tot["kills_wb"], "kb": tot["kb"], "assist": tot["assist"], "updated": updated}]
        rows += [{"type": "buff", "name": b, "count": n}
                 for b, n in sorted(tot["by_buff"].items(), key=lambda x: -x[1])]
        rows += [{"type": "kill", "t": k["t"][:16], "victim": k["victim"], "kind": k["kind"],
                  "buffs": ", ".join(k["buffs"]), "count": len(k["buffs"]), "zone": k.get("zone"),
                  "class": k.get("class"), "ilvl": k.get("ilvl")} for k in wb[:25]]
        json.dump({"rows": rows}, open(opts["--rows"], "w"), indent=1)
    if opts.get("--lua"):
        bb = ", ".join(f"[{lua_str(k)}] = {v}" for k, v in sorted(tot["by_buff"].items()))
        lines = ["-- Written by the dashboard sync. Changes show after /reload.",
                 f"BuffBreakerData = {{ total = {tot['buffs_all']}, kb_buffs = {tot['buffs_kb']}, "
                 f"kills = {tot['kills_wb']}, kb = {tot['kb']}, assist = {tot['assist']}, "
                 f"by_buff = {{ {bb} }}, updated = {lua_str(updated)}, log = {{"]
        for k in kills:
            buffs = ", ".join(lua_str(b) for b in k["buffs"])
            fields = {"t": k["t"], "victim": k["victim"], "kind": k["kind"], "zone": k.get("zone"),
                      "class": k.get("class"), "ilvl": k.get("ilvl"), "hp": k.get("hp"), "killer": k.get("killer"),
                      "spell": k.get("spell"), "dmg": k.get("dmg"), "me": k.get("me")}
            body = ", ".join(f"{a} = {lua_str(v)}" for a, v in fields.items() if v is not None)
            lines.append(f"  {{ {body}, buffs = {{ {buffs} }} }},")
        lines.append("} }")
        open(opts["--lua"], "w", newline="\n", encoding="utf-8").write("\n".join(lines) + "\n")
    print(json.dumps(tot, indent=1)[:1500])


if __name__ == "__main__":
    main()
