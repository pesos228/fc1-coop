-- FarCryCoop: the radar on wide screens (owner's playtest 2026-11-24, item 15: the bottom of the
-- compass off the screen, the "where to go" arrow not seen).
-- The stock HUD (GUI/HudCommon.lua) draws in an 800x600 screen stretched over the whole window.
-- The radar itself is CryGame's (SDK GameRadar.cpp CXGame::DrawRadar): 130 wide in that screen
-- and 130 * (width / height) * 0.75 high, to stay round, around the middle of the box the HUD gives
-- (15, 480, 104, 102: centre y 531). On 16:9 its bottom goes 18 under the screen's bottom, on 21:9
-- 45, and the objective arrow on its rim (52 out from the centre) with it, half or all of it when
-- the way is behind the player.
-- While the stock HUD draws the radar and the stealth meter's brackets around it, everything they
-- draw goes up until the radar's bottom is on the screen again. The rest of the HUD stays as in
-- the original game (the goggles' energy and the vehicle's damage bar right of the radar are on the
-- screen anyway; lifted, they went over the messages box). (Keeping the
-- other elements as wide as on 4:3 on 21:9 was tried: the zoom scopes, the binoculars' marks and
-- the objectives box are drawn from the same calls and fell apart.)
-- coop_hudwide 0: as the original game. Loaded by COOP ClientStuff, hooked by CoopHookHud.
COOP_HUDWIDE_RADAR_CY = 531 -- 480 + 102 / 2
COOP_HUDWIDE_LIFT = nil -- how far up, while one of those draws, else nil
-- the Hud's methods that draw around the radar
COOP_HUDWIDE_GROUP = {"DrawRadar", "DrawStealthMeter"}
-- how far up on this screen, or nil
function CoopHudWideLift()
	if ((tonumber(getglobal("coop_hudwide")) or 1) == 0) then return; end
	local w, h = tonumber(getglobal("r_Width")), tonumber(getglobal("r_Height"));
	if (not w or not h or h <= 0) then return; end
	-- the radar's bottom (radius 65 * width / height * 0.75, CXGame::DrawRadar's fScaleY) 2 above
	-- the screen's
	local lift = COOP_HUDWIDE_RADAR_CY + 65 * w / h * 0.75 + 2 - 600;
	if (lift > 0) then return lift; end
end
-- f with the y of its arguments (the table arg, y at arg[iy]) lifted; one per f and iy
COOP_HUDWIDE_UPS = {}
function CoopHudWideUp(f, iy)
	local ups = COOP_HUDWIDE_UPS[iy] or {};
	COOP_HUDWIDE_UPS[iy] = ups;
	if (ups[f]) then return ups[f]; end
	ups[f] = function(...)
		if (COOP_HUDWIDE_LIFT and type(arg[%iy]) == "number") then arg[%iy] = arg[%iy] - COOP_HUDWIDE_LIFT; end
		return call(%f, arg);
	end
	return ups[f];
end
-- the draw calls those methods use: {table, name, index of y in arg}. Most of the HUD goes through
-- the Hud's own quad renderer (Hud.rend, Game:CreateRenderer, made anew with every Hud).
function CoopHudWideCalls(hud)
	return {
		{System, "DrawImageColor", 4}, -- (self, texture, x, y, w, h, ...)
		{System, "DrawImageColorCoords", 4},
		{System, "DrawImage", 4},
		{Game, "DrawRadar", 3}, -- (self, x, y, w, h, ...)
		{Game, "WriteHudString", 3},
		{hud.rend, "PushQuad", 3},
	};
end
-- m (a Hud method) with those calls swapped for lifted ones while it runs. Swapped in only then,
-- so nothing else (zoom scopes, binoculars, the menu) is moved and costs anything.
-- (the methods take at most 4 arguments after self: (x, y, w, h), (x, y))
function CoopHudWideGroup(m)
	return function(self, a, b, c, d)
		-- already lifted (one inside another, or wrapped twice): once is enough
		local lift = not COOP_HUDWIDE_LIFT and CoopHudWideLift();
		if (not lift) then return %m(self, a, b, c, d); end
		local calls, saved = CoopHudWideCalls(self), {};
		for i, s in calls do
			if (type(s[1]) == "table" and s[1][s[2]]) then
				saved[i] = s[1][s[2]];
				s[1][s[2]] = CoopHudWideUp(saved[i], s[3]);
			end
		end
		COOP_HUDWIDE_LIFT = lift;
		-- failed only if the call gives nothing back: the handler is also called for errors inside it
		-- the engine caught itself (it stands in for _ERRORMESSAGE while the call runs)
		local ok = call(function(f, s, a, b, c, d) f(s, a, b, c, d); return 1; end, {%m, self, a, b, c, d; n = 6}, "x", CoopHudWideError);
		COOP_HUDWIDE_LIFT = nil;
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
		return call(%draw, arg);
	end
end
