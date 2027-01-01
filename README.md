# CS:GO Server Fix

One SourceMod plugin with seven fixes for **CS:GO 1.38.8.1** dedicated servers (the final CS:GO build, October 2023),
plus an `sm_status` player list that shows which CS:GO app every player joined with.
Works with both clients of the same game: **Counter-Strike: Global Offensive (app 730)** and
**Counter-Strike: Global Offensive - legacy (app 4465480)**.

Every part has its own cvar and works on its own. If one part can't start (game update, wrong OS, missing extension),
only that part switches itself off; the others keep working.

## Features

| Part | What it does | OS | ConVar |
|---|---|---|---|
| No Lobby Reservation | Players can join with a plain `connect ip:port`, without a lobby / GC reservation. Needed for legacy (4465480) clients and servers without a GSLT. | Linux + Windows | `sm_nolobbyreservation_enable` |
| Workshop Fix | Workshop maps download while the server runs as app 4465480 (`steam.inf` appID). Without it the game refuses them: "UGC file info consumer_appid 730 != engine 4465480". | Linux + Windows | `sm_workshopfix_enable` |
| Steam Logon Fix | No "Disconnected: No user logon" kick for players Steam has not validated yet, when `sv_steamauth_enforce` is 0 or 1. | Linux | `sm_steamlogonfix_enable` |
| Steam AppId Fix | A player whose **real** Steam ticket is for the other CS:GO app (730 on a 4465480 server or the other way round) gets in instead of "STEAM validation rejected". | Linux | `sm_appidfix_enable` |
| BanId Fix | Banned players (`banid` list) are rejected before they get a slot, so there are no "ghost" players. Needs [PTaH](https://github.com/komashchenko/PTaH). | Linux + Windows | `sm_banidfix_enable` |
| Server Info Fix | GameTracker and the server browser show the players really on the server, including the 730 players let in by Steam AppId Fix. | Linux | `sm_serverinfofix_enable` |
| Map Change Fix | Every player reconnects right before a map change. This fixes the Panorama crash early in map loading. For workshop maps, players stay on the current map while the server downloads the new one. | Linux + Windows | `sm_mapchangefix_enable` |
| `sm_status` | Player list in the console for everybody: user id, nick, Steam ID, **730 / 4465480**, country. | Linux + Windows | - |
| `sm_mapws` / `!rtvws` | Change to a workshop map by its id: admin command, or a Yes/No vote. | Linux + Windows | `sm_rtvws_*` |

## Requirements
- CS:GO dedicated server **1.38.8.1** (Linux or Windows). The gamedata matches this build only.
- MetaMod:Source + **SourceMod 1.12** (tested with 1.12.0.7260). DHooks and GeoIP are part of SourceMod.
- Optional: [PTaH](https://github.com/komashchenko/PTaH) for BanId Fix. Without it only that part is off.
- Workshop maps (`sm_mapws`, `!rtvws`) need a Steam Web API key: start the server with `-authkey <key>`
  or put the key into `csgo/webapi_authkey.txt`. The game reads the key **only when srcds starts**.

## Installation
1. Download the release zip (or this repository) and copy `addons` and `cfg` into your server's `csgo/` folder.
2. If you run any of the old separate plugins, delete them. This plugin replaces them:
   `nolobbyreservation.smx`, `workshopfix.smx`, `steamlogonfix.smx`, `BanId_Fix.smx`, and Reconnect Players
   (`reconnect_players.smx` / `fixcrash_mapchange.smx`).
3. Change the map or restart the server, then check everything with `sm_serverfix_status`.

**Update from an older version:** overwrite `csgo_server_fix.smx` **and** `gamedata/csgo_server_fix.games.txt` (always
both), then `sm plugins reload csgo_server_fix`. Your cfg stays, no restart is needed.
**Remove:** `sm plugins unload csgo_server_fix`, then delete the `.smx`, the gamedata file and
`cfg/sourcemod/csgo_server_fix.cfg`. Unloading puts the original engine bytes back at once.

## Commands

| Command | Access | What it does |
|---|---|---|
| `sm_status` / `!status` | everybody | Player list in the console (see below). |
| `sm_mapws <workshop id>` | flag `g` (change map) | Changes to that workshop map now, no vote. |
| `sm_rtvws <workshop id>` / `!rtvws <id>` | flag in `sm_rtvws_flag` (default `b`, `""` = everybody) | Yes/No vote for that workshop map. Only T and CT players get the vote. |
| `sm_serverfix_status` | flag `m` (rcon) | State of every part. |

`<workshop id>` is the number from the Workshop link: `...filedetails/?id=125438255` means `125438255`.
If the map can't be loaded (not on the Workshop, no Steam Web API key, Steam does not answer), the current map stays and
the chat says why.

### sm_status
```
------------------------------------------------------------
#userid | Nick      | Steam ID           | App     | Country
------------------------------------------------------------
[#1387] | Alpha     | STEAM_1:0:12345678 | 4465480 | Serbia
[#1388] | Борис     | STEAM_1:1:9876543  | 730     | Germany
[#1391] | Bravo_Two | STEAM_1:0:55555    | -       | -
------------------------------------------------------------
```
- Every column is as wide as its longest entry, counted in characters, so the lines stand under each other
  (Cyrillic, Latin and other UTF-8 nicks too). Nicks longer than 32 characters are cut.
- **App** = the CS:GO app in the player's Steam auth ticket: `730` = CS:GO, `4465480` = CS:GO legacy, `-` = unknown
  (the plugin was loaded after the player joined). It is read with a hook of `ISteamGameServer::BeginAuthSession`;
  no engine code is patched for it. The ticket's Steam ID must match the player's, otherwise it shows `-`.
- Country comes from GeoIP. Unknown = `-`. A Steam ID that is not validated yet shows `PENDING`.

## ConVars
The repository ships `cfg/sourcemod/csgo_server_fix.cfg` with comments. If the file is missing, the plugin writes one with
the default values. The shipped file differs from the defaults in one place: Steam Logon Fix is off (see its row).

| ConVar | Default | Description |
|---|---|---|
| `sm_nolobbyreservation_enable` | `1` | Join without lobby reservation. |
| `sm_workshopfix_enable` | `1` | Accept 730 workshop items on a 4465480 server. |
| `sm_steamlogonfix_enable` | `1` | Linux only. No "No user logon" kick for not yet validated players. Has an effect only with `sv_steamauth_enforce 0` or `1`. **The shipped cfg sets `0` and `sv_steamauth_enforce 2`, the game default.** |
| `sm_appidfix_enable` | `1` | Linux only. Let in real Steam tickets of the other CS:GO app. |
| `sm_banidfix_enable` | `1` | Reject banned players before they get a slot (needs PTaH). |
| `sv_banned_from_server_message` | `#Valve_Reject_Banned_From_Server` | Message shown to a banned player. |
| `sm_serverinfofix_enable` | `1` | Linux only. Real players in server info. Used while `host_info_show` / `host_players_show` are `2`. |
| `sm_mapchangefix_enable` | `1` | Reconnect players right before a map change. |
| `sm_mapchangefix_lead_time` | `0.6` | Seconds between the reconnect and the map change. |
| `sm_mapchangefix_smmap_delay` | `3.0` | How long `sm_map` waits before it changes the map (basecommands uses 3.0). |
| `sm_rtvws_enable` | `1` | `!rtvws` vote on/off (`sm_mapws` always works). |
| `sm_rtvws_flag` | `b` | Admin flag(s) needed to start a vote. `""` = every player. A letter that is not an admin flag = only root (`z`). |
| `sm_serverfix_version` | - | Version of the plugin (read only). |
| `sm_rtvws_percent` | `60` | % of the T + CT players that must vote Yes. Not voting counts as No. |
| `sm_rtvws_time` | `15` | Vote time in seconds. |
| `sm_rtvws_cooldown` | `300` | Seconds between two votes. |

Every part can be switched off live with its cvar set to `0`. No restart is needed: memory parts restore the original
bytes at once.

## How the parts work
- **Steam AppId Fix**: changes **only** the "ticket for the wrong game" result (`k_EBeginAuthSessionResultGameMismatch`)
  to OK, so the player goes through the normal accept and Steam ID check. It is a real Steam ticket, so the Steam ID is
  real. No-Steam / invalid / duplicate / expired tickets are still rejected. Use `sm_status` to see who joins with which app.
- **Server Info Fix**: with `host_info_show 2` / `host_players_show 2` the Steam library answers A2S queries and lists
  only the players **it** validated, so players let in by Steam AppId Fix were missing (`0/32` while people play).
  The player count is corrected in Steam's A2S_INFO answer, and A2S_PLAYER is answered by the plugin (own challenge).
  It lists humans and T/CT bots, not GOTV and not bots in Spectators.
- **Map Change Fix**: `map`, `changelevel` and `changelevel2` from the server console, rcon or a plugin are held back.
  Every human gets `disconnect;retry`, and the same command runs again 0.6 s later. A second change while one is held
  back is dropped. With nobody on the server, the change runs at once.
  - Workshop maps: `host_workshop_map`, and `map` / `changelevel workshop/<id>/<name>` (for example from the
    end-of-match vote), do not change the map at once. The engine first asks Steam about the file and downloads it,
    while the old map keeps running (often several seconds). These changes are not held back. Instead the plugin hooks
    `IServerGameDLL::HasPendingMapDownloads`, which the engine asks every frame while it waits. When the map is ready,
    every human gets `disconnect;retry` and the change waits 0.6 s more. Players load the new map once, and do not
    load the old map again first. A bad workshop id in `host_workshop_map` touches nobody.
  - A workshop map that is not on the server and can't be downloaded: the engine alone shuts the running map down and the
    server crashes when the next player connects. The plugin stops that change, the current map stays and the chat says so.
  - If that hook can't be installed (`sm_serverfix_status` shows `download hook OFF`), workshop changes get the
    reconnect at the command, like other changes.
  - This fixes the crash in the first part of map loading. A crash late in loading (around 90%) is the player's own
    game running out of memory: `csgo.exe` is a 32-bit program (max 4 GB, no matter how much RAM the PC has), and
    heavy maps with high texture / model settings fill it. Lower graphics settings help with that; the server can't.
  - While Ilusion9's old Reconnect Players plugin is still loaded, this part stays idle, so players are not reconnected twice.
- **Workshop votes**: with `sm_rtvws_flag ""` anybody can start a vote. Any workshop map can run server commands
  itself (`point_servercommand`), and with 2 players on the server 2 votes pass any map, so the default is admins (`b`).
- **Workshop maps and the end-of-match vote**: `host_workshop_map` runs `mapgroup <id>` = a map group with only that
  map, so the end-of-match vote offers nothing else. Put `mapgroup mg_active` (or your own group) at the end of
  `cfg/server.cfg`.

## Safety
- Before anything is written, the original bytes are checked (`*_Check` / `*_Before` keys in the gamedata).
  On another build that part writes nothing and `sm_serverfix_status` shows it OFF with the reason.
- Written bytes are read back. A plugin reload over still-patched memory is detected.
- Unloading the plugin, or setting a part's cvar to `0`, restores the original bytes.

## Changelog
- **1.5.2**:
  - Fixed a server crash: a map change to a workshop map that is missing and can't be downloaded. The current map stays now.
  - `sm_mapws` / `!rtvws` say in the chat why a workshop map could not be loaded; a clearer answer to a wrong id.
  - `sm_map`: the map changes 0.6 s after the reconnect, like every other change (it was 1.2 s); for a workshop map the
    reconnect comes when the map really changes, not while the server still asks Steam.
  - A map change no longer waits for the next player when the only player leaves for good and the empty server falls asleep.
  - A normal map change during a workshop download is one change (the workshop map no longer follows it).
  - `sm_status`: app of accounts above 2147483647; invisible and right-to-left characters in nicks no longer break the table.
  - Server Info Fix: everybody is in the player list, also on a full server with long nicks; stronger query challenge.
  - An empty `sv_banned_from_server_message` shows the game's own text. A held map change survives a plugin reload.
  - `sm_serverfix_status` shows if the server has a Steam Web API key.
- **1.5.1**: Map Change Fix: workshop map changes (end-of-match vote, `changelevel workshop/...`) reconnect players
  when the server has the map, not at the command. Before, players loaded the old map again, then the real change came.
- **1.5.0**: `sm_status` player list with aligned columns and the player's CS:GO app (730 / 4465480).
- **1.4.0**: Map Change Fix (Ilusion9's Reconnect Players merged). Workshop map changes no longer load the same map twice.
- **1.3.0**: Server Info Fix.
- **1.2.0**: Steam AppId Fix.
- **1.1.0**: `sm_mapws` and `!rtvws` workshop map commands.
- **1.0.0**: No Lobby Reservation + Workshop Fix + Steam Logon Fix + BanId Fix in one plugin.

## Credits
- **mln & Clody** (Clody = Claude by Anthropic): this plugin.
- **vanz**: the original No Lobby Reservation idea and offsets: https://github.com/vanz666/NoLobbyReservation
- **Phoenix (komashchenko)**: the original BanId Fix (GPL-3.0): https://github.com/komashchenko/BanId_Fix
- **Ilusion9**: Reconnect Players, the base of Map Change Fix: https://github.com/Ilusion9/

## License
GPL-3.0, see [LICENSE](LICENSE). SourceMod plugins are GPL, and BanId Fix is GPL-3.0.
