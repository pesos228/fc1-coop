-- FarCryCoop: the radar on wide screens (owner's playtest 2026-11-24, item 15: the bottom of the
-- compass off the screen, the "where to go" arrow not seen).
-- The stock HUD (GUI/HudCommon.lua) draws in an 800x600 screen stretched over the whole window.
-- The radar itself is CryGame's (SDK GameRadar.cpp CXGame::DrawRadar): 130 wide in that screen
-- and 130 * (width / height) * 0.75 high, to stay round, around the middle of the box the HUD gives
-- (15, 480, 104, 102: centre y 531). On 16:9 its bottom goes 18 under the screen's bottom, on 21:9
-- 45, and the objective arrow on its rim (52 out from the centre) with it, half or all of it when
-- the way is behind the player.
-- Two ways, while the stock HUD draws the radar and the stealth meter's brackets around it:
-- - with the ASI (FIX 19, "#COOP_AsiRadar=1"): CryGame draws the radar as on a 4:3 screen of this
--   height, x and widths divided by k = width / height * 0.75, so it is as big against the height
--   as there and fits; the brackets are narrowed the same way;
-- - without it: everything they draw goes up until the radar's bottom is on the screen again.
-- The rest of the HUD stays as in the original game (the goggles' energy and the vehicle's damage
-- bar right of the radar are on the screen anyway; lifted, they went over the messages box).
-- (Keeping the other elements as wide as on 4:3 on 21:9 was tried: the zoom scopes, the
-- binoculars' marks and the objectives box are drawn from the same calls and fell apart.)
-- coop_hudwide 0: as the original game (the ASI reads it too). Loaded by COOP ClientStuff, hooked by
-- CoopHookHud.
COOP_HUDWIDE_RADAR_CY = 531 -- 480 + 102 / 2
COOP_HUDWIDE_MOVE = nil -- {k = narrower} or {lift = up}, while one of those draws, else nil
-- the Hud's methods that draw around the radar
COOP_HUDWIDE_GROUP = {"DrawRadar", "DrawStealthMeter"}
-- how the radar's group is moved on this screen, or nil
function CoopHudWideMove()
	if ((tonumber(getglobal("coop_hudwide")) or 1) == 0) then return; end
	local w, h = tonumber(getglobal("r_Width")), tonumber(getglobal("r_Height"));
	if (not w or not h or h <= 0) then return; end
	local sy = w / h * 0.75; -- CXGame::DrawRadar's fScaleY
	if (COOP_AsiRadar and w * 3 > h * 4) then return {k = sy}; end -- as the ASI tests it
	-- the radar's bottom (radius 65 * sy) 2 above the screen's
	local lift = COOP_HUDWIDE_RADAR_CY + 65 * sy + 2 - 600;
	if (lift > 0) then return {lift = lift}; end
end
-- f with its arguments (the table arg: x at arg[ix], y at arg[iy], the width at arg[iw]) moved;
-- one per f and the indices
COOP_HUDWIDE_UPS = {}
function CoopHudWideUp(f, ix, iy, iw)
	local key = ix.." "..iy.." "..tostring(iw);
	local ups = COOP_HUDWIDE_UPS[key] or {};
	COOP_HUDWIDE_UPS[key] = ups;
	if (ups[f]) then return ups[f]; end
	ups[f] = function(...)
		local m = COOP_HUDWIDE_MOVE;
		if (m and m.lift and type(arg[%iy]) == "number") then arg[%iy] = arg[%iy] - m.lift; end
		if (m and m.k) then
			if (type(arg[%ix]) == "number") then arg[%ix] = arg[%ix] / m.k; end
			if (%iw and type(arg[%iw]) == "number") then arg[%iw] = arg[%iw] / m.k; end
		end
		return call(%f, arg);
	end
	return ups[f];
end
-- the draw calls those methods use: {table, name, x, y, width at arg[...]}. Most of the HUD goes
-- through the Hud's own quad renderer (Hud.rend, Game:CreateRenderer, made anew with every Hud).
-- Game:DrawRadar only lifted: narrowed, the ASI does it in CryGame.
function CoopHudWideCalls(hud, m)
	local t = {
		{System, "DrawImageColor", 3, 4, 5}, -- (self, texture, x, y, w, h, ...)
		{System, "DrawImageColorCoords", 3, 4, 5},
		{System, "DrawImage", 3, 4, 5},
		{Game, "WriteHudString", 2, 3}, -- (self, x, y, text, ...)
		{hud.rend, "PushQuad", 2, 3, 4}, -- (self, x, y, w, h, ...)
	};
	if (not m.k) then t[6] = {Game, "DrawRadar", 2, 3, 4}; end
	return t;
end
-- m (a Hud method) with those calls swapped for moved ones while it runs. Swapped in only then,
-- so nothing else (zoom scopes, binoculars, the menu) is moved and costs anything.
-- (the methods take at most 4 arguments after self: (x, y, w, h), (x, y))
function CoopHudWideGroup(m)
	return function(self, a, b, c, d)
		-- already moved (one inside another, or wrapped twice): once is enough
		local mv = not COOP_HUDWIDE_MOVE and CoopHudWideMove();
		if (not mv) then return %m(self, a, b, c, d); end
		local calls, saved = CoopHudWideCalls(self, mv), {};
		for i, s in calls do
			if (type(s[1]) == "table" and s[1][s[2]]) then
				saved[i] = s[1][s[2]];
				s[1][s[2]] = CoopHudWideUp(saved[i], s[3], s[4], s[5]);
			end
		end
		COOP_HUDWIDE_MOVE = mv;
		-- failed only if the call gives nothing back: the handler is also called for errors inside it
		-- the engine caught itself (it stands in for _ERRORMESSAGE while the call runs)
		local ok = call(function(f, s, a, b, c, d) f(s, a, b, c, d); return 1; end, {%m, self, a, b, c, d; n = 6}, "x", CoopHudWideError);
		COOP_HUDWIDE_MOVE = nil;
		for i, f in saved do calls[i][1][calls[i][2]] = f; end
		if (not ok) then CoopHudWideError("the stock HUD failed"); end
	end
end
function CoopHudWideError(msg)
	if (COOP_HudWideErr) then return; end
	COOP_HudWideErr = 1;
	System:LogAlways("coop: hudwide error: "..tostring(msg));
end
-- hook hud's methods; again whenever one was set anew (the HUD's scripts loaded again)
function CoopHudWideHook(hud)
	if (type(hud) ~= "table") then return; end
	local done = hud.COOP_WideDone or {};
	hud.COOP_WideDone = done;
	for i, name in COOP_HUDWIDE_GROUP do
		local m = hud[name];
		if (type(m) == "function" and done[name] ~= m) then
			done[name] = CoopHudWideGroup(m);
			hud[name] = done[name];
		end
	end
end
function CoopHudWideInstall()
	if (COOP_HudWideOn or not Game) then return; end
	COOP_HudWideOn = 1; -- the Game table outlives the map: once per game
	if (Game.CreateVariable) then Game:CreateVariable("coop_hudwide", 1); end
	-- the radar box as the game gets it, for the harness (tests/hud-wide.txt)
	local draw = Game.DrawRadar;
	Game.DrawRadar = function(...)
		COOP_HudWideRadar = {arg[2], arg[3], arg[4], arg[5]};
		-- the arrows to far players (COOP Radar.lua): the box, and k if the ASI narrows the radar
		COOP_RadarBox = COOP_HudWideRadar;
		COOP_RadarBoxK = COOP_HUDWIDE_MOVE and COOP_HUDWIDE_MOVE.k;
		return call(%draw, arg);
	end
end
