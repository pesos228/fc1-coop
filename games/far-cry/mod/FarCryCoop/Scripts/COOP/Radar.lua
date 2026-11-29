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
	for i, P in t do
		local e = (type(P) == "table") and P.pEntity;
		if (type(e) == "table") then
			if (e.classname == "Player" and not e.ai and e ~= _localplayer) then
				e.bShowOnRadar = 1;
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
	-- failed only if the call gives nothing back: the handler is also called for errors inside it
	-- the engine caught itself (it stands in for _ERRORMESSAGE while the call runs)
	local ok = call(function(h, f) f(h); return 1; end, {hud, stock}, "x", CoopRadarError);
	Game.GetPlayerEntitiesInRadius = COOP_RadarStockPlayers;
	COOP_RadarStockPlayers = nil;
	if (not ok) then CoopRadarError("the stock HUD failed"); end
	call(CoopRadarTagsSeen, {}, "x", CoopRadarError);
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
