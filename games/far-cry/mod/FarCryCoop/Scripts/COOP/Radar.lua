-- FarCryCoop: the radar in co-op (owner's playtest 2026-11-24, docs/ideas.md): the other players are
-- always on it, in a colour of their own, and an enemy any player tagged with the binoculars is on
-- everyone's.
-- The stock Hud:DrawRadar (GUI/HudCommon.lua) takes everyone Game:GetPlayerEntitiesInRadius gives;
-- in a multiplayer game with no teams (ours) it keeps only those with bShowOnRadar set, which the
-- binoculars' motion tracker (Default/Hud/MoTrackLayer.lua) sets on the machine of the one who
-- looked. While the stock HUD draws (COOP ClientStuff CoopHookHud), Game.GetPlayerEntitiesInRadius
-- is swapped for one that sets it on the other players and on the tagged enemies, and the Hud's
-- SetPlayerColor gives the other players their colour. Nothing stays swapped outside COOP's HUD.
-- A tag: the tracker marks its entry bSndPlayed when it sets bShowOnRadar; we tell the server
-- ("RTAG <id>"), it tells everyone (COOP gamerules CoopRadarTag) and a joining player (CoopHudSync).
-- Loaded by COOP ClientStuff.
COOP_RADAR_MATE = {r = 0.35, g = 0.65, b = 1} -- the other players' colour (yours is 0, 0.9, 0.8)
-- the radar's candidates (the table Game:GetPlayerEntitiesInRadius filled): the other players and
-- the tagged enemies shown
function CoopRadarFill(t)
	if (type(t) ~= "table" or not CoopRadarIsCoop()) then return; end
	local r = max(tonumber(getglobal("g_RadarRange")) or 200, 10); -- CXGame::DrawRadar: 10 at least
	local me = _localplayer and new(_localplayer:GetPos()); -- a copy: GetPos tables are shared
	for i, P in t do
		local e = (type(P) == "table") and P.pEntity;
		if (type(e) == "table") then
			if (e.classname == "Player" and not e.ai and e ~= _localplayer) then
				-- farther than the radar shows: our arrow (CoopRadarArrows), not CryGame's small dot on the rim
				-- across, as CXGame::DrawRadar measures (fDistance2 is in 3D: one above would get neither)
				local q, d2 = me and e:GetPos(), 0;
				if (q) then d2 = (q.x - me.x) * (q.x - me.x) + (q.y - me.y) * (q.y - me.y); end
				if (d2 > r * r) then e.bShowOnRadar = nil; else e.bShowOnRadar = 1; end
				e.COOP_Mate = 1;
			elseif (e.COOP_Tag) then
				e.bShowOnRadar = 1; -- again, if anything reset it
			end
		end
	end
end
-- this game is COOP's: its ClientStuff (made anew for each game type) has our RTAG. A safeguard:
-- the other players on the radar must never get into another game type (hard rule 3).
function CoopRadarIsCoop()
	return ClientStuff and ClientStuff.ServerCommandTable and ClientStuff.ServerCommandTable["RTAG"];
end
-- (self, pos, radius, table[, mask])
function CoopRadarPlayers(...)
	local r = call(COOP_RadarStockPlayers, arg);
	CoopRadarFill(arg[4]);
	return r;
end
-- the Hud's SetPlayerColor (self, player, r, g, b, a): the other players in their colour
function CoopRadarColor(stock, self, P, r, g, b, a)
	local e = type(P) == "table" and P.pEntity;
	if (type(e) == "table" and e.COOP_Mate and e ~= _localplayer) then
		r, g, b = COOP_RADAR_MATE.r, COOP_RADAR_MATE.g, COOP_RADAR_MATE.b;
	end
	return stock(self, P, r, g, b, a);
end
-- stock: the stock Hud.OnUpdate, run with the swaps
function CoopRadarDraw(hud, stock)
	if (COOP_RadarStockPlayers or not Game or not Game.GetPlayerEntitiesInRadius) then
		return stock(hud); -- already swapped (a wrapper inside a wrapper)
	end
	-- once per Hud (made anew with each map), and again if its SetPlayerColor was set anew
	if (hud.SetPlayerColor ~= hud.COOP_RadarColor) then
		hud.COOP_RadarStock = hud.SetPlayerColor;
		hud.COOP_RadarColor = function(self, P, r, g, b, a) return CoopRadarColor(%hud.COOP_RadarStock, self, P, r, g, b, a); end
		if (hud.COOP_RadarStock) then hud.SetPlayerColor = hud.COOP_RadarColor; end
	end
	COOP_RadarStockPlayers = Game.GetPlayerEntitiesInRadius;
	Game.GetPlayerEntitiesInRadius = CoopRadarPlayers;
	COOP_RadarBox = nil; -- Game.DrawRadar's box, if the radar is drawn this frame (HudWide.lua)
	-- failed only if the call gives nothing back: the handler is also called for errors inside it
	-- the engine caught itself (it stands in for _ERRORMESSAGE while the call runs)
	local ok = call(function(h, f) f(h); return 1; end, {hud, stock}, "x", CoopRadarError);
	Game.GetPlayerEntitiesInRadius = COOP_RadarStockPlayers;
	COOP_RadarStockPlayers = nil;
	if (not ok) then CoopRadarError("the stock HUD failed"); end
	call(CoopRadarTagsSeen, {}, "x", CoopRadarError);
	call(CoopRadarArrows, {}, "x", CoopRadarError);
end
function CoopRadarError(msg)
	if (COOP_RadarErr) then return; end
	COOP_RadarErr = 1;
	System:LogAlways("coop: radar error: "..tostring(msg));
end
-- the tracker's entries that have just been tagged here: to the server
function CoopRadarTagsSeen()
	local cur = MoTrackLayer and MoTrackLayer.CurrEntities;
	if (type(cur) ~= "table") then return; end
	for i, t in cur do
		if (type(t) == "table" and t.bSndPlayed and t.id) then
			local e = System:GetEntity(t.id);
			if (e and e.bShowOnRadar and not e.COOP_Tag and not e.COOP_TagSent) then
				e.COOP_TagSent = 1;
				if (Game:IsServer()) then
					if (CoopRadarTag) then CoopRadarTag(e.id, 1); end
				else
					Client:SendCommand("RTAG "..e.id);
				end
			end
		end
	end
end
-- RTAG <id> ...: enemies tagged for everyone (COOP gamerules CoopRadarTag)
ClientStuff.ServerCommandTable["RTAG"] = function(String, tk)
	for i = 2, getn(tk) do
		local e = System:GetEntity(tonumber(tk[i]) or 0);
		if (e) then
			e.COOP_Tag = 1;
			e.bShowOnRadar = 1;
		end
	end
end
-- A player farther off than the radar shows: an arrow toward them on the radar's rim (owner,
-- 2026-11-29), as the objective has one; inside the objective's (CXGame::DrawRadar draws that one
-- 52 out from the centre, 10 big), so the two never cover each other. Lua cannot turn an image:
-- drawn with lines, as the crosshair is. The radar's box is what Game.DrawRadar got this frame
-- (COOP HudWide.lua's recorder, after the lift); none, no arrows (radar hidden or blinking).
COOP_RADAR_ARROW = {tip = 46, base = 37, half = 5} -- out from the centre, in the HUD's 800x600 screen
COOP_RadarMates = {}
-- the other players, looked up once a second
function CoopRadarMateList()
	if (COOP_RadarMatesAt and _time >= COOP_RadarMatesAt and _time - COOP_RadarMatesAt < 1) then return COOP_RadarMates; end
	COOP_RadarMatesAt = _time;
	local l, k = {}, 0; -- by index: tinsert would add a field n, a number in the loops over it
	for i, e in System:GetEntities() do
		if (e.classname == "Player" and not e.ai and e ~= _localplayer) then k = k + 1; l[k] = e; end
	end
	COOP_RadarMates = l;
	return l;
end
-- the direction to world point (x, y) on the radar: (right, down), as CXGame::DrawRadar turns it
-- (scaled, turned by -the player's yaw, x mirrored); nil when closer than d0
function CoopRadarDir(me, x, y, d0)
	local p = me:GetPos();
	local dx, dy = x - p.x, y - p.y;
	local d = sqrt(dx * dx + dy * dy);
	if (d <= (d0 or 0.01)) then return; end
	local a = -me:GetAngles().z * 3.14159265 / 180; -- sin/cos take radians here
	local c, s = cos(a), sin(a);
	return -(dx * c - dy * s) / d, (dx * s + dy * c) / d;
end
function CoopRadarArrows()
	local box, me = COOP_RadarBox, _localplayer;
	COOP_RadarArrowsDrawn = {};
	if (not box or not me or not CoopRadarIsCoop()) then return; end
	local W, H = tonumber(getglobal("r_Width")), tonumber(getglobal("r_Height"));
	if (not W or not H or H <= 0) then return; end
	-- the radar's centre and how a unit out from it maps across and down: CXGame::DrawRadar keeps it
	-- round with fScaleY = W / H * 0.75; narrowed by the ASI (HudWide.lua, k): x / k, fScaleY 1
	local cx, cy = box[1] + box[3] * 0.5, box[2] + box[4] * 0.5;
	local fx, fy = 1, W / H * 0.75;
	if (COOP_RadarBoxK) then cx, fx, fy = cx / COOP_RadarBoxK, 1 / COOP_RadarBoxK, 1; end
	local range = max(tonumber(getglobal("g_RadarRange")) or 200, 10); -- CXGame::DrawRadar: 10 at least
	-- faded as CryGame fades its icons: the colour times hud_fadeamount
	local fade = tonumber(getglobal("hud_fadeamount")) or 1;
	local lines = max(ceil(10 * W / 800) + 1, 9); -- a line per pixel across the base: no gaps
	for i, e in CoopRadarMateList() do
		if (System:GetEntity(e.id) == e and e.cnt and (e.cnt.health or 0) > 0) then
			local q = e:GetPos();
			local ux, uy = CoopRadarDir(me, q.x, q.y, range);
			if (ux) then
				CoopRadarArrow(cx, cy, fx, fy, ux, uy, COOP_RADAR_MATE.r * fade, COOP_RADAR_MATE.g * fade, COOP_RADAR_MATE.b * fade, lines);
				COOP_RadarArrowsDrawn[e.id] = {ux, uy}; -- for the harness (tests/radar-arrows.txt)
			end
		end
	end
end
-- a filled triangle, its tip out along (ux, uy)
function CoopRadarArrow(cx, cy, fx, fy, ux, uy, r, g, b, lines)
	local A = COOP_RADAR_ARROW;
	local tx, ty = cx + ux * A.tip * fx, cy + uy * A.tip * fy;
	local bx, by = ux * A.base, uy * A.base;
	local nx, ny = -uy * A.half, ux * A.half;
	for k = 0, lines - 1 do
		local f = 2 * k / (lines - 1) - 1;
		System:Draw2DLine(tx, ty, cx + (bx + nx * f) * fx, cy + (by + ny * f) * fy, r, g, b, 1);
	end
end
