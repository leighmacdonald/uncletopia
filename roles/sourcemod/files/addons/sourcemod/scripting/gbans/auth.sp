#pragma semicolon 1
#pragma tabsize 4
#pragma newdecls required

#include "common.sp"

// Set once the current token has been used to trigger the post-auth setup.
bool gHasAuthed = false;

float authRetryDelays[5] = {2.0, 4.0, 8.0, 16.0, 30.0};

// Admin data only changes on the website, not on map boundaries, so the map
// start refresh is throttled to avoid three HTTP requests and a full cache
// rebuild on every single map load.
const adminReloadInterval = 900;
int gLastAdminReloadAt    = 0;

public
Action onAdminCmdReload(int clientId, int argc) {
    // Drop the cached token so a rotated gb_core_server_key takes effect, and
    // force the admin cache rebuild that runs after a successful auth.
    gToken[0]     = '\0';
    gHasAuthed    = false;
    gAuthAttempts = 0;

    if (!authenticateServer()) {
        reply(clientId, "[GB] Failed to send the authentication request to gbans");

        return Plugin_Handled;
    }

    reply(clientId, "[GB] Re-authenticating with gbans");

    return Plugin_Handled;
}

public
void reloadAdmins(bool force) {
    int now = GetTime();
    if (!force && gLastAdminReloadAt > 0 && now - gLastAdminReloadAt < adminReloadInterval) {
        return;
    }

    gLastAdminReloadAt = now;
    ServerCommand("sm_reloadadmins");
}

public
void OnClientPostAdminCheck(int clientId) {
    if (!(clientId > 0 && IsClientInGame(clientId) && !IsFakeClient(clientId))) {
        return;
    }

    checkPlayer(clientId);
}

public
bool authenticateServer() {
    // Several startup forwards can ask for authentication at once; only one
    // request should be in flight, and queued requests are replayed on success.
    if (gAuthInFlight) {
        return true;
    }

    gAuthInFlight = true;

    char passwd[40];
    gb_core_server_key.GetString(passwd, sizeof passwd);

    JSON_Object req = new JSON_Object();
    req.SetString("password", passwd);

    bool sent = postHTTPRequest("/connect/sourcemod.v1.PluginService/SMAuthenticate", req, onAuthenticate, 0, false);
    if (!sent) {
        gAuthInFlight = false;
        scheduleAuthRetry();
    }

    return sent;
}

void onAuthenticate(Handle request, bool failure, bool successful, EHTTPStatusCode status, any value1, any value2) {
    if (status == k_EHTTPStatusCode200OK) {
        JSON_Object data = GetResponseJSON(request);
        if (data == null || !data.GetString("token", gToken, sizeof gToken)) {
            LogError("No token found");
            json_cleanup_and_delete(data);
            delete request;
            gAuthInFlight = false;
            scheduleAuthRetry();

            return;
        }

        json_cleanup_and_delete(data);
        delete request;
        gAuthInFlight = false;
        gAuthAttempts = 0;
        cancelAuthRetry();

        LogMessage("Authenticated server successfully");
        replayQueuedRequests();
        if (!gHasAuthed) {
            onAuthSuccess();
        }

        return;
    }

    PrintRPCError(request, failure, status);
    delete request;
    gToken[0]     = '\0';
    gAuthInFlight = false;
    scheduleAuthRetry();
}

void cancelAuthRetry() {
    if (gAuthRetryTimer != null) {
        KillTimer(gAuthRetryTimer);
        gAuthRetryTimer = null;
    }
}

void scheduleAuthRetry() {
    if (gAuthRetryTimer != null) {
        return;
    }

    if (gAuthAttempts >= sizeof authRetryDelays) {
        LogError("Giving up on server authentication after %d attempts", gAuthAttempts);

        return;
    }

    float delay = authRetryDelays[gAuthAttempts++];
    LogMessage("Server authentication failed, retrying in %.0f seconds", delay);
    gAuthRetryTimer = CreateTimer(delay, Timer_RetryAuth);
}

public
Action Timer_RetryAuth(Handle timer) {
    gAuthRetryTimer = null;
    authenticateServer();

    return Plugin_Stop;
}

void replayQueuedRequests() {
    if (gAuthQueue == null) {
        return;
    }

    if (gReplayQueue == null) {
        gReplayQueue = new ArrayList();
    }

    for (int idx = 0; idx < gAuthQueue.Length; idx++) {
        Handle queued = view_as<Handle>(gAuthQueue.Get(idx));
        ResetPack(queued);

        char url[1024];
        ReadPackString(queued, url, sizeof url);
        int bodyLen = ReadPackCell(queued);
        char[] body = new char[bodyLen];
        ReadPackString(queued, body, bodyLen);

        // Keep the original callback and context value in the pack. The
        // dispatcher forwards them once SteamWorks completes the replay.
        int slot = gReplayQueue.Push(view_as<any>(queued));
        if (sendHTTPRequest(url, body, onQueuedReplayComplete, slot, true)) {
            gPendingReplays++;
        } else {
            delete queued;
            gReplayQueue.Set(slot, view_as<any>(0));
        }
    }

    gAuthQueue.Clear();
}

void onQueuedReplayComplete(Handle request, bool failure, bool successful, EHTTPStatusCode status, any slot,
                            any unused) {
    int index = view_as<int>(slot);
    if (gReplayQueue == null || index < 0 || index >= gReplayQueue.Length) {
        delete request;

        return;
    }

    Handle queued = view_as<Handle>(gReplayQueue.Get(index));
    if (queued == null) {
        delete request;

        return;
    }

    ResetPack(queued);

    char url[1024];
    ReadPackString(queued, url, sizeof url);
    int bodyLen = ReadPackCell(queued);
    char[] body = new char[bodyLen];
    ReadPackString(queued, body, bodyLen);
    Function callback = ReadPackFunction(queued);
    any      value    = ReadPackCell(queued);

    Call_StartFunction(INVALID_HANDLE, callback);
    Call_PushCell(request);
    Call_PushCell(failure);
    Call_PushCell(successful);
    Call_PushCell(status);
    Call_PushCell(value);
    Call_PushCell(0);
    Call_Finish();

    delete queued;
    gReplayQueue.Set(index, view_as<any>(0));
    // The original callback owns the request handle and frees it.

    if (--gPendingReplays <= 0) {
        gPendingReplays = 0;
        gReplayQueue.Clear();
    }
}

void cleanupAuthQueue() {
    cancelAuthRetry();
    gPendingReplays = 0;

    if (gAuthQueue != null) {
        for (int idx = 0; idx < gAuthQueue.Length; idx++) {
            delete view_as<Handle>(gAuthQueue.Get(idx));
        }

        gAuthQueue.Clear();
        delete gAuthQueue;
        gAuthQueue = null;
    }

    if (gReplayQueue != null) {
        for (int idx = 0; idx < gReplayQueue.Length; idx++) {
            Handle queued = view_as<Handle>(gReplayQueue.Get(idx));
            if (queued != null) {
                delete queued;
            }
        }

        gReplayQueue.Clear();
        delete gReplayQueue;
        gReplayQueue = null;
    }
}

void onAuthSuccess() {
    gHasAuthed = true;
    reloadAdmins(true);
    checkCrashStatus();
}

void checkPlayer(int clientId) {
    if (!(clientId > 0 && IsClientInGame(clientId) && !IsFakeClient(clientId))) {
        return;
    }

    char ip[16];
    GetClientIP(clientId, ip, sizeof ip);

    char name[32];
    GetClientName(clientId, name, sizeof name);

    char clientAuth[64];
    GetClientAuthId(clientId, AuthId_SteamID64, clientAuth, sizeof clientAuth);

    JSON_Object obj = new JSON_Object();
    obj.SetString("steamId", clientAuth);
    obj.SetInt("clientId", clientId);
    obj.SetString("ip", ip);
    obj.SetString("name", name);

    postHTTPRequest("/connect/sourcemod.v1.PluginService/SMCheck", obj, onCheckResp, GetClientUserId(clientId));
}

void onCheckResp(Handle request, bool failure, bool successful, EHTTPStatusCode status, any userId, any value2) {
    if (status != k_EHTTPStatusCode200OK) {
        PrintRPCError(request, failure, status);
        delete request;

        return;
    }

    // The response echoes the client index that was sent with the request, but
    // that slot may have been reused by another player while the request was
    // in flight. Resolving the user id is the only reliable way back to the
    // client that was checked.
    int clientId = GetClientOfUserId(view_as<int>(userId));
    if (!isValidClient(clientId)) {
        delete request;

        return;
    }

    JSON_Object data = GetResponseJSON(request);
    if (data == null) {
        LogError("Failed to parse check response");
        delete request;

        return;
    }

    char banType[48];
    if (!data.GetString("banType", banType, sizeof banType)) {
        LogError("Could not parse banType");
        json_cleanup_and_delete(data);
        delete request;

        return;
    }

    char msg[256];
    if (!data.GetString("msg", msg, sizeof msg)) {
        LogError("Could not parse message");
        json_cleanup_and_delete(data);
        delete request;

        return;
    }

    json_cleanup_and_delete(data);
    delete request;

    if (StrEqual(banType, "BAN_TYPE_NO_COMM")) {
        if (!BaseComm_IsClientMuted(clientId)) {
            BaseComm_SetClientMute(clientId, true);
        }
        if (!BaseComm_IsClientGagged(clientId)) {
            BaseComm_SetClientGag(clientId, true);
        }
        ReplyToCommand(clientId, "You are currently muted/gag, it will expire automatically");
        LogMessage("Muted \"%L\" for an unfinished mute punishment.", clientId);

        return;
    } else if (StrEqual(banType, "BAN_TYPE_BANNED")) {
        KickClient(clientId, "%s", msg);
        LogAction(0, clientId, "Kicked \"%L\" for an unfinished ban.", clientId);

        return;
    } else if (StrEqual(banType, "BAN_TYPE_NETWORK")) {
        KickClient(clientId, "%s", msg);
        LogAction(0, clientId, "Kicked \"%L\" for a network block.", clientId);

        return;
    }
}
