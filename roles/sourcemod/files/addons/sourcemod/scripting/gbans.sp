#pragma semicolon 1
#pragma tabsize 4
#pragma newdecls required

#include <SteamWorks>
#include <admin>
#include <adminmenu>
#include <afk_manager>
#include <autoexecconfig>
#include <basecomm>
#include <gbans>
#include <json>
#include <sdktools>
#include <sourcemod>
#include <sourcetvmanager>
#include <tf2_stocks>

#include "gbans/admins.sp"
#include "gbans/auth.sp"
#include "gbans/balance.sp"
#include "gbans/ban.sp"
#include "gbans/commands.sp"
#include "gbans/common.sp"
#include "gbans/connect.sp"
#include "gbans/crash.sp"
#include "gbans/globals.sp"
#include "gbans/report.sp"
#include "gbans/stac.sp"
#include "gbans/stats.sp"
#include "gbans/stv.sp"

public
Plugin myinfo = {
    name        = "gbans",
    author      = "Leigh MacDonald",
    description = "gbans game client",
    version     = PLUGIN_VERSION,
    url         = "https://github.com/leighmacdonald/gbans",
};

public
void OnPluginStart() {
    LoadTranslations("common.phrases.txt");

    RegConsoleCmd("gb_version", onCmdVersion, "Get gbans version");
    RegConsoleCmd("gb_help", onCmdHelp, "Get a list of gbans commands");
    RegConsoleCmd("gb_admins", onCmdAdmins, "List admins and groups");
    RegConsoleCmd("gb_mod", onCmdMod, "Ping a moderator");
    RegConsoleCmd("mod", onCmdMod, "Ping a moderator");
    RegConsoleCmd("seed", onCmdSeed, "Send a seed request to discord");

    RegConsoleCmd("report", onCmdReport, "Report a player");
    // "stats" is a built-in TF2 server command; the gbans player command is
    // /rank. Register both the chat and sm_ forms.
    RegConsoleCmd("sm_rank", onCmdStats, "View your current stats");
    RegConsoleCmd("rank", onCmdStats, "View your current stats");
    RegConsoleCmd("autoteam", onCmdAutoTeamAction);

    RegAdminCmd("gb_ban", onAdminCmdBan, ADMFLAG_BAN);
    RegAdminCmd("gb_reload", onAdminCmdReload, ADMFLAG_ROOT);
    RegAdminCmd("gb_balance", onCmdBalance, ADMFLAG_GENERIC, "Show current team balance");

    RegAdminCmd("gb_stv_record", Command_Record, ADMFLAG_KICK, "Starts a SourceTV demo");
    RegAdminCmd("gb_stv_stoprecord", Command_StopRecord, ADMFLAG_KICK, "Stops the current SourceTV demo");

    HookEvent("player_disconnect", Event_PlayerDisconnect, EventHookMode_Pre);
    HookEvent("player_connect_client", Event_PlayerConnect, EventHookMode_Pre);
    HookEvent("teamplay_round_start", onPrematchRoundStart, EventHookMode_Post);

    AutoExecConfig_SetFile("gbans");

    // Core settings
    gb_core_host = AutoExecConfig_CreateConVar("gb_core_host", "localhost", "Remote gbans host", FCVAR_NONE);
    gb_core_port =
        AutoExecConfig_CreateConVar("gb_core_port", "6006", "Remote gbans port", FCVAR_NONE, true, 1.0, true, 65535.0);
    gb_core_server_key = AutoExecConfig_CreateConVar(
        "gb_core_server_key", "", "GBans server key used to authenticate with the service", FCVAR_NONE);

    // In Game Tweaks
    gb_net_chan_limit_active = AutoExecConfig_CreateConVar(
        "gb_net_chan_limit_active", "192",
        "net_chan_limit_msec value after a player connects. Negative disables hibernation handling", FCVAR_NONE);
    gb_disable_autoteam = AutoExecConfig_CreateConVar(
        "gb_disable_autoteam", "1", "Dont allow the use of autoteam command", FCVAR_NONE, true, 0.0, true, 1.0);
    gb_hide_connections = AutoExecConfig_CreateConVar(
        "gb_hide_connections", "1", "Dont show the disconnect message to users", FCVAR_NONE, true, 0.0, true, 1.0);
    gb_seed_promo_minplayers = AutoExecConfig_CreateConVar(
        "gb_seed_promo_minplayers", "20",
        "Broadcast the /seed command when fewer than this many real players are online (0 disables)", FCVAR_NONE, true,
        0.0);

    // Debug settings
    gb_debug_scramble = AutoExecConfig_CreateConVar(
        "gb_debug_scramble", "1", "Log a table of team assignments after a scramble", FCVAR_NONE, true, 0.0, true, 1.0);

    // Pre-match balancing
    gb_prematch_scramble = AutoExecConfig_CreateConVar(
        "gb_prematch_scramble", "0", "Check team balance on the first live round and scramble if needed", FCVAR_NONE,
        true, 0.0, true, 1.0);
    gb_prematch_scramble_suggest = AutoExecConfig_CreateConVar(
        "gb_prematch_scramble_suggest", "1", "Notify players when teams are imbalanced without scrambling them",
        FCVAR_NONE, true, 0.0, true, 1.0);
    gb_prematch_scramble_gap = AutoExecConfig_CreateConVar(
        "gb_prematch_scramble_gap", "25.0", "Minimum average rating difference needed to scramble before a match",
        FCVAR_NONE, true, 0.0);
    gb_prematch_scramble_minplayers = AutoExecConfig_CreateConVar(
        "gb_prematch_scramble_minplayers", "12", "Minimum number of real players needed for a pre-match balance check",
        FCVAR_NONE, true, 0.0);

    // STV settings
    gb_stv_enable =
        AutoExecConfig_CreateConVar("gb_stv_enable", "1", "Enable SourceTV", FCVAR_NONE, true, 0.0, true, 1.0);
    gb_auto_record = AutoExecConfig_CreateConVar("gb_auto_record", "1", "Enable automatic recording", FCVAR_NONE, true,
                                                 0.0, true, 1.0);
    gb_stv_minplayers = AutoExecConfig_CreateConVar("gb_stv_minplayers", "1",
                                                    "Minimum players on server to start recording", _, true, 0.0);
    gb_stv_ignorebots = AutoExecConfig_CreateConVar("gb_stv_ignorebots", "1", "Ignore bots in the player count",
                                                    FCVAR_NONE, true, 0.0, true, 1.0);
    gb_stv_timestart  = AutoExecConfig_CreateConVar(
        "gb_stv_timestart", "-1", "Hour in the day to start recording (0-23, -1 disables)", FCVAR_NONE);
    gb_stv_timestop  = AutoExecConfig_CreateConVar("gb_stv_timestop", "-1",
                                                   "Hour in the day to stop recording (0-23, -1 disables)", FCVAR_NONE);
    gb_stv_finishmap = AutoExecConfig_CreateConVar(
        "gb_stv_finishmap", "1", "If 1, continue recording until the map ends", FCVAR_NONE, true, 0.0, true, 1.0);
    gb_stv_chat_forward  = AutoExecConfig_CreateConVar("gb_stv_chat_forward", "1",
                                                       "Print SourceTV spectator chat messages to in-game players",
                                                       FCVAR_NONE, true, 0.0, true, 1.0);
    gb_stv_path          = AutoExecConfig_CreateConVar("gb_stv_path", "stv_demos/active",
                                                       "Path to store currently recording demos", FCVAR_NONE);
    gb_stv_path_complete = AutoExecConfig_CreateConVar("gb_stv_path_complete", "stv_demos/complete",
                                                       "Path to store complete demos", FCVAR_NONE);

    AutoExecConfig_ExecuteFile();
    AutoExecConfig_CleanFile();

    gTimerCheckStatus    = CreateTimer(300.0, Timer_CheckStatus, _, TIMER_REPEAT);
    gTimerCheckSeedPromo = CreateTimer(600.0, Timer_CheckSeedPromo, _, TIMER_REPEAT);

    gb_stv_minplayers.AddChangeHook(OnConVarChanged);
    gb_stv_ignorebots.AddChangeHook(OnConVarChanged);
    gb_stv_timestart.AddChangeHook(OnConVarChanged);
    gb_stv_timestop.AddChangeHook(OnConVarChanged);
    gb_stv_path.AddChangeHook(OnConVarChanged);

    // Create the demo directories on startup, before any recording can begin.
    ensureDemoDirectories();

    // Setup log files for crash reporting back to gbans
    BuildPath(Path_SM, g_accelerator_log_path, sizeof(g_accelerator_log_path), "/logs/accelerator.log");
    BuildPath(Path_SM, g_crash_log_path, sizeof(g_crash_log_path), "/data/Stored_data.txt");

    g_accelerator_log_handle = OpenFile(g_accelerator_log_path, "r", false);
    g_crash_log_handle       = OpenFile(g_crash_log_path, "a+", false);

    // BuildPath(Path_SM, logFile, sizeof(logFile), "logs/gbans.log");

    if (gLateLoaded) {
        AccountForLateLoading();
    }

    reloadAdmins(true);
}

public
void OnAllPluginsLoaded() {
    // StAC may load before or after gbans, so check once all plugins are ready.
    ensureStacDirectory();
}

stock void AccountForLateLoading() {
    char auth[30];

    for (int i = 1; i <= MaxClients; i++) {
        if (IsClientInGame(i) && !IsFakeClient(i) && IsClientAuthorized(i)
            && GetClientAuthId(i, AuthId_Steam2, auth, sizeof auth)) {
            checkPlayer(i);
        }
    }
}

public
void OnConfigsExecuted() {
    ensureDemoDirectories();

    authenticateServer();

    StopRecord();
}

public
void OnClientDisconnect_Post(int client) { CheckStatus(); }

public
void OnMapEnd() {
    if (gIsRecording) {
        StopRecord();
        gIsManual = false;
    }
    flushActiveDemos();
}

public
void OnMapStart() {
    reloadAdmins(false);
    gSeedPromoSent        = false;
    gPrematchChecked      = false;
    gPrematchCheckPending = false;
    gPrematchGap          = 0.0;
}

public
void OnPluginEnd() {
    if (gIsRecording) {
        StopRecord();
    }
    flushActiveDemos();
    cleanupAuthQueue();

    if (gTimerCheckStatus != null) {
        KillTimer(gTimerCheckStatus);
    }
    if (gTimerCheckSeedPromo != null) {
        KillTimer(gTimerCheckSeedPromo);
    }

    if (g_accelerator_log_handle != null) {
        CloseHandle(g_accelerator_log_handle);
        g_accelerator_log_handle = null;
    }
    if (g_crash_log_handle != null) {
        CloseHandle(g_crash_log_handle);
        g_crash_log_handle = null;
    }
}

public
APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max) {
    RegPluginLibrary("gbans");
    CreateNative("GB_BanClient", Native_GB_BanClient);
    CreateNative("GB_BanClientAC", Native_GB_BanClientAC);
    CreateNative("GB_ScrambleTeams", Native_GB_ScrambleTeams);

    gLateLoaded = late;

    return APLRes_Success;
}
