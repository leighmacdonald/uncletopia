// a2scache_invalidate.sp — tell the local a2scache daemon to re-warm its
// A2S cache when server state changes.
//
// Requires: SourceMod 1.10+ and the SteamWorks extension (HTTP natives).
//
// Install:
//   1. Compile to addons/sourcemod/plugins/a2scache_invalidate.smx
//   2. Ensure addons/sourcemod/extensions/SteamWorks.ext.so is loaded
//   3. On the daemon host, set [control] listen = "127.0.0.1:27299" in
//      a2scache.toml (that is already the default). The endpoint is
//      loopback-only and needs no authentication.
//   4. If the daemon runs on another port, set the ConVar
//      `a2scache_control_port` (or let AutoExecConfig create the cfg).
//
// The plugin sends only the game port (from `hostport`) and a reason string.
// No player IPs are transmitted; the daemon refetches INFO and PLAYER from
// the backend itself. All events have the same effect: an immediate refresh
// of that backend's cached entry. The daemon debounces by 200 ms so the
// server's A2S state has caught up with the join/leave/map change.

#include <sourcemod>
#include <SteamWorks>

#pragma semicolon 1
#pragma newdecls required

public Plugin myinfo =
{
	name = "a2scache cache invalidator",
	author = "ebpf-query-cache",
	description = "Signals a local a2scache daemon to refresh A2S_INFO/A2S_PLAYER on player and map changes",
	version = "1.0.0",
	url = "https://github.com/leighmacdonald/ebpf-query-cache"
};

#define CONTROL_HOST "127.0.0.1"

ConVar g_cvControlPort;

public void OnPluginStart()
{
	g_cvControlPort = CreateConVar(
		"a2scache_control_port", "27299",
		"TCP port of the local a2scache plugin control endpoint",
		_, true, 1.0, true, 65535.0);

	AutoExecConfig(true, "a2scache_invalidate");
}

// A player actually entering the game is the point at which the server's
// A2S_PLAYER roster (and the INFO player count) changes.
public void OnClientPutInServer(int client)
{
	if (!IsFakeClient(client))
	{
		Notify("join");
	}
}

public void OnClientDisconnect(int client)
{
	if (!IsFakeClient(client))
	{
		Notify("leave");
	}
}

public void OnMapStart()
{
	// Cached INFO carries the map name, and the player list resets.
	Notify("map");
}

static void Notify(const char[] reason)
{
	ConVar hostport = FindConVar("hostport");
	if (hostport == null)
	{
		LogError("a2scache: `hostport` convar not found; cannot signal the daemon");
		return;
	}

	char url[192];
	Format(url, sizeof(url), "http://%s:%d/event", CONTROL_HOST, g_cvControlPort.IntValue);

	Handle request = SteamWorks_CreateHTTPRequest(k_EHTTPMethodPOST, url);
	if (request == null)
	{
		LogError("a2scache: could not create HTTP request for %s", url);
		return;
	}

	char port[8], why[16];
	IntToString(hostport.IntValue, port, sizeof(port));
	strcopy(why, sizeof(why), reason);

	SteamWorks_SetHTTPRequestGetOrPostParameter(request, "port", port);
	SteamWorks_SetHTTPRequestGetOrPostParameter(request, "reason", why);
	SteamWorks_SetHTTPCallbacks(request, OnHTTPComplete);

	if (!SteamWorks_SendHTTPRequest(request))
	{
		LogError("a2scache: could not send refresh event (%s) to %s", reason, url);
		CloseHandle(request);
	}
}

public void OnHTTPComplete(Handle request, bool failure, bool successful, EHTTPStatusCode status)
{
	CloseHandle(request);
	if (failure || !successful)
	{
		LogError("a2scache: refresh event failed (status %d)", view_as<int>(status));
	}
}
