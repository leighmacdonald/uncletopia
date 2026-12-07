#pragma semicolon 1
#pragma tabsize 4
#pragma newdecls required

#define PLUGIN_VERSION "0.8.12"

#define MAX_SCORES 256

// Core gbans options
ConVar gb_core_host;
ConVar gb_core_port;
ConVar gb_core_server_key;
// In Game Tweaks
ConVar gb_net_chan_limit_active;
ConVar gb_disable_autoteam;
ConVar gb_hide_connections;
ConVar gb_seed_promo_minplayers;
// Debug options
ConVar gb_debug_scramble;
// Pre-match balancing
ConVar gb_prematch_scramble;
ConVar gb_prematch_scramble_suggest;
ConVar gb_prematch_scramble_gap;
ConVar gb_prematch_scramble_minplayers;
// STV options
ConVar gb_stv_enable;
ConVar gb_auto_record;
ConVar gb_stv_minplayers;
ConVar gb_stv_ignorebots;
ConVar gb_stv_timestart;
ConVar gb_stv_timestop;
ConVar gb_stv_finishmap;
ConVar gb_stv_chat_forward;
ConVar gb_stv_path;
ConVar gb_stv_path_complete;

Handle gTimerCheckStatus;
Handle gTimerCheckSeedPromo;

// Reports command
int          gReportSourceId         = -1;
int          gReportTargetId         = -1;
bool         gReportWaitingForReason = false;
GB_BanReason gReportTargetReason;
int          gReportStartedAtTime = -1;
Handle       gReportTimeoutTimer;

bool gIsRecording = false;
bool gIsManual    = false;
// set once the /seed promo has been broadcast this map; reset in OnMapStart
bool gSeedPromoSent = false;
// jwt returned and used once authenticated
char  gToken[1024] = "";
bool  gLateLoaded;
bool  gPrematchChecked      = false;
bool  gPrematchCheckPending = false;
float gPrematchGap          = 0.0;

// Requests waiting for server authentication.
#define AUTH_QUEUE_MAX 64
ArrayList gAuthQueue;
ArrayList gReplayQueue;
bool      gAuthInFlight   = false;
int       gAuthAttempts   = 0;
int       gPendingReplays = 0;
Handle    gAuthRetryTimer;
