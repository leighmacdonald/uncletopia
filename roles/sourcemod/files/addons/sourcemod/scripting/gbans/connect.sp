#pragma semicolon 1
#pragma tabsize 4
#pragma newdecls required

#include <connect>

#define NET_CHAN_LIMIT_DISABLED 0

/**
 * Disable the channel rate limit before hibernation so the first player can
 * complete the slow cold-start handshake without being dropped. A negative
 * gb_net_chan_limit_active disables this behaviour entirely.
 */
public
void OnServerEnterHibernation() {
    if (GetConVarInt(gb_net_chan_limit_active) < 0) {
        return;
    }

    ConVar limit = FindConVar("net_chan_limit_msec");
    if (limit == null) {
        return;
    }

    SetConVarInt(limit, NET_CHAN_LIMIT_DISABLED);
    LogMessage("Server entering hibernation, net_chan_limit_msec disabled for cold start");
}

/**
 * Once a real player is fully in the server the cold start is over, so put the
 * normal channel rate limit back in place.
 */
public
void OnClientPutInServer(int client) {
    int activeLimit = GetConVarInt(gb_net_chan_limit_active);
    if (activeLimit < 0 || !isValidClient(client)) {
        return;
    }

    ConVar limit = FindConVar("net_chan_limit_msec");
    if (limit == null || GetConVarInt(limit) == activeLimit) {
        return;
    }

    SetConVarInt(limit, activeLimit);
    LogMessage("Restored net_chan_limit_msec to %d after client %d connected", activeLimit, client);
}

public
Action Event_PlayerConnect(Event event, const char[] name, bool dontBroadcast) {
    event.BroadcastDisabled = GetConVarBool(gb_hide_connections);
    return Plugin_Continue;
}

public
Action Event_PlayerDisconnect(Event event, const char[] name, bool dontBroadcast) {
    event.BroadcastDisabled = GetConVarBool(gb_hide_connections);
    return Plugin_Continue;
}

/**
 * Reject connections that did not complete Steam authentication. The Connect
 * extension validates the auth ticket before firing this forward, and passes
 * the verified id as STEAM_<universe>:<instance>:<accountid>. Bots and SourceTV
 * are created server-side and never reach this forward.
 */
public
bool OnClientPreConnectEx(const char[] name, char password[255], const char[] ip, const char[] steamID,
                          char rejectReason[255]) {
    if (hasValidSteamAuth(steamID)) {
        return true;
    }

    LogMessage("Rejected connection from %s (%s): invalid Steam auth '%s'", name, ip, steamID);
    strcopy(rejectReason, 255, "Steam authentication is required to join this server");

    return false;
}

bool hasValidSteamAuth(const char[] steamID) {
    int length = strlen(steamID);
    if (length < 11 || strncmp(steamID, "STEAM_", 6) != 0 || steamID[6] < '0' || steamID[6] > '1') {
        return false;
    }

    int firstColon  = -1;
    int secondColon = -1;
    for (int idx = 6; idx < length; idx++) {
        if (steamID[idx] != ':') {
            continue;
        }

        if (firstColon < 0) {
            firstColon = idx;
        } else if (secondColon < 0) {
            secondColon = idx;
        } else {
            return false;
        }
    }

    if (firstColon < 0 || secondColon <= firstColon + 1 || secondColon >= length - 1) {
        return false;
    }

    if (steamID[firstColon + 1] < '0' || steamID[firstColon + 1] > '1') {
        return false;
    }

    char accountID[16];
    int  count = 0;
    for (int idx = secondColon + 1; idx < length && count < sizeof accountID - 1; idx++, count++) {
        accountID[count] = steamID[idx];
    }
    accountID[count] = '\0';

    if (count != length - secondColon - 1) {
        return false;
    }

    for (int idx = 0; idx < count; idx++) {
        if (accountID[idx] < '0' || accountID[idx] > '9') {
            return false;
        }
    }

    return StringToInt(accountID) > 0;
}
