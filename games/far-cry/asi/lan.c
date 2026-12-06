// ---- LAN search on every network (included by FarCryCoopNet.c after steam.c) ----
// The engine finds LAN games by multicast: a client sends "status" to 234.5.6.7:5678 (Game:
// RefreshServerList), a server listens on that group and answers by unicast. Both use one network
// interface: the server joins the group with INADDR_ANY (Windows picks one), the client's query
// leaves by the default one. With a VPN, ZeroTier, Radmin VPN or a second adapter the query and
// the group can be on different networks: nothing is found, while joining by IP works (owner's
// playtest 2026-11-20, docs/specs/playtest-2026-11-20.md item 1). CryNetwork.dll's imports of
// setsockopt and sendto (WSOCK32 ordinals 21 and 20) are patched: a server joins the group on
// every IPv4 interface, and a client's query also goes out on each of them, to the group and as
// that subnet's broadcast (the server's socket is bound to 0.0.0.0:5678 and takes those too).
// WinSock 1 option numbers: CryNetwork calls WSOCK32, which takes them.
#define LAN_GROUP 0x070605eaUL // 234.5.6.7, network order
#define LAN_PORT 0x2e16        // 5678, network order
#define WS1_IP_MULTICAST_IF 2
#define WS1_IP_ADD_MEMBERSHIP 5
#define WS_SOL_SOCKET 0xffff
#define WS_SO_BROADCAST 0x20
#define LAN_MAX 16

static int(__stdcall *oLanSetOpt)(SOCKET, int, int, const char *, int);
static int(__stdcall *oLanSendTo)(SOCKET, const char *, int, int, const void *, int);
static DWORD(__stdcall *pIpAddrTable)(void *, DWORD *, BOOL);
typedef struct { DWORD addr, index, mask, bcast, reasm; WORD unused, type; } IpRow; // MIB_IPADDRROW

// this PC's IPv4 addresses and masks (network order), loopback left out
static int lanAddrs(DWORD *addr, DWORD *mask)
{
	static BYTE buf[4 + sizeof(IpRow) * 32];
	DWORD size = sizeof buf, i, n = 0;
	IpRow *r = (IpRow *)(buf + 4);
	if (!pIpAddrTable || pIpAddrTable(buf, &size, 0) != 0)
		return 0;
	for (i = 0; i < *(DWORD *)buf && i < 32 && n < LAN_MAX; i++)
		if (r[i].addr && (r[i].addr & 0xff) != 127) {
			addr[n] = r[i].addr;
			mask[n] = r[i].mask;
			n++;
		}
	return (int)n;
}

static int __stdcall hLanSetOpt(SOCKET s, int level, int opt, const char *val, int len)
{
	int r = oLanSetOpt(s, level, opt, val, len);
	// the server's LAN socket joins the group on "any" interface: join it on each of them too (the
	// one Windows picked answers WSAEADDRINUSE, which is fine)
	if (level == 0 && opt == WS1_IP_ADD_MEMBERSHIP && val && len >= 8 && ((const DWORD *)val)[0] == LAN_GROUP && ((const DWORD *)val)[1] == 0) {
		DWORD a[LAN_MAX], m[LAN_MAX], mr[2];
		int i, n = lanAddrs(a, m), k = 0;
		for (i = 0; i < n; i++) {
			mr[0] = LAN_GROUP;
			mr[1] = a[i];
			if (oLanSetOpt(s, 0, WS1_IP_ADD_MEMBERSHIP, (const char *)mr, 8) == 0)
				k++;
		}
		logf("lan: the LAN search group joined on %d more of %d interfaces", k, n);
	}
	return r;
}

static int __stdcall hLanSendTo(SOCKET s, const char *buf, int len, int flags, const void *to, int tolen)
{
	const Addr *t = (const Addr *)to;
	int r = oLanSendTo(s, buf, len, flags, to, tolen);
	if (t && tolen >= 16 && r > 0)
		voiceGameSent(t->ip, t->port); // voice.c: who we play with by IP
	if (t && tolen >= 16 && t->ip == LAN_GROUP && t->port == LAN_PORT) { // a LAN search
		DWORD a[LAN_MAX], m[LAN_MAX], on = 1, any = 0;
		int i, n = lanAddrs(a, m), sent = 0;
		Addr b = *t;
		oLanSetOpt(s, WS_SOL_SOCKET, WS_SO_BROADCAST, (const char *)&on, 4);
		for (i = 0; i < n; i++) {
			if (oLanSetOpt(s, 0, WS1_IP_MULTICAST_IF, (const char *)&a[i], 4) == 0 && oLanSendTo(s, buf, len, flags, to, tolen) > 0)
				sent++;
			if (m[i] != 0xffffffffUL) { // a /32 network (some VPNs) has no broadcast
				b.ip = (a[i] & m[i]) | ~m[i];
				if (oLanSendTo(s, buf, len, flags, &b, tolen) > 0)
					sent++;
			}
		}
		oLanSetOpt(s, 0, WS1_IP_MULTICAST_IF, (const char *)&any, 4); // back to the default interface
		logf("lan: LAN search sent %d more times on %d interfaces", sent, n);
	}
	return r;
}

// CryNetwork.dll's import table: the entries that hold WSOCK32's setsockopt and sendto
static void lanPatch(void)
{
	BYTE *b = 0, *nt;
	HANDLE ws, ip;
	void *so, *st;
	DWORD imp, old;
	int i, n = 0;
	for (i = 0; i < 600 && !(b = (BYTE *)GetModuleHandleA("CryNetwork.dll")); i++)
		Sleep(100);
	ws = LoadLibraryA("wsock32.dll");
	ip = LoadLibraryA("iphlpapi.dll");
	so = ws ? (void *)GetProcAddress(ws, (const char *)21) : 0;
	st = ws ? (void *)GetProcAddress(ws, (const char *)20) : 0;
	pIpAddrTable = ip ? (DWORD(__stdcall *)(void *, DWORD *, BOOL))GetProcAddress(ip, "GetIpAddrTable") : 0;
	if (!b || !so || !st || !pIpAddrTable) {
		logf("lan: CryNetwork.dll, wsock32 or iphlpapi missing, LAN search on one interface only");
		return;
	}
	oLanSetOpt = (int(__stdcall *)(SOCKET, int, int, const char *, int))so;
	oLanSendTo = (int(__stdcall *)(SOCKET, const char *, int, int, const void *, int))st;
	nt = b + *(DWORD *)(b + 0x3c);
	imp = *(DWORD *)(nt + 0x80); // OptionalHeader.DataDirectory[IMPORT]
	for (; imp && *(DWORD *)(b + imp + 12); imp += 20) { // IMAGE_IMPORT_DESCRIPTOR, till Name 0
		void **slot = (void **)(b + *(DWORD *)(b + imp + 16)); // FirstThunk
		for (; *slot; slot++)
			if (*slot == so || *slot == st) {
				VirtualProtect(slot, 4, 0x04, &old);
				*slot = (*slot == so) ? (void *)hLanSetOpt : (void *)hLanSendTo;
				VirtualProtect(slot, 4, old, &old);
				n++;
			}
	}
	logf("lan: %d CryNetwork imports patched (LAN search on every interface)", n);
}

// "coop_addr" (console): this PC's IPv4 addresses for the host's Esc menu, the ones friends join by
// IP with (owner's playtest 2026-11-20 item 2; MenuScreens/CoopInGame.lua CoopAddr_On). Link-local
// 169.254 (an adapter without DHCP) left out. Runs on the main thread (hExec).
static void lanAddrLine(char *out, int size)
{
	DWORD a[LAN_MAX], m[LAN_MAX];
	int i, k, n, o = 0;
	const char *t;
	if (!pIpAddrTable) {
		HANDLE ip = LoadLibraryA("iphlpapi.dll");
		pIpAddrTable = ip ? (DWORD(__stdcall *)(void *, DWORD *, BOOL))GetProcAddress(ip, "GetIpAddrTable") : 0;
	}
	n = lanAddrs(a, m);
	for (t = "#if CoopAddr_On then CoopAddr_On(\""; *t; t++)
		out[o++] = *t;
	for (i = 0; i < n && o < size - 64; i++) {
		if ((a[i] & 0xffff) == 0xfea9) // 169.254
			continue;
		if (out[o - 1] != '"')
			out[o++] = ' ';
		for (k = 0; k < 4; k++) {
			DWORD b = (a[i] >> (k * 8)) & 0xff;
			if (k)
				out[o++] = '.';
			if (b >= 100)
				out[o++] = (char)('0' + b / 100);
			if (b >= 10)
				out[o++] = (char)('0' + b / 10 % 10);
			out[o++] = (char)('0' + b % 10);
		}
	}
	for (t = "\") end"; *t; t++)
		out[o++] = *t;
	out[o] = 0;
}
