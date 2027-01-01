/**
 * CS:GO Server Fix (SourceMod 1.12) - seven server fixes + sm_status for CS:GO 1.38.8.1 (also the legacy app 4465480) in one plugin.
 * Each part has its own cvar and works alone: if one part can't start (game update, Windows-only / Linux-only,
 * PTaH missing) only that part is switched off, the others keep working.
 *
 *   1. No Lobby Reservation  (original idea + offsets: vanz)       sm_nolobbyreservation_enable
 *      engine: clients can join with a plain "connect" (no lobby / GC reservation) - needed for csgo legacy 4465480.
 *   2. Workshop Fix                                                sm_workshopfix_enable
 *      server: workshop maps download while steam.inf appID is 4465480 (consumer_appid 730 accepted too).
 *   3. Steam Logon Fix  (Linux only)                               sm_steamlogonfix_enable
 *      engine: clients not yet validated by Steam are not kicked with "No user logon" when sv_steamauth_enforce is 0/1.
 *   4. Steam AppId Fix  (Linux only)                               sm_appidfix_enable
 *      engine: a client whose Steam ticket is for the OTHER CS:GO appid (730 vs 4465480, same game) is let in
 *      instead of "STEAM validation rejected" / "ticket for the wrong game". A real Steam ticket is still
 *      required - no-steam / invalid / expired tickets stay rejected.
 *   5. BanId Fix  (original: Phoenix / komashchenko, GPL; needs the PTaH extension)   sm_banidfix_enable
 *      banned players ("banid" list) are rejected before they get a slot (no ghost players).
 *   6. Server Info Fix  (Linux only, 1.3.0)                        sm_serverinfofix_enable
 *      server info (GameTracker, server browser) = the players really on the server. With host_info_show /
 *      host_players_show 2 the Steam library answers these queries and it lists only players it validated
 *      itself, so the 730 players let in by part 4 were missing (0 players while somebody plays).
 *      A2S_INFO: player + bot count patched in Steam's answer right before it is sent (NET_SendPacket).
 *      A2S_PLAYER: answered here (own challenge, like ServerRedirect) with every human + every bot in T/CT
 *      (not GOTV / spectator bots). Does nothing while ServerRedirect's sr_target is set (the door shows the main list).
 *   7. Map Change Fix  (1.4.0, was fixcrash_mapchange.smx = "Reconnect Players" 2.0.0 by Ilusion9)
 *                                                                  sm_mapchangefix_enable
 *      Panorama map change crash fix: map / changelevel / changelevel2 / ds_workshop_changelevel from the server
 *      console are held back, every human gets "disconnect;retry", the change is re-issued sm_mapchangefix_lead_time
 *      (0.6 s) later; sm_map: the reconnect lands just before basecommands' ForceChangeLevel (3.0 s).
 *      NEW: host_workshop_map is let through WITHOUT a reconnect - it does not change the map yet (the server first
 *      asks Steam and downloads, seconds), the old plugin sent everybody back into the SAME map first.
 *      1.5.1: a WORKSHOP change (map / changelevel workshop/<id>/<name> - the end-of-match vote, the server's own map
 *      after host_workshop_map, rcon) is NOT held: the engine first asks Steam for the newest file and waits for the
 *      download (seconds, the old map keeps running - ~9 s on a live server), it asks IServerGameDLL::HasPendingMapDownloads
 *      every frame. A raw DHooks post hook on that function: the first time it answers "nothing pending" the players
 *      are told to reconnect and the answer stays "pending" for sm_mapchangefix_lead_time, then the change happens.
 *      (1.5.0 reconnected at the command = players reloaded the OLD map, then the change came.) Hook missing = old way.
 *      1.5.2: the map's file is not on the server after all (download failed) = no change, the map stays: the engine would
 *      shut the running level down and the first player who reconnects to that crashes the server.
 *      Idle while the old fixcrash_mapchange.smx is still loaded (else both would reconnect players).
 *
 *      + workshop map commands (1.1.0): both run "host_workshop_map <id>"
 *        sm_rtvws <id> / !rtvws (sm_rtvws_flag, default b; "" = everybody) = SourceMod Yes/No vote for the T + CT
 *                                               players (not spectators), passes when sm_rtvws_percent of them vote Yes,
 *                                               sm_rtvws_cooldown 300 s between votes (sm_rtvws_enable / _time)
 *        a bad id does what "host_workshop_map <bad id>" does: console "File id X not found", map stays, no hang
 *        sm_mapws <id> (flag g = change map) = change at once, no vote
 *      + sm_status (1.5.0, everybody): player list in the console, columns under each other:
 *        [#userid] | nick | Steam ID | 730 / 4465480 | country
 *        730 = CS:GO, 4465480 = CS:GO legacy, read from the player's Steam auth ticket when he connects
 *        (vtable hook of ISteamGameServer::BeginAuthSession, no engine code patched); GeoIP for the country.
 *
 * Memory patches: the original bytes are verified before anything is written (wrong binary -> that part writes
 * nothing), bytes are read back, already-patched memory (plugin reload) is detected, unload restores the original.
 * Status: sm_serverfix_status (flag m / rcon). Gamedata: gamedata/csgo_server_fix.games.txt
 */
#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#if defined MCF_TEST
#include <profiler>
#endif
#include <sdktools>
#include <dhooks>
#undef REQUIRE_EXTENSIONS
#include <PTaH>
#include <geoip>
#define REQUIRE_EXTENSIONS

#define PLUGIN_VERSION "1.5.2"
#define MAX_BYTES 32

public Plugin myinfo =
{
	name        = "CS:GO Server Fix",
	author      = "mln&Clody; No Lobby Reservation idea: vanz; BanId Fix: Phoenix (komashchenko); Map Change Fix: Ilusion9",
	description = "No Lobby Reservation + Workshop Fix + Steam Logon Fix + Steam AppId Fix + BanId Fix + Server Info Fix + Map Change Fix in one plugin, sm_status player list with 730 / 4465480",
	version     = PLUGIN_VERSION,
	url         = ""
};

// ===================================================================================== parts
enum
{
	PART_NOLOBBY = 0,
	PART_WORKSHOP,
	PART_STEAMLOGON,
	PART_APPIDFIX,
	PART_BANID,
	PART_SERVERINFO,   // not a memory patch (DHooks detours) - keep it after PART_BANID (patch loops stop at PART_BANID)
	PART_MAPCHANGE,    // not a memory patch (command listeners)
	PART_COUNT
}

static const char g_sPartName[PART_COUNT][] = { "No Lobby Reservation", "Workshop Fix", "Steam Logon Fix", "Steam AppId Fix", "BanId Fix", "Server Info Fix", "Map Change Fix" };
ConVar g_cvPartEnable[PART_COUNT];   // PART_BANID: sm_banidfix_enable is checked in ClientConnectPre (no memory patch)
bool   g_bPartReady[PART_COUNT];
char   g_sPartError[PART_COUNT][160];

// ===================================================================================== memory patches
#define PATCH_COUNT 8

enum struct MemPatch
{
	int   part;
	bool  used;        // defined for this OS
	Address addr;
	int   len;
	int   patch[MAX_BYTES];
	int   orig[MAX_BYTES];
	bool  canRestore;
	bool  applied;
}

MemPatch g_Patches[PATCH_COUNT];

static const int g_iPatchPart[PATCH_COUNT] =
{
	PART_NOLOBBY, PART_NOLOBBY, PART_NOLOBBY, PART_NOLOBBY, PART_NOLOBBY, PART_WORKSHOP, PART_STEAMLOGON, PART_APPIDFIX
};
static const char g_sPatchKey[PATCH_COUNT][] =
{
	"CBaseServer::IsExclusiveToLobbyConnections_Patch",
	"CBaseServer::ReplyChallenge_Patch1",
	"CBaseServer::ReplyChallenge_Patch2",
	"CBaseServer::ReplyChallenge_Patch3",
	"CBaseServer::ReplyChallenge_Patch4",
	"UGCFileInfo_AppIdPatch",
	"Steam3Server_UserNotLoggedOn_Patch",
	"Steam3Server_WrongGameAccept_Patch"
};
static const char g_sPatchBase[PATCH_COUNT][] =
{
	"CBaseServer::IsExclusiveToLobbyConnections",
	"CBaseServer::ReplyChallenge",
	"CBaseServer::ReplyChallenge",
	"CBaseServer::ReplyChallenge",
	"CBaseServer::ReplyChallenge",
	"UGCFileInfo_Parse",
	"Steam3Server_UserNotLoggedOn",
	"Steam3Server_OnValidateAuthTicket"
};

// ===================================================================================== BanId Fix
bool   g_bWindows;
ConVar g_cvBanMessage;
Handle g_hIsUserBanned;
Handle g_hSteam64ToUserID;
bool   g_bBanHooked;
#define STEAMID64_HIGH 17825793   // 0x01100001: universe public, individual account, desktop instance

// ===================================================================================== Server Info Fix
#define NA_IP        3      // netadr type of an IPv4 address
#define APP_KEEP     2000   // app ids remembered before the players who left are thrown out
#define MAX_QUERY    1200   // NET_SendPacket refuses bigger packets ("MTU is 1200")
Handle g_hSendPacket;       // SDKCall NET_SendPacket
DynamicDetour g_hDetSend;   // NET_SendPacket pre: patch the counts in Steam's A2S_INFO answer
DynamicDetour g_hDetQuery;  // CBaseServer::ProcessConnectionlessPacket pre: answer A2S_PLAYER here
int    g_iPktData = -1, g_iPktSize = -1, g_iSockOff = -1;
int    g_iSocket = 1;       // NS_SERVER; read from CBaseServer::m_Socket on every query
int    g_iQueryKey[4];   // random key of the query challenge
float  g_fConnectedAt[MAXPLAYERS + 1];   // bots: connect time (GetClientTime works only for humans)
int    g_iInfoPatched, g_iListAnswered;  // counters for sm_serverfix_status

// ===================================================================================== workshop map commands
ConVar g_cvRtvEnable;
ConVar g_cvRtvPercent;
ConVar g_cvRtvTime;
ConVar g_cvRtvFlag;
ConVar g_cvRtvCooldown;
float  g_fNextVote;       // GetEngineTime() when the next !rtvws vote may start
char   g_sVoteId[24];     // workshop id of the running !rtvws vote
int    g_iVoteAsked;      // T + CT players the vote was shown to
bool   g_bChanging;       // a host_workshop_map is already queued
char   g_sWsAsked[24];    // !mapws / !rtvws: the engine is getting this map now
int    g_iWsRun;          // number of the last request
int    g_iWsQuiet;        // seconds the engine is not busy with it any more
Address g_aGameDll;       // the server's IServerGameDLL object
Handle g_hWsCall;         // its HasPendingMapDownloads()
bool   g_bWsOwnCall;      // the plugin asks now, not the engine

// ===================================================================================== Map Change Fix
#define MC_LATCH_TIMEOUT 15.0   // a held-back change that never happened (bad map, failed command) stops blocking after this
#define MC_AWAKE_TIME    5.0    // an empty server does not fall asleep until the lead time + this
#define MC_RETRY_DEDUPE  1.5    // players are not told to reconnect twice inside this window
#define MC_WS_NAME       0x40B   // CHostState: map name [256] -> ... -> "waits" byte (engine.so 2fb82a0 / 2fb86ab, engine.dll 105aa970 / 105aad7b)
#define MC_OLD_PLUGIN    "fixcrash_mapchange.smx"
#define MC_OLD_NAME      "Reconnect Players"   // Ilusion9's plugin (any file name)
char   g_sMcOldFile[PLATFORM_MAX_PATH];
ConVar g_cvMcLead;
ConVar g_cvMcSmMapDelay;
char   g_sMcCommand[64];                // the change we held back and re-issue ourselves
char   g_sMcArgs[PLATFORM_MAX_PATH];
float  g_fMcPendingTime;
float  g_fMcLastRetry;
bool   g_bMcAwake;                      // sv_hibernate_when_empty was 1 and is 0 until the change is through
float  g_fMcSmMapTold;                  // sm_map's players were told, its changelevel follows after the lead time
int    g_iMcTold;                       // players told to reconnect since the plugin started (status)
int    g_iMcWsPassed;                   // host_workshop_map commands let through without a reconnect (status)
// 1.5.1 workshop changes: reconnect when the ENGINE has the map (IServerGameDLL::HasPendingMapDownloads post hook)
DynamicHook g_hWsHook;
bool   g_bMcWsHook;                     // hook installed
char   g_sMcWsError[96];                // why not (status)
float  g_fMcWsSeen;                     // first "still downloading" answer of this change (log)
float  g_fMcWsHoldEnd;                  // players told: answer "pending" until this time
bool   g_bMcWsReleased;                 // this change was let go - never tell twice
Address g_aMcWsWait;                    // engine: CHostState "a workshop change waits" (byte), its map name = MC_WS_NAME before it
bool   g_bMcReissue;                    // the lead time is over, the held change was sent again
int    g_iMcWsHeld;                     // workshop changes timed by the hook (status)

// ===================================================================================== sm_status (1.5.0)
DynamicHook g_hBeginAuth;               // ISteamGameServer::BeginAuthSession (vtable hook)
Address g_aSteam3 = Address_Null;       // engine CSteam3Server object
int     g_iSteamGsOff = -1;             // CSteam3Server -> ISteamGameServer*
Address g_aSteamGs = Address_Null;      // hooked ISteamGameServer object
int     g_iAuthHookId = INVALID_HOOK_ID;
StringMap g_hAppByAcc;                  // account id -> app id of his last connect ticket (730 / 4465480)
char    g_sAppError[96];
char    g_sStCell[MAXPLAYERS + 2][5][136];   // sm_status table (row 0 = header); global = not on the plugin stack
#if defined MCF_TEST
int     g_iTestAcc[MAXPLAYERS + 1];     // test build: bots have no account id -> the test sets one
#endif

// =====================================================================================

public void OnPluginStart()
{
	g_cvPartEnable[PART_NOLOBBY]    = CreateConVar("sm_nolobbyreservation_enable", "1", "1 = clients can join without lobby / GC reservation (needed for csgo legacy 4465480).", _, true, 0.0, true, 1.0);
	g_cvPartEnable[PART_WORKSHOP]   = CreateConVar("sm_workshopfix_enable", "1", "1 = accept CS:GO (730) workshop items while steam.inf appID is different (4465480).", _, true, 0.0, true, 1.0);
	g_cvPartEnable[PART_STEAMLOGON] = CreateConVar("sm_steamlogonfix_enable", "1", "ONLY FOR LINUX. 1 = no \"No user logon\" kick for clients that Steam did not validate yet (needs sv_steamauth_enforce 0 or 1).", _, true, 0.0, true, 1.0);
	g_cvPartEnable[PART_APPIDFIX]   = CreateConVar("sm_appidfix_enable", "1", "ONLY FOR LINUX. 1 = let in clients whose real Steam ticket is for the other CS:GO appid (730 vs 4465480, same game); no-steam / invalid tickets still rejected.", _, true, 0.0, true, 1.0);
	g_cvPartEnable[PART_BANID]      = CreateConVar("sm_banidfix_enable", "1", "1 = banned players (banid list) are rejected before they get a slot (needs PTaH).", _, true, 0.0, true, 1.0);
	g_cvPartEnable[PART_SERVERINFO] = CreateConVar("sm_serverinfofix_enable", "1", "ONLY FOR LINUX. 1 = server info (GameTracker, server browser) player count + player list = the players really on the server (Steam leaves out players it did not validate itself, e.g. 730 clients let in by Steam AppId Fix). Used while host_info_show / host_players_show are 2.", _, true, 0.0, true, 1.0);
	g_cvPartEnable[PART_MAPCHANGE]  = CreateConVar("sm_mapchangefix_enable", "1", "1 = every human reconnects (disconnect;retry) right before a map change = fix for the Panorama crash in the FIRST part of map loading (about the first 50%). It can NOT help a crash late in loading (about 90%): that is the player's own game running out of memory - csgo.exe on Windows is a 32-bit program (max 4 GB, no matter how much RAM the PC has), heavy maps + high graphics settings fill it. host_workshop_map / sm_mapws / !rtvws: players stay on the map while the server downloads the workshop map and reconnect only right before the real change. Was fixcrash_mapchange.smx - delete that one.", _, true, 0.0, true, 1.0);
	g_cvMcLead       = CreateConVar("sm_mapchangefix_lead_time", "0.6", "Map Change Fix: seconds between telling players to reconnect and the map really changing. Too low and the client is still on the server when the level changes, too high and it reconnects before it.", _, true, 0.1, true, 5.0);
	g_cvMcSmMapDelay = CreateConVar("sm_mapchangefix_smmap_delay", "3.0", "Map Change Fix: seconds sm_map waits before it changes the map (basecommands uses 3.0). Only change this if you edited basecommands.", _, true, 0.5, true, 30.0);
	g_cvBanMessage = CreateConVar("sv_banned_from_server_message", "#Valve_Reject_Banned_From_Server", "BanId Fix: message shown to a banned player when he tries to join.");
	g_cvRtvEnable  = CreateConVar("sm_rtvws_enable", "1", "1 = the !rtvws <id> workshop map vote is on (who can start it: sm_rtvws_flag).", _, true, 0.0, true, 1.0);
	g_cvRtvPercent = CreateConVar("sm_rtvws_percent", "60", "!rtvws passes when this % of the T + CT players (spectators are not asked) vote Yes.", _, true, 1.0, true, 100.0);
	g_cvRtvTime    = CreateConVar("sm_rtvws_time", "15", "!rtvws vote time in seconds.", _, true, 5.0, true, 60.0);
	g_cvRtvFlag    = CreateConVar("sm_rtvws_flag", "b", "Admin flag(s) needed to START a !rtvws vote (\"\" = every player). Any workshop map can run server commands itself (point_servercommand: sv_cheats 1, exec, quit...), and with few players 2 people can pass any map.");
	g_cvRtvCooldown = CreateConVar("sm_rtvws_cooldown", "300", "Seconds after a !rtvws vote before the next one can start.", _, true, 0.0);
	ConVar version = CreateConVar("sm_serverfix_version", PLUGIN_VERSION, "CS:GO Server Fix version", FCVAR_NOTIFY | FCVAR_DONTRECORD);
	version.SetString(PLUGIN_VERSION);   // after a live update SourceMod keeps the value of the old version
	for (int p = 0; p < PART_COUNT; p++)
	{
		if (g_cvPartEnable[p] != null)
			g_cvPartEnable[p].AddChangeHook(OnEnableChanged);
	}
	AutoExecConfig(true, "csgo_server_fix");

	RegAdminCmd("sm_serverfix_status", Cmd_Status, ADMFLAG_RCON, "CS:GO Server Fix: state of every part");
	RegConsoleCmd("sm_rtvws", Cmd_RtvWs, "sm_rtvws <workshop id> - vote to change to a workshop map");
	RegAdminCmd("sm_mapws", Cmd_MapWs, ADMFLAG_CHANGEMAP, "sm_mapws <workshop id> - change to a workshop map now (no vote)");
	// 1.5.0: for everybody - only nick / userid / Steam ID / app / country, nothing dangerous
	RegConsoleCmd("sm_status", Cmd_PlayerList, "Player list in the console: [#userid] | nick | Steam ID | 730 / 4465480 | country");
#if defined MCF_TEST
	RegServerCmd("sf_test_setacc", Cmd_TestSetAcc);     // sf_test_setacc <client> <account> (bots have no account)
	RegServerCmd("sf_test_speed", Cmd_TestSpeed);       // sf_test_speed <client> - how long the busiest functions take
	RegServerCmd("sf_test_ticket", Cmd_TestTicket);     // sf_test_ticket <account> <appid> [bad|short]
#endif

	// Map Change Fix: console / rcon / plugin map changes go through the command dispatcher, so they can be held back
	AddCommandListener(Listener_MapChange, "map");
	AddCommandListener(Listener_MapChange, "changelevel");
	AddCommandListener(Listener_MapChange, "changelevel2");
	AddCommandListener(Listener_MapChange, "ds_workshop_changelevel");   // not a command in CS:GO 1.38 - kept from the old plugin
	AddCommandListener(Listener_MapChange, "host_workshop_map");
	AddCommandListener(Listener_SmMap, "sm_map");
	g_bPartReady[PART_MAPCHANGE] = true;

	GameData gd = new GameData("csgo_server_fix.games");
	if (gd == null)
		SetFailState("Could not load gamedata/csgo_server_fix.games.txt - nothing was patched.");
	char os[16];
	gd.GetKeyValue("OS", os, sizeof(os));
	g_bWindows = StrEqual(os, "windows");

	LoadPatches(gd);
	SetupBanId(gd);
	SetupServerInfo(gd);
	SetupAppHook(gd);
	SetupWsHook(gd);
	delete gd;
	CreateTimer(1.0, T_SteamHook, _, TIMER_REPEAT);

	float now = GetEngineTime();
	for (int i = 1; i <= MaxClients; i++)
		g_fConnectedAt[i] = now;   // late load: bots count from now

	for (int p = 0; p < PART_COUNT; p++)
	{
		if (!g_bPartReady[p])
			LogMessage("%s: OFF - %s", g_sPartName[p], g_sPartError[p]);
	}
	ApplyEnabled();
}

public void OnConfigsExecuted()
{
	ApplyEnabled();   // cfg may have changed the values before the change hooks existed
}

public void OnPluginEnd()
{
	McMaySleep();
	// a held map change must not get lost with the plugin (players were already told to reconnect)
	if (g_sMcCommand[0] && !g_bMcReissue)
	{
		char change[PLATFORM_MAX_PATH + 64];
		FormatEx(change, sizeof(change), "%s %s", g_sMcCommand, g_sMcArgs);
		McClearPending();
		McWsForget();
		ServerCommand("%s", change);
	}
	for (int p = 0; p < PART_COUNT; p++)
		RestorePart(p);
	if (g_bBanHooked)
		PTaH(PTaH_ClientConnectPre, UnHook, ClientConnectPre);
}

public void OnEnableChanged(ConVar cv, const char[] oldValue, const char[] newValue)
{
	ApplyEnabled();
}

void ApplyEnabled()
{
	for (int p = 0; p < PART_BANID; p++)
	{
		if (g_cvPartEnable[p].BoolValue)
			ApplyPart(p);
		else
			RestorePart(p);
	}
}

void PartFail(int part, const char[] fmt, any ...)
{
	if (!g_sPartError[part][0])
		VFormat(g_sPartError[part], sizeof(g_sPartError[]), fmt, 3);
	g_bPartReady[part] = false;
}

// ===================================================================================== patch helpers

// "AA BB ?? CC" -> values, -1 = wildcard. returns count or -1 on error
int ParseBytes(const char[] text, int[] out, int maxlen, bool allowWild)
{
	char parts[MAX_BYTES + 1][8];
	int n = ExplodeString(text, " ", parts, sizeof(parts), sizeof(parts[]));
	int len;
	for (int i = 0; i < n; i++)
	{
		TrimString(parts[i]);
		if (!parts[i][0])
			continue;
		if (len >= maxlen)
			return -1;
		if (StrEqual(parts[i], "??"))
		{
			if (!allowWild)
				return -1;
			out[len++] = -1;
			continue;
		}
		int value;
		int consumed = StringToIntEx(parts[i], value, 16);
		if (consumed != strlen(parts[i]) || value < 0 || value > 0xFF)
			return -1;
		out[len++] = value;
	}
	return len;
}

int ReadByte(Address addr)
{
	return LoadFromAddress(addr, NumberType_Int8) & 0xFF;
}

void WriteBytes(Address addr, const int[] bytes, int len)
{
	for (int b = 0; b < len; b++)
		StoreToAddress(addr + view_as<Address>(b), bytes[b], NumberType_Int8);
}

bool VerifyBytes(Address addr, const int[] bytes, int len)
{
	for (int b = 0; b < len; b++)
	{
		if (ReadByte(addr + view_as<Address>(b)) != bytes[b])
			return false;
	}
	return true;
}

void LoadPatches(GameData gd)
{
	int found[PART_COUNT];
	for (int p = 0; p < PART_BANID; p++)
		g_bPartReady[p] = true;

	char value[128], key[96];
	int check[MAX_BYTES], before[MAX_BYTES];
	for (int i = 0; i < PATCH_COUNT; i++)
	{
		MemPatch mp;
		mp.part = g_iPatchPart[i];
		int part = mp.part;
		g_Patches[i] = mp;
		if (!g_bPartReady[part])
			continue;   // this part already failed - don't touch its other patches

		if (!gd.GetKeyValue(g_sPatchKey[i], value, sizeof(value)))
			continue;   // not defined for this OS (e.g. NoLobby Patch1/2 are windows only, Steam Logon is linux only)

		Address base = gd.GetAddress(g_sPatchBase[i]);
		int offset = gd.GetOffset(g_sPatchKey[i]);
		if (base == Address_Null)
		{
			PartFail(part, "signature %s not found (game updated?) - nothing written", g_sPatchBase[i]);
			continue;
		}
		if (offset < 0)
		{
			PartFail(part, "offset %s missing in gamedata - nothing written", g_sPatchKey[i]);
			continue;
		}

		mp.len = ParseBytes(value, mp.patch, MAX_BYTES, false);
		FormatEx(key, sizeof(key), "%s_Check", g_sPatchKey[i]);
		int checkLen = -1;
		if (gd.GetKeyValue(key, value, sizeof(value)))
			checkLen = ParseBytes(value, check, MAX_BYTES, true);
		if (mp.len <= 0 || checkLen != mp.len)
		{
			PartFail(part, "bad gamedata for %s - nothing written", g_sPatchKey[i]);
			continue;
		}
		mp.addr = base + view_as<Address>(offset);

		// optional: the bytes right before the patch must be the expected instruction
		FormatEx(key, sizeof(key), "%s_Before", g_sPatchKey[i]);
		if (gd.GetKeyValue(key, value, sizeof(value)))
		{
			int beforeLen = ParseBytes(value, before, MAX_BYTES, false);
			if (beforeLen <= 0 || beforeLen > offset)
			{
				PartFail(part, "bad gamedata for %s_Before - nothing written", g_sPatchKey[i]);
				continue;
			}
			bool ok = true;
			for (int b = 0; b < beforeLen; b++)
			{
				if (ReadByte(mp.addr - view_as<Address>(beforeLen - b)) != before[b])
					ok = false;
			}
			if (!ok)
			{
				PartFail(part, "engine bytes before %s do not match (game updated?) - nothing written", g_sPatchKey[i]);
				continue;
			}
		}

		bool isOrig = true, isPatched = true, hasWild;
		for (int b = 0; b < mp.len; b++)
		{
			int cur = ReadByte(mp.addr + view_as<Address>(b));
			mp.orig[b] = cur;
			if (check[b] == -1)
				hasWild = true;
			else if (cur != check[b])
				isOrig = false;
			if (cur != mp.patch[b])
				isPatched = false;
		}
		if (!isOrig && !isPatched)
		{
			PartFail(part, "engine bytes for %s do not match gamedata (game updated?) - nothing written", g_sPatchKey[i]);
			continue;
		}
		mp.used = true;
		mp.canRestore = true;
		if (isPatched && !isOrig)
		{
			// plugin reloaded while the memory is still patched: originals = check bytes (if they have no wildcards)
			mp.applied = true;
			if (hasWild)
				mp.canRestore = false;
			else
			{
				for (int b = 0; b < mp.len; b++)
					mp.orig[b] = check[b];
			}
		}
		g_Patches[i] = mp;
		found[part]++;
	}

	for (int p = 0; p < PART_BANID; p++)
	{
		if (g_bPartReady[p] && found[p] == 0)
			PartFail(p, "%s", g_bWindows ? "not available on Windows" : "no patch for this OS in gamedata");
		if (!g_bPartReady[p])
		{
			// all-or-nothing per part: forget the patches of a part that failed
			for (int i = 0; i < PATCH_COUNT; i++)
			{
				if (g_Patches[i].part == p)
					g_Patches[i].used = false;
			}
		}
	}
}

void ApplyPart(int part)
{
	if (!g_bPartReady[part])
		return;
	for (int i = 0; i < PATCH_COUNT; i++)
	{
		if (g_Patches[i].part != part || !g_Patches[i].used || g_Patches[i].applied)
			continue;
		WriteBytes(g_Patches[i].addr, g_Patches[i].patch, g_Patches[i].len);
		g_Patches[i].applied = VerifyBytes(g_Patches[i].addr, g_Patches[i].patch, g_Patches[i].len);
		if (!g_Patches[i].applied)
			LogError("%s: writing %s failed (memory not writable?)", g_sPartName[part], g_sPatchKey[i]);
	}
}

void RestorePart(int part)
{
	if (part >= PART_BANID || !g_bPartReady[part])
		return;
	for (int i = 0; i < PATCH_COUNT; i++)
	{
		if (g_Patches[i].part != part || !g_Patches[i].used || !g_Patches[i].applied || !g_Patches[i].canRestore)
			continue;
		WriteBytes(g_Patches[i].addr, g_Patches[i].orig, g_Patches[i].len);
		g_Patches[i].applied = !VerifyBytes(g_Patches[i].addr, g_Patches[i].orig, g_Patches[i].len);
	}
}

// ===================================================================================== BanId Fix

void SetupBanId(GameData gd)
{
	g_bPartReady[PART_BANID] = false;
	if (GetFeatureStatus(FeatureType_Native, "PTaH") != FeatureStatus_Available)
	{
		PartFail(PART_BANID, "PTaH extension not installed - only this part needs it");
		return;
	}

	if (g_bWindows)
		StartPrepSDKCall(SDKCall_Raw);   // __fastcall, one argument = ECX = "this" of a raw call
	else
	{
		StartPrepSDKCall(SDKCall_Static);
		PrepSDKCall_AddParameter(SDKType_String, SDKPass_Pointer);   // int[4] USERID_t passed as a pointer
	}
	PrepSDKCall_SetReturnInfo(SDKType_Bool, SDKPass_Plain);
	if (!PrepSDKCall_SetFromConf(gd, SDKConf_Signature, "Filter_IsUserBanned") || (g_hIsUserBanned = EndPrepSDKCall()) == null)
	{
		PartFail(PART_BANID, "signature Filter_IsUserBanned not found");
		return;
	}
	if (g_bWindows)
	{
		StartPrepSDKCall(SDKCall_Static);
		PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Plain);
		PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Plain);
		PrepSDKCall_SetReturnInfo(SDKType_PlainOldData, SDKPass_Plain);
		if (!PrepSDKCall_SetFromConf(gd, SDKConf_Signature, "Filter_Steam64bitIdToUserID") || (g_hSteam64ToUserID = EndPrepSDKCall()) == null)
		{
			PartFail(PART_BANID, "signature Filter_Steam64bitIdToUserID not found");
			return;
		}
	}
	if (!PTaH(PTaH_ClientConnectPre, Hook, ClientConnectPre))
	{
		PartFail(PART_BANID, "could not hook PTaH_ClientConnectPre");
		return;
	}
	g_bBanHooked = true;
	g_bPartReady[PART_BANID] = true;
}

bool IsAccountBanned(int accountId)
{
	if (g_bWindows)
	{
		Address userId = view_as<Address>(SDKCall(g_hSteam64ToUserID, accountId, STEAMID64_HIGH));
		if (userId == Address_Null)
			return false;
		return SDKCall(g_hIsUserBanned, userId);
	}

	int id[4];
	id[0] = 1;                 // idtype = IDTYPE_STEAM
	id[1] = 1;                 // steamid.m_SteamInstanceID = 1 (short + padding)
	id[2] = accountId >>> 1;   // m_SteamLocalUserID.Split.Low32bits  (Z of STEAM_1:Y:Z)
	id[3] = accountId & 1;     // m_SteamLocalUserID.Split.High32bits (Y of STEAM_1:Y:Z)
	return SDKCall(g_hIsUserBanned, id);
}

Action ClientConnectPre(int iAccountID, const char[] sIP, const char[] sName, char sPassword[128], char sRejectReason[255])
{
	if (iAccountID == 0 || !g_cvPartEnable[PART_BANID].BoolValue || !IsAccountBanned(iAccountID))
		return Plugin_Continue;
	g_cvBanMessage.GetString(sRejectReason, sizeof(sRejectReason));
	if (!sRejectReason[0])
		strcopy(sRejectReason, sizeof(sRejectReason), "#Valve_Reject_Banned_From_Server");   // never an empty window
	return Plugin_Handled;
}

// ===================================================================================== Server Info Fix

void SetupServerInfo(GameData gd)
{
	g_bPartReady[PART_SERVERINFO] = false;
	if (g_bWindows)
	{
		PartFail(PART_SERVERINFO, "not available on Windows");
		return;
	}
	g_iPktData = gd.GetOffset("netpacket_t::data");
	g_iPktSize = gd.GetOffset("netpacket_t::size");
	g_iSockOff = gd.GetOffset("CBaseServer::m_Socket");
	if (g_iPktData == -1 || g_iPktSize == -1 || g_iSockOff == -1)
	{
		PartFail(PART_SERVERINFO, "offsets netpacket_t / CBaseServer::m_Socket missing in gamedata");
		return;
	}

	StartPrepSDKCall(SDKCall_Static);
	if (!PrepSDKCall_SetFromConf(gd, SDKConf_Signature, "NET_SendPacket"))
	{
		PartFail(PART_SERVERINFO, "signature NET_SendPacket not found");
		return;
	}
	PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Plain);   // socket
	PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Plain);   // ns_address* (the received packet starts with it)
	PrepSDKCall_AddParameter(SDKType_String, SDKPass_Pointer);       // data (byte array, may contain 0)
	PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Plain);   // length
	PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Plain);   // 0
	PrepSDKCall_SetReturnInfo(SDKType_PlainOldData, SDKPass_Plain);
	if ((g_hSendPacket = EndPrepSDKCall()) == null)
	{
		PartFail(PART_SERVERINFO, "SDKCall NET_SendPacket could not be made");
		return;
	}

	g_hDetSend = new DynamicDetour(Address_Null, CallConv_CDECL, ReturnType_Int, ThisPointer_Ignore);
	if (!g_hDetSend.SetFromConf(gd, SDKConf_Signature, "NET_SendPacket"))
	{
		delete g_hDetSend;
		PartFail(PART_SERVERINFO, "signature NET_SendPacket not found (detour)");
		return;
	}
	for (int i = 0; i < 5; i++)
		g_hDetSend.AddParam(HookParamType_Int);   // socket, ns_address*, data, length, 0

	g_hDetQuery = new DynamicDetour(Address_Null, CallConv_THISCALL, ReturnType_Bool, ThisPointer_Address);
	if (!g_hDetQuery.SetFromConf(gd, SDKConf_Signature, "CBaseServer::ProcessConnectionlessPacket"))
	{
		delete g_hDetSend;
		delete g_hDetQuery;
		PartFail(PART_SERVERINFO, "signature CBaseServer::ProcessConnectionlessPacket not found");
		return;
	}
	g_hDetQuery.AddParam(HookParamType_Int);   // netpacket_t*

	if (!g_hDetSend.Enable(Hook_Pre, Detour_SendPacket))
	{
		delete g_hDetSend;
		delete g_hDetQuery;
		PartFail(PART_SERVERINFO, "NET_SendPacket detour failed");
		return;
	}
	if (!g_hDetQuery.Enable(Hook_Pre, Detour_Connectionless))
	{
		g_hDetSend.Disable(Hook_Pre, Detour_SendPacket);
		delete g_hDetSend;
		delete g_hDetQuery;
		PartFail(PART_SERVERINFO, "ProcessConnectionlessPacket detour failed");
		return;
	}
	for (int i = 0; i < sizeof(g_iQueryKey); i++)
		g_iQueryKey[i] = GetURandomInt() ^ (GetURandomInt() << 16);
	g_bPartReady[PART_SERVERINFO] = true;
}

// ServerRedirect door (sr_target set) answers the server info itself with the main server's list - leave it alone
bool IsRedirectDoor()
{
	ConVar cv = FindConVar("sr_target");
	if (cv == null)
		return false;
	char s[8];
	cv.GetString(s, sizeof(s));
	TrimString(s);
	return s[0] != '\0';
}

int ShowCvar(const char[] name)
{
	ConVar cv = FindConVar(name);
	return cv == null ? 1 : cv.IntValue;
}

bool ServerInfoActive()
{
	if (!g_bPartReady[PART_SERVERINFO] || !g_cvPartEnable[PART_SERVERINFO].BoolValue)
		return false;
	ConVar lan = FindConVar("sv_lan");
	if (lan != null && lan.BoolValue)
		return false;   // sv_lan 1: the engine answers no queries at all
	return !IsRedirectDoor();
}

// who is listed: every human (also while connecting) + bots in T / CT (not GOTV / Replay, not spectator bots)
bool IsListedClient(int client, bool &bot)
{
	bot = false;
	if (!IsClientConnected(client))
		return false;
	if (!IsFakeClient(client))
		return true;
	if (!IsClientInGame(client) || IsClientSourceTV(client) || IsClientReplay(client) || GetClientTeam(client) < 2)
		return false;
	bot = true;
	return true;
}

int CountListed(int &bots)
{
	int total;
	bool bot;
	bots = 0;
	for (int i = 1; i <= MaxClients; i++)
	{
		if (!IsListedClient(i, bot))
			continue;
		total++;
		if (bot)
			bots++;
	}
	return total;
}

public void OnClientConnected(int client)
{
	g_fConnectedAt[client] = GetEngineTime();
}

int QueryByte(Address a)
{
	return LoadFromAddress(a, NumberType_Int8) & 0xFF;
}

void QueryPutInt(char[] b, int pos, int v)
{
	b[pos]     = v & 0xFF;
	b[pos + 1] = (v >> 8) & 0xFF;
	b[pos + 2] = (v >> 16) & 0xFF;
	b[pos + 3] = (v >>> 24) & 0xFF;
}

// position right after the 0-terminated string at data+pos (inside len), -1 if it runs past the end
int SkipQueryString(Address data, int pos, int len)
{
	while (pos < len)
	{
		if (QueryByte(data + view_as<Address>(pos++)) == 0)
			return pos;
	}
	return -1;
}

// Steam's A2S_INFO answer on its way out: protocol at 5, then name, map, folder, game, appid(2), players, max, bots
public MRESReturn Detour_SendPacket(DHookReturn ret, DHookParam params)
{
	int len = params.Get(4);
	if (len < 20 || len > MAX_QUERY)
		return MRES_Ignored;
	Address data = view_as<Address>(params.Get(3));
	if (data == Address_Null || LoadFromAddress(data, NumberType_Int32) != -1 || QueryByte(data + view_as<Address>(4)) != 'I')
		return MRES_Ignored;
	if (ShowCvar("host_info_show") != 2 || !ServerInfoActive())
		return MRES_Ignored;   // 1 = the engine builds the answer itself with its own (right) count

	int pos = 6;
	for (int i = 0; i < 4 && pos != -1; i++)
		pos = SkipQueryString(data, pos, len);
	if (pos == -1 || pos + 5 > len)
		return MRES_Ignored;
	int bots, total = CountListed(bots);
	StoreToAddress(data + view_as<Address>(pos + 2), total > 255 ? 255 : total, NumberType_Int8, false);
	StoreToAddress(data + view_as<Address>(pos + 4), bots > 255 ? 255 : bots, NumberType_Int8, false);
	g_iInfoPatched++;
	return MRES_Ignored;
}

// The number a client must send back before it gets the (big) list. 1.5.2: XTEA of ip + port with a random key - the old
// formula could be turned around, so somebody could have the list sent to a stranger's address.
int QueryChallenge(int ip, int port)
{
	int v0 = ip, v1 = port, sum;
	for (int i = 0; i < 32; i++)
	{
		v0 += (((v1 << 4) ^ (v1 >>> 5)) + v1) ^ (sum + g_iQueryKey[sum & 3]);
		sum += 0x9E3779B9;
		v1 += (((v0 << 4) ^ (v0 >>> 5)) + v0) ^ (sum + g_iQueryKey[(sum >>> 11) & 3]);
	}
	return (v0 == -1 || v0 == 0) ? 0x5EED1234 : v0;
}

// A2S_PLAYER ('U') - answered here instead of by Steam
public MRESReturn Detour_Connectionless(Address pThis, DHookReturn ret, DHookParam params)
{
	Address pkt = params.Get(1);
	if (pkt == Address_Null || pThis == Address_Null)
		return MRES_Ignored;
	int size = LoadFromAddress(pkt + view_as<Address>(g_iPktSize), NumberType_Int32);
	if (size < 5 || size > 4096 || LoadFromAddress(pkt, NumberType_Int32) != NA_IP)
		return MRES_Ignored;
	Address data = view_as<Address>(LoadFromAddress(pkt + view_as<Address>(g_iPktData), NumberType_Int32));
	if (data == Address_Null || LoadFromAddress(data, NumberType_Int32) != -1 || QueryByte(data + view_as<Address>(4)) != 'U')
		return MRES_Ignored;
	if (ShowCvar("host_players_show") != 2 || !ServerInfoActive())
		return MRES_Ignored;   // 0 = no list, 1 = the engine answers only the max player count

	g_iSocket = LoadFromAddress(pThis + view_as<Address>(g_iSockOff), NumberType_Int32);
	int ip = LoadFromAddress(pkt + view_as<Address>(4), NumberType_Int32);
	int port = LoadFromAddress(pkt + view_as<Address>(8), NumberType_Int16) & 0xFFFF;
	int want = QueryChallenge(ip, port);
	int chal = size >= 9 ? LoadFromAddress(data + view_as<Address>(5), NumberType_Int32) : -1;

	char buf[MAX_QUERY + 64];
	QueryPutInt(buf, 0, -1);
	int len;
	if (chal != want)
	{
		buf[4] = 'A';   // challenge first: no big answer to a faked address
		QueryPutInt(buf, 5, want);
		len = 9;
	}
	else
		len = BuildPlayerList(buf);

	SDKCall(g_hSendPacket, g_iSocket, pkt, buf, len, 0);   // the packet starts with the sender's ns_address
	ret.Value = true;
	return MRES_Supercede;
}

// 'D' answer: count, then per player index(0), name, score (int), time on the server (float). One packet = 1200 bytes:
// when the nicks are too long for it, the longest ones are cut (1.5.2; before, the last players were missing)
int BuildPlayerList(char[] buf)
{
	int who[MAXPLAYERS + 1], count;
	bool bot[MAXPLAYERS + 1];
	char name[MAXPLAYERS + 1][MAX_NAME_LENGTH];
	int len[MAX_NAME_LENGTH];   // how many nicks have this length
	for (int i = 1; i <= MaxClients; i++)
	{
		if (!IsListedClient(i, bot[count]))
			continue;
		if (!GetClientName(i, name[count], sizeof(name[])))
			name[count][0] = '\0';
		len[strlen(name[count])]++;
		who[count++] = i;
	}

	// the longest nick length at which everybody fits
	int room = MAX_QUERY - 6 - count * 10, longest = MAX_NAME_LENGTH - 1, total;
	for (int l = 1; l < MAX_NAME_LENGTH; l++)
		total += len[l] * l;
	int longer;   // nicks longer than "longest"
	while (total > room && longest > 0)
	{
		longer += len[longest];
		total -= longer;
		longest--;
	}

	buf[4] = 'D';
	buf[5] = count;
	int pos = 6;
	float now = GetEngineTime();
	for (int k = 0; k < count; k++)
	{
		int i = who[k], n = strlen(name[k]);
		if (n > longest)
		{
			n = longest;
			while (n > 0 && (name[k][n] & 0xC0) == 0x80)   // never inside a UTF-8 character
				n--;
		}
		buf[pos++] = 0;   // index (Steam sends 0 too)
		for (int c = 0; c < n; c++)
			buf[pos++] = name[k][c];
		buf[pos++] = 0;
		QueryPutInt(buf, pos, IsClientInGame(i) ? GetClientFrags(i) : 0);
		float t = bot[k] ? now - g_fConnectedAt[i] : GetClientTime(i);
		QueryPutInt(buf, pos + 4, view_as<int>(t < 0.0 ? 0.0 : t));
		pos += 8;
	}
	g_iListAnswered++;
	return pos;
}

// ===================================================================================== workshop map commands

public void OnMapStart()
{
	g_bChanging = false;
	g_sWsAsked[0] = '\0';
	McClearPending();
	McWsReset();
	g_fMcLastRetry = 0.0;
	g_fMcSmMapTold = 0.0;
	HookSteam();
}

public void OnMapEnd()
{
	McClearPending();
	McWsReset();
	g_fMcLastRetry = 0.0;
	g_fMcSmMapTold = 0.0;
}

// "<id>" -> digits only. false + usage/error reply when it is not a workshop id
bool GetWorkshopId(int client, int args, const char[] cmd, char[] id, int maxlen)
{
	if (args < 1)
	{
		ReplyToCommand(client, "[WS] Usage: %s <workshop id>   (the number from the map's Workshop link, for example %s 125438255)", cmd, cmd);
		return false;
	}
	GetCmdArgString(id, maxlen);
	StripQuotes(id);
	TrimString(id);
	int len = strlen(id);
	bool ok = len > 0 && len < 21 && id[0] != '0';
	for (int i = 0; i < len && ok; i++)
	{
		if (!IsCharNumeric(id[i]))
			ok = false;
	}
	if (!ok)
	{
		ReplyToCommand(client, "[WS] \"%s\" is not a workshop id. Type only the number from the map's Workshop link, for example: %s 125438255", id, cmd);
		return false;
	}
	return true;
}

void QueueWorkshopMap(const char[] id)
{
	// nobody in game = nobody reads the chat line, and timers don't run while the server hibernates
	bool human;
	for (int i = 1; i <= MaxClients && !human; i++)
		human = IsClientInGame(i) && !IsFakeClient(i);
	if (!human)
	{
		LogMessage("host_workshop_map %s", id);
		ServerCommand("host_workshop_map %s", id);
		return;
	}
	g_bChanging = true;   // only blocks a 2nd command during the 3 s chat delay
	DataPack pack;
	CreateDataTimer(3.0, Timer_WorkshopMap, pack, TIMER_FLAG_NO_MAPCHANGE);
	pack.WriteString(id);
}

public Action Timer_WorkshopMap(Handle timer, DataPack pack)
{
	char id[24];
	pack.Reset();
	pack.ReadString(id, sizeof(id));
	g_bChanging = false;   // if the engine ignores the command, the next one may try again
	LogMessage("host_workshop_map %s", id);
	ServerCommand("host_workshop_map %s", id);
	strcopy(g_sWsAsked, sizeof(g_sWsAsked), id);
	g_iWsQuiet = 0;
	if (g_hWsCall != null)
		CreateTimer(1.0, Timer_WsCheck, ++g_iWsRun, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
	return Plugin_Stop;
}

// 1.5.2: the engine tells nobody when host_workshop_map did not work. It is still busy while HasPendingMapDownloads says
// yes; 3 s without that and without its own "map workshop/<id>/<name>" = no map is coming.
public Action Timer_WsCheck(Handle timer, int data)
{
	if (!g_sWsAsked[0] || data != g_iWsRun)   // data = which request this timer belongs to
		return Plugin_Stop;
	g_bWsOwnCall = true;
	bool busy = SDKCall(g_hWsCall, g_aGameDll);
	g_bWsOwnCall = false;
	g_iWsQuiet = busy && HasWebApiKey() ? 0 : g_iWsQuiet + 1;   // without a key it stays "busy" for ever
	if (g_iWsQuiet < 3)
		return Plugin_Continue;
	char why[96];
	strcopy(why, sizeof(why), HasWebApiKey() ? "it is not on the Workshop, or Steam does not answer" : "the server has no Steam Web API key");
	PrintToChatAll("[WS] Workshop map %s could not be loaded: %s.", g_sWsAsked, why);
	LogMessage("workshop map %s could not be loaded: %s", g_sWsAsked, why);
	g_sWsAsked[0] = '\0';
	return Plugin_Stop;
}

// the engine takes the key from -authkey or from csgo/webapi_authkey.txt; only "is there one", the key itself is never read
bool HasWebApiKey()
{
	return FindCommandLineParam("-authkey") || FileSize("webapi_authkey.txt") > 0;
}

public Action Cmd_MapWs(int client, int args)
{
	char id[24];
	if (!GetWorkshopId(client, args, "sm_mapws", id, sizeof(id)))
		return Plugin_Handled;
	if (g_bChanging)
	{
		ReplyToCommand(client, "[WS] A map change is already on the way.");
		return Plugin_Handled;
	}
	ShowActivity2(client, "[WS] ", "loading workshop map %s...", id);
	LogAction(client, -1, "\"%L\" changed the map to workshop map %s (sm_mapws)", client, id);
	QueueWorkshopMap(id);
	return Plugin_Handled;
}

public Action Cmd_RtvWs(int client, int args)
{
	if (!g_cvRtvEnable.BoolValue)
	{
		ReplyToCommand(client, "[RTVWS] Workshop map vote is turned off.");
		return Plugin_Handled;
	}
	char flags[32];
	g_cvRtvFlag.GetString(flags, sizeof(flags));
	TrimString(flags);
	if (client > 0 && flags[0])
	{
		int read;
		int need = ReadFlagString(flags, read);
		if (!need || read != strlen(flags))
		{
			// wrong letter in the cvar -> safe side: only root (z) may start, never "everybody"
			LogError("sm_rtvws_flag \"%s\" has a letter that is not an admin flag - only root (z) can start !rtvws", flags);
			need = ADMFLAG_ROOT;
		}
		if (!(GetUserFlagBits(client) & (need | ADMFLAG_ROOT)))
		{
			ReplyToCommand(client, "[RTVWS] You don't have access to !rtvws.");
			return Plugin_Handled;
		}
	}
	char id[24];
	if (!GetWorkshopId(client, args, "!rtvws", id, sizeof(id)))
		return Plugin_Handled;
	float now = GetEngineTime();
	if (now < g_fNextVote)
	{
		ReplyToCommand(client, "[RTVWS] Wait %d s before the next workshop map vote.", RoundToCeil(g_fNextVote - now));
		return Plugin_Handled;
	}
	if (g_bChanging)
	{
		ReplyToCommand(client, "[RTVWS] A map change is already on the way.");
		return Plugin_Handled;
	}
	if (IsVoteInProgress())
	{
		ReplyToCommand(client, "[RTVWS] Another vote is running, try again later.");
		return Plugin_Handled;
	}

	int clients[MAXPLAYERS + 1];
	int count;
	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientInGame(i) && !IsFakeClient(i) && GetClientTeam(i) >= 2)
			clients[count++] = i;
	}
	if (count == 0)
	{
		ReplyToCommand(client, "[RTVWS] No T / CT players to vote.");
		return Plugin_Handled;
	}

	Menu menu = new Menu(RtvWsMenu, MenuAction_End | MenuAction_VoteCancel);
	menu.SetTitle("Change map to workshop map %s?", id);
	menu.AddItem("yes", "Yes");
	menu.AddItem("no", "No");
	menu.ExitButton = false;
	menu.VoteResultCallback = RtvWsResult;
	strcopy(g_sVoteId, sizeof(g_sVoteId), id);
	g_iVoteAsked = count;
	if (!menu.DisplayVote(clients, count, g_cvRtvTime.IntValue))
	{
		delete menu;
		ReplyToCommand(client, "[RTVWS] Could not start the vote, try again later.");
		return Plugin_Handled;
	}
	g_fNextVote = now + g_cvRtvTime.FloatValue + g_cvRtvCooldown.FloatValue;   // cooldown counts from the vote's end
	PrintToChatAll("[RTVWS] %N started a vote: change map to workshop map %s (%d%% of T/CT players must vote Yes).",
		client, id, g_cvRtvPercent.IntValue);
	LogAction(client, -1, "\"%L\" started a workshop map vote for %s (%d T/CT players asked)", client, id, count);
	return Plugin_Handled;
}

public int RtvWsMenu(Menu menu, MenuAction action, int param1, int param2)
{
	if (action == MenuAction_End)
		delete menu;
	else if (action == MenuAction_VoteCancel && param1 == VoteCancel_NoVotes)
		PrintToChatAll("[RTVWS] Vote failed: nobody voted (workshop map %s).", g_sVoteId);
	return 0;
}

public void RtvWsResult(Menu menu, int num_votes, int num_clients, const int[][] client_info, int num_items, const int[][] item_info)
{
	int yes;
	for (int i = 0; i < num_items; i++)
	{
		if (item_info[i][VOTEINFO_ITEM_INDEX] == 0)
			yes = item_info[i][VOTEINFO_ITEM_VOTES];
	}
	int need = g_cvRtvPercent.IntValue;
	int got = yes * 100 / g_iVoteAsked;
	if (yes * 100 < need * g_iVoteAsked)
	{
		PrintToChatAll("[RTVWS] Vote failed: %d of %d T/CT players voted Yes (%d%%, %d%% needed).", yes, g_iVoteAsked, got, need);
		LogMessage("rtvws %s failed: %d/%d yes", g_sVoteId, yes, g_iVoteAsked);
		return;
	}
	if (g_bChanging)
	{
		PrintToChatAll("[RTVWS] Vote passed, but a map change is already on the way.");
		return;
	}
	PrintToChatAll("[RTVWS] Vote passed: %d of %d T/CT players voted Yes (%d%%). Changing to workshop map %s...", yes, g_iVoteAsked, got, g_sVoteId);
	LogMessage("rtvws %s passed: %d/%d yes", g_sVoteId, yes, g_iVoteAsked);
	QueueWorkshopMap(g_sVoteId);
}

// ===================================================================================== Map Change Fix
// Same logic as fixcrash_mapchange.smx 2.0.0 (Ilusion9 "Reconnect Players" 2.0.0), only host_workshop_map is no longer held back (see the header).

// the old plugin still running would reconnect players too (both listeners) -> this part waits until it is gone
bool McOldPluginRunning()
{
	Handle it = GetPluginIterator();
	bool found;
	char file[PLATFORM_MAX_PATH], name[64];
	int len = strlen(MC_OLD_PLUGIN);
	while (!found && MorePlugins(it))
	{
		Handle pl = ReadPlugin(it);
		if (GetPluginStatus(pl) != Plugin_Running)
			continue;
		GetPluginFilename(pl, file, sizeof(file));
		int flen = strlen(file);
		// "fixcrash_mapchange.smx" or "<folder>/fixcrash_mapchange.smx", or Ilusion9's plugin under any file name
		found = flen >= len && StrEqual(file[flen - len], MC_OLD_PLUGIN, false)
			&& (flen == len || file[flen - len - 1] == '/' || file[flen - len - 1] == '\\');
		if (!found && GetPluginInfo(pl, PlInfo_Name, name, sizeof(name)))
			found = StrEqual(name, MC_OLD_NAME);
		if (found)
			strcopy(g_sMcOldFile, sizeof(g_sMcOldFile), file);
	}
	delete it;
	return found;
}

bool McActive()
{
	return g_cvPartEnable[PART_MAPCHANGE].BoolValue && !McOldPluginRunning();
}

public Action Listener_MapChange(int client, const char[] command, int args)
{
	if (!client && !StrEqual(command, "host_workshop_map", false))
		g_sWsAsked[0] = '\0';   // a map is coming
	// players can't run these, only the server console / rcon / plugins (client 0)
	if (client || !McActive())
		return Plugin_Continue;

	char arguments[PLATFORM_MAX_PATH];
	GetCmdArgString(arguments, sizeof(arguments));
	TrimString(arguments);

	if (g_sMcCommand[0])
	{
		// the change we re-issued ourselves (the same command typed twice = still one change, not an earlier one)
		if (g_bMcReissue && StrEqual(command, g_sMcCommand, false) && StrEqual(arguments, g_sMcArgs, true))
		{
			McClearPending();
			McWsForget();
			return Plugin_Continue;
		}
		// a change is already on its way
		if (GetEngineTime() - g_fMcPendingTime < MC_LATCH_TIMEOUT)
		{
			LogMessage("Map Change Fix: dropped \"%s %s\": a map change is already in progress.", command, arguments);
			return Plugin_Handled;
		}
		McClearPending();   // the held-back change never happened, start over
	}

	// no map given (the engine prints the usage), or something we can not safely re-issue
	if (!arguments[0] || StrContains(arguments, ";") != -1 || StrContains(arguments, "\n") != -1)
		return Plugin_Continue;

	// host_workshop_map does NOT change the map now: the server asks Steam for the file (and downloads it, seconds),
	// then runs "mapgroup <id>;map workshop/<id>/<name>" itself - that "map" is held back below like any other.
	// A reconnect here sent everybody back into the SAME map first. A bad id = no change at all.
	if (StrEqual(command, "host_workshop_map", false))
	{
		g_iMcWsPassed++;
		LogMessage("Map Change Fix: host_workshop_map %s - players stay on this map until the server has the workshop map", arguments);
		return Plugin_Continue;
	}

	char map[PLATFORM_MAX_PATH], resolved[PLATFORM_MAX_PATH];
	GetCmdArg(1, map, sizeof(map));

	// 1.5.1: "map / changelevel workshop/<id>/<name>" = the engine first waits for Steam / the download (old map keeps
	// running) -> not held here; Hook_HasPendingMapDownloads tells the players once the engine really changes.
	if (g_bMcWsHook && McIsWorkshopPath(map))
	{
		McWsReset();
		LogMessage("Map Change Fix: \"%s %s\" - players stay until the server has the workshop map (reconnect right before the change).", command, arguments);
		return Plugin_Continue;
	}

	// nobody is kicked for a map that does not exist: the engine only prints "changelevel failed: X not found"
	// 1.5.2: ... but not for a name that starts with "workshop/": there it shuts the running level down first, and a
	// player who connects to that broken level crashes the server -> such a change is not let through at all
	bool workshop = McStartsWithWorkshop(map);
	if (workshop && !McIsWorkshopPath(map) && !McMapFileExists(map))
	{
		LogMessage("Map Change Fix: \"%s %s\" was not done: the map is not on this server.", command, arguments);
		PrintToServer("[ServerFix] %s failed: %s not found", command, map);
		return Plugin_Handled;
	}
	if (!workshop && FindMap(map, resolved, sizeof(resolved)) == FindMap_NotFound)
		return Plugin_Continue;

	// sm_map told the players its lead time ago, this is its change (1.5.2: was held once more = twice the lead time)
	float smmap = GetEngineTime() - g_fMcSmMapTold;
	if (g_fMcSmMapTold > 0.0 && smmap >= g_cvMcLead.FloatValue * 0.5 && smmap < g_cvMcLead.FloatValue + 1.0)
	{
		g_fMcSmMapTold = 0.0;
		McWsForget();
		return Plugin_Continue;
	}

	// nobody to protect: change the map right now
	if (!McReconnectClients())
	{
		McWsForget();
		return Plugin_Continue;
	}

	strcopy(g_sMcCommand, sizeof(g_sMcCommand), command);
	strcopy(g_sMcArgs, sizeof(g_sMcArgs), arguments);
	g_fMcPendingTime = GetEngineTime();

	DataPack pk;
	CreateDataTimer(g_cvMcLead.FloatValue, Timer_McReissue, pk, TIMER_FLAG_NO_MAPCHANGE);
	pk.WriteString(g_sMcCommand);
	pk.WriteString(g_sMcArgs);
	return Plugin_Handled;
}

// sm_map calls ForceChangeLevel() from its own 3 s timer -> the reconnect is timed to land just before it
public Action Listener_SmMap(int client, const char[] command, int args)
{
	if (args < 1 || !McActive())   // no argument = map menu / usage
		return Plugin_Continue;
	if (!CheckCommandAccess(client, "sm_map", ADMFLAG_CHANGEMAP))   // listeners run before the admin check
		return Plugin_Continue;

	char map[PLATFORM_MAX_PATH], resolved[PLATFORM_MAX_PATH];
	GetCmdArg(1, map, sizeof(map));
	if (FindMap(map, resolved, sizeof(resolved)) == FindMap_NotFound)
		return Plugin_Continue;

	// a workshop map: the engine asks Steam first, the players are told when it really changes (like changelevel workshop/...)
	if (g_bMcWsHook && McIsWorkshopPath(resolved))
		return Plugin_Continue;

	float delay = g_cvMcSmMapDelay.FloatValue - g_cvMcLead.FloatValue;
	if (delay < 0.1)
		delay = 0.1;
	CreateTimer(delay, Timer_McReconnectOnly, 0, TIMER_FLAG_NO_MAPCHANGE);
	return Plugin_Continue;
}

public Action Timer_McReissue(Handle timer, DataPack pk)
{
	pk.Reset();
	char command[64], arguments[PLATFORM_MAX_PATH];
	pk.ReadString(command, sizeof(command));
	pk.ReadString(arguments, sizeof(arguments));
	g_bMcReissue = true;
	if (arguments[0])
		ServerCommand("%s %s", command, arguments);
	else
		ServerCommand("%s", command);
	return Plugin_Stop;
}

public Action Timer_McReconnectOnly(Handle timer, int data)
{
	if (McReconnectClients())
		g_fMcSmMapTold = GetEngineTime();
	return Plugin_Stop;
}

int McReconnectClients()
{
	float time = GetEngineTime();
	// already told a moment ago (two map commands, or sm_map + its changelevel)
	if (g_fMcLastRetry > 0.0 && time - g_fMcLastRetry < MC_RETRY_DEDUPE)
		return 1;

	int count;
	for (int i = 1; i <= MaxClients; i++)
	{
		if (!IsClientConnected(i))
			continue;
		if (IsFakeClient(i))
		{
#if defined MCF_TEST
			// test build: SM fake clients named MCF* play humans (counted, a bot can't run a client command)
			char name[MAX_NAME_LENGTH];
			GetClientName(i, name, sizeof(name));
			if (strncmp(name, "MCF", 3) == 0)
				count++;
#endif
			continue;
		}
		ClientCommand(i, "disconnect;retry");
		count++;
	}
	if (count)
	{
		g_fMcLastRetry = time;
		g_iMcTold += count;
		LogMessage("Map Change Fix: told %d player(s) to reconnect before the map change.", count);
		McStayAwake();
	}
	return count;
}

// Everybody leaves for a moment = the server is empty = it falls asleep and no timer runs: the held change came only when
// somebody was back (the only player left for good = never). So it stays awake until the change is through.
void McStayAwake()
{
	ConVar sleep = FindConVar("sv_hibernate_when_empty");
	if (sleep == null || !sleep.BoolValue)
		return;
	g_bMcAwake = true;
	sleep.BoolValue = false;
	CreateTimer(g_cvMcLead.FloatValue + MC_AWAKE_TIME, Timer_McMaySleep, 0, TIMER_REPEAT);
}

public Action Timer_McMaySleep(Handle timer, int data)
{
	if (g_sMcCommand[0])   // another change is held right now
		return Plugin_Continue;
	McMaySleep();
	return Plugin_Stop;
}

void McMaySleep()
{
	if (!g_bMcAwake)
		return;
	g_bMcAwake = false;
	FindConVar("sv_hibernate_when_empty").BoolValue = true;
}

bool McStartsWithWorkshop(const char[] map, bool exact = false)
{
	return strncmp(map, "workshop", 8, exact) == 0 && (map[8] == '/' || map[8] == '\\');
}

// Does the engine wait for Steam / the download with this map? Same rule as the server's own GetUGCMapFileID (server.so
// 00c97070): the name starts with "workshop/" (small letters) and the folder right before the map is a number.
// "workshop/<id>" without a map name, "workshop/abc", "Workshop/..." = the engine changes at once.
bool McIsWorkshopPath(const char[] map)
{
	if (!McStartsWithWorkshop(map, true))
		return false;
	int last = -1, before = -1;
	for (int i = 0; map[i]; i++)
	{
		if (map[i] == '/' || map[i] == '\\')
		{
			before = last;
			last = i;
		}
	}
	if (before == -1)
		return false;
	for (int i = before + 1; IsCharNumeric(map[i]); i++)
	{
		if (map[i] != '0')
			return true;
	}
	return false;
}

// is the map's file on the server? (the game's own file system, the same one the engine loads the map from)
bool McMapFileExists(const char[] map)
{
	char file[PLATFORM_MAX_PATH];
	FormatEx(file, sizeof(file), "maps/%s.bsp", map);
	ReplaceString(file, sizeof(file), "\\", "/");
	return FileExists(file, true);
}

void McWsReset()
{
	g_fMcWsSeen = 0.0;
	g_fMcWsHoldEnd = 0.0;
	g_bMcWsReleased = false;
}

// The engine forgets the workshop change it waits for. Needed before a normal change (else the engine loads the new map a
// second time when the download is done) and when the map never came.
void McWsForget()
{
	if (g_aMcWsWait != Address_Null)
		StoreToAddress(g_aMcWsWait, 0, NumberType_Int8);
}

// 1.5.2: Steam is done but the file is not here (removed from the Workshop, no Web API key, Steam down). The engine would
// shut the running level down ("Unable to change level!") and the first player who reconnects to it crashes the server
// -> the change is forgotten and the running map goes on.
bool McWsMissing()
{
	if (g_aMcWsWait == Address_Null)
		return false;
	char map[PLATFORM_MAX_PATH];
	for (int i = 0; i < sizeof(map) - 1; i++)
	{
		map[i] = LoadFromAddress(g_aMcWsWait - view_as<Address>(MC_WS_NAME) + view_as<Address>(i), NumberType_Int8);
		if (!map[i])
			break;
	}
	if (McMapFileExists(map))
		return false;
	McWsForget();
	LogError("Map Change Fix: %s is not on this server and could not be downloaded - the map change was not done.", map);
	PrintToChatAll(" \x04[SM]\x01 The workshop map could not be downloaded. The map stays.");
	return true;
}

// IServerGameDLL::HasPendingMapDownloads (vtable 50): the engine (CHostState frame) calls it ONLY while a workshop
// change waits (engine.so 00281870: flag set by HostState_ChangeLevelMP after UpdateUGCMap) and changes the map on
// the first "false". Raw hook on the server's own ServerGameDLL005 object = no engine code touched.
void SetupWsHook(GameData gd)
{
	int off = gd.GetOffset("IServerGameDLL::HasPendingMapDownloads");
	char iface[64];
	if (off == -1 || !gd.GetKeyValue("ServerGameDLL", iface, sizeof(iface)))
	{
		strcopy(g_sMcWsError, sizeof(g_sMcWsError), "HasPendingMapDownloads offset / ServerGameDLL key missing in gamedata");
		LogMessage("Map Change Fix: workshop hook OFF - %s (workshop changes reconnect at the command, like 1.5.0)", g_sMcWsError);
		return;
	}
	StartPrepSDKCall(SDKCall_Static);
	if (!PrepSDKCall_SetFromConf(gd, SDKConf_Signature, "CreateInterface_Server"))
	{
		strcopy(g_sMcWsError, sizeof(g_sMcWsError), "server CreateInterface not found");
		LogMessage("Map Change Fix: workshop hook OFF - %s (workshop changes reconnect at the command, like 1.5.0)", g_sMcWsError);
		return;
	}
	PrepSDKCall_AddParameter(SDKType_String, SDKPass_Pointer);
	PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Pointer, VDECODE_FLAG_ALLOWNULL);
	PrepSDKCall_SetReturnInfo(SDKType_PlainOldData, SDKPass_Plain);
	Handle call = EndPrepSDKCall();
	Address gamedll = Address_Null;
	if (call != null)
	{
		gamedll = SDKCall(call, iface, 0);
		delete call;
	}
	if (gamedll == Address_Null)
	{
		FormatEx(g_sMcWsError, sizeof(g_sMcWsError), "%s not found", iface);
		LogMessage("Map Change Fix: workshop hook OFF - %s (workshop changes reconnect at the command, like 1.5.0)", g_sMcWsError);
		return;
	}
	StartPrepSDKCall(SDKCall_Raw);
	PrepSDKCall_SetVirtual(off);
	PrepSDKCall_SetReturnInfo(SDKType_Bool, SDKPass_Plain);
	g_hWsCall = EndPrepSDKCall();
	g_aGameDll = gamedll;
	g_hWsHook = new DynamicHook(off, HookType_Raw, ReturnType_Bool, ThisPointer_Ignore);
	if (g_hWsHook.HookRaw(Hook_Post, gamedll, Hook_HasPendingMapDownloads) == INVALID_HOOK_ID)
	{
		delete g_hWsHook;
		strcopy(g_sMcWsError, sizeof(g_sMcWsError), "HasPendingMapDownloads hook failed");
		LogMessage("Map Change Fix: workshop hook OFF - %s (workshop changes reconnect at the command, like 1.5.0)", g_sMcWsError);
		return;
	}
	g_bMcWsHook = true;   // removed by DHooks when the plugin unloads
	g_aMcWsWait = gd.GetAddress("HostState_WorkshopWait");
	if (g_aMcWsWait == Address_Null)
		LogError("Map Change Fix: HostState_WorkshopWait not found - the gamedata file is older than the plugin, copy it too.");
}

public MRESReturn Hook_HasPendingMapDownloads(DHookReturn ret)
{
	if (g_bWsOwnCall || g_bMcWsReleased || !McActive())
		return MRES_Ignored;
	float now = GetEngineTime();
	if (ret.Value)
	{
		// Steam is still checking / downloading: the old map keeps running, players stay
		if (g_fMcWsSeen == 0.0)
		{
			g_fMcWsSeen = now;
			LogMessage("Map Change Fix: the server is getting the workshop map - players stay on this map meanwhile.");
		}
		return MRES_Ignored;
	}
	// the engine changes the map NOW unless we say "still pending"
	if (g_fMcWsHoldEnd == 0.0)
	{
		if (McWsMissing())
		{
			ret.Value = true;
			return MRES_Override;
		}
		int told = McReconnectClients();
		if (!told)
		{
			g_bMcWsReleased = true;
			return MRES_Ignored;
		}
		g_iMcWsHeld++;
		g_fMcWsHoldEnd = now + g_cvMcLead.FloatValue;
		LogMessage("Map Change Fix: workshop map ready (Steam check / download %.1f s) - map changes in %.1f s.",
			g_fMcWsSeen > 0.0 ? now - g_fMcWsSeen : 0.0, g_cvMcLead.FloatValue);
		ret.Value = true;
		return MRES_Override;
	}
	if (now < g_fMcWsHoldEnd)
	{
		ret.Value = true;
		return MRES_Override;
	}
	g_bMcWsReleased = true;
	return MRES_Ignored;
}

void McClearPending()
{
	g_sMcCommand[0] = '\0';
	g_sMcArgs[0] = '\0';
	g_bMcReissue = false;
	g_fMcPendingTime = 0.0;
}

// ===================================================================================== status

public Action Cmd_Status(int client, int args)
{
	ReplyToCommand(client, "[ServerFix] %s %s", PLUGIN_VERSION, g_bWindows ? "(Windows)" : "(Linux)");
	for (int p = 0; p < PART_COUNT; p++)
	{
		if (!g_bPartReady[p])
		{
			ReplyToCommand(client, "  %-20s : OFF (%s)", g_sPartName[p], g_sPartError[p]);
			continue;
		}
		if (p == PART_BANID)
		{
			ReplyToCommand(client, "  %-20s : %s (PTaH ClientConnectPre hooked)", g_sPartName[p], g_cvPartEnable[p].BoolValue ? "enabled" : "disabled");
			continue;
		}
		if (p == PART_SERVERINFO)
		{
			int bots, total = CountListed(bots);
			ReplyToCommand(client, "  %-20s : %s, shown now %d players (%d bots) | host_info_show %d host_players_show %d%s | answered: info %d, list %d%s",
				g_sPartName[p], g_cvPartEnable[p].BoolValue ? "enabled" : "disabled", total, bots,
				ShowCvar("host_info_show"), ShowCvar("host_players_show"),
				ShowCvar("host_info_show") >= 2 || ShowCvar("host_players_show") >= 2 ? "" : " (not needed: the game answers right itself, only 2 needs this part)",
				g_iInfoPatched, g_iListAnswered,
				IsRedirectDoor() ? " | idle: ServerRedirect sr_target is set" : "");
			continue;
		}
		if (p == PART_MAPCHANGE)
		{
			ReplyToCommand(client, "  %-20s : %s, lead %.1f s, sm_map %.1f s | players told to reconnect: %d, host_workshop_map let through: %d%s%s",
				g_sPartName[p], g_cvPartEnable[p].BoolValue ? "enabled" : "disabled", g_cvMcLead.FloatValue, g_cvMcSmMapDelay.FloatValue,
				g_iMcTold, g_iMcWsPassed, McOldPluginRunning() ? " | IDLE: old Reconnect Players plugin is still loaded - delete it: " : "", McOldPluginRunning() ? g_sMcOldFile : "");
			if (g_bMcWsHook)
				ReplyToCommand(client, "  %-20s   workshop changes: reconnect when the server has the map (download hook ON), timed: %d", "", g_iMcWsHeld);
			else
				ReplyToCommand(client, "  %-20s   workshop changes: reconnect at the command (download hook OFF: %s)", "", g_sMcWsError);
			continue;
		}
		int total, applied;
		for (int i = 0; i < PATCH_COUNT; i++)
		{
			if (g_Patches[i].part == p && g_Patches[i].used)
			{
				total++;
				if (g_Patches[i].applied)
					applied++;
			}
		}
		ReplyToCommand(client, "  %-20s : %s, %d/%d patch(es) APPLIED", g_sPartName[p], g_cvPartEnable[p].BoolValue ? "enabled" : "disabled", applied, total);
	}
	ReplyToCommand(client, "  %-20s : %s | app ids seen: %d | GeoIP %s", "sm_status",
		g_iAuthHookId != INVALID_HOOK_ID ? "app id hook ON (730 / 4465480 from the Steam ticket)" : g_sAppError,
		g_hAppByAcc.Size, GeoipReady() ? "ON" : "OFF (no country)");
	ConVar enforce = FindConVar("sv_steamauth_enforce");
	if (enforce != null)
		ReplyToCommand(client, "  sv_steamauth_enforce = %d%s", enforce.IntValue,
			enforce.IntValue >= 2 && g_bPartReady[PART_STEAMLOGON] && g_cvPartEnable[PART_STEAMLOGON].BoolValue ? "  <- Steam Logon Fix needs 0 (or 1)" : "");
	ReplyToCommand(client, "  Steam Web API key    : %s", HasWebApiKey() ? "found (workshop maps can be downloaded)"
		: "MISSING - no workshop map can be downloaded (put it in csgo/webapi_authkey.txt or start with -authkey <key>)");
	return Plugin_Handled;
}

// ===================================================================================== sm_status (1.5.0)
// Player list for everybody: [#userid] | nick | Steam ID | 730 / 4465480 | country, every column padded to the
// longest entry (counted in characters, not bytes: UTF-8 names) so the lines stand under each other in the console.
// 730 = CS:GO, 4465480 = CS:GO legacy: read from the player's Steam auth ticket when he connects (vtable hook of
// ISteamGameServer::BeginAuthSession, no engine code patched). Unknown (late load, LAN, bot) = "-".

void SetupAppHook(GameData gd)
{
	g_hAppByAcc = new StringMap();
	g_aSteam3 = gd.GetAddress("Steam3Server");
	g_iSteamGsOff = gd.GetOffset("CSteam3Server::m_pSteamGameServer");
	int vOff = gd.GetOffset("ISteamGameServer::BeginAuthSession");
	if (g_aSteam3 == Address_Null || g_iSteamGsOff == -1 || vOff == -1)
	{
		strcopy(g_sAppError, sizeof(g_sAppError), "app id OFF - Steam3Server not found in gamedata (app column = -)");
		LogMessage("sm_status: %s", g_sAppError);
		return;
	}
	// EBeginAuthSessionResult BeginAuthSession(const void *pAuthTicket, int cbAuthTicket, CSteamID steamID)
	// CSteamID by value = 8 bytes on the stack = 2 ints (low = account id, high = universe/type/instance)
	g_hBeginAuth = new DynamicHook(vOff, HookType_Raw, ReturnType_Int, ThisPointer_Address);
	g_hBeginAuth.AddParam(HookParamType_Int);
	g_hBeginAuth.AddParam(HookParamType_Int);
	g_hBeginAuth.AddParam(HookParamType_Int);
	g_hBeginAuth.AddParam(HookParamType_Int);
	strcopy(g_sAppError, sizeof(g_sAppError), "app id waiting for Steam (server not logged on yet)");
	HookSteam();
}

// the Steam interface exists only once the server started Steam (map start) -> checked again every second
void HookSteam()
{
	if (g_hBeginAuth == null)
		return;
	Address gs = view_as<Address>(LoadFromAddress(g_aSteam3 + view_as<Address>(g_iSteamGsOff), NumberType_Int32));
	if (gs == g_aSteamGs)
		return;
	if (g_iAuthHookId != INVALID_HOOK_ID)
		DynamicHook.RemoveHook(g_iAuthHookId);
	g_iAuthHookId = INVALID_HOOK_ID;
	g_aSteamGs = gs;
	if (gs != Address_Null)
		g_iAuthHookId = g_hBeginAuth.HookRaw(Hook_Post, gs, Hook_BeginAuthSession);
}

public Action T_SteamHook(Handle timer)
{
	HookSteam();
	return Plugin_Continue;
}

public MRESReturn Hook_BeginAuthSession(Address pThis, DHookReturn hReturn, DHookParam hParams)
{
	Address ticket = view_as<Address>(hParams.Get(1));
	int len = hParams.Get(2);
	int acc = hParams.Get(3);
	int high = hParams.Get(4);
	int result = hReturn.Value;
	// only a ticket Steam took (0) or a real one for the other CS:GO app (4): a made-up ticket with somebody else's
	// account number must not change what is shown for him
	if (acc == 0 || (result != 0 && result != 4))
		return MRES_Ignored;
	int app = TicketAppId(ticket, len, acc, high);
	if (g_hAppByAcc.Size >= APP_KEEP)
		AppForgetGone();
	char key[16];
	IntToString(acc, key, sizeof(key));
	if (app > 0)
		g_hAppByAcc.SetValue(key, app);
	else
		g_hAppByAcc.Remove(key);
	return MRES_Ignored;
}

// the list only grows while the server runs: keep the players who are here
void AppForgetGone()
{
	StringMap keep = new StringMap();
	char key[16];
	int app, acc;
	for (int i = 1; i <= MaxClients; i++)
	{
		if (!IsClientConnected(i) || IsFakeClient(i) || (acc = GetSteamAccountID(i, false)) == 0)
			continue;
		IntToString(acc, key, sizeof(key));
		if (g_hAppByAcc.GetValue(key, app))
			keep.SetValue(key, app);
	}
	delete g_hAppByAcc;
	g_hAppByAcc = keep;
}

int Load32At(Address base, int off)
{
	return LoadFromAddress(base + view_as<Address>(off), NumberType_Int32);
}

// Steam session ticket (GetAuthSessionTicket):
//   +0 gc token length (20) | +4 gc token 8, steam id 8, time 4 | +24 session header length (24) | +28 header 24 bytes
//   +52 ownership section length | +56 ownership ticket length | +60 version | +64 steam id (8) | +72 APP ID ...
// Only trusted when the layout matches AND the ticket's steam id = the connecting steam id; else 0 (unknown).
int TicketAppId(Address t, int len, int acc, int high)
{
	if (t == Address_Null || len < 76)
		return 0;
	if (Load32At(t, 0) != 20 || Load32At(t, 24) != 24 || Load32At(t, 64) != acc || Load32At(t, 68) != high)
		return 0;
	int app = Load32At(t, 72);
	return (app > 0 && app < 100000000) ? app : 0;
}

int ClientAppId(int client)
{
#if defined MCF_TEST
	if (g_iTestAcc[client] != 0)
	{
		char tkey[16];
		int tapp;
		IntToString(g_iTestAcc[client], tkey, sizeof(tkey));
		return g_hAppByAcc.GetValue(tkey, tapp) ? tapp : 0;
	}
#endif
	int acc = GetSteamAccountID(client, false);
	if (acc == 0)   // accounts above 2147483647 are negative numbers here
		return 0;
	char key[16];
	int app;
	IntToString(acc, key, sizeof(key));
	return g_hAppByAcc.GetValue(key, app) ? app : 0;
}

bool GeoipReady()
{
	return GetFeatureStatus(FeatureType_Native, "GeoipCountry") == FeatureStatus_Available;
}

// one UTF-8 character at s[i]: its code point, i moves behind it; a broken byte = '?'
int Utf8Next(const char[] s, int &i)
{
	int c = s[i++] & 0xFF;
	int more = c < 0x80 ? 0 : c < 0xC0 ? -1 : c < 0xE0 ? 1 : c < 0xF0 ? 2 : c < 0xF8 ? 3 : -1;
	if (more == 0)
		return c;
	if (more == -1)
		return '?';
	c &= 0x3F >> more;
	for (int k = 0; k < more; k++)
	{
		if ((s[i] & 0xC0) != 0x80)
			return '?';
		c = (c << 6) | (s[i++] & 0x3F);
	}
	return c;
}

// characters nobody can see or that turn the rest of the line around: a nick made of them breaks the columns (1.5.2)
bool IsHiddenChar(int c)
{
	return c == 0xAD || c == 0x34F || c == 0x61C || c == 0x115F || c == 0x1160 || c == 0x180E || (c >= 0x200B && c <= 0x200F)
		|| (c >= 0x2028 && c <= 0x202E) || (c >= 0x2060 && c <= 0x206F) || c == 0x3164 || (c >= 0xFE00 && c <= 0xFE0F)
		|| c == 0xFEFF || c == 0xFFA0 || (c >= 0xFFF9 && c <= 0xFFFB) || (c >= 0xE0000 && c <= 0xE0FFF);
}

// accents that sit on the letter before them take no place of their own
bool IsCombiningChar(int c)
{
	return (c >= 0x300 && c <= 0x36F) || (c >= 0x1AB0 && c <= 0x1AFF) || (c >= 0x1DC0 && c <= 0x1DFF) || (c >= 0x20D0 && c <= 0x20FF) || (c >= 0xFE20 && c <= 0xFE2F);
}

// width in characters, not bytes
int Utf8Chars(const char[] s)
{
	int n, i;
	while (s[i] != '\0')
	{
		if (!IsCombiningChar(Utf8Next(s, i)))
			n++;
	}
	return n;
}

// a nick for the table: at most maxChars characters (never cut inside one), hidden characters out, control characters -> space
void Utf8Clean(char[] s, int maxChars)
{
	int n, i, o;
	bool seen;
	while (s[i] != '\0')
	{
		int from = i, c = Utf8Next(s, i);
		if (IsHiddenChar(c))
			continue;
		if (!IsCombiningChar(c) && ++n > maxChars)
			break;
		if (c < 0x20 || c == 0x7F)
			c = s[from] = ' ';
		else if (c != ' ')
			seen = true;
		if (c == '?')
			s[o++] = '?';
		else
		{
			while (from < i)
				s[o++] = s[from++];
		}
	}
	s[o] = '\0';
	if (!seen)
		strcopy(s, 12, "(no name)");
}

void PadCell(char[] line, int maxlen, const char[] text, int width)
{
	StrCat(line, maxlen, text);
	for (int k = Utf8Chars(text); k < width; k++)
		StrCat(line, maxlen, " ");
}

bool StatusRowCounts(int i)
{
	if (!IsClientInGame(i))
		return false;
	if (!IsFakeClient(i))
		return true;
#if defined MCF_TEST
	char name[MAX_NAME_LENGTH];
	GetClientName(i, name, sizeof(name));
	return strncmp(name, "MCF", 3) == 0;   // test build: SM fake clients named MCF* play humans
#else
	return false;
#endif
}

public Action Cmd_PlayerList(int client, int args)
{
	// row 0 = header
	strcopy(g_sStCell[0][0], sizeof(g_sStCell[][]), "#userid");
	strcopy(g_sStCell[0][1], sizeof(g_sStCell[][]), "Nick");
	strcopy(g_sStCell[0][2], sizeof(g_sStCell[][]), "Steam ID");
	strcopy(g_sStCell[0][3], sizeof(g_sStCell[][]), "App");
	strcopy(g_sStCell[0][4], sizeof(g_sStCell[][]), "Country");
	int rows = 1;
	bool geo = GeoipReady();
	char ip[32];
	for (int i = 1; i <= MaxClients; i++)
	{
		if (!StatusRowCounts(i))
			continue;
		FormatEx(g_sStCell[rows][0], sizeof(g_sStCell[][]), "[#%d]", GetClientUserId(i));
		GetClientName(i, g_sStCell[rows][1], sizeof(g_sStCell[][]));
		Utf8Clean(g_sStCell[rows][1], 32);
		if (!GetClientAuthId(i, AuthId_Steam2, g_sStCell[rows][2], sizeof(g_sStCell[][])))
			strcopy(g_sStCell[rows][2], sizeof(g_sStCell[][]), "PENDING");
		int app = ClientAppId(i);
		if (app > 0)
			IntToString(app, g_sStCell[rows][3], sizeof(g_sStCell[][]));
		else
			strcopy(g_sStCell[rows][3], sizeof(g_sStCell[][]), "-");
		g_sStCell[rows][4][0] = '\0';
		if (geo && GetClientIP(i, ip, sizeof(ip), true))
			GeoipCountry(ip, g_sStCell[rows][4], sizeof(g_sStCell[][]));
		if (g_sStCell[rows][4][0] == '\0')
			strcopy(g_sStCell[rows][4], sizeof(g_sStCell[][]), "-");
		rows++;
	}

	int width[5];
	for (int r = 0; r < rows; r++)
	{
		for (int c = 0; c < 5; c++)
		{
			int w = Utf8Chars(g_sStCell[r][c]);
			if (w > width[c])
				width[c] = w;
		}
	}
	int total = width[0] + width[1] + width[2] + width[3] + width[4] + 4 * 3;
	char dash[256];
	for (int k = 0; k < total && k < sizeof(dash) - 1; k++)
		dash[k] = '-';
	dash[total < sizeof(dash) - 1 ? total : sizeof(dash) - 1] = '\0';

	char line[512];
	StatusLine(client, dash);
	for (int r = 0; r < rows; r++)
	{
		line[0] = '\0';
		for (int c = 0; c < 5; c++)
		{
			if (c > 0)
				StrCat(line, sizeof(line), " | ");
			PadCell(line, sizeof(line), g_sStCell[r][c], c < 4 ? width[c] : 0);   // last column: no trailing spaces
		}
		StatusLine(client, line);
		if (r == 0)
			StatusLine(client, dash);
	}
	StatusLine(client, dash);
	if (client > 0 && IsClientInGame(client))
		PrintToChat(client, " \x04[SM]\x01 Player list and country info have been printed to your console.");
	return Plugin_Handled;
}

void StatusLine(int client, const char[] s)
{
	if (client == 0)
		PrintToServer("%s", s);
	else
		PrintToConsole(client, "%s", s);
}

#if defined MCF_TEST
// test build only: bots have no Steam account -> give one; sf_test_ticket builds a ticket like Steam's and calls the REAL
// ISteamGameServer::BeginAuthSession through its vtable (the engine's own call) -> our hook must see it. Steam answers
// "invalid ticket" (fake signature) - no session is created.
public Action Cmd_TestSpeed(int args)
{
	static const char what[][] = { "McActive", "ServerInfoActive", "BuildPlayerList", "sm_status for a player" };
	static const int times[] = { 2000, 2000, 500, 20 };
	char buf[MAX_QUERY + 64];
	int client = GetCmdArgInt(1);
	for (int w = 0; w < sizeof(what); w++)
	{
		Profiler prof = new Profiler();
		prof.Start();
		for (int i = 0; i < times[w]; i++)
		{
			switch (w)
			{
				case 0: McActive();
				case 1: ServerInfoActive();
				case 2: BuildPlayerList(buf);
				case 3: if (client > 0) Cmd_PlayerList(client, 0);
			}
		}
		prof.Stop();
		PrintToServer("[test] %-24s %.4f ms each", what[w], prof.Time * 1000.0 / times[w]);
		delete prof;
	}
	return Plugin_Handled;
}

public Action Cmd_TestSetAcc(int args)
{
	int client = GetCmdArgInt(1);
	if (client >= 1 && client <= MaxClients)
		g_iTestAcc[client] = GetCmdArgInt(2);
	return Plugin_Handled;
}

void TestPut32(char[] b, int off, int v)
{
	b[off] = v & 0xFF;
	b[off + 1] = (v >> 8) & 0xFF;
	b[off + 2] = (v >> 16) & 0xFF;
	b[off + 3] = (v >>> 24) & 0xFF;
}

public Action Cmd_TestTicket(int args)
{
	int acc = GetCmdArgInt(1), app = GetCmdArgInt(2);
	char mode[8];
	GetCmdArg(3, mode, sizeof(mode));
	if (g_aSteamGs == Address_Null || g_iAuthHookId == INVALID_HOOK_ID)
	{
		LogMessage("[test] ticket: no hook (ISteamGameServer %x)", g_aSteamGs);
		return Plugin_Handled;
	}
	GameData gd = new GameData("csgo_server_fix.games");
	int vOff = gd.GetOffset("ISteamGameServer::BeginAuthSession");
	delete gd;
	StartPrepSDKCall(SDKCall_Raw);
	PrepSDKCall_SetVirtual(vOff);
	PrepSDKCall_AddParameter(SDKType_String, SDKPass_Pointer);
	PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Plain);
	PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Plain);
	PrepSDKCall_AddParameter(SDKType_PlainOldData, SDKPass_Plain);
	PrepSDKCall_SetReturnInfo(SDKType_PlainOldData, SDKPass_Plain);
	Handle call = EndPrepSDKCall();
	if (call == null)
	{
		LogMessage("[test] ticket: SDKCall failed");
		return Plugin_Handled;
	}
	int high = 0x01100001;               // public universe, individual, desktop instance
	char tk[128];
	TestPut32(tk, 0, 20);
	TestPut32(tk, 4, 0x11223344);
	TestPut32(tk, 8, 0x55667788);
	TestPut32(tk, 12, acc);
	TestPut32(tk, 16, high);
	TestPut32(tk, 20, GetTime());
	TestPut32(tk, 24, 24);
	TestPut32(tk, 28, 1);
	TestPut32(tk, 32, 2);
	TestPut32(tk, 36, 0x0100007F);
	TestPut32(tk, 44, 12345);
	TestPut32(tk, 48, 1);
	TestPut32(tk, 52, 128 - 56);
	TestPut32(tk, 56, 128 - 56);
	TestPut32(tk, 60, 4);
	TestPut32(tk, 64, StrEqual(mode, "bad") ? acc + 1 : acc);
	TestPut32(tk, 68, high);
	TestPut32(tk, 72, app);
	TestPut32(tk, 76, 1);
	int len = StrEqual(mode, "short") ? 60 : 128;
	int res;
	for (int more = GetCmdArgInt(4); ; more--)   // 4th word = that many further accounts
	{
		res = SDKCall(call, g_aSteamGs, tk, len, acc, high);
		if (more <= 0)
			break;
		acc++;
		TestPut32(tk, 12, acc);
		TestPut32(tk, 64, acc);
	}
	delete call;
	LogMessage("[test] ticket: acc %d app %d mode '%s' -> Steam result %d", acc, app, mode, res);
	return Plugin_Handled;
}
#endif
