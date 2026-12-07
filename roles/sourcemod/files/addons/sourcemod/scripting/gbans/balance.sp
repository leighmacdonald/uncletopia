#pragma semicolon 1
#pragma tabsize 4
#pragma newdecls required

#include "globals.sp"

#define SCRAMBLE_MAX_PLAYERS 64
#define SCRAMBLE_TEAM_SPEC   1
#define SCRAMBLE_TEAM_RED    2
#define SCRAMBLE_TEAM_BLU    3
#define PREMATCH_MANUAL      0
#define PREMATCH_SUGGEST     1
#define PREMATCH_SCRAMBLE    2

public
Action onCmdAutoTeamAction(int clientId, int argc) {
    if (GetConVarBool(gb_disable_autoteam)) {
        KickClient(clientId, "Please stop trying to stack :(");

        char auth_id[50];
        if (!GetClientAuthId(clientId, AuthId_Steam3, auth_id, sizeof auth_id, true)) {
            ReplyToCommand(clientId, "Failed to get auth_id of user: %d", clientId);
            return Plugin_Continue;
        }

        char name[64];
        if (!GetClientName(clientId, name, sizeof name)) {
            LogError("Failed to get user name?");
            return Plugin_Continue;
        }

        LogMessage("Autoteam blocked: %s [%s]", name, auth_id);
        return Plugin_Handled;
    }

    return Plugin_Continue;
}

/**
 * GB_ScrambleTeams native. Collects the real players from the supplied client
 * list, asks the backend for a balanced split, then applies the teams itself.
 */
public
any Native_GB_ScrambleTeams(Handle plugin, int numParams) {
    if (numParams < 3) {
        ThrowNativeError(SP_ERROR_PARAM, "GB_ScrambleTeams requires at least 3 arguments");
        return 0;
    }

    int requested[SCRAMBLE_MAX_PLAYERS];
    GetNativeArray(1, requested, sizeof requested);

    int numClients = GetNativeCell(2);
    if (numClients < 0 || numClients > sizeof requested) {
        ThrowNativeError(SP_ERROR_PARAM, "GB_ScrambleTeams client count must be between 0 and %d",
                         SCRAMBLE_MAX_PLAYERS);
        return 0;
    }

    Function callback = GetNativeFunction(3);
    int      maxExact = numParams >= 4 ? GetNativeCell(4) : 32;

    int none[SCRAMBLE_MAX_PLAYERS];
    startScramble(requested, numClients, callback, maxExact, none, 0, none, 0, PREMATCH_MANUAL);

    return 0;
}

/**
 * Shared async balance request used by both the public native and the
 * automatic pre-match check. Current team memberships are only sent when the
 * caller supplies both teams, which is what makes the backend include the
 * pre-match rating gap in its response.
 */
void startScramble(const int[] requested, int numClients, Function callback, int maxExact, const int[] currentRed,
                   int currentRedCount, const int[] currentBlu, int currentBluCount, int mode) {
    int        clients[SCRAMBLE_MAX_PLAYERS];
    int        userIds[SCRAMBLE_MAX_PLAYERS];
    char       authIds[SCRAMBLE_MAX_PLAYERS][32];
    JSON_Array steamIds = new JSON_Array();
    int        count    = 0;

    for (int idx = 0; idx < numClients; idx++) {
        int client = requested[idx];
        // isValidClient filters out bots, SourceTV, replay clients and anyone
        // not currently in game.
        if (!isValidClient(client)) {
            continue;
        }

        char authId[32];
        if (!GetClientAuthId(client, AuthId_SteamID64, authId, sizeof authId)) {
            continue;
        }

        bool duplicate = false;
        for (int other = 0; other < count; other++) {
            if (strcmp(authIds[other], authId) == 0) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) {
            continue;
        }

        clients[count] = client;
        userIds[count] = GetClientUserId(client);
        strcopy(authIds[count], sizeof authIds[], authId);
        steamIds.PushString(authId);
        count++;
    }

    bool prematch = currentRedCount > 0 && currentBluCount > 0;

    // The callback and the pre-match mode are stored in a typed data pack so
    // they survive the async HTTP round-trip.
    Handle context = CreateDataPack();
    WritePackFunction(context, callback);
    WritePackCell(context, count);
    for (int idx = 0; idx < count; idx++) {
        WritePackCell(context, userIds[idx]);
        WritePackString(context, authIds[idx]);
    }
    WritePackCell(context, mode);

    if (count == 0) {
        finishScramble(context, false, "No valid players were supplied for the scramble");
        delete steamIds;
        return;
    }

    if (gToken[0] == '\0') {
        finishScramble(context, false, "Server is not authenticated with gbans yet");
        authenticateServer();
        delete steamIds;
        return;
    }

    JSON_Object body = new JSON_Object();
    body.SetObject("steamIds", view_as<JSON_Object>(steamIds));
    body.SetInt("maxExact", maxExact);

    if (prematch) {
        JSON_Array redIds = new JSON_Array();
        JSON_Array bluIds = new JSON_Array();
        addTeamSteamIDs(redIds, clients, authIds, count, currentRed, currentRedCount);
        addTeamSteamIDs(bluIds, clients, authIds, count, currentBlu, currentBluCount);
        body.SetObject("redSteamIds", view_as<JSON_Object>(redIds));
        body.SetObject("bluSteamIds", view_as<JSON_Object>(bluIds));
    }

    if (!postHTTPRequest("/connect/sourcemod.v1.PluginService/SMBalanceTeams", body, onBalanceTeamsResp, context)) {
        finishScramble(context, false, "Failed to contact the gbans backend");
    }
}

void addTeamSteamIDs(JSON_Array ids, const int[] clients, const char[][] authIds, int count, const int[] teamClients,
                     int teamCount) {
    for (int idx = 0; idx < teamCount; idx++) {
        for (int other = 0; other < count; other++) {
            if (clients[other] == teamClients[idx]) {
                ids.PushString(authIds[other]);
                break;
            }
        }
    }
}

void onBalanceTeamsResp(Handle request, bool failure, bool successful, EHTTPStatusCode status, any value, any unused) {
    Handle context = view_as<Handle>(value);

    char error[256] = "";
    if (failure || status != k_EHTTPStatusCode200OK) {
        if (status == k_EHTTPStatusCode401Unauthorized) {
            authenticateServer();
            strcopy(error, sizeof error, "Server authentication expired, please try again");
        } else {
            PrintRPCError(request, failure, status);
            strcopy(error, sizeof error, "Backend rejected the scramble request");
        }

        finishScramble(context, false, error);
        delete request;
        return;
    }

    JSON_Object data = GetResponseJSON(request);
    if (data == null) {
        finishScramble(context, false, "Invalid response from backend");
        delete request;
        return;
    }

    int mode = prematchMode(context);
    if (mode != PREMATCH_MANUAL) {
        float gap = data.GetFloat("currentImbalance", -1.0);
        if (gap < 0.0) {
            finishScramble(context, false, "Backend did not return a current team imbalance");
            json_cleanup_and_delete(data);
            delete request;

            return;
        }

        gPrematchGap = gap;
        if (gap < GetConVarFloat(gb_prematch_scramble_gap)) {
            if (GetConVarBool(gb_debug_scramble)) {
                LogMessage("[GB Prematch] Gap %.2f below threshold %.2f, leaving teams unchanged", gap,
                           GetConVarFloat(gb_prematch_scramble_gap));
            }

            gPrematchCheckPending = false;
            json_cleanup_and_delete(data);
            delete context;
            delete request;

            return;
        }

        if (mode == PREMATCH_SUGGEST) {
            printPrematchNotice(false, 0, 0);
            gPrematchCheckPending = false;
            json_cleanup_and_delete(data);
            delete context;
            delete request;

            return;
        }
    }

    int redClients[SCRAMBLE_MAX_PLAYERS];
    int bluClients[SCRAMBLE_MAX_PLAYERS];
    int waitingClients[SCRAMBLE_MAX_PLAYERS];
    int redCount     = collectTeamClients(context, data, "redSteamIds", redClients, sizeof redClients);
    int bluCount     = collectTeamClients(context, data, "bluSteamIds", bluClients, sizeof bluClients);
    int waitingCount = collectTeamClients(context, data, "waitingSteamIds", waitingClients, sizeof waitingClients);

    float redMu[SCRAMBLE_MAX_PLAYERS];
    float bluMu[SCRAMBLE_MAX_PLAYERS];
    float waitingMu[SCRAMBLE_MAX_PLAYERS];
    collectTeamRatings(data, "redMu", redMu, sizeof redMu);
    collectTeamRatings(data, "bluMu", bluMu, sizeof bluMu);
    collectTeamRatings(data, "waitingMu", waitingMu, sizeof waitingMu);

    debugPrintScrambleResult(true, redClients, redCount, bluClients, bluCount, waitingClients, waitingCount, redMu,
                             bluMu, waitingMu, error);

    for (int idx = 0; idx < redCount; idx++) {
        applyScrambleTeam(redClients[idx], SCRAMBLE_TEAM_RED);
    }
    for (int idx = 0; idx < bluCount; idx++) {
        applyScrambleTeam(bluClients[idx], SCRAMBLE_TEAM_BLU);
    }
    for (int idx = 0; idx < waitingCount; idx++) {
        applyScrambleTeam(waitingClients[idx], SCRAMBLE_TEAM_SPEC);
    }

    resetScrambleContext(context);
    Function callback = ReadPackFunction(context);
    invokeScrambleCallback(callback, true, redClients, redCount, bluClients, bluCount, waitingClients, waitingCount,
                           error);

    json_cleanup_and_delete(data);
    delete context;
    delete request;
}

/**
 * Reads the per-player mu values that are index-aligned with a team's SteamID
 * list in the response. Missing values are stored as -1 so they can be shown
 * as unavailable in the debug table.
 */
void collectTeamRatings(JSON_Object data, const char[] field, float[] ratings, int maxRatings) {
    JSON_Array values = view_as<JSON_Array>(data.GetObject(field));
    if (values == null) {
        return;
    }

    int count = 0;
    for (int idx = 0; idx < values.Length && count < maxRatings; idx++) {
        ratings[count++] = values.GetFloat(idx, -1.0);
    }
}

/**
 * Resolves the SteamID64s of one response team back to the client user ids
 * collected when the request was made. Disconnected players are skipped.
 */
int collectTeamClients(Handle context, JSON_Object data, const char[] field, int[] clients, int maxClients) {
    JSON_Array ids = view_as<JSON_Array>(data.GetObject(field));
    if (ids == null) {
        return 0;
    }

    rewindScramblePlayers(context);
    int count = ReadPackCell(context);

    int found = 0;
    for (int idx = 0; idx < ids.Length && found < maxClients; idx++) {
        char wanted[32];
        if (!ids.GetString(idx, wanted, sizeof wanted)) {
            continue;
        }

        for (int other = 0; other < count; other++) {
            int  userId = ReadPackCell(context);
            char existing[32];
            ReadPackString(context, existing, sizeof existing);

            if (strcmp(existing, wanted) != 0) {
                continue;
            }

            int client = GetClientOfUserId(userId);
            if (isValidClient(client)) {
                clients[found++] = client;
            }
            break;
        }

        // Restart the player scan for the next SteamID64.
        rewindScramblePlayers(context);
    }

    return found;
}

void resetScrambleContext(Handle context) { ResetPack(context); }

// Rewind to the first player cell, skipping the stored callback.
void rewindScramblePlayers(Handle context) {
    ResetPack(context);
    ReadPackFunction(context);
}

void finishScramble(Handle context, bool success, const char[] error) {
    int   none[SCRAMBLE_MAX_PLAYERS];
    float noMu[SCRAMBLE_MAX_PLAYERS];

    debugPrintScrambleResult(success, none, 0, none, 0, none, 0, noMu, noMu, noMu, error);

    resetScrambleContext(context);
    Function callback = ReadPackFunction(context);
    invokeScrambleCallback(callback, success, none, 0, none, 0, none, 0, error);
    delete context;
}

void debugPrintScrambleResult(bool success, const int[] redClients, int redCount, const int[] bluClients, int bluCount,
                              const int[] waitingClients, int waitingCount, const float[] redMu, const float[] bluMu,
                              const float[] waitingMu, const char[] error) {
    if (!GetConVarBool(gb_debug_scramble)) {
        return;
    }

    if (!success || error[0] != '\0') {
        LogMessage("[GB Scramble] Failed: %s", error);
        return;
    }

    char redAvg[16];
    char bluAvg[16];
    char waitingAvg[16];
    formatRating(redAvg, sizeof redAvg, debugTeamAverage(redMu, redCount));
    formatRating(bluAvg, sizeof bluAvg, debugTeamAverage(bluMu, bluCount));
    formatRating(waitingAvg, sizeof waitingAvg, debugTeamAverage(waitingMu, waitingCount));

    LogMessage("[GB Scramble] Balanced teams (red=%d blu=%d waiting=%d, avg mu: red=%s blu=%s waiting=%s)", redCount,
               bluCount, waitingCount, redAvg, bluAvg, waitingAvg);
    LogMessage("[GB Scramble]   %-8s %2s %-24s %10s %-17s %s", "TEAM", "#", "NAME", "USERID", "STEAMID64", "MU");
    debugPrintScrambleTeam("RED", redClients, redCount, redMu);
    debugPrintScrambleTeam("BLU", bluClients, bluCount, bluMu);
    debugPrintScrambleTeam("WAITING", waitingClients, waitingCount, waitingMu);
}

void debugPrintScrambleTeam(const char[] team, const int[] clients, int count, const float[] ratings) {
    char name[64];
    char authId[32];
    char rating[16];
    char line[192];

    for (int idx = 0; idx < count; idx++) {
        int client = clients[idx];
        if (!isValidClient(client)) {
            continue;
        }

        if (!GetClientName(client, name, sizeof name)) {
            strcopy(name, sizeof name, "unknown");
        }
        if (name[24] != '\0') {
            name[24] = '\0';
        }

        if (!GetClientAuthId(client, AuthId_SteamID64, authId, sizeof authId)) {
            strcopy(authId, sizeof authId, "n/a");
        }

        formatRating(rating, sizeof rating, ratings[idx]);
        Format(line, sizeof line, "[GB Scramble]   %-8s %2d %-24s %10d %-17s %s", team, idx + 1, name,
               GetClientUserId(client), authId, rating);
        LogMessage("%s", line);
    }
}

float debugTeamAverage(const float[] ratings, int count) {
    float total = 0.0;
    int   found = 0;

    for (int idx = 0; idx < count; idx++) {
        if (ratings[idx] >= 0.0) {
            total += ratings[idx];
            found++;
        }
    }

    return found > 0 ? total / float(found) : -1.0;
}

void formatRating(char[] buffer, int maxLen, float value) {
    if (value < 0.0) {
        strcopy(buffer, maxLen, "n/a");
    } else {
        Format(buffer, maxLen, "%.1f", value);
    }
}

void applyScrambleTeam(int client, int team) {
    if (!isValidClient(client)) {
        return;
    }

    if (GetClientTeam(client) != team) {
        ChangeClientTeam(client, team);
    }

    // Force a respawn so living players actually spawn with their new team.
    if (IsPlayerAlive(client)) {
        ForcePlayerSuicide(client);
    }
}

void invokeScrambleCallback(Function callback, bool success, const int[] redClients, int redCount,
                            const int[] bluClients, int bluCount, const int[] waitingClients, int waitingCount,
                            const char[] error) {
    Call_StartFunction(INVALID_HANDLE, callback);
    Call_PushCell(success);
    Call_PushArray(redClients, SCRAMBLE_MAX_PLAYERS);
    Call_PushCell(redCount);
    Call_PushArray(bluClients, SCRAMBLE_MAX_PLAYERS);
    Call_PushCell(bluCount);
    Call_PushArray(waitingClients, SCRAMBLE_MAX_PLAYERS);
    Call_PushCell(waitingCount);
    Call_PushString(error);
    Call_Finish();
}

/**
 * Check the current teams once, on the first live round of the map. Warmup
 * rounds are skipped so the check happens as close to match start as possible
 * without disrupting the warmup itself.
 */
public
void onPrematchRoundStart(Event event, const char[] name, bool dontBroadcast) {
    bool scramble = GetConVarBool(gb_prematch_scramble);
    bool suggest  = GetConVarBool(gb_prematch_scramble_suggest);
    if ((!scramble && !suggest) || gPrematchChecked || gPrematchCheckPending || isWarmupPeriod()) {
        return;
    }

    gPrematchChecked = true;

    int allClients[SCRAMBLE_MAX_PLAYERS];
    int redClients[SCRAMBLE_MAX_PLAYERS];
    int bluClients[SCRAMBLE_MAX_PLAYERS];
    int redCount = 0;
    int bluCount = 0;
    int count    = 0;

    for (int client = 1; client <= MaxClients; client++) {
        if (!isValidClient(client)) {
            continue;
        }

        char authId[32];
        if (!GetClientAuthId(client, AuthId_SteamID64, authId, sizeof authId)) {
            continue;
        }

        allClients[count++] = client;

        switch (GetClientTeam(client)) {
        case SCRAMBLE_TEAM_RED: {
            redClients[redCount++] = client;
        }
        case SCRAMBLE_TEAM_BLU: {
            bluClients[bluCount++] = client;
        }
        }
    }

    if (count < GetConVarInt(gb_prematch_scramble_minplayers) || redCount == 0 || bluCount == 0) {
        return;
    }

    if (gToken[0] == '\0') {
        authenticateServer();

        return;
    }

    gPrematchCheckPending = true;
    int mode              = scramble ? PREMATCH_SCRAMBLE : PREMATCH_SUGGEST;
    startScramble(allClients, count, onPrematchScrambled, 32, redClients, redCount, bluClients, bluCount, mode);
}

bool isWarmupPeriod() {
    // Older or custom mods may not expose the prop; treat those as live so the
    // check still runs on the first teamplay_round_start.
    if (FindSendPropInfo("CTeamplayRoundBasedRules", "m_bWarmupPeriod") <= 0) {
        return false;
    }

    return view_as<bool>(GameRules_GetProp("m_bWarmupPeriod", 1));
}

int prematchMode(Handle context) {
    ResetPack(context);
    ReadPackFunction(context);

    int count = ReadPackCell(context);
    for (int idx = 0; idx < count; idx++) {
        ReadPackCell(context);

        char authId[32];
        ReadPackString(context, authId, sizeof authId);
    }

    return ReadPackCell(context);
}

void onPrematchScrambled(bool success, const int[] redClients, int redCount, const int[] bluClients, int bluCount,
                         const int[] waitingClients, int waitingCount, const char[] error) {
    gPrematchCheckPending = false;

    if (!success) {
        LogMessage("[GB Prematch] Balance check failed: %s", error);

        return;
    }

    printPrematchNotice(true, redCount, bluCount);
}

void printPrematchNotice(bool scrambled, int redCount, int bluCount) {
    float threshold = GetConVarFloat(gb_prematch_scramble_gap);
    char  message[192];

    if (scrambled) {
        Format(message, sizeof message, "[GB] Imbalanced teams detected (gap %.1f > %.1f) - teams rebalanced (%d v %d)",
               gPrematchGap, threshold, redCount, bluCount);
    } else {
        Format(message, sizeof message, "[GB] Imbalanced teams detected (gap %.1f > %.1f) - consider scrambling",
               gPrematchGap, threshold);
    }

    PrintToChatAll("%s", message);
    LogMessage("[GB Prematch] %s", message);
}

/**
 * Admin command: report the current team imbalance without scrambling. Runs
 * the backend's balance check against current RED/BLU memberships and replies
 * only to the requesting admin.
 */
public
Action onCmdBalance(int clientId, int argc) {
    startBalanceReport(clientId);

    return Plugin_Handled;
}

void startBalanceReport(int clientId) {
    int redCount = 0;
    int bluCount = 0;

    JSON_Array steamIds = new JSON_Array();
    JSON_Array redIds   = new JSON_Array();
    JSON_Array bluIds   = new JSON_Array();

    for (int client = 1; client <= MaxClients; client++) {
        if (!isValidClient(client)) {
            continue;
        }

        char authId[32];
        if (!GetClientAuthId(client, AuthId_SteamID64, authId, sizeof authId)) {
            continue;
        }

        int team = GetClientTeam(client);
        if (team != SCRAMBLE_TEAM_RED && team != SCRAMBLE_TEAM_BLU) {
            continue;
        }

        steamIds.PushString(authId);
        if (team == SCRAMBLE_TEAM_RED) {
            redIds.PushString(authId);
            redCount++;
        } else {
            bluIds.PushString(authId);
            bluCount++;
        }
    }

    if (redCount == 0 || bluCount == 0) {
        reply(clientId, "[GB] Need at least one real player on each team to measure current balance");
        delete steamIds;
        delete redIds;
        delete bluIds;

        return;
    }

    JSON_Object body = new JSON_Object();
    body.SetObject("steamIds", view_as<JSON_Object>(steamIds));
    body.SetInt("maxExact", 32);
    body.SetObject("redSteamIds", view_as<JSON_Object>(redIds));
    body.SetObject("bluSteamIds", view_as<JSON_Object>(bluIds));

    Handle context = CreateDataPack();
    WritePackCell(context, clientId);

    if (!postHTTPRequest("/connect/sourcemod.v1.PluginService/SMBalanceTeams", body, onBalanceReportResp, context)) {
        reply(clientId, "[GB] Failed to contact the gbans backend");
        delete context;
    }
}

void onBalanceReportResp(Handle request, bool failure, bool successful, EHTTPStatusCode status, any value, any unused) {
    Handle context = view_as<Handle>(value);
    ResetPack(context);
    int clientId = ReadPackCell(context);

    if (failure || status != k_EHTTPStatusCode200OK) {
        PrintRPCError(request, failure, status);
        reply(clientId, "[GB] Backend rejected the balance check");
        delete context;
        delete request;

        return;
    }

    JSON_Object data = GetResponseJSON(request);
    if (data == null) {
        reply(clientId, "[GB] Invalid response from backend");
        delete context;
        delete request;

        return;
    }

    float gap       = data.GetFloat("currentImbalance", -1.0);
    float threshold = GetConVarFloat(gb_prematch_scramble_gap);

    if (gap < 0.0) {
        reply(clientId, "[GB] Backend did not return a current team imbalance");
    } else {
        char gapStr[16];
        char thresholdStr[16];
        formatRating(gapStr, sizeof gapStr, gap);
        formatRating(thresholdStr, sizeof thresholdStr, threshold);

        char message[192];
        Format(message, sizeof message, "[GB] Current team balance: imbalance %s mu (scramble threshold %s, %s)",
               gapStr, thresholdStr, gap >= threshold ? "scramble would trigger" : "within tolerance");
        reply(clientId, message);
    }

    json_cleanup_and_delete(data);
    delete context;
    delete request;
}
