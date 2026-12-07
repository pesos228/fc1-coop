-- FarCryCoop: campaign co-op rules. For now the single-player rules as they are:
-- they already handle per-slot connect, disconnect and checkpoint respawn.
Script:LoadScript("scripts/Default/gamerules.lua");
Script:LoadScript("scripts/COOP/Monitor.lua");
Script:LoadScript("scripts/COOP/LevelEnd.lua");
Script:LoadScript("scripts/COOP/Version.lua");
Script:LoadScript("scripts/COOP/Materials.lua");
Script:LoadScript("scripts/COOP/SaveScreen.lua");
CoopMonEvent("S", "map "..tostring(COOP_Map)); -- this file runs on every map load

-- In a multiplayer game BasicWeapon.Server:OnFire counts the shot of a player for the deathmatch
-- statistics (SVplayerTrack:SetBySs) before it takes the round from the clip, and Server:OnHit does
-- the same before it sends the hit effect. SVplayerTrack is loaded only by the deathmatch rules
-- (Multiplayer/GameRulesLib.lua): here the call raised a Lua error, so no player's clip ever went
-- down on the server (the host never had to reload; tests/weapon-clip.txt). Co-op keeps no such
-- statistics: an empty stand-in.
if (not SVplayerTrack) then
	SVplayerTrack = {SetBySs = function() end, GetBySs = function() return 0; end};
end

-- Load every weapon class on the server before players spawn: a player's weapon table
-- (CPlayer::m_mapPlayerWeapons) only has the classes loaded at that time, so weapons outside the
-- mission's <Weapons><Used> list could never be given (MakeWeaponAvailable returned -1).
-- On the first map load this file runs before WeaponClassesEx exists, so GameRules:OnUpdate
-- does it on its first tick (a loop here aborted the whole file: no co-op rules at all).
COOP_WeaponsLoaded = nil -- this file runs on every map load
function CoopPreloadWeapons()
	if (COOP_WeaponsLoaded or not WeaponClassesEx) then return; end
	COOP_WeaponsLoaded = 1;
	for name, def in WeaponClassesEx do
		Game:AddWeapon(name);
	end
end

-- On a dedicated server the AI puppets stay asleep: they stand still and never notice
-- anyone (the single-player game wakes them around its local player). Once a second wake
-- the puppets near any player. Hidden puppets (Event_Hide) are left to their mission triggers.
COOP_WAKE_RADIUS = 150 -- ponytail: fixed radius, tune if far snipers or patrols stay frozen
-- Puppets placed asleep (bSleepOnSpawn) are left out: in single player they wake once they are on
-- the local player's screen, so the host's own view still does that, and a remote client reports
-- the sleepers it sees (COOP ClientStuff CoopReportSeen, CoopWakeSeen here). A hit wakes them too.
COOP_NextWake = 0

-- AI animation keyframes without animations. A dedicated server never ticks character
-- animations (nothing is rendered), so no animation event ever arrives, and AI actions that wait
-- for one never happen: melee hits (KEYFRAME_APPLY_MELEE), drawing the gun (HOLD_GUN), the big
-- mutant's rocket (FIRE_*), job attachments. Every AI animation started from Lua goes through
-- entity:StartAnimation or entity:InsertAnimationPipe: those are wrapped per entity, and the
-- keyframes of that animation (entity.SoundEvents = AI_ANIM_KEYFRAMES of its KEYFRAME_TABLE,
-- {anim, frame, number}) run frame/COOP_ANIM_FPS seconds later through the normal keyframe
-- handler. The animation is also sent to the clients ("ANIM" with its layer): AI animations are
-- not replicated. A client used to play them all on layer 3: a looped one the server played on
-- another layer (sidle, kneel_idle_loop, sitdown_breath on 0) stayed on 3 over the walk.
-- A real keyframe (listen-server host watching that AI) cancels the pending fake one.
-- Animations the engine starts itself (jumps, locomotion) are not covered.
COOP_ANIM_FPS = 30
COOP_KeyDue = {} -- {t, id, number}
-- An AI's own animation system (cnt.AnimationSystemEnabled, CPlayer::m_AnimationSystemEnabled: its
-- walk animations on layer 0, SDK XPlayer.cpp) is switched off by the poses played on layer 0
-- (Idle_SitDown, Idle_StandLook, Idle_IndoorSmoke, ...: the walk would replace them) and the layer 3
-- ones (Idle_Any), and on again by BackToJob. It is not replicated: on a client the copy's walk
-- replaced a layer 0 pose as soon as its animation name changed (a move, a turn). The server sends
-- it ("AISYS <id> <0|1> ...", COOP ClientStuff) before the animation that follows the change, once a
-- second for changes without one, and all the switched off ones to a joining client with the other
-- resent state (CoopSyncAnimSys).
COOP_AnimSysSent = {} -- AI id -> flag the clients have (1 when missing: a new copy has it on)
function CoopSendAnimSys(e)
	local v = e.cnt and e.cnt.AnimationSystemEnabled;
	if (v and (COOP_AnimSysSent[e.id] or 1) ~= v) then
		COOP_AnimSysSent[e.id] = v;
		Server:BroadcastCommand("AISYS "..e.id.." "..v);
	end
end
function CoopSyncAnimSys(all)
	local out, k = {}, 0;
	for i, e in System:GetEntities() do
		if (e.ai and e.classname ~= "Player" and e.cnt and e.cnt.AnimationSystemEnabled) then
			local v = e.cnt.AnimationSystemEnabled;
			if ((COOP_AnimSysSent[e.id] or 1) ~= v or (all and v ~= 1)) then
				COOP_AnimSysSent[e.id] = v;
				k = k + 1;
				out[k] = e.id.." "..v;
			end
		end
	end
	if (k > 0) then CoopSendPacked("AISYS", out); end
end
function CoopAnimStarted(e, anim, layer)
	if (type(anim) ~= "string" or not e.cnt or e.cnt.health <= 0) then return; end
	CoopSendAnimSys(e);
	-- behaviours re-insert the same animation while it plays: once per animation length and layer
	-- ("NULL" on 4 then on 3 within 0.3 s: the second was lost, and layer 3 kept its job loop)
	local key = anim..layer;
	e.COOP_AnimNext = e.COOP_AnimNext or {};
	if (_time < (e.COOP_AnimNext[key] or 0) and e.COOP_AnimNext[key] - _time < 30) then return; end
	e.COOP_AnimNext[key] = _time + max(e:GetAnimationLength(anim) or 0, 0.3);
	-- idle animations of every AI on the map were ~5 reliable messages a second for nothing
	if (strsub(anim, 1, 4) ~= "idle") then Server:BroadcastCommand("ANIM "..e.id.." "..anim.." "..layer); end
	for i, ev in (e.SoundEvents or {}) do
		if (ev[1] == anim and type(ev[3]) == "number" and ev[3] ~= KEYFRAME_BREATH_SOUND) then
			tinsert(COOP_KeyDue, {t = _time + ev[2] / COOP_ANIM_FPS, id = e.id, number = ev[3]});
		end
	end
end
function CoopWrapAnim(e)
	e.COOP_AnimWrapped = 1;
	local start, pipe = e.StartAnimation, e.InsertAnimationPipe;
	e.StartAnimation = function(self, pos, anim, a, b, c)
		CoopAnimStarted(self, anim, a or 0);
		return %start(self, pos, anim, a, b, c);
	end
	e.InsertAnimationPipe = function(self, anim, a, b, c, d)
		CoopAnimStarted(self, anim, a or 4); -- BasicAI:InsertAnimationPipe: layer 4 unless given
		return %pipe(self, anim, a, b, c, d);
	end
	CoopWrapAttach(e);
end
-- What an AI holds for its job is loaded and bound to its bones by the behaviours, which run on
-- the server only: Idle_Any (LoadObject + AttachObjectToBone: the fishing rod of Idle_Fish, a
-- cigarette in "Bip01 L Hand", ...), Job_CarryBox (AttachToBone of an AICrate, the crate drawn off,
-- SetPos where it is put down). Where the gun is (cnt:HoldGun in the hands on weapon_bone,
-- cnt:HolsterGun on the back) is not sent either: a relaxed AI (bGunReady 0, BasicAI:InitAIRelaxed)
-- had its gun in hand on the clients, and carried the crate with it. The clients' copies played
-- the job's animations (ANIM) with the gun in hand, the crates never moved (owner's playtest
-- 2026-11-20, item 11). The server sends each call ("ATT <id> <op> ...", COOP ClientStuff) and
-- keeps what is held now for a player who joins later (CoopSendAttach).
COOP_Att, COOP_AttSent = {}, {}; -- [id] = {name, load = {[slot] = "scale file"}, draw = {[slot] = mode}, bone = {[bone] = {[slot or "e"..child] = args}}, gun}; this file runs on every map load
function CoopAttOf(e)
	local a = COOP_Att[e.id];
	if (not (a and a.name == e:GetName())) then -- an id given to a new entity
		a = {name = e:GetName(), load = {}, draw = {}, bone = {}};
		COOP_Att[e.id] = a;
	end
	return a;
end
function CoopAttSend(id, s)
	if (Server) then Server:BroadcastCommand("ATT "..id.." "..s); end
end
-- calls f(self, <the caller's arguments>) with exactly as many: the engine's functions read a
-- nil passed on as an argument (SetPos(p, nil, nil) did not move the crate)
function CoopPassOn(f, self, arg)
	local t = {self};
	for i = 1, arg.n do t[i + 1] = arg[i]; end
	t.n = arg.n + 1;
	return call(f, t);
end
function CoopAttBoneOk(bone)
	return type(bone) == "string" and bone ~= "" and strlen(bone) < 64 and not strfind(bone, "%c");
end
function CoopWrapAttachDraw(e, carried)
	-- the AI's own slots, and a crate carried by it: drawn off while carried, put down with SetPos
	if (e.COOP_AttDrawWrapped) then return; end
	e.COOP_AttDrawWrapped = 1;
	local draw, setpos = e.DrawObject, e.SetPos;
	e.DrawObject = function(self, ...)
		local slot, mode = arg[1], arg[2];
		if (type(slot) == "number" and type(mode) == "number") then
			CoopAttOf(self).draw[slot] = mode;
			CoopAttSend(self.id, format("D %d %d", slot, mode));
		end
		return CoopPassOn(%draw, self, arg);
	end
	if (not carried) then return; end -- an AI's own place comes with the entity
	e.SetPos = function(self, ...)
		local p = arg[1];
		local x, y, z = type(p) == "table" and p.x, type(p) == "table" and p.y, type(p) == "table" and p.z;
		local r = CoopPassOn(%setpos, self, arg);
		if (x and y and z) then CoopAttSend(self.id, format("P %.2f %.2f %.2f", x, y, z)); end
		return r;
	end
end
function CoopWrapAttach(e)
	local load, att, det, bind = e.LoadObject, e.AttachObjectToBone, e.DetachObjectToBone, e.AttachToBone;
	if (not (load and att and det and bind)) then return; end
	CoopWrapAttachDraw(e);
	e.LoadObject = function(self, ...)
		local file, slot, scale = arg[1], arg[2], arg[3];
		if (type(file) == "string" and type(slot) == "number" and not strfind(file, "%c")) then
			local s = format("%d %s", tonumber(scale) or 0, file);
			CoopAttOf(self).load[slot] = s;
			CoopAttSend(self.id, format("L %d %s", slot, s));
		end
		return CoopPassOn(%load, self, arg);
	end
	-- bone names have spaces ("Bip01 L Hand"): the bone goes last
	e.AttachObjectToBone = function(self, ...)
		local slot, bone, multi, zoff = arg[1], arg[2], arg[3], arg[4];
		if (type(slot) == "number" and CoopAttBoneOk(bone)) then
			local s = format("%d %d %s", (multi and multi ~= 0) and 1 or 0, (zoff and zoff ~= 0) and 1 or 0, bone);
			local b = CoopAttOf(self).bone;
			b[bone] = b[bone] or {};
			b[bone][slot] = format("A %d %s", slot, s);
			CoopAttSend(self.id, b[bone][slot]);
		end
		return CoopPassOn(%att, self, arg);
	end
	-- the behaviours detach everything on the bone (Job_CarryBox: no handle, Idle_Any: a table);
	-- what was loaded for it is done with (Idle_Any RemoveAttachments: drawn off)
	e.DetachObjectToBone = function(self, ...)
		local bone = arg[1];
		if (CoopAttBoneOk(bone)) then
			local a = CoopAttOf(self);
			for k, v in (a.bone[bone] or {}) do
				if (type(k) == "number") then a.load[k] = nil; a.draw[k] = nil; end
			end
			a.bone[bone] = nil;
			CoopAttSend(self.id, "X "..bone);
		end
		return CoopPassOn(%det, self, arg);
	end
	e.AttachToBone = function(self, ...)
		local child, bone = arg[1], arg[2];
		if (type(child) == "table" and child.id and CoopAttBoneOk(bone)) then
			CoopWrapAttachDraw(child, 1);
			local b = CoopAttOf(self).bone;
			b[bone] = b[bone] or {};
			b[bone]["e"..child.id] = format("B %d %s", child.id, bone);
			CoopAttSend(self.id, b[bone]["e"..child.id]);
		end
		return CoopPassOn(%bind, self, arg);
	end
	-- the gun: in the hands (1) or on the back (0). Only calls are sent, from the first one on:
	-- the one at spawn (Job_* OnSpawn -> BasicAI:InitAIRelaxed -> HolsterGun) comes before the AI
	-- has a weapon selected, does nothing (SDK CPlayer::SetWeaponPositionState), and the gun is
	-- in hand on every machine (2026-11-22 harness: Training 1stguy, Job_Observe, bGunReady 0,
	-- rifle in hand on the host). A call that does not change it does nothing on either side.
	local cnt = e.cnt;
	if (type(cnt) ~= "table" or not (cnt.HoldGun and cnt.HolsterGun)) then return; end
	local gun = function(name, v) -- Lua 4: an upvalue comes from the enclosing function only
		local f, ent = %cnt[name], %e;
		%cnt[name] = function(self, ...)
			local a = CoopAttOf(%ent);
			if (a.gun ~= %v) then
				a.gun = %v;
				CoopAttSend(%ent.id, "G "..%v);
			end
			return CoopPassOn(%f, self, arg);
		end
	end
	gun("HoldGun", 1);
	gun("HolsterGun", 0);
end
-- a player who joins later, once per map (CoopHudSync comes again on each respawn: its copies
-- already have it all, and a second X would take their guns off the bone)
function CoopSendAttach(server_slot)
	local sid = server_slot:GetId();
	if (COOP_AttSent[sid]) then return; end
	COOP_AttSent[sid] = 1;
	for id, a in COOP_Att do
		local e = System:GetEntity(id);
		if (not (e and e:GetName() == a.name)) then
			COOP_Att[id] = nil;
		else
			for slot, s in a.load do server_slot:SendCommand(format("ATT %d L %d %s", id, slot, s)); end
			for bone, t in a.bone do
				for k, s in t do server_slot:SendCommand(format("ATT %d %s", id, s)); end
			end
			for slot, mode in a.draw do server_slot:SendCommand(format("ATT %d D %d %d", id, slot, mode)); end
			if (a.gun) then server_slot:SendCommand(format("ATT %d G %d", id, a.gun)); end
			if (e.classname == "AICrate") then
				local p = e:GetPos();
				server_slot:SendCommand(format("ATT %d P %.2f %.2f %.2f", id, p.x, p.y, p.z));
			end
		end
	end
end
-- An AI's spoken lines play only on the machine that says them: the server. Readability lines
-- (C++, CAIHandler::DoReadibilityPack) come here from the ASI (FIX 18) with the line it picked,
-- the ones from Lua (BasicAI:Say: conversations, idle talk) from CoopWrapSay. The clients play
-- the same file on their copy (SAY, COOP ClientStuff). min and max in thousandths (no float in the ASI).
function CoopSay(id, volume, min1000, max1000, file)
	local e = System:GetEntity(id);
	if (not (e and Server)) then return; end
	Server:BroadcastCommand(format("SAY %d %d %.2f %.2f %s", id, volume, min1000 / 1000, max1000 / 1000, file));
	CoopMonEvent("S", "say "..e:GetName().." "..file);
end
function CoopWrapSay(e)
	e.COOP_SayWrapped = 1;
	local say = e.Say;
	e.Say = function(self, phrase, conv)
		if (type(phrase) == "table" and phrase.soundFile) then
			CoopSay(self.id, phrase.Volume or 255, (phrase.min or 12) * 1000, (phrase.max or 200) * 1000, phrase.soundFile);
		end
		return %say(self, phrase, conv);
	end
	-- a line broken off (AI_Conversation:Stop, Idle_Talk:OnJobExit, BasicAI:StopConversation) is
	-- broken off on the clients too (SAYSTOP, COOP ClientStuff); a dead AI's client copy stops its
	-- own (BasicAI Client Dead state)
	local stop = e.StopDialog;
	if (stop) then
		e.StopDialog = function(self)
			if (Server and self.cnt and self.cnt.health and self.cnt.health > 0) then
				Server:BroadcastCommand("SAYSTOP "..self.id);
				CoopMonEvent("S", "saystop "..self:GetName());
			end
			return %stop(self);
		end
	end
end
function CoopUpdateKeys()
	local keep, k = {}, 0;
	for i = 1, getn(COOP_KeyDue) do
		local d = COOP_KeyDue[i];
		if (_time >= d.t or d.t - _time > 10) then -- second test: _time restarted on map load
			local e = System:GetEntity(d.id);
			if (e and e.cnt and e.cnt.health > 0) then
				CoopMonEvent("S", "key "..e:GetName().." "..d.number); -- same as sp-monitor
				COOP_FakeKey = 1;
				BasicPlayer.Server_EventHandler[ScriptEvent_AnimationKey](e, {number = d.number});
				COOP_FakeKey = nil;
			end
		else
			k = k + 1; keep[k] = d;
		end
	end
	COOP_KeyDue = keep;
end
-- AI behaviours compare players with _localplayer (nil on a dedicated server, the host on a
-- listen server): "retaliate against who shot me", the trigen jump, cars and boats (which even
-- index _localplayer.theVehicle and break). While any behaviour function runs, _localplayer is
-- the player this AI deals with: the sender if it is a player, else its attention target if it
-- is a player, else the nearest player. Errors are caught so _localplayer is always restored,
-- and logged once per function.
COOP_AIPlayers = {}
function CoopAIPlayer(entity, sender)
	if (type(sender) == "table" and sender.classname == "Player") then return sender; end
	local t = AI:GetAttentionTargetOf(entity.id);
	if (type(t) == "table" and t.classname == "Player") then return t; end
	return CoopNearestPlayer(entity);
end
-- nearest living player to an entity
function CoopNearestPlayer(entity)
	-- GetPos returns one table shared by all entities: copy first, or the first player's position
	-- overwrote the entity's and the first player (the host) was always the nearest (a client's
	-- checkpoint saved the host's spot, owner's playtest 2026-11-20, tests/checkpoint-client.txt)
	local e = entity:GetPos();
	local best, bd, px, py, pz = nil, nil, e.x, e.y, e.z;
	for i, P in COOP_AIPlayers do
		if (BasicPlayer.IsAlive(P)) then
			local q = P:GetPos();
			local d = (px-q.x)*(px-q.x) + (py-q.y)*(py-q.y) + (pz-q.z)*(pz-q.z);
			if (not bd or d < bd) then best, bd = P, d; end
		end
	end
	return best;
end

-- A vehicle that drops a player on the server (the paraglider hit by the gunship, landing on
-- water) must drop him on the clients too: the paraglider's client table has no OnUnBind, so the
-- client kept gliding. Tell the clients ("VEHOUT <vehicle> <player>", COOP ClientStuff).
-- VC loads with the first vehicle class, so this is checked once a second.
-- Sent a second later and only if the player is really out of that vehicle: on a listen host
-- the host's own client code (same Lua state) also calls ReleaseUser while getting in, and an
-- immediate VEHOUT made the other clients pull the host off his paraglider.
COOP_VehOut = {}
function CoopWrapReleaseUser()
	if (not VC or VC.COOP_Wrapped) then return; end
	VC.COOP_Wrapped = 1;
	local old = VC.ReleaseUser;
	VC.ReleaseUser = function(self, aTable, a, b)
		local p = aTable and aTable.entity;
		local r = %old(self, aTable, a, b);
		if (p and p.classname == "Player") then COOP_VehOut[getn(COOP_VehOut) + 1] = {v = self.id, p = p.id}; end
		return r;
	end
end
-- A helicopter drops its troopers in Gunship:UpdateServer (TrooperOut): an Unbind without the seat,
-- not ReleaseUser, so the clients' copies stayed seated with their physics off (VC.OnUnBind takes
-- seat 0, a Gunship has no driver's). Tell them as for a player (tests/heli-trooper-seat.txt).
function CoopWrapTrooperOut(e)
	e.COOP_TrooperWrapped = 1;
	local old = e.TrooperOut;
	if (not old) then return; end
	e.TrooperOut = function(self, dt)
		local before = {};
		for i, t in (self.passengersTT or {}) do before[i] = t.entity; end
		local r = %old(self, dt);
		for i, t in (self.passengersTT or {}) do
			if (before[i] and t.entity ~= before[i]) then Server:BroadcastCommand("VEHOUT "..self.id.." "..before[i].id); end
		end
		return r;
	end
end
-- An AI that gets into a vehicle is bound at the start of its entering animation and seated when
-- that ends, in VC:UserEntered, which only the server's vehicle update calls. Tell the clients then
-- ("VSEAT <vehicle> <entity>", COOP ClientStuff): they seated it at the bind, 1-4 s early
-- (tests/board-early.txt). A player is seated by AddUserT at once on every side. A joining client
-- gets a VSEAT for every AI already seated (CoopSendSeats from CoopHudSync), the crews seated at
-- the map start included.
function CoopWrapUserEntered()
	if (not VC or VC.COOP_SeatWrapped) then return; end
	VC.COOP_SeatWrapped = 1;
	local old = VC.UserEntered;
	VC.UserEntered = function(self, tbl)
		local r = %old(self, tbl);
		if (Server and tbl and tbl.entity and tbl.entity.ai) then Server:BroadcastCommand("VSEAT "..self.id.." "..tbl.entity.id); end
		return r;
	end
end
function CoopSendSeats(slot)
	for i, v in System:GetEntities() do
		if (v.driverT or v.gunnerT or v.passengersTT) then
			local seats = {v.driverT, v.gunnerT};
			for j, t in (v.passengersTT or {}) do tinsert(seats, t); end
			for j, t in seats do
				if (type(t) == "table" and t.entity and t.entity.ai and t.state == 2) then
					slot:SendCommand("VSEAT "..v.id.." "..t.entity.id);
				end
			end
		end
	end
end
function CoopSendVehOut()
	for i = 1, getn(COOP_VehOut) do
		local o = COOP_VehOut[i];
		local p = System:GetEntity(o.p);
		if (p and not (p.theVehicle and p.theVehicle.id == o.v)) then
			Server:BroadcastCommand("VEHOUT "..o.v.." "..o.p);
		end
	end
	COOP_VehOut = {};
end

-- Vehicles with fewer seats than players (issue #5). A paraglider has one seat, a buggy or a boat
-- two (InflatableBoat after CoopBoatSeats): the first players to reach them rode, the others had
-- nothing. A vehicle's start spot is remembered while it is empty. A living player on foot within
-- 30 m of a spot gets a new empty vehicle of that kind there when none standing at the spot (20 m)
-- has a free seat, however the old one went: a player drove it off, the enemies did (the level's
-- events board them), or it was destroyed (owner's request 2026-12-05, "vehicles for everyone";
-- tests/vehicle-respawn.txt). Before, only a vehicle that left with a player in it counted, and a
-- free seat in one that had gone was counted too (Fort's two-seat Zodiac gone with the host alone:
-- owner's playtest 2026-11-24, item 11; tests/vehicle-copy-left.txt). A spot gives at most one
-- vehicle per player: the ones from it that are in one piece and have no AI in them count. Only
-- once the spot is clear (nothing of that kind within 6 m): a car spawned inside one still standing
-- there would blow up. A wreck there (destroyed at its spot) is hidden first, 3 s after it blew up
-- (owner, 2026-12-05; the new one comes whole: tests/vehicle-respawn.txt), the way multiplayer
-- hides an abandoned vehicle (state Abandoned), and the new one comes a second later (owner's
-- decision 2026-11-19: a destroyed vehicle comes back at its spot). Nobody on foot by the spot, no
-- copy (both players gone in one boat, a captured enemy boat that drifted off where its crew died;
-- review 2026-11-28).
-- Paraglider: Pier and Boat have 2, Rebellion 3, each at its own launch spot. The level's own
-- vehicles keep their mission events (DriverIn, PlayerEntered); the copies are only for getting
-- around. FWDVehicle (the Humvees, 7 seats) since 2026-12-05. Not copied: COOP_NO_COPY (Swamp's
-- Val4WD, Valerie's by its events; the boats Research's reinforcements come in; the two kept
-- hidden at Fort's start until they attack), a vehicle the level made unusable (Swamp's enemy
-- 4WDs, bUsable 0; a Boat keeps it in PropertiesInstance), Bigtrack (10 seats), Forklift (mission
-- puzzles). A vehicle an AI sat in before it was first seen empty gets no spot: a patrol boat
-- whose crew was shot mid-water, a Humvee its crew left at a firefight (review 2026-12-05).
-- ponytail: copies are never removed
COOP_COPY_CLASSES = {Paraglider = 1, Buggy = 1, Boat = 1, InflatableBoat = 1, FWDVehicle = 1}
COOP_NO_COPY = {Val4WD = 1, AB1_ID10_BoatReinforce = 1, AB1_ID11_BoatReinforce = 1,
	attack_fort_from_beach = 1, attack_fort_from_beach2nd_boat = 1}
function CoopSeatList(e)
	local t = {e.driverT};
	if (e.gunnerT) then t[getn(t) + 1] = e.gunnerT; end
	for i = 1, (e.passengerLimit or 0) do
		if (e.passengersTT and e.passengersTT[i]) then t[getn(t) + 1] = e.passengersTT[i]; end
	end
	return t;
end
function CoopDist2(a, b) return (a.x-b.x)*(a.x-b.x) + (a.y-b.y)*(a.y-b.y) + (a.z-b.z)*(a.z-b.z); end
-- An empty vehicle vanished for good 120 s after its last user got out: in multiplayer
-- VC:UpdateServerCommonT calls Event_Abandoned, and its state hides the vehicle (VehicleCommon.lua;
-- a deathmatch respawns it, the campaign never does). 2026-12-05: Training's Buggy5, left at t=17,
-- was gone at t=147 (tests/vehicle-abandoned.txt). VC:CreateVehicle gives each vehicle its own
-- reference to VC.Event_Abandoned, so the level's vehicles are changed one by one.
function CoopNoAbandoned() end
-- A copy of a settings table, tables in it copied too
function CoopCopyTable(t)
	if (type(t) ~= "table") then return t; end
	local c = {};
	for k, v in t do c[k] = CoopCopyTable(v); end
	return c;
end
-- A spot keeps the settings of the level's vehicle that stood there (its own Properties and
-- PropertiesInstance: the patrol boats differ in health, damage taken, rockets, lights), and a new
-- vehicle there gets them, not the class defaults (owner, 2026-12-05: "именно та, что была на
-- карте"; tests/vehicle-copy-props.txt). Server:SpawnEntity takes Properties with the description
-- (SDK ScriptObjectServer.cpp; the table is used as it is, so a copy each time) and sets them
-- before the vehicle starts; PropertiesInstance it does not take, so it is set right after (the AI
-- registration at the spawn keeps the class one: these vehicles start empty). A client is sent the
-- class only: "VPROP <id> <level vehicle>" has it copy the settings from its own copy of the level
-- vehicle (COOP ClientStuff), again for a player who joins later (CoopHudSync).
COOP_VProp = {} -- copy id -> the level vehicle's id; this file runs on every map load
function CoopSpawnLike(class, spot, pos)
	local cid = spot.props and Game:GetEntityClassIDByClassName(class);
	local g;
	if (cid) then
		g = Server:SpawnEntity({classid = cid, properties = CoopCopyTable(spot.props), pos = pos});
	else
		g = Server:SpawnEntity(class, pos);
	end
	if (not g) then return; end
	if (spot.propsi) then g.PropertiesInstance = CoopCopyTable(spot.propsi); end
	if (spot.src) then
		COOP_VProp[g.id] = spot.src;
		Server:BroadcastCommand("VPROP "..g.id.." "..spot.src);
	end
	return g;
end
function CoopSendVProps(server_slot)
	for id, src in COOP_VProp do
		if (System:GetEntity(id) and System:GetEntity(src)) then
			server_slot:SendCommand("VPROP "..id.." "..src);
		else
			COOP_VProp[id] = nil;
		end
	end
end
function CoopVehicleCopies()
	if (VC and VC.Event_Abandoned ~= CoopNoAbandoned) then VC.Event_Abandoned = CoopNoAbandoned; end
	local cars = {};
	for i, e in System:GetEntities() do
		if (e.driverT) then
			if (e.Event_Abandoned and e.Event_Abandoned ~= CoopNoAbandoned) then e.Event_Abandoned = CoopNoAbandoned; end
			-- one the level keeps from players: never a spot, but it still takes room at one (a copy
			-- spawned inside a Swamp enemy 4WD stopped there would blow up; review 2026-12-05)
			local kept = COOP_NO_COPY[e:GetName()] or (e.Properties and e.Properties.bUsable == 0)
				or (e.PropertiesInstance and e.PropertiesInstance.bUsable == 0);
			if (COOP_COPY_CLASSES[e.classname]) then
				local seats, used, ai = CoopSeatList(e), 0, nil;
				for j = 1, getn(seats) do
					local p = seats[j].entity;
					if (p) then
						used = used + 1;
						if (p.classname ~= "Player") then ai = 1; end
					end
				end
				local st = e:GetState();
				local dead = (st == "Dead" or st == "Abandoned"); -- Abandoned: a wreck hidden below
				if (st == "Dead" and not e.COOP_DeadAt) then e.COOP_DeadAt = _time; end
				if (ai) then e.COOP_HadAI = 1; end
				if (not e.COOP_Start and used == 0 and not dead and not e.COOP_HadAI and not kept) then
					e.COOP_Start = {pos = new(e:GetPos()), ang = new(e:GetAngles()), src = e.id,
						props = CoopCopyTable(e.Properties), propsi = CoopCopyTable(e.PropertiesInstance)};
				end
				-- GetPos returns one shared table: copied
				cars[getn(cars) + 1] = {e = e, p = new(e:GetPos()), free = ((dead or kept) and 0) or (getn(seats) - used), ai = ai, dead = dead, st = st};
			end
		end
	end
	local players, done = CoopPlayers(), {};
	for i = 1, getn(cars) do
		local spot = cars[i].e.COOP_Start;
		if (spot and not done[spot]) then
			done[spot] = 1;
			local s, class = spot.pos, cars[i].e.classname;
			local free, mine, clear, wrecks = 0, 0, 1, {};
			for j = 1, getn(cars) do
				local c = cars[j];
				if (c.e.classname == class) then
					-- across the ground: Carrier's boat dropped from its chains lies 20 m below the spot,
					-- and a copy spawned there would fall on it (tests/carrier-boat-copy.txt)
					local d = (c.p.x-s.x)*(c.p.x-s.x) + (c.p.y-s.y)*(c.p.y-s.y);
					if (d < 400) then free = free + c.free; end -- standing at the spot now (20 m)
					if (d < 36 and c.st == "Dead") then wrecks[getn(wrecks) + 1] = c.e;
					elseif (d < 36 and c.st ~= "Abandoned") then clear = nil; end -- 6 m
					if (c.e.COOP_Start == spot and not c.dead and not c.ai) then mine = mine + 1; end
				end
			end
			local waiting;
			for k, P in players do
				if (P.cnt and P.cnt.health > 0 and not P.theVehicle and CoopDist2(P:GetPos(), s) < 900) then waiting = 1; end -- 30 m
			end
			if (free == 0 and clear and waiting and mine < getn(players) and getn(wrecks) > 0) then
				for k = 1, getn(wrecks) do
					if (_time < wrecks[k].COOP_DeadAt + 3) then return; end -- the blast
				end
				for k = 1, getn(wrecks) do
					wrecks[k]:GotoState("Abandoned");
					CoopMonEvent("S", "vehicle wreck "..wrecks[k]:GetName().." hidden");
				end
				return; -- the new one next second
			elseif (free == 0 and clear and waiting and mine < getn(players)) then
				-- the position goes with the spawn: a SetPos after it did not reach the clients (they saw
				-- the copy at 0,0: an empty vehicle sends no updates)
				local g = CoopSpawnLike(class, spot, s);
				if (not g) then System:LogAlways("coop: could not spawn a "..class); return; end
				g:SetAngles(spot.ang);
				g:EnableSave(0);
				g.COOP_Start = spot;
				-- where it stands goes to the clients with the rest check right after this one (the same
				-- tick, after the spawn on the same channel), not once it has settled there (the angles
				-- of the spawn did not reach them, CoopSyncDrops)
				COOP_Drops[g.id] = {born = _time, t = _time, boat = 1, x = s.x, y = s.y, z = s.z};
				CoopMonEvent("S", "vehicle copy "..g:GetName().." ("..class..") at "..cars[i].e:GetName());
				return; -- one per second; the new one is free until someone takes it
			end
		end
	end
end

-- The level starts in a boat on Fort and Boat: its event (Fort ProximityTrigger53, Boat add_to_boat
-- and AreaTrigger12) calls Zodiac0's AddPlayer, and InflatableBoat:Event_AddPlayer seats
-- _localplayer only, the host; 2026-12-05 the client stood in the host's boat. Every other living
-- player on foot within 10 m of where that boat was then (a client joins there) gets a boat of
-- their own next to that place until COOP_START_BOAT_TIME seconds after the event or the end of
-- the map start's wait, whichever is later, one per player, all of them in the same second (owner,
-- 2026-12-05: with 8 players nobody waits for the others), and is put at its wheel a second later
-- (in the spawn's frame the boat is not set up). Also while the map start waits for the others:
-- before, a client who was in spawned on the host's spot in Zodiac0, slid off into the sea and
-- stood under water until the wait was over (owner saw it in a run, 2026-12-06,
-- tests/start-boat-wait.txt). The wait's hold follows a start boat's driver, and its gather leaves
-- him at the wheel of his own. Owner's decision 2026-11-19 and 2026-12-05 ("each their own");
-- tests/start-boats.txt. Only a call that seated somebody counts: Boat calls AddPlayer from two triggers, and a second call must not hand
-- out boats again (review 2026-12-05). The new boat is a copy spot of its own (CoopVehicleCopies).
COOP_START_BOAT_TIME = 300
COOP_StartBoat = nil -- this file runs on every map load
function CoopWrapAddPlayer()
	for i, e in System:GetEntities() do
		if (e.classname == "InflatableBoat" and e.Event_AddPlayer and not e.COOP_AddWrapped) then
			e.COOP_AddWrapped = 1;
			local old = e.Event_AddPlayer;
			e.Event_AddPlayer = function(self, params)
				local before = self.driverT and self.driverT.entity;
				local r = %old(self, params);
				local d = self.driverT and self.driverT.entity;
				if (d and d ~= before) then
					local p = self:GetPos();
					local x, y, z = p.x, p.y, p.z; -- GetPos and GetAngles share one table
					local a = self:GetAngles();
					COOP_StartBoat = {e = self, pos = {x = x, y = y, z = z}, ang = {x = a.x, y = a.y, z = a.z}, t = _time, given = {}, seat = {},
						src = self.id, props = CoopCopyTable(self.Properties), propsi = CoopCopyTable(self.PropertiesInstance)};
					COOP_StartBoat.given[d.id] = 1;
					CoopMonEvent("S", "start boat "..self:GetName());
				end
				return r;
			end
		end
	end
end
-- Places for the start boats, nearest first, worked out once per start event: a grid around the
-- start boat's place, 4 m apart sideways and 7 m along it, out to 24 and 28 m (enough for 32
-- players and more; owner, 2026-12-05). A place is kept when nothing stands between it and the
-- start boat's place (rock, a pier), the water there is deep enough (a ray from above it to 0.8 m
-- below the water's surface hits nothing: not a beach or a shoal) and there is ground under it
-- within 60 m (inside the map: past its edge there is no terrain). Where no place is deep enough (a
-- start in shallow water) the depth check is dropped rather than giving no boats at all.
function CoopStartBoatPlaces(s, shallow)
	local x, y, z = s.pos.x, s.pos.y, s.pos.z;
	local a = s.ang.z * 3.14159265 / 180; -- sin and cos take radians
	local sx, sy, fx, fy = cos(a), sin(a), sin(a), -cos(a); -- the nose points (sin z, -cos z)
	local grid = {};
	for i = -6, 6 do
		for j = -4, 4 do
			if (i ~= 0 or j ~= 0) then
				local u, v = i * 4, j * 7;
				grid[getn(grid) + 1] = {d = u * u + v * v, x = x + sx * u + fx * v, y = y + sy * u + fy * v, z = z};
			end
		end
	end
	sort(grid, function(p, q) return p.d < q.d; end);
	local mask, places = ent_static + ent_sleeping_rigid + ent_terrain, {};
	local w = Game:GetWaterHeight({x = x, y = y, z = z}) or z;
	for k = 1, getn(grid) do
		local c = grid[k];
		if (getn(System:RayWorldIntersection({x = x, y = y, z = z + 1}, {x = c.x, y = c.y, z = z + 1}, 1, mask, s.e.id, nil)) == 0
			and (shallow or getn(System:RayWorldIntersection({x = c.x, y = c.y, z = z + 1}, {x = c.x, y = c.y, z = w - 0.8}, 1, mask, s.e.id, nil)) == 0)
			and getn(System:RayWorldIntersection({x = c.x, y = c.y, z = z + 1}, {x = c.x, y = c.y, z = z - 60}, 1, mask, s.e.id, nil)) > 0) then
			places[getn(places) + 1] = {x = c.x, y = c.y, z = c.z};
		end
	end
	if (getn(places) == 0 and not shallow) then
		System:LogAlways("coop: no deep water by the start boat, its places taken without the depth check");
		return CoopStartBoatPlaces(s, 1);
	end
	return places;
end
-- the first of those places with no vehicle within 3 m (taken: positions of the vehicles)
function CoopStartBoatPlace(s, taken)
	if (not s.places) then s.places = CoopStartBoatPlaces(s); end
	for k = 1, getn(s.places) do
		local c, free = s.places[k], 1;
		for i = 1, getn(taken) do
			if (free and CoopDist2(taken[i], c) < 9) then free = nil; end
		end
		if (free) then return c; end
	end
end
-- P drives a start boat: the level's (Zodiac0 on Fort) or one CoopStartBoats gave
function CoopStartBoatDriver(P)
	local V, s = P.theVehicle, COOP_StartBoat;
	return V and V.driverT and V.driverT.entity == P and (V.COOP_StartBoat or (s and V == s.e));
end
function CoopStartBoats()
	if (_time < 60) then CoopWrapAddPlayer(); end -- the level's boats are there from its start
	local s = COOP_StartBoat;
	if (not s) then return; end
	-- the window counts from the end of the wait (its gather keeps the players in their start
	-- boats: before, it took a client seated while the third one was coming out of his boat to the
	-- host's; 2026-12-05, tests/start-boats.txt)
	if (COOP_WaitDone and not s.open) then s.open = 1; s.t = max(s.t, _time); end
	local seat = s.seat;
	s.seat = {};
	for id, pid in seat do
		local g, P = System:GetEntity(id), System:GetEntity(pid);
		if (g and P and P.cnt and P.cnt.health > 0 and not P.theVehicle) then
			local t = VC.GetAvailablePosition(g, P);
			if (t) then
				P.cnt.use_pressed = nil;
				t.entity = P;
				VC.AddUserT(g, t);
				CoopMonEvent("S", "start boat "..g:GetName().." for "..P:GetName());
			end
		end
	end
	if (COOP_WaitDone and _time > s.t + COOP_START_BOAT_TIME) then return; end
	local taken;
	for k, P in CoopPlayers() do
		if (not s.given[P.id] and P.cnt and P.cnt.health > 0 and not P.theVehicle and CoopDist2(P:GetPos(), s.pos) < 100) then
			if (not taken) then
				taken = {};
				for i, b in System:GetEntities() do
					if (b.driverT) then taken[getn(taken) + 1] = new(b:GetPos()); end
				end
			end
			local c = CoopStartBoatPlace(s, taken);
			if (not c) then
				if (not s.full) then System:LogAlways("coop: no place for a start boat"); s.full = 1; end
				return;
			end
			local ang = {x = s.ang.x, y = s.ang.y, z = s.ang.z};
			local g = CoopSpawnLike("InflatableBoat", s, c); -- like the host's boat
			if (not g) then System:LogAlways("coop: could not spawn a start boat"); return; end
			g:SetAngles(ang);
			g:EnableSave(0);
			g.COOP_StartBoat = 1;
			g.COOP_Start = {pos = new(c), ang = ang, src = s.src, props = s.props, propsi = s.propsi};
			COOP_Drops[g.id] = {born = _time, t = _time, boat = 1, x = c.x, y = c.y, z = c.z};
			taken[getn(taken) + 1] = c;
			s.given[P.id] = 1;
			s.seat[g.id] = P.id;
		end
	end
end
CoopWrapAddPlayer();

-- Level scripts move _localplayer (on the server: the host only) at a cutscene. Wrap exactly
-- those Mission functions (level survey in NOTES) and bring the others to the host's spot right
-- after them. A generic SetPos watch on the host fired at other moves too and put a client
-- into a wall. The Mission table is new on every level, so the flag lives in it.
COOP_CUTSCENE_MOVES = {"Event_Moveplayer", "Event_MoveplayerStartCutscene", "Event_MoveValForVaccine",
	"Event_MoveplayerControlCenter", "Event_MoveplayerHackingComputer", "Event_MoveplayerOutpostCoords",
	"Event_CutScene01", "Event_CutScene02", "moveplayercam"}
function CoopWrapCutsceneMoves()
	if (not Mission or Mission.COOP_MovesWrapped) then return; end
	Mission.COOP_MovesWrapped = 1;
	for i = 1, getn(COOP_CUTSCENE_MOVES) do
		local name = COOP_CUTSCENE_MOVES[i];
		local old = Mission[name];
		if (old) then
			Mission[name] = function(self, a, b)
				local r = %old(self, a, b);
				if (_localplayer) then
					CoopGather(_localplayer);
					CoopMonEvent("S", "gather after "..%name);
				end
				return r;
			end
		end
	end
end

-- Checkpoints: a mission's save trigger calls GameEvent:Event_Save, which starts a timer; its
-- OnTimer saves the respawn point at _localplayer's spot: the host's (on a dedicated server
-- nobody's, and it failed). The engine keeps the OnTimer it found when the entity was made, so a
-- wrapped OnTimer never ran: a joined player's checkpoint saved where the host stood, and he came
-- back there (owner's playtest 2026-11-20, tests/checkpoint-client.txt). Event_Save is called from
-- Lua: it runs both timer steps at once, with the player who reached the checkpoint as _localplayer.
function CoopCheckpointPlayer(e, sender)
	local alive = function(P) return type(P) == "table" and P.classname == "Player" and not P.ai and BasicPlayer.IsAlive(P) and P; end
	if (alive(sender)) then return sender; end
	-- who set the chain off (COOP LevelEnd COOP_BroadcastEvent: a player walking into a trigger, kept
	-- along DelayTriggers), if recent
	local c = COOP_CurrentCause or e.COOP_Cause;
	if (c and alive(c.P) and _time >= c.t and _time - c.t <= (COOP_EXIT_CAUSE_AGE or 60)) then return c.P; end
	if (type(sender) == "table" and sender.GetPos) then
		-- an area trigger on a server is "entered" by itself: the ASI names the player whose areas it
		-- updates (COOP_AreaUser, as COOP LevelEnd)
		if (sender.Who == sender and COOP_AreaUser and alive(System:GetEntity(COOP_AreaUser))) then return System:GetEntity(COOP_AreaUser); end
		if (alive(sender.Who)) then return sender.Who; end
		return CoopNearestPlayer(sender);
	end
	return CoopNearestPlayer(e);
end
function CoopWrapGameEvent(e)
	e.COOP_Wrapped = 1;
	local old = e.Event_Save;
	e.Event_Save = function(self, sender)
		local saved = _localplayer;
		local P = CoopCheckpointPlayer(self, sender);
		_localplayer = P or saved;
		-- a dedicated server has no player of its own: Game:TouchCheckPoint reads it (SDK
		-- CScriptObjectGame::TouchCheckPoint, GetMyPlayer) and would crash; a multiplayer game does
		-- not save the engine's way anyway
		local touch = Game.TouchCheckPoint;
		if (not saved) then Game.TouchCheckPoint = function() end; end
		call(function(self, sender, old)
			old(self, sender); -- the stock one: starts the timer
			self:KillTimer(); -- never left to the stock OnTimer (the host's spot, or none)
			if (_localplayer and self.OnTimer) then
				self:OnTimer(); -- Game:OnBeforeSave, bSaveNow
				self:KillTimer();
				if (self.bSaveNow) then self:OnTimer(); end -- the respawn point, AI:Checkpoint, the save
			end
		end, {self, sender, %old}, "x", function(msg) System:LogAlways("coop: checkpoint error: "..tostring(msg)); end);
		Game.TouchCheckPoint = touch;
		if (_LastCheckPPos and P) then
			CoopMonEvent("S", format("checkpoint %s by %s at %.1f,%.1f,%.1f", self:GetName(), P:GetName(), _LastCheckPPos.x, _LastCheckPPos.y, _LastCheckPPos.z));
		end
		_localplayer = saved;
	end
end
-- Proximity triggers with bOnlyMyPlayer (19 of 20 maps, up to 41 on Carrier, the end of Training
-- among them) accept only _localplayer in IsValidSource: the host on a listen server, nobody on a
-- dedicated one. Any player is "my player" in coop: check with the entering one as _localplayer.
function CoopWrapProximity(e)
	e.COOP_ProxWrapped = 1;
	local old = e.IsValidSource;
	e.IsValidSource = function(self, entity)
		local saved = _localplayer;
		if (entity and entity.type == "Player" and not entity.ai) then _localplayer = entity; end
		local r = call(%old, {self, entity}, "x", function(msg) System:LogAlways("coop: trigger error: "..tostring(msg)); end);
		_localplayer = saved;
		return r or 0;
	end
end
-- Use-button triggers (alarm switches, elevators, key doors: bActivateWithUseButton) remember the
-- first player in as self.Who and check only its use key and keycards: a second player could not
-- use it (their boxes are often 0.2-1 m, two players do not even fit), and a dead Who held it for
-- good. As in Sven Co-op, every living player at the box can press use, and a key counts for the
-- one who presses; the box empties when nobody is left there. The state tables are shared by every
-- entity of a class, so their functions are wrapped once (on the server).
-- CoopUseGap: how far P's body (0.45 m around its feet, 1.8 m up) is from the trigger's box, below 0
-- when it reaches into it. The box is centred on the entity and lies along the world axes, turned
-- or not: the engine lets players in that way (observed on turned boxes, tests/use-rotated.txt).
function CoopUseGap(self, P)
	local p = self:GetPos(); -- GetPos returns one shared table: copy before the next call
	local px, py, pz = p.x, p.y, p.z;
	local q = P:GetPos();
	local d = self.Properties;
	return max(abs(q.x - px) - d.DimX / 2 - 0.45, abs(q.y - py) - d.DimY / 2 - 0.45, q.z - pz - d.DimZ / 2, pz - d.DimZ / 2 - q.z - 1.8);
end
-- CoopUseNear: does P's body reach the trigger's box grown by m?
function CoopUseNear(self, P, m)
	return CoopUseGap(self, P) <= m;
end
-- Is another use button that P is at nearer to P? A press goes to the nearest one: buttons close
-- together (a lift's call button and its panel either side of a wall) would all fire at once.
-- Inside two boxes at once both fire, as in the stock game. A button counts while it was waiting
-- for use in the last half second: the nearer one may have fired earlier in this very frame.
COOP_UseOn = {};
function CoopUseCloser(self, P)
	local g = max(CoopUseGap(self, P), 0);
	for id, o in COOP_UseOn do
		if (o ~= self and o.COOP_UseAt >= _time - 0.5 and System:GetEntity(id) == o and max(CoopUseGap(o, P), 0) < g) then return 1; end
	end
end
-- Is a living player other than except in the trigger's box (the body reaching 0.2 m around it:
-- the engine counts the player's bounding box)?
function CoopPlayerIn(self, except)
	for i, P in CoopPlayers() do
		if (P ~= except and P.cnt and P.cnt.health > 0 and CoopUseGap(self, P) <= 0.2 and self:IsValidSource(P) ~= 0) then return 1; end
	end
end
-- Once a second: an Occupied trigger held by a player with no living player left in it starts its
-- leave timer, as the stock leave would.
function CoopSweepOccupied(e)
	local w = e.Who;
	if (e.COOP_Leaving or not (w and w.type == "Player" and not w.ai) or e:GetState() ~= "Occupied" or CoopPlayerIn(e)) then return end
	e.COOP_Leaving = 1;
	e:SetTimer(max(e.Properties.ExitDelay, 0.01) * 1000);
end
function CoopWrapUseStates(e)
	local U, O = e.OccupiedUse, e.Occupied;
	U.COOP_UseWrapped = 1;
	-- pressed from the edge, outside the box itself: no leave event will come to end the Occupied
	-- state of a reusable trigger, so start its leave timer (Occupied.OnTimer) when it begins
	-- (GotoState from OnUpdate takes effect after the update returns)
	local begin = O.OnBeginState;
	O.OnBeginState = function(self)
		self.COOP_Leaving = nil;
		local r = %begin(self);
		if (self.COOP_EdgePress) then
			self.COOP_EdgePress = nil;
			self.COOP_Leaving = 1;
			self:SetTimer(max(self.Properties.ExitDelay, 0.01) * 1000);
		end
		return r;
	end
	-- Occupied keeps one player (Who), and anybody leaving starts the leave timer: with another
	-- player still inside it emptied. A player still inside keeps it now; the sweep
	-- (CoopSweepOccupied) ends it once no living player is left, which also covers a player
	-- dying inside (the dead are not valid sources, no leave comes for them).
	local leave = O.OnLeaveArea;
	O.COOP_LeaveWrapped = 1;
	O.OnLeaveArea = function(self, entity, areaId)
		if (entity and entity.type == "Player" and not entity.ai and CoopPlayerIn(self, entity)) then return end
		if (self:IsValidSource(entity) ~= 0) then self.COOP_Leaving = 1; end -- the stock one starts the timer
		return %leave(self, entity, areaId);
	end
	U.OnLeaveArea = function(self, entity, areaId) end -- the update decides who is still there
	local update = U.OnUpdate;
	U.OnUpdate = function(self)
		self.WhoID = nil; -- a Who saved by OnSave may name a player of another session
		self.COOP_EdgePress = nil; -- still here: the last press did not fire (no key)
		local presser, n, inside = nil, 0, nil;
		local key = self.bLocked == 1 and self.Properties.iNeededKey;
		local text = self.Properties.TextInstruction or "";
		if (self.COOP_GateWait and self.COOP_GateWait.t > _time) then text = self.COOP_GateWait.text; end
		local hint = (self.COOP_HintAt or 0) <= _time;
		COOP_UseOn[self.id], self.COOP_UseAt = self, _time;
		for i, P in CoopPlayers() do
			if (P.cnt and P.cnt.health > 0 and CoopUseNear(self, P, 0.5)) then
				n = n + 1;
				if (CoopUseNear(self, P, -0.45)) then inside = 1; end
				-- two pressing at a locked door: the one with the key
				if (P.cnt.use_pressed and not (presser and key and P.keycards and P.keycards[key] ~= 1)
					and not CoopUseCloser(self, P)) then presser = P; end
				if (text ~= "") then
					if (P == _localplayer) then
						Hud.label = text;
					elseif (hint) then
						local slot = Server:GetServerSlotByEntityId(P.id);
						if (slot) then slot:SendCommand("MHUD label "..text); end
					end
				end
			end
		end
		if (hint) then self.COOP_HintAt = _time + 1; end
		if (n == 0) then
			COOP_UseOn[self.id] = nil;
			self:GotoState("Empty");
		elseif (presser) then
			if (self.COOP_Gate and not CoopGateOpen(self)) then return end
			self.Who = presser; -- the stock update goes on with its use key and keycards
			if (not inside and self.Properties.bTriggerOnce ~= 1) then self.COOP_EdgePress = 1; end
			return %update(self);
		end
	end
end
-- a hint line for a joined player's screen (MHUD label, COOP ClientStuff keeps it 1.5 s): once a
-- second per player and holder, as the holder asks for it every frame. The stock doors show theirs
-- from their server state to _localplayer only; the COOP copies of Door.lua and AutomaticDoor.lua
-- send it to the others with this (owner's playtest 2026-11-24, item 10).
function CoopSendHint(holder, P, text)
	if (not P or P == _localplayer or P.ai or P.type ~= "Player" or not text or text == "") then return end
	local at = holder.COOP_HintTo or {};
	holder.COOP_HintTo = at;
	if ((at[P.id] or 0) > _time) then return end
	at[P.id] = _time + 1;
	local slot = Server:GetServerSlotByEntityId(P.id);
	if (slot) then slot:SendCommand("MHUD label "..text); end
end
-- Holds: a zone trigger whose event shuts the others out (Training: ProximityTrigger83 plays
-- falldown, planks come down into the passage from the start, at x 336.9-337.0; one player went
-- ahead and the other was cut off, owner's playtest 2026-11-24, item 19). Its Enter waits until
-- every player is past it (alive, within COOP_HOLD_RADIUS of it and on its far side), or
-- COOP_HOLD_TIME seconds; then the living ones not past it are brought to spots on the far side,
-- the respawn point goes there (a dead one came back on the start side) and the event goes out
-- (owner's decision 2026-11-29: wait for all, with a timer). Those past it are told how many are
-- there. Per map, by trigger name: the far side as a bound on one axis (x >= 338.5: the planks lie
-- west of it, the route comes from the west), spots walked to in the harness (2026-11-29, floor
-- z 31.63).
COOP_HOLDS = {training = {ProximityTrigger83 = {axis = "x", from = 338.5, spots = {
	{x = 341.4, y = 1056.0, z = 31.9}, {x = 341.4, y = 1057.2, z = 31.9}, {x = 342.4, y = 1056.0, z = 31.9},
	{x = 342.4, y = 1057.2, z = 31.9}, {x = 343.4, y = 1056.0, z = 31.9}, {x = 343.4, y = 1057.2, z = 31.9}}}}}
COOP_HOLD_RADIUS = 30
COOP_HOLD_TIME = 60
COOP_HoldList = {} -- id -> trigger; this file runs on every map load
-- From COOP_BroadcastEvent (LevelEnd.lua): 1 when the event is held back
function CoopHoldEvent(sender, event)
	if (event ~= "Enter" or sender.COOP_HoldDone or not sender.GetName or not Game:IsServer()) then return; end
	local m = COOP_HOLDS[strlower(tostring(COOP_Map))];
	local h = m and m[sender:GetName()];
	if (not h) then return; end
	if (not sender.COOP_Hold) then
		local P = sender.Who;
		if (not (type(P) == "table" and P.classname == "Player" and not P.ai)) then P = nil; end
		sender.COOP_Hold = {t = _time + COOP_HOLD_TIME, def = h};
		COOP_HoldList[sender.id] = sender;
		CoopMonEvent("S", "hold "..sender:GetName().." by "..(P and P:GetName() or "-"));
	end
	return 1;
end
-- is P past the trigger e (at x, y, z) of hold def h?
function CoopHoldPast(h, P, x, y, z)
	if (not (P.cnt and P.cnt.health > 0)) then return; end
	local q = P:GetPos();
	local r2 = COOP_HOLD_RADIUS * COOP_HOLD_RADIUS;
	if ((q.x - x) * (q.x - x) + (q.y - y) * (q.y - y) + (q.z - z) * (q.z - z) >= r2) then return; end
	return q[h.axis] >= h.from;
end
function CoopHoldTick()
	local done, nd = {}, 0;
	for id, e in COOP_HoldList do
		local h = e.COOP_Hold.def;
		local p = e:GetPos();
		local x, y, z = p.x, p.y, p.z; -- GetPos returns a shared table
		local all, past, away, na = 0, {}, {}, 0;
		for i, P in CoopPlayers() do
			all = all + 1;
			if (CoopHoldPast(h, P, x, y, z)) then
				past[getn(past) + 1] = P;
			elseif (P.cnt and P.cnt.health > 0) then
				na = na + 1;
				away[na] = P;
			end
		end
		-- a dead player is not past it: the wait goes on while it respawns
		if ((all > 0 and getn(past) == all) or _time >= e.COOP_Hold.t) then
			nd = nd + 1;
			done[nd] = {e = e, away = away, n = getn(past), all = all};
		else
			local text = format("Waiting for players: %d/%d (%d s)", getn(past), all, max(ceil(e.COOP_Hold.t - _time), 0));
			for i = 1, getn(past) do
				if (past[i] == _localplayer) then Hud.label = text; else CoopSendHint(e, past[i], text); end
			end
		end
	end
	-- after the loop: the event may start another hold (a new key while traversing is undefined)
	for k = 1, nd do
		local d = done[k];
		local e, h = d.e, d.e.COOP_Hold.def;
		COOP_HoldList[e.id] = nil;
		e.COOP_HoldDone, e.COOP_Hold = 1, nil;
		local n = getn(h.spots);
		for i = 1, getn(d.away) do CoopMovePlayer(d.away[i], h.spots[mod(i - 1, n) + 1]); end
		local s = h.spots[1];
		_LastCheckPPos, _LastCheckPAngles = {x = s.x, y = s.y, z = s.z}, {x = 0, y = 0, z = 0};
		CoopMonEvent("S", format("hold %s over: %d/%d past, brought %d", e:GetName(), d.n, d.all, getn(d.away)));
		e.Who = nil; -- set when it was entered, up to COOP_HOLD_TIME ago: that entity may be gone
		BroadcastEvent(e, "Enter");
	end
end
-- Gates: use triggers whose event shuts the others out for good (2026-11-18, docs/findings.md:
-- the Regulator computer deactivates its room's door, AutomaticDoor7, behind the one at it). As
-- Synergy's trigger_coop: a press works only with more than half of the living players in the
-- gate's zone, a rectangle on the floor every player sees outlined in sparks (GATE, COOP
-- ClientStuff); until then the one pressing is told how many are there. When it fires, the others
-- are brought into the zone (spots 1 m apart: players do not pass through each other) and its
-- centre is the respawn point. Per map (COOP_Map), by trigger name: x1..x2, y1..y2 = the zone
-- along the world axes, z = its floor; a player counts within 1 m of it and 2 m up or down, or at
-- the trigger itself (the one pressing). s, if given: a smaller rectangle in the zone for the
-- spots, where nothing stands in the way of the players brought (else the zone itself).
-- Regulator: the zone is the raised floor in front of the computer, between the railing and the
-- wall, from the console to the vent door (6.3 x 3.3 m, 18 spots; seen on screenshots 2026-11-18,
-- runs/20261118-204248; floor z 54.08 probed by dropping a player over x 1905.5-1909, y 715-718).
-- Cooler: the flood valve (ProximityTrigger36) locks the tank hall's doors 51, 84 and 85
-- (ForceClose) on the ones outside (2026-12-06, tests/softlock-cooler-valve.txt). The zone is the
-- whole walkway along the hall's north wall, between the railing and the wall, the valve in the
-- middle (28.5 x 4 m, room for 32 and more; owner); floor z 34.0 mapped with rays down. Consoles
-- and pipes stand by the wall, so the spots are the two rows by the railing, y 1074 and 1075, from
-- x 311.5 (west of it the floor goes down to a stair) to 332.5: 44, each checked by putting a
-- player there (runs/20261206-021224). The respawn point is their centre, 322,1074.5.
-- ride, if given: the zone is a lift's floor that the trigger sends this many metres up or down
-- (negative: down). The respawn point is where the floor ends up, and the teleport watch does not
-- take the players brought for fallen through the ground when the floor takes them down.
-- Archive: the button in the end lift (ProximityTrigger53) sends AutomaticElevator12 16 m down to
-- the mission's end, one way, and its door (AutomaticDoor99) deactivates itself behind it
-- (2026-12-06, tests/softlock-archive-lift.txt). The zone is the cabin's floor, x 313-318.5,
-- y 1134.5-1141, z 87.1 (mapped with rays down; 30 spots).
COOP_GATES = {
	regulator = {ProximityTrigger_ExplosionMain = {x1 = 1904.0, y1 = 714.8, x2 = 1910.3, y2 = 718.1, z = 54.1}},
	cooler = {ProximityTrigger36 = {x1 = 305.0, y1 = 1073.4, x2 = 333.5, y2 = 1077.4, z = 34.0,
		s = {x1 = 311.0, y1 = 1073.5, x2 = 333.0, y2 = 1075.5}}},
	archive = {ProximityTrigger53 = {x1 = 313.0, y1 = 1134.5, x2 = 318.5, y2 = 1141.0, z = 87.1, ride = -16}},
}
COOP_GateList, COOP_GateN = {}, 0 -- this file runs on every map load
function CoopGateOf(e)
	local m = COOP_GATES[strlower(tostring(COOP_Map))];
	return m and m[e:GetName()];
end
-- is P within m metres of the zone g, dz up or down?
function CoopGateBox(g, P, m, dz)
	local q = P:GetPos();
	return q.x >= g.x1 - m and q.x <= g.x2 + m and q.y >= g.y1 - m and q.y <= g.y2 + m and abs(q.z - g.z) <= dz;
end
function CoopGateIn(e, P)
	return CoopUseNear(e, P, 0.5) or CoopGateBox(e.COOP_Gate, P, 1, 2);
end
-- living players, and those of them in the zone
function CoopGateCount(e)
	local alive, near = 0, 0;
	for i, P in CoopPlayers() do
		if (P.cnt and P.cnt.health > 0) then
			alive = alive + 1;
			if (CoopGateIn(e, P)) then near = near + 1; end
		end
	end
	return alive, near;
end
-- a gate that already fired (a coop save loaded after it brings back bTriggered of a one-shot)
function CoopGateSpent(e)
	return e.COOP_GateDone or (e.Properties.bTriggerOnce == 1 and e.bTriggered == 1);
end
function CoopGateOpen(e)
	if (CoopGateSpent(e)) then return 1; end -- the stock trigger decides (a one-shot does nothing)
	local alive, near = CoopGateCount(e);
	local need = floor(alive / 2) + 1;
	if (near >= need) then return 1; end
	if (not e.COOP_GateWait or e.COOP_GateWait.t <= _time) then
		CoopMonEvent("S", format("gate %s waits %d/%d", e:GetName(), near, need));
	end
	local text = format("Waiting for players: %d/%d", near, need);
	if (not e.COOP_GateWait or e.COOP_GateWait.t <= _time or e.COOP_GateWait.text ~= text) then
		e.COOP_HintAt = 0; -- the clients get the new text now
	end
	e.COOP_GateWait = {t = _time + 3, text = text};
end
function CoopWrapGate(e, g)
	e.COOP_Gate = g;
	COOP_GateN = COOP_GateN + 1;
	COOP_GateList[COOP_GateN] = e; -- not tinsert: its field "n" would show up in the loop
	local old = e.Event_Enter;
	e.Event_Enter = function(self, sender)
		local was, spent = self.Entered, CoopGateSpent(self);
		local r = %old(self, sender);
		if (was == 0 and self.Entered == 1 and not spent) then
			call(CoopGateFired, {self}, "x", function(msg) System:LogAlways("coop: gate error: "..tostring(msg)); end);
		end
		return r;
	end
end
-- Is P in the ring itself or at the button? (The count takes 1.5 m more, which may reach
-- through a wall: such a player is brought in all the same.)
function CoopGateInside(e, P)
	return CoopUseNear(e, P, 0.5) or CoopGateBox(e.COOP_Gate, P, 0, 1);
end
-- spots 1 m apart inside the zone (or its rectangle s), 0.5 m from its edges, the middle first
function CoopGateSpots(g)
	local r = g.s or g;
	local cx, cy = (r.x1 + r.x2) / 2, (r.y1 + r.y2) / 2;
	local nx, ny = floor(max(r.x2 - r.x1 - 1, 0)) + 1, floor(max(r.y2 - r.y1 - 1, 0)) + 1;
	local list, k = {}, 0;
	for j = 0, ny - 1 do
		for i = 0, nx - 1 do
			k = k + 1;
			list[k] = {x = cx + i - (nx - 1) / 2, y = cy + j - (ny - 1) / 2, z = g.z + 0.3};
		end
	end
	sort(list, function(a, b) return abs(a.y - %cy) + abs(a.x - %cx) < abs(b.y - %cy) + abs(b.x - %cx); end);
	return list, k;
end
-- Fired: the zone's centre (or that of its spots, s: the zone's may be by a wall) is the respawn
-- point, the living players not in it or at the button are brought to spots in it (one spot for
-- all stacked them up).
function CoopGateFired(e)
	e.COOP_GateDone, e.COOP_GateWait = 1, nil;
	Server:BroadcastCommand("GATE "..e.id.." off");
	local g = e.COOP_Gate;
	local L = e.Who;
	if (not (L and L.type == "Player" and not L.ai)) then L = nil; end
	local ang = {x = 0, y = 0, z = 0};
	if (L) then local t = L:GetAngles(); ang = {x = 0, y = 0, z = t.z}; end -- shared table: copy
	local r = g.s or g;
	_LastCheckPPos, _LastCheckPAngles = {x = (r.x1 + r.x2) / 2, y = (r.y1 + r.y2) / 2, z = g.z + (g.ride or 0) + 0.3}, ang;
	local list, k = {}, 0;
	for i, P in CoopPlayers() do
		if (P ~= L and P.cnt and P.cnt.health > 0 and not CoopGateInside(e, P)) then k = k + 1; list[k] = P; end
	end
	local spots, n = CoopGateSpots(g);
	for i = 1, k do
		CoopMovePlayer(list[i], spots[mod(i - 1, n) + 1], ang);
	end
	if (g.ride) then
		local brought = {};
		for i = 1, k do brought[list[i].id] = 1; end
		for i, slot in Server:GetServerSlotMap() do
			local w = COOP_TeleWatch[slot:GetId()];
			if (w and brought[slot:GetPlayerId()]) then w.ride = 1; end -- set just now by CoopMovePlayer
		end
	end
	local c = _LastCheckPPos;
	CoopMonEvent("S", format("gate %s fired by %s, brought %d, respawn at %.1f,%.1f,%.1f", e:GetName(), L and L:GetName() or "-", k, c.x, c.y, c.z));
end
-- every 2 s: the ring of each gate still waiting, to every player (a joining one gets it too)
function CoopGateTick()
	if (COOP_GateAt and COOP_GateAt > _time and COOP_GateAt - _time <= 2) then return; end -- _time restarts with a map load
	COOP_GateAt = _time + 2;
	for i = 1, COOP_GateN do
		local e = COOP_GateList[i];
		local g = e.COOP_Gate;
		if (System:GetEntity(e.id) == e and not CoopGateSpent(e) and e:GetState() ~= "Inactive") then
			Server:BroadcastCommand(format("GATE %d %.2f %.2f %.2f %.2f %.2f", e.id, g.x1, g.y1, g.x2, g.y2, g.z));
		end
	end
end
function CoopWrapBehaviour(bname, fname, old)
	local where = bname.."."..fname;
	return function(...)
		local saved, entity, where = _localplayer, arg[2], %where; -- Lua 4: upvalues reach one level only
		if (type(entity) == "table" and entity.id) then
			_localplayer = CoopAIPlayer(entity, arg[3]) or saved;
		end
		local r = call(%old, arg, "x", function(msg)
			if (not COOP_AIErrors[%where]) then
				COOP_AIErrors[%where] = 1;
				System:LogAlways("coop: AI error in "..%where..": "..tostring(msg));
			end
		end);
		_localplayer = saved;
		return r;
	end
end
if (not COOP_AIErrors) then COOP_AIErrors = {}; end

-- behaviours load on demand, so this runs once a second for new ones
-- AIBehaviour.DEFAULT.CONVERSATION_REQUEST(_INPLACE) index sender.CurrentConversation, which is nil
-- when the sender's conversation ended before the signal arrived (the original game has the same
-- race; with the wrapper below it showed up as one "attempt to index field `CurrentConversation'")
function CoopGuardConversation(b, fname)
	local old = b[fname];
	if (type(old) ~= "function") then return; end
	b[fname] = function(self, entity, sender)
		if (sender and not sender.CurrentConversation) then return; end
		return %old(self, entity, sender);
	end
end

function CoopWrapBehaviours()
	local d = AIBehaviour.DEFAULT;
	if (type(d) == "table" and not d.COOP_Wrapped) then -- before the loop below wraps every function
		CoopGuardConversation(d, "CONVERSATION_REQUEST");
		CoopGuardConversation(d, "CONVERSATION_REQUEST_INPLACE");
	end
	for bname, b in AIBehaviour do
		if (type(b) == "table" and not b.COOP_Wrapped) then
			b.COOP_Wrapped = 1;
			for fname, f in b do
				if (type(f) == "function") then b[fname] = CoopWrapBehaviour(bname, fname, f); end
			end
		end
	end
end
if (not COOP_OrigAnimKey) then
	COOP_OrigAnimKey = BasicPlayer.Server_EventHandler[ScriptEvent_AnimationKey];
end
BasicPlayer.Server_EventHandler[ScriptEvent_AnimationKey] = function(self, Params)
	if (not COOP_FakeKey and type(Params) == "table" and Params.number) then
		-- the real animation got there: drop the pending fake keyframe
		for i = getn(COOP_KeyDue), 1, -1 do
			local d = COOP_KeyDue[i];
			if (d.id == self.id and d.number == Params.number) then tremove(COOP_KeyDue, i); break; end
		end
	end
	return COOP_OrigAnimKey(self, Params);
end

-- Teammate bots (#CoopBot()): a mercenary spawned with the players' species (0; mercs are 1),
-- so it is a friend of the players and an enemy of the mercs. Once a second: shoot its
-- attention target if that is an enemy, else run to the nearest player.
-- ponytail: merc model and merc behaviours, leader by name (all players may be "Jack
-- Carver"); give it its own character/model if it should look and act like a teammate
COOP_Bots = {} -- this file runs on every map load; old ids would point at other entities
COOP_BOT_CLASSES = {"Grunt", "MercCover", "MercRear", "MercScout"}
COOP_BOT_FOLLOW = 5 -- metres: closer than this to its leader, it stays put
function CoopBotPipes()
	if (COOP_BotPipes) then return; end
	COOP_BotPipes = 1;
	AI:CreateGoalPipe("coop_follow");
	AI:PushGoal("coop_follow", "firecmd", 0, 0);
	AI:PushGoal("coop_follow", "run", 0, 1);
	AI:PushGoal("coop_follow", "acqtarget", 0, ""); -- the leader named in SelectPipe
	AI:PushGoal("coop_follow", "approach", 1, 4);
	AI:PushGoal("coop_follow", "timeout", 1, 0.5);
	AI:CreateGoalPipe("coop_fight");
	AI:PushGoal("coop_fight", "firecmd", 0, 1);
	AI:PushGoal("coop_fight", "timeout", 1, 1);
end

function CoopBot()
	local leader = _localplayer or COOP_AIPlayers[1];
	if (not leader) then System:LogAlways("coop_bot: no player to follow"); return; end
	local class;
	for i = 1, getn(COOP_BOT_CLASSES) do
		local c = getglobal(COOP_BOT_CLASSES[i]);
		if (type(c) == "table" and c.Properties and c.Properties.species) then class = COOP_BOT_CLASSES[i]; break; end
	end
	if (not class) then System:LogAlways("coop_bot: no mercenary class loaded on this map"); return; end
	CoopBotPipes();
	-- the spawned entity copies the class defaults: spawn it as the players' species
	local props = getglobal(class).Properties;
	local species = props.species;
	props.species = 0;
	local bot = Server:SpawnEntity(class);
	props.species = species;
	if (not bot) then System:LogAlways("coop_bot: could not spawn "..class); return; end
	local p = leader:GetPos();
	bot:SetPos({x = p.x + 2, y = p.y + 2, z = p.z + 1});
	bot:EnableSave(0);
	tinsert(COOP_Bots, bot.id);
	CoopMonEvent("S", "bot "..bot:GetName().." ("..class..")");
end
Game:AddCommand("coop_bot", "CoopBot()", "coop_bot: spawn a teammate bot that follows the nearest player");
Game:AddCommand("coop_expect", "COOP_ExpectPlayers = tonumber(%%) or 1", "coop_expect <n>: same as coop_minplayers");
Game:AddCommand("coop_minplayers", "COOP_ExpectPlayers = tonumber(%%) or 1", "coop_minplayers <n>: a map starts when n players are in (COOP_ExpectTimeout s at most)");
-- console commands do nothing in the game client (NOTES: coop_map), so the host types #CoopStart()
function CoopStart() COOP_ForceStart = 1; end
Game:AddCommand("coop_start", "CoopStart()", "coop_start: start the map now, without waiting for more players (#CoopStart() in the game)");

function CoopUpdateBots()
	local keep = {};
	for i = 1, getn(COOP_Bots) do
		local bot = System:GetEntity(COOP_Bots[i]);
		if (bot and bot.cnt and bot.cnt.health > 0) then
			tinsert(keep, bot.id);
			local t = AI:GetAttentionTargetOf(bot.id);
			if (type(t) == "table" and t.Properties and t.Properties.species and t.Properties.species ~= 0
				and t.cnt and t.cnt.health and t.cnt.health > 0) then
				bot:SelectPipe(0, "coop_fight");
			else
				local leader = CoopNearestPlayer(bot);
				if (leader) then
					local p = bot:GetPos();
					local px, py = p.x, p.y; -- GetPos returns one shared table
					local q = leader:GetPos();
					if ((px-q.x)*(px-q.x) + (py-q.y)*(py-q.y) > COOP_BOT_FOLLOW*COOP_BOT_FOLLOW) then
						bot:SelectPipe(0, "coop_follow", leader:GetName());
					end
				end
			end
		end
	end
	COOP_Bots = keep;
end

-- Weapons carry over to the next level, as in the single-player story. At a mission end the
-- server remembers every player's equipment under the player's key (CoopSetKey); on the next
-- level, once that player is alive, the level's own starting weapons are replaced by it. Single
-- player does this for its _localplayer only (SavePlayerElements/LoadPlayerElements), and in
-- co-op the host got the level's defaults. A player who leaves keeps the equipment too and gets
-- it back on joining again, on this map or a later one; saves keep it for every player who ever
-- joined (CoopSave), so a server started from a save a week later still has it.
-- Kept in globals: they survive the map load.
-- What single player keeps (SDK ScriptObjectPlayer.cpp): weapons, ammo, the rounds in every
-- weapon's clips and its fire mode, the selected weapon, armor, binoculars, flashlight and the
-- items table (cryvision goggles); health comes back full.
-- What P carries, or the save point a respawn is owed while CoopApplyLoadouts has not given it yet
-- (up to a second): a save or a map change in that second kept the mission's starting equipment.
function CoopKeyLoadout(key, P)
	local L = key and COOP_RespawnOwed[key] and (COOP_RespawnLoadout[key] or COOP_SavePoint[key]);
	if (L) then return L; end
	return CoopCollectLoadout(P);
end
function CoopCollectLoadout(P)
	if (not (P and P.cnt and P.cnt.GetWeaponsSlots)) then return; end
	-- the selected weapon keeps its ammo in cnt.ammo / cnt.ammo_in_clip, not in P.Ammo
	if (P.Ammo and P.cnt.weapon) then
		call(BasicPlayer.SyncCachedAmmoValues, {P}, "x", function(msg) System:LogAlways("coop: ammo sync error: "..tostring(msg)); end);
	end
	local names, clips = {}, {};
	for k, w in P.cnt:GetWeaponsSlots() do
		if (type(w) == "table" and w.name) then
			names[getn(names) + 1] = w.name;
			local def = WeaponClassesEx[w.name];
			local ws = def and P.WeaponState and P.WeaponState[def.id];
			if (ws and type(ws.AmmoInClip) == "table") then clips[w.name] = {fm = ws.FireMode, clip = new(ws.AmmoInClip)}; end
		end
	end
	local cur = P.cnt.weapon;
	return {weapons = names, ammo = new(P.Ammo or {}), current = (type(cur) == "table" and cur.name) or names[1],
		clips = clips, grenadetype = P.cnt.grenadetype, armor = P.cnt.armor, binoculars = P.cnt.has_binoculars, flashlight = P.cnt.has_flashlight,
		items = new(P.items or {})};
end

-- replace the player's weapons by the loadout L (CoopCollectLoadout; an old save has only
-- weapons, ammo and current), in LoadPlayerElements' order: the weapon is put away first, so
-- that selecting it again reads the carried ammo instead of keeping the level's in cnt.ammo
function CoopGiveLoadout(P, L)
	P.cnt:SetCurrWeapon(); -- no weapon: the selected one writes its cached ammo back now, not later
	local keep = {};
	for k = 1, getn(L.weapons) do keep[L.weapons[k]] = 1; end
	for k, w in P.cnt:GetWeaponsSlots() do -- drop the level's starting weapons we did not carry
		if (type(w) == "table" and w.name and not keep[w.name] and WeaponClassesEx[w.name]) then
			P.cnt:MakeWeaponAvailable(WeaponClassesEx[w.name].id, 0);
		end
	end
	for k = 1, getn(L.weapons) do
		local def = WeaponClassesEx[L.weapons[k]];
		if (def) then
			Game:AddWeapon(L.weapons[k]);
			P.cnt:MakeWeaponAvailable(def.id, 1);
			-- a weapon's state is made when it is first selected, and loads its first clip from
			-- P.Ammo: make it now, before the ammo is set (else a clip of ammo was lost)
			if (P.WeaponState and not P.WeaponState[def.id]) then BasicPlayer.ScriptInitWeapon(P, L.weapons[k]); end
		end
	end
	for ammotype, n in P.Ammo do P.Ammo[ammotype] = 0; end -- as single player: only what was carried
	for ammotype, n in L.ammo do P.Ammo[ammotype] = n; end
	for name, c in (L.clips or {}) do
		local def = WeaponClassesEx[name];
		local ws = def and P.WeaponState and P.WeaponState[def.id];
		if (ws) then ws.FireMode = c.fm; ws.AmmoInClip = new(c.clip); end
	end
	-- the thrown grenade's count is cached in cnt too (the rocks' as a byte: 255 at most)
	local gt = L.grenadetype;
	if (not (gt and GrenadesClasses[gt] and (P.Ammo[GrenadesClasses[gt]] or 0) > 0)) then
		gt = 1; -- the rock
		for id = 2, getn(GrenadesClasses) do
			if ((P.Ammo[GrenadesClasses[id]] or 0) > 0) then gt = id; break; end
		end
	end
	P.cnt.grenadetype = gt;
	P.cnt.numofgrenades = P.Ammo[GrenadesClasses[gt]] or 0;
	if (L.armor) then P.cnt.armor = L.armor; end
	local slot = Server:GetServerSlotByEntityId(P.id);
	if (L.binoculars == 1 and P.cnt.has_binoculars ~= 1) then
		P.cnt:GiveBinoculars(1);
		if (slot) then slot:SendCommand("GI B"); end
	end
	if (L.flashlight == 1 and P.cnt.has_flashlight ~= 1) then
		P.cnt:GiveFlashLight(1);
		if (slot) then slot:SendCommand("GI F"); end
	end
	if (L.items and P.items) then
		for k, v in L.items do P.items[k] = v; end
		if (L.items.heatvisiongoggles and slot) then slot:SendCommand("GI C"); end
	end
	if (L.current and WeaponClassesEx[L.current]) then P.cnt:SetCurrWeapon(WeaponClassesEx[L.current].id);
	else P.cnt:SelectFirstWeapon(); end
	P.COOP_Carried = 1; -- CoopApplyPrefs: keep these, only refill the ammo
end

-- Who the player in a server slot is: the key sent by COOP ClientStuff ("COOPID", the Steam
-- ID or the name). A client without it is known by its slot number for this session only.
if (not COOP_SlotKeys) then COOP_SlotKeys = {}; end -- server slot id -> key
if (not COOP_KeyWait) then COOP_KeyWait = {}; end -- server slot id -> _time its player was first seen without a key
if (not COOP_Progress) then COOP_Progress = {}; end -- key -> loadout (CoopCollectLoadout)
if (not COOP_Owed) then COOP_Owed = {}; end -- key -> 1: give COOP_Progress[key] to that player's next spawn
-- key -> loadout at the last save point (a save, F6, a checkpoint, the map change, a loaded save's
-- record): what a respawn gives, as single player reloads it (owner's decision 2026-11-12). Not
-- COOP_Progress, which also takes everybody's current equipment when anyone leaves (CoopWriteProgress).
-- CoopMap empties it for a new game.
if (not COOP_SavePoint) then COOP_SavePoint = {}; end
if (not COOP_RespawnOwed) then COOP_RespawnOwed = {}; end -- key -> 1: give COOP_RespawnLoadout[key] to the new entity
if (not COOP_RespawnLoadout) then COOP_RespawnLoadout = {}; end -- key -> the loadout a respawn gives (CoopDeathLoadout)
COOP_KEY_WAIT = 5 -- seconds to wait for COOPID before falling back to the slot number

function CoopSetKey(server_slot, cmd)
	local s, e, key = strfind(cmd, "^COOPID%s+(.-)%s*$");
	-- any client's text (it goes to saves and logs): letters, digits, spaces and "_.-" (a SteamID,
	-- or the player name), 40 at most (tests/name-host.txt)
	key = strsub(gsub(key or "", "[^%w _%.%-]", ""), 1, 40);
	if (key == "") then return; end
	local id = server_slot:GetId();
	local base, n = key, 1;
	for sid, k in COOP_SlotKeys do -- two players asked for the same name: the second is someone else
		if (sid ~= id and k == key) then n = n + 1; key = base.."#"..n; end
	end
	if (COOP_SlotKeys[id] ~= key) then CoopMonEvent("S", "key slot "..id.." "..key); end
	COOP_SlotKeys[id] = key;
	if (CoopCheckBan(server_slot, key)) then return; end
	CoopSendTaken(server_slot, key); -- the level pickups he took before
end

-- the slot's key, or nil while its COOPID may still come
function CoopSlotKey(slot)
	local id = slot:GetId();
	if (COOP_SlotKeys[id]) then return COOP_SlotKeys[id]; end
	COOP_KeyWait[id] = COOP_KeyWait[id] or _time;
	if (_time < COOP_KeyWait[id]) then COOP_KeyWait[id] = _time; end -- _time restarted with a map load
	if (_time - COOP_KeyWait[id] >= COOP_KEY_WAIT) then return "slot"..id; end
end

-- remember the player's equipment and owe it to the next spawn under the same key
function CoopKeepLoadout(slot)
	local key = COOP_SlotKeys[slot:GetId()] or "slot"..slot:GetId();
	local P = System:GetEntity(slot:GetPlayerId());
	if (P and P.cnt and BasicPlayer.IsAlive(P)) then COOP_Progress[key] = CoopKeyLoadout(key, P); end
	if (COOP_Progress[key]) then COOP_Owed[key] = 1; end -- a dead player gets what was kept last
end

-- Keycards, mission objects (PickupGeneric) and explosives (PickupExplo) (docs/specs/mission-items.md):
-- a player respawns as a new entity without them (without even the tables: a pickup then failed on
-- nil), and a player who leaves took them along. Either could lock a door for good (one key per
-- door). Once a second each slot's are copied; a new entity of that slot gets them back first. A
-- leaving player's go to the nearest living player, or to the next one to spawn when nobody is
-- alive. They belong to the map: this file runs on every map load.
-- Level pickups for everyone (owner's decision 2026-11-21, docs/specs/playtest-2026-11-20.md item 28):
-- a weapon, ammo, armor, a medkit or the binoculars the map holds from the start, each player takes
-- his own copy of: it stays for the others and is hidden on the taker's machine only ("PHIDE",
-- COOP ClientStuff). Drops (spawned, ids from 65535 down) go to whoever is first, as before; keys,
-- mission objects and explosives (above) stay one for the team. Who took what is kept by player key
-- (a respawn or a reconnect takes nothing twice) and in the saves (CoopSave, CoopApplyMissionState).
-- BasePickup's Active state calls BasePickup.AttemptPick through the global table, so a wrap of it
-- reaches every pickup (a wrap of the state's own OnContact would not: the engine keeps those).
-- one for all: and every class with "KeyCard" in its name, and what never runs out (doesnt_expire)
COOP_PICKUP_TEAM = {PickupGeneric = 1, PickupExplo = 1, Checkpoint = 1, HealingPoint = 1}
COOP_PickTaken = {} -- level pickup id -> {player key = 1}; this file runs on every map load
function CoopIsMapPickup(e)
	return e.id < COOP_STATIC_IDS and not e.doesnt_expire and not COOP_PICKUP_TEAM[e.classname] and not strfind(strlower(tostring(e.classname)), "keycard");
end
function CoopPickKey(P)
	local slot = Server:GetServerSlotByEntityId(P.id);
	if (not slot) then return; end
	return COOP_SlotKeys[slot:GetId()] or "slot"..slot:GetId(), slot;
end
function CoopWrapPickups()
	if (not BasePickup or BasePickup.COOP_PickWrapped) then return; end
	BasePickup.COOP_PickWrapped = 1;
	COOP_OrigAttemptPick = BasePickup.AttemptPick;
	BasePickup.AttemptPick = function(self, collider, entering)
		if (type(collider) ~= "table" or collider.type ~= "Player" or collider.ai or not CoopIsMapPickup(self)) then
			return COOP_OrigAttemptPick(self, collider, entering);
		end
		-- the stock checks (BasePickup.AttemptPick)
		if (not collider.cnt or collider.cnt.health < 1 or collider.theVehicle) then return; end
		if (GameRules:IsInteractionPossible(collider, self) == nil) then return; end
		local key, slot = CoopPickKey(collider);
		if (not key) then return; end
		local taken = COOP_PickTaken[self.id] or {};
		if (taken[key]) then return; end -- his copy is gone
		-- his copy: what is left of it (a weapon he took only the ammo of), and his own "sent the
		-- message lately" time (binoculars, flashlight and goggles give nothing within 6 s of it)
		local a1, a2 = self.Properties.Amount, self.Properties.Amount2;
		self.COOP_Left, self.COOP_Last = self.COOP_Left or {}, self.COOP_Last or {};
		local left = self.COOP_Left[key];
		if (left) then self.Properties.Amount, self.Properties.Amount2 = left[1], left[2]; end
		self.lasttime = self.COOP_Last[key];
		self.ammopicked = nil;
		local picked = self:Pick(collider, entering, self.ammo_type, self.Properties.Amount);
		self.COOP_Last[key] = self.lasttime;
		local r1, r2 = self.Properties.Amount, self.Properties.Amount2;
		self.Properties.Amount, self.Properties.Amount2 = a1, a2; -- the next player's copy is a full one
		if (self.weapon and not picked and self.ammopicked) then -- no free slot or has it: only ammo
			self.COOP_Left[key] = {r1, r2}; -- the weapon stays his to take, with what ammo is left
		end
		self.ammopicked = nil;
		if (not picked) then return; end -- nothing, or only a weapon's ammo
		self.COOP_Left[key] = nil;
		-- the binoculars' and the flashlight's pick only sends "GI B" / "GI F": the taker's own
		-- machine gives them, the server's copy of a joined player never had them, so no save
		-- point and no map change kept them (owner's playtest 2026-11-24, item 6;
		-- tests/respawn-pickups.txt). The host's is its own player: given already.
		if (self.classname == "PickupBinoculars" and collider.cnt.has_binoculars ~= 1) then collider.cnt:GiveBinoculars(1); end
		if (self.classname == "PickupFlashlight" and collider.cnt.has_flashlight ~= 1) then collider.cnt:GiveFlashLight(1); end
		taken[key] = 1;
		COOP_PickTaken[self.id] = taken;
		if (not self.COOP_PickedOnce) then -- the mission hears of it once, as of the stock pick
			self.COOP_PickedOnce = 1;
			BroadcastEvent(self, "Picked");
		end
		slot:SendCommand("PHIDE 1 "..self.id); -- 1: just picked, with its sound
		CoopMonEvent("S", format("pickup %s by %s (%s)", self:GetName(), collider:GetName(), key));
	end
end
function CoopCopyTaken(t)
	local c = {};
	for id, keys in t do
		c[id] = {};
		for k, v in keys do c[id][k] = v; end
	end
	return c;
end
-- A respawn gives the save point's equipment back (CoopApplyLoadouts), as single player reloads
-- it; what was taken after the save point went with the death, and the copies stayed taken: they
-- were gone for that player for good (owner's playtest 2026-11-24, item 6: the binoculars and
-- weapons; tests/respawn-pickups.txt). Single player's reload puts them back on the map: here they
-- become that player's to take again, at the respawn itself (CoopOweSavePoint), with or without a
-- save point (before the first one the respawn gives the mission's start, so all of them), and
-- before a save in the second until the equipment is given could see them taken.
-- COOP_PickAtSave: key -> {pickup id = 1} at its save point (CoopSave; empty at a map's start: this
-- file runs on every map load; a loaded save's own).
COOP_PickAtSave = {}
function CoopPicksOf(key)
	local t = {};
	for id, keys in COOP_PickTaken do if (keys[key]) then t[id] = 1; end end
	return t;
end
function CoopUntakePicks(key, slot, L)
	local keep, list, k = COOP_PickAtSave[key] or {}, {}, 0;
	local kept = {}; -- the weapons the respawn keeps (CoopDeathLoadout): their pickups stay taken
	for i = 1, getn((L and L.weapons) or {}) do kept[L.weapons[i]] = 1; end
	for id, keys in COOP_PickTaken do
		if (keys[key] and not keep[id] and not CoopPickKept(System:GetEntity(id), L, kept)) then
			keys[key] = nil;
			k = k + 1;
			list[k] = tostring(id);
			-- a whole copy again, and no "given lately" time: binoculars, flashlight and goggles
			-- give nothing within 6 s of it and still count as picked
			local e = System:GetEntity(id);
			if (e) then
				if (e.COOP_Left) then e.COOP_Left[key] = nil; end
				if (e.COOP_Last) then e.COOP_Last[key] = nil; end
			end
		end
	end
	if (k > 0) then
		CoopSendPacked("PSHOW", list, slot);
		CoopMonEvent("S", format("respawn gives back %d pickups (%s)", k, key));
	end
end
function CoopPickKept(e, L, kept)
	if (not (e and L)) then return; end
	if (e.weapon and kept[e.weapon]) then return 1; end
	if (e.classname == "PickupBinoculars") then return L.binoculars == 1; end
	if (e.classname == "PickupFlashlight") then return L.flashlight == 1; end
	if (e.classname == "PickupHeatVisionGoggles") then return L.items and L.items.heatvisiongoggles; end
end
-- the copies a player took, hidden again on his machine (a reconnect, a save load)
function CoopSendTaken(slot, key)
	local list, k = {}, 0;
	for id, t in COOP_PickTaken do
		if (t[key]) then k = k + 1; list[k] = tostring(id); end
	end
	if (k > 0) then CoopSendPacked("PHIDE 0", list, slot); end
end
COOP_ITEM_TABLES = {"keycards", "objects", "explosives"}
COOP_Items = {} -- server slot id -> {eid = entity id, keycards = {...}, ...}
COOP_ItemsPool = nil -- a leaver's, while nobody was alive to take them
function CoopCopyItems(P)
	local c = {eid = P.id};
	for i, t in COOP_ITEM_TABLES do
		c[t] = {};
		for k, v in (P[t] or {}) do c[t][k] = v; end
	end
	return c;
end
-- give P the items in c (keys and objects by name; explosives are a list of up to 4 slots)
function CoopGiveItems(P, c)
	local got = nil;
	for i, t in COOP_ITEM_TABLES do
		P[t] = P[t] or {};
		for k, v in (c[t] or {}) do
			if (v == 1) then
				got = 1;
				if (t == "explosives") then
					local j = 1;
					while (P[t][j] == 1) do j = j + 1; end
					P[t][j] = 1;
				else
					P[t][k] = 1;
				end
			end
		end
	end
	return got;
end
function CoopKeepItems()
	for i, slot in Server:GetServerSlotMap() do
		local P = System:GetEntity(slot:GetPlayerId());
		if (P and P.type == "Player" and P.cnt) then
			local id = slot:GetId();
			for j, t in COOP_ITEM_TABLES do P[t] = P[t] or {}; end
			if (COOP_Items[id] and COOP_Items[id].eid ~= P.id) then CoopGiveItems(P, COOP_Items[id]); end -- respawned
			if (COOP_ItemsPool and P.cnt.health > 0) then CoopGiveItems(P, COOP_ItemsPool); COOP_ItemsPool = nil; end
			COOP_Items[id] = CoopCopyItems(P);
			if (P ~= _localplayer) then CoopSendItems(slot, P); end
		end
	end
end
-- A client's HUD draws its own player's items, which only the server's entity has (the pickups and
-- doors run there): send them on every change, and again to a new entity. "ITEMS <keys> <objects>
-- <explosives>": comma lists of what is held ("-" for none), the number of explosives.
COOP_ItemsSent = {} -- server slot id -> {eid =, s = the last line}

-- Each client's danger meter (COOP ClientStuff "PERC"): the AI perceive every player on their own,
-- and AI:GetPerception(<entity id>) gives that player's value (ASI FIX 15; nil for an id with no AI
-- object, so without the ASI, where the id is ignored and every client would get the host's, nothing
-- is sent). Asking also keeps the value updated, the host's too: the AI system updates its first
-- player only, a client once the host respawned. Four times a second, on a change.
COOP_PercSent, COOP_PercNext = {}, 0 -- server slot id -> {eid =, s = the last line}
function CoopSendPerception()
	if (_time < COOP_PercNext and COOP_PercNext - _time <= 0.25) then return; end
	COOP_PercNext = _time + 0.25;
	if (AI:GetPerception(0) ~= nil) then return; end
	if (_localplayer) then AI:GetPerception(_localplayer.id); end
	for i, slot in Server:GetServerSlotMap() do
		local P = System:GetEntity(slot:GetPlayerId());
		if (P and P ~= _localplayer and P.type == "Player") then
			local v = AI:GetPerception(P.id) or 0; -- nil: no AI object yet
			local s = format("PERC %.1f", (v < 0.05) and 0 or v); -- an unseen player's value starts as a denormal
			local id, sent = slot:GetId(), COOP_PercSent[slot:GetId()];
			if (not sent or sent.eid ~= P.id or sent.s ~= s) then
				COOP_PercSent[id] = {eid = P.id, s = s};
				slot:SendCommand(s);
			end
		end
	end
end
function CoopSendItems(slot, P)
	local csv = function(t)
		local s = "";
		for k, v in (t or {}) do if (v == 1) then s = s..((s == "") and "" or ",")..k; end end
		return (s == "") and "-" or s;
	end
	local n = 0;
	for k, v in (P.explosives or {}) do if (v == 1) then n = n + 1; end end
	local s = "ITEMS "..csv(P.keycards).." "..csv(P.objects).." "..n;
	local id, sent = slot:GetId(), COOP_ItemsSent[slot:GetId()];
	if (sent and sent.eid == P.id and sent.s == s) then return; end
	COOP_ItemsSent[id] = {eid = P.id, s = s};
	slot:SendCommand(s);
end
-- A respawn gets them back at once: a second later a save or a leave in between had lost them. The
-- stock respawn calls this before the slot points to the new entity.
-- It also starts the spawn protection (owner's decision 2026-11-19): no damage for COOP_SPAWN_SAFE
-- seconds (GameRules:OnDamage), as the checkpoints of Research and Regulator sit in fights and a
-- player respawned there died again within 3 s. A first spawn (a join, a new map) is one too.
COOP_SPAWN_SAFE = 5
COOP_DefaultRespawnPlayer = GameRules.RespawnPlayer; -- the single-player rules, loaded above
function GameRules:RespawnPlayer(server_slot, player)
	local r = COOP_DefaultRespawnPlayer(self, server_slot, player);
	if (player) then player.COOP_SafeUntil = _time + COOP_SPAWN_SAFE; end
	call(function(slot, P)
		for i, t in COOP_ITEM_TABLES do P[t] = P[t] or {}; end
		local c = COOP_Items[slot:GetId()];
		if (c and c.eid ~= P.id) then
			CoopGiveItems(P, c);
			COOP_Items[slot:GetId()] = CoopCopyItems(P);
		end
	end, {server_slot, player}, "x", function(msg) System:LogAlways("coop: respawn items error: "..tostring(msg)); end);
	return r;
end
-- The copy may be up to a second old (a key picked up just before dying, and a client respawns at
-- once: GameRules.TimeDied is set for the host's player only): take it from the dead body first,
-- which the stock respawn removes.
COOP_DefaultRequestRespawn = GameRules.OnClientRequestRespawn;
function GameRules:OnClientRequestRespawn(server_slot, requested_classid)
	local old, dead = server_slot:GetPlayerId(), {};
	call(function(slot)
		local P = System:GetEntity(slot:GetPlayerId());
		if (P and P.type == "Player") then COOP_Items[slot:GetId()] = CoopCopyItems(P); end
	end, {server_slot}, "x", function(msg) System:LogAlways("coop: respawn items error: "..tostring(msg)); end);
	call(function(slot) -- the dead body's weapons (MP drops none: GameRules.bSuppressDropWeapon)
		local P = System:GetEntity(slot:GetPlayerId());
		if (P and P.type == "Player" and P.cnt) then
			%dead.L = CoopCollectLoadout(P);
			%dead.alive = BasicPlayer.IsAlive(P);
		end
	end, {server_slot}, "x", function(msg) System:LogAlways("coop: death loadout error: "..tostring(msg)); end);
	local r = COOP_DefaultRequestRespawn(self, server_slot, requested_classid);
	call(CoopOweSavePoint, {server_slot, old, dead.L, dead.alive}, "x", function(msg) System:LogAlways("coop: respawn loadout error: "..tostring(msg)); end);
	return r;
end
-- the stock respawn gives the mission's starting equipment (on Training nothing): owe the
-- weapons of the death with the save point's ammo instead (CoopDeathLoadout), CoopApplyLoadouts
-- gives it
function CoopOweSavePoint(slot, old, dead, alive)
	if (slot:GetPlayerId() == old) then return; end -- not respawned yet (the first request, or too early)
	local key = CoopSlotKey(slot);
	if (not key) then return; end
	-- a request again right after the respawn respawns the new player once more (the stock respawn
	-- does not ask if he is dead): what the first one owes him stands
	if (alive and COOP_RespawnOwed[key]) then return; end
	if (dead) then
		CoopMonEvent("S", format("respawn of %s: %d weapons at the %s, binoculars %s", key, getn(dead.weapons), alive and "respawn" or "death", tostring(dead.binoculars)));
	end
	-- before any save point (a new game) the mission's start, as the stock respawn just gave it,
	-- with the weapons of the death: else their ammo came back with its pickups (review
	-- 2026-12-07). No weapons at the death: the stock respawn's equipment stands.
	local S = COOP_SavePoint[key];
	if (not S and dead and getn(dead.weapons) > 0) then
		S = CoopCollectLoadout(System:GetEntity(slot:GetPlayerId())) or {weapons = {}, ammo = {}};
	end
	local L = CoopDeathLoadout(S, dead);
	COOP_RespawnLoadout[key] = L;
	if (L) then COOP_RespawnOwed[key] = 1; end
	CoopUntakePicks(key, slot, L); -- what was taken after the save point and not kept (CoopPicksOf)
end
-- What a respawn gives (owner's decision 2026-12-06, "variant 2"): every weapon the player had
-- when he died, the binoculars, the flashlight and the goggles too; the ammo, the grenades and the
-- armor of the save point S (a weapon picked up after it keeps the rounds in its clip). No
-- weapons at the death: the save point's. The body holds no weapon (Dead.OnBeginState deselects
-- it): the one selected is the save point's if kept.
function CoopDeathLoadout(S, D)
	if (not (D and D.weapons and getn(D.weapons) > 0)) then return S; end
	local cur = D.current;
	for i = 1, getn(D.weapons) do if (D.weapons[i] == S.current) then cur = S.current; end end
	local L = {weapons = D.weapons, current = cur, ammo = new(S.ammo or {}), clips = {},
		grenadetype = S.grenadetype, armor = S.armor, items = new(S.items or {})};
	if (D.binoculars == 1 or S.binoculars == 1) then L.binoculars = 1; end
	if (D.flashlight == 1 or S.flashlight == 1) then L.flashlight = 1; end
	for k, v in (D.items or {}) do L.items[k] = v; end
	for name, c in (D.clips or {}) do L.clips[name] = (S.clips and S.clips[name]) or c; end
	return L;
end
-- In a save they are the team's: the host gets them all after the load (on a dedicated server the
-- first player to spawn), so they never wait for a player who does not come back.
function CoopTeamItems()
	local c = {};
	for i, P in CoopPlayers() do CoopGiveItems(c, CoopCopyItems(P)); end
	if (COOP_ItemsPool) then CoopGiveItems(c, COOP_ItemsPool); end
	return c;
end
-- a player leaves: the items go to the nearest living player
function CoopHandOverItems(slot)
	local id = slot:GetId();
	local P = System:GetEntity(slot:GetPlayerId());
	local c = (P and P.type == "Player") and CoopCopyItems(P) or COOP_Items[id];
	COOP_Items[id], COOP_ItemsSent[id] = nil, nil;
	if (not c) then return; end
	local p = P and P:GetPos() or {x = 0, y = 0, z = 0};
	local px, py, pz = p.x, p.y, p.z; -- GetPos returns a shared table
	local near, n = {}, 0; -- the living others, nearest first
	for i, Q in CoopPlayers() do
		if (Q ~= P and Q.cnt and Q.cnt.health > 0) then
			local q = Q:GetPos();
			n = n + 1;
			near[n] = {Q, (q.x-px)*(q.x-px) + (q.y-py)*(q.y-py) + (q.z-pz)*(q.z-pz)};
		end
	end
	sort(near, function(a, b) return a[2] < b[2]; end);
	local best = near[1] and near[1][1];
	if (best) then
		-- explosives up to 4 a player (PickupExplo takes no more), nearest first; the rest to the nearest
		local left = 0;
		for k, v in (c.explosives or {}) do if (v == 1) then left = left + 1; end end
		local had = (left > 0) and 1;
		c.explosives = {};
		for i = 1, n do
			local Q, held = near[i][1], 0;
			for k, v in (Q.explosives or {}) do if (v == 1) then held = held + 1; end end
			local give = min(left, max(4 - held, 0));
			for j = 1, give do CoopGiveItems(Q, {explosives = {1}}); end
			left = left - give;
		end
		for j = 1, left do c.explosives[j] = 1; end
		if (CoopGiveItems(best, c)) then had = 1; end
		if (had) then
			for i = 1, n do COOP_Items[Server:GetServerSlotByEntityId(near[i][1].id):GetId()] = CoopCopyItems(near[i][1]); end
			CoopAnnounce(slot:GetName().." left: keys and items go to "..best:GetName());
		end
	elseif (COOP_ItemsPool) then
		CoopGiveItems(COOP_ItemsPool, c);
	else
		COOP_ItemsPool = c;
	end
end

-- the map changes: everybody's equipment comes along
function CoopSaveLoadouts()
	for i, slot in Server:GetServerSlotMap() do
		CoopKeepLoadout(slot); -- slots and their keys stay
		-- the next map starts with what CoopKeepLoadout kept, a dead player's included
		local key = COOP_SlotKeys[slot:GetId()] or "slot"..slot:GetId();
		if (COOP_Progress[key]) then COOP_SavePoint[key] = COOP_Progress[key]; end
	end
	COOP_MapChanging = 1; -- CoopMap: not a new game
	CoopWriteProgress("map change");
end

-- Between two saves the equipment lived in memory only: a host who quit or crashed lost what
-- players got since the last checkpoint, also for those who had left already. When a player
-- leaves, the map changes or the server shuts down, the progress part of the last save
-- (COOP_LastSave, written or loaded) is written again; the save point itself (positions,
-- mission state, the players' records) stays as it was. Who is not in the game when that save
-- is loaded gets the newer equipment (CoopApplyLoad: save.progress).
function CoopWriteProgress(why)
	local save = COOP_LastSave;
	if (not (save and save.name and Server)) then return; end
	for i, slot in Server:GetServerSlotMap() do
		local key = COOP_SlotKeys[slot:GetId()];
		local P = System:GetEntity(slot:GetPlayerId());
		if (key and P and P.cnt and BasicPlayer.IsAlive(P)) then COOP_Progress[key] = CoopKeyLoadout(key, P); end
	end
	save.progress = COOP_Progress;
	save.t0 = nil; -- CoopApplyLoad's wait, not part of the save
	writeto(COOP_SAVE_PATH..save.name..".lua");
	write("COOP_LoadedSave = "..CoopSer(save).."\n");
	writeto();
	System:LogAlways("coop: progress written to "..save.name.." ("..why..")");
end
function CoopWriteProgressError(msg) System:LogAlways("coop: progress write error: "..tostring(msg)); writeto(); end

-- Everybody sees who comes and goes (docs/specs/lobby-and-cutscenes.md, point 5): "<name> is
-- connecting..." once its slot exists without a player yet (GameRules:OnClientConnect comes only
-- when the client has loaded the map: CXServerSlot::FinishOnContextReady, SDK; a slot is there
-- while it loads), "<name> has entered the game" at its first spawn
-- on a map (CoopJoinNearTeam), "<name> has left the game" when it disconnects. Through the
-- host's Hud:AddMessage, which CoopWrapHud forwards to every client (MHUD): Server:BroadcastText
-- showed nothing (the single-player ClientStuff has no OnTextMessage), and with one added the
-- clients got every message twice. Nothing about the host's own player.
function CoopAnnounce(text)
	if (Hud and Hud.AddMessage) then Hud:AddMessage(text); else Server:BroadcastCommand("MHUD msg "..text); end
	CoopMonEvent("S", "announce "..text);
end
function CoopAnnounceConnecting()
	for i, slot in Server:GetServerSlotMap() do
		local id = slot:GetId();
		-- the host's own slot at the map start has no player either: only once somebody plays
		if (not COOP_Connecting[id] and not COOP_Entered[id] and not System:GetEntity(slot:GetPlayerId())
			and getn(CoopPlayers()) > 0) then
			COOP_Connecting[id] = 1;
			local name = slot:GetName(); -- empty until the client has loaded
			CoopAnnounce(((name and name ~= "") and name or "A player").." is connecting...");
		end
	end
end

-- a player leaves: keep the equipment for the next join
COOP_DefaultOnClientDisconnect = GameRules.OnClientDisconnect; -- the single-player rules, loaded above
function GameRules:OnClientDisconnect(server_slot)
	if (COOP_SeqSent) then COOP_SeqSent[server_slot:GetId()] = nil; end -- a rejoin gets the sequences again (CoopSendSequences)
	if (COOP_EAnimSent) then COOP_EAnimSent[server_slot:GetId()] = nil; end -- and the animations (CoopSendEntityAnims)
	if (COOP_LiftSent) then COOP_LiftSent[server_slot:GetId()] = nil; end -- and the lifts (CoopSendLifts)
	if (COOP_AttSent) then COOP_AttSent[server_slot:GetId()] = nil; end -- and what the AIs hold (CoopSendAttach)
	-- turned away for its version (CoopSetVersion): it never played, its equipment from the last
	-- game stays as it was (its fresh spawn's had replaced it, review 2026-11-19)
	if (not COOP_VerRefused[server_slot:GetId()]) then
		call(CoopKeepLoadout, {server_slot}, "x", function(msg) System:LogAlways("coop: loadout keep error: "..tostring(msg)); end);
		call(CoopHandOverItems, {server_slot}, "x", function(msg) System:LogAlways("coop: hand over error: "..tostring(msg)); end);
		call(CoopWriteProgress, {"player left"}, "x", CoopWriteProgressError);
		call(CoopAnnounce, {server_slot:GetName().." has left the game"}, "x", function(msg) System:LogAlways("coop: announce error: "..tostring(msg)); end);
	end
	COOP_VerRefused[server_slot:GetId()] = nil;
	COOP_SlotKeys[server_slot:GetId()], COOP_KeyWait[server_slot:GetId()] = nil, nil;
	COOP_SlotVer[server_slot:GetId()], COOP_VerSeen[server_slot:GetId()] = nil, nil;
	COOP_JoinedSlots[server_slot:GetId()], COOP_Entered[server_slot:GetId()], COOP_Connecting[server_slot:GetId()] = nil, nil, nil;
	return COOP_DefaultOnClientDisconnect(self, server_slot);
end

-- the server goes down (CXServerRules::ShutDown: quit, disconnect, a new map)
COOP_DefaultOnShutdown = GameRules.OnShutdown;
function GameRules:OnShutdown()
	call(CoopWriteProgress, {"shutdown"}, "x", CoopWriteProgressError);
	if (COOP_DefaultOnShutdown) then return COOP_DefaultOnShutdown(self); end
end

-- A player who joins a running map spawned where the single-player rules put him: at the last
-- checkpoint or the level start, maybe far from everybody. The first spawn of a slot on this map
-- goes next to a living teammate (the host's player first) when that one is more than
-- COOP_JOIN_RADIUS away. A respawn after death is not a first spawn and stays at the checkpoint,
-- as in single player; at a map start everybody spawns together anyway; a save load puts the
-- players where it keeps them (CoopApplyLoad marks them).
COOP_JOIN_RADIUS = 30
COOP_JoinedSlots = {} -- slot ids already spawned on this map; this file runs on every map load
COOP_Entered = COOP_Entered or {} -- slot ids announced as entered; kept through map loads
COOP_Connecting = COOP_Connecting or {} -- slot ids announced as connecting
function CoopJoinNearTeam()
	if (COOP_PendingLoad) then return; end
	local list = CoopPlayers();
	for i, slot in Server:GetServerSlotMap() do
		local P = System:GetEntity(slot:GetPlayerId());
		if (P and P.cnt and BasicPlayer.IsAlive(P) and not COOP_JoinedSlots[slot:GetId()]) then
			COOP_JoinedSlots[slot:GetId()] = 1;
			if (P ~= _localplayer and not COOP_Entered[slot:GetId()]) then -- once per connection, not per map
				COOP_Entered[slot:GetId()] = 1;
				CoopAnnounce(P:GetName().." has entered the game");
			end
			local mate = (_localplayer ~= P and _localplayer and BasicPlayer.IsAlive(_localplayer)) and _localplayer;
			for j, Q in list do
				if (not mate and Q ~= P and Q.cnt and BasicPlayer.IsAlive(Q)) then mate = Q; end
			end
			if (mate) then
				local p = P:GetPos();
				local x, y, z = p.x, p.y, p.z; -- GetPos returns a shared table
				local t = mate:GetPos();
				local d2 = (t.x - x) * (t.x - x) + (t.y - y) * (t.y - y) + (t.z - z) * (t.z - z);
				if (d2 > COOP_JOIN_RADIUS * COOP_JOIN_RADIUS) then
					local a = mate:GetAngles();
					local pos, ang = {x = t.x, y = t.y, z = t.z + 0.3}, {x = a.x, y = a.y, z = a.z};
					CoopMovePlayer(P, pos, ang); -- on the mate's spot, as coop_gather
					CoopMonEvent("S", format("joined %s next to %s (was %.0f m away)", P:GetName(), mate:GetName(), sqrt(d2)));
				end
			end
		end
	end
end

-- AI health reaches no client: CPlayer::Write sends health only to the client whose own player
-- it is (SDK XPlayer.cpp, bLocalHostEntity), so clients kept every enemy at full health until it
-- died (harness: mutants sv 198-245 / cl 255 on Treehouse and Cooler). The other players' health
-- neither (the name and health under the crosshair, tests/player-info.txt). The server sends what
-- changed ("AIHP <id> <hp> ...", COOP ClientStuff): in the frame of a hit (GameRules:OnDamage
-- marks the target), once a second for any other change, and all of it to a joining client
-- (CoopHudSync). Deaths reach the clients by themselves and are not sent.
COOP_HPDirty = {}
function CoopSyncsHP(e) return e.ai or e.classname == "Player"; end
function CoopSendHP(list, slot)
	local words = {};
	for i = 1, getn(list) do words[i] = list[i].id.." "..list[i].cnt.health; end
	CoopSendPacked("AIHP", words, slot);
end

-- AI and players whose health is not what the clients got last; ents: the marked ones (by id),
-- else all. One seen the first time by the sweep is where the clients have it too (the level's health).
function CoopSyncAIHealth(ents)
	local list, k = {}, 0;
	for i, e in (ents or System:GetEntities()) do
		if (type(e) == "table" and CoopSyncsHP(e) and e.cnt and e.cnt.health and e.COOP_HP ~= e.cnt.health) then
			if (e.cnt.health > 0 and (ents or e.COOP_HP)) then k = k + 1; list[k] = e; end
			e.COOP_HP = e.cnt.health;
		end
	end
	if (k > 0) then CoopSendHP(list); end
end

-- a joining client: every AI and player that is hurt
function CoopSendAllHP(server_slot)
	local list, k = {}, 0;
	for i, e in System:GetEntities() do
		if (CoopSyncsHP(e) and e.cnt and e.cnt.health and e.cnt.health > 0 and e.COOP_HP) then k = k + 1; list[k] = e; end
	end
	if (k > 0) then CoopSendHP(list, server_slot); end
end

function CoopApplyLoadouts()
	if (COOP_PendingLoad) then return; end -- CoopApplyLoad gives the save's equipment
	for i, slot in Server:GetServerSlotMap() do
		local P = System:GetEntity(slot:GetPlayerId());
		if (P and P.cnt and P.cnt.GetWeaponsSlots and BasicPlayer.IsAlive(P)) then
			local key = CoopSlotKey(slot);
			if (key and COOP_RespawnOwed[key]) then
				COOP_RespawnOwed[key], COOP_Owed[key] = nil, nil; -- the save point is the newer one
				local L = COOP_RespawnLoadout[key] or COOP_SavePoint[key];
				COOP_RespawnLoadout[key] = nil;
				if (L) then
					CoopGiveLoadout(P, L);
					CoopMonEvent("S", "respawn loadout "..P:GetName().." ("..key..") "..getn(L.weapons).." weapons");
				end
			elseif (key and COOP_Owed[key] and COOP_Progress[key]) then
				COOP_Owed[key] = nil;
				CoopGiveLoadout(P, COOP_Progress[key]);
				-- before any save point here, what the player came in with is the one to respawn with
				COOP_SavePoint[key] = COOP_SavePoint[key] or COOP_Progress[key];
				CoopMonEvent("S", "loadout "..P:GetName().." ("..key..") "..getn(COOP_Progress[key].weapons).." weapons");
			end
		end
	end
end

-- Player settings (prefs.lua, loaded by COOP ClientStuff): every client sends its shirt color
-- and chosen weapons ("PREF", OnClientCmd). Once per spawned player entity (a respawn is a new
-- entity): everyone paints it ("PCOLOR", COOP ClientStuff). With the host's COOP_LoadoutMode=1
-- it also gets its own 4 weapons instead of the mission's, unless it carried
-- weapons over from the last level (CoopApplyLoadouts), and full ammo every spawn.
COOP_LOADOUT_WEAPONS = {Machete=1, Falcon=1, MP5=1, P90=1, M4=1, AG36=1, OICW=1, Shotgun=1, SniperRifle=1, M249=1, RL=1}
if (not COOP_Prefs) then COOP_Prefs = {}; end -- per server slot id; kept through map loads

function CoopSetPrefs(server_slot, tk)
	local color = tonumber(tk[2]) or 1;
	if (color < 0 or color > 9) then color = 1; end
	local weapons = {};
	for k = 3, 6 do
		if (tk[k] and COOP_LOADOUT_WEAPONS[tk[k]]) then weapons[getn(weapons) + 1] = tk[k]; end
	end
	COOP_Prefs[server_slot:GetId()] = {color = color, weapons = weapons};
	-- a player who just joined has not seen the others' colors
	for i, slot in Server:GetServerSlotMap() do
		local p, P = COOP_Prefs[slot:GetId()], System:GetEntity(slot:GetPlayerId());
		if (p and P and P.COOP_Prefed) then server_slot:SendCommand("PCOLOR "..P.id.." "..p.color); end
	end
	CoopMonEvent("S", "prefs slot "..server_slot:GetId().." color "..color.." weapons "..getn(weapons));
end

function CoopFillAmmo(P)
	for ammotype, amount in MaxAmmo do
		if (P.Ammo and P.Ammo[ammotype] and P.Ammo[ammotype] < amount) then
			BasicPlayer.AddAmmo(P, ammotype, amount - P.Ammo[ammotype]);
		end
	end
end

function CoopApplyPrefs()
	for i, slot in Server:GetServerSlotMap() do
		local p, P = COOP_Prefs[slot:GetId()], System:GetEntity(slot:GetPlayerId());
		local key = CoopSlotKey(slot);
		local waiting = not key or COOP_Owed[key] or COOP_RespawnOwed[key]; -- carried weapons not given yet
		if (p and P and not P.COOP_Prefed and not waiting and P.cnt and BasicPlayer.IsAlive(P)) then
			P.COOP_Prefed = 1;
			Server:BroadcastCommand("PCOLOR "..P.id.." "..p.color);
			if (COOP_LoadoutMode == 1) then
				if (not P.COOP_Carried) then
					for k, w in P.cnt:GetWeaponsSlots() do -- drop the mission's starting weapons
						if (type(w) == "table" and w.name and WeaponClassesEx[w.name]) then
							P.cnt:MakeWeaponAvailable(WeaponClassesEx[w.name].id, 0);
						end
					end
					local give = p.weapons;
					for k = 1, getn(give) do
						Game:AddWeapon(give[k]);
						P.cnt:MakeWeaponAvailable(WeaponClassesEx[give[k]].id, 1);
					end
					if (getn(give) > 0) then P.cnt:SetCurrWeapon(WeaponClassesEx[give[getn(give)]].id); end
				end
				CoopFillAmmo(P);
			end
			CoopMonEvent("S", "prefs "..P:GetName().." color "..p.color.." carried "..tostring(P.COOP_Carried));
		end
	end
end

-- One error in the once-per-second work must not stop the rest of it (the first error per name is logged).
function CoopRun(name, fn)
	call(fn, {}, "x", function(msg)
		COOP_RunErrors = COOP_RunErrors or {};
		if (not COOP_RunErrors[%name]) then
			COOP_RunErrors[%name] = 1;
			System:LogAlways("coop: "..%name.." error: "..tostring(msg));
		end
	end);
end

-- The level intro (Training first_cutscene, Steam val_leaves) is Mission:OnMapChange, which single
-- player's engine calls after a map load and a listen server never does (g_MapChanged stayed 1).
-- Call it once every player is alive: Movie:PlaySequence reaches the clients (SEQ).
-- BasicAI:Drop spawns each dropped item with Server:SpawnEntity(name), i.e. at (0,0,0), and moves
-- it with SetPos afterwards. The spawn reaches the clients, the move does not (pickups have no net
-- presence): clients had every dropped weapon at the map origin (harness diff on Training:
-- PickupM4 sv 708,720,18 / cl 0,0,0). During the original Drop, spawn by class name at the body.
function CoopDrop(self, packname)
	local p = self:GetPos();
	local pos = {x = p.x, y = p.y, z = p.z + 1.2};
	local orig = Server.SpawnEntity;
	Server.SpawnEntity = function(srv, what)
		if (type(what) == "string") then
			local id = Game:GetEntityClassIDByClassName(what);
			if (id) then return %orig(srv, {classid = id, pos = %pos}); end
		end
		return %orig(srv, what);
	end
	call(COOP_OrigDrop, {self, packname}, "x", function(msg) System:LogAlways("coop: drop error: "..tostring(msg)); end);
	Server.SpawnEntity = orig;
end

-- A dropped weapon has no net presence either: each side lets it fall on its own. On River the
-- boat crews' weapons lie on the decks on the server (z 28.4), while a client's boat is 1-3 m
-- off, so its copy missed the deck and sank 5-7 m to the river bed (harness: SetPos on the
-- server did not move the client's copy at all; they are dropped in the first second of the map,
-- before CoopWrapDrop). Physical props (BasicEntity, RigidBody, DestroyableObject: the temple
-- rubble on River) do get net presence once they move (ASI), but the server sends a body only
-- while it is awake: the rubble falls at the map start on both sides, each settles somewhere
-- else (one stone lay at z 34.4 on one side and 37.7 on the other, swapped between runs), and once
-- asleep nothing was sent again (ASI watch: 2 updates, then none, also after a SetPos).
-- So the server tells the clients where each of them has come to rest ("PPOS <id> x y z ax ay az
-- ...", as many as fit, COOP ClientStuff): spawned pickups (id from 65535 down, any BasePickup
-- class: ammo boxes too) and the rigid props of the level, once at rest and again whenever they
-- come to rest somewhere new; one that is still moving 5 s after it was first seen (a deck under
-- way, a pontoon of River on the water), every second. A BasicEntity that is not a rigid body (Properties.Physics.bRigidBody 0) is left
-- out: the level's sequences move those (Training first_cutscene, BasicEntity182), and a rest
-- place set before the cutscene sent the client's copy 1000 m away.
-- A joining client gets them all again 2, 5 and 15 s after it asked for the HUD (CoopHudSync): sent
-- at once, its copies were set right and then fell again (the client was still setting them up).
-- Without the 2 s one a parked boat stood 1-3 m up for the first 5 s (tests/boat-parked.txt).
-- Boats too, only once at rest (a sailing one is the snapshot's): a client that came in after a
-- parked boat settled on the water kept it at the level's height (Steam AB01_attackboat2, 3.4 m up,
-- 10-30 s: the server sends a body checksums only until the client asks for its state, ASI notes).
-- The vehicles that get copies too (CoopVehicleCopies), the copies included: a copy turned with
-- SetAngles after its spawn stood the spawn's way on the clients until it settled, 4-9 s (Pier
-- glider turned 90 degrees, owner's playtest 2026-11-24, item 18; tests/glider-copy-angles.txt).
COOP_REST_CLASSES = {BasicEntity = 1, RigidBody = 1, DestroyableObject = 1, Boat = 2, InflatableBoat = 2, BoatPatrol = 2,
	Paraglider = 2, Buggy = 2}
COOP_Drops = {} -- id -> {x, y, z (last sample), sx, sy, sz, s (sent), t (sent at), born, drop}; this file runs on every map load
COOP_DropResend = {}
-- And to everybody every COOP_REST_RESEND seconds: a client's copy may drift off after it was set
-- (a pontoon on the client's own water) while the server's lies still and is not sent again.
COOP_REST_RESEND = 10
COOP_RestResendAt = 0
-- Server commands reach the clients cut at 255 characters (harness: a 400-character command
-- arrived as 255): pack the words of one kind into messages under COOP_CMD_MAX.
COOP_CMD_MAX = 240
function CoopSendPacked(head, list, slot)
	local msg = head;
	for i = 1, getn(list) do
		if (msg ~= head and strlen(msg) + 1 + strlen(list[i]) > COOP_CMD_MAX) then
			if (slot) then slot:SendCommand(msg); else Server:BroadcastCommand(msg); end
			msg = head;
		end
		msg = msg.." "..list[i];
	end
	if (msg ~= head) then
		if (slot) then slot:SendCommand(msg); else Server:BroadcastCommand(msg); end
	end
end
function CoopSendRest(list, slot) CoopSendPacked("PPOS", list, slot); end
-- a drop (spawned pickup) or a rigid prop of the level
function CoopRestTracked(e)
	if (e.id >= COOP_STATIC_IDS) then
		if (COOP_COPY_CLASSES[e.classname]) then return 1; end -- a vehicle copy
		return BasePickup and e.Physicalize == BasePickup.Physicalize; -- pickup classes copy BasePickup's functions
	end
	if (not COOP_REST_CLASSES[e.classname]) then return; end
	if (e.classname ~= "BasicEntity") then return 1; end
	local ph = e.Properties and e.Properties.Physics;
	return ph and ph.bRigidBody == 1;
end
-- a vehicle with anybody in any seat (passengers too: the buggy's second seat, a boat's
-- CoopBoatSeats) is the snapshot's
function CoopCrewed(e)
	if ((e.userCounter or 0) > 0) then return 1; end
	if (not e.driverT) then return; end
	local seats = CoopSeatList(e);
	for j = 1, getn(seats) do if (seats[j].entity) then return 1; end end
end
function CoopSyncDrops()
	local out, k = {}, 0;
	local again = _time >= COOP_RestResendAt;
	if (COOP_DropResend[1] and _time >= COOP_DropResend[1]) then
		tremove(COOP_DropResend, 1);
		again = 1;
	end
	if (again) then
		COOP_RestResendAt = _time + COOP_REST_RESEND;
		for id, d in COOP_Drops do
			-- not to a vehicle somebody got into since the last check (its rest place is old: a glider
			-- goes 4 m up as one gets in; the check below clears it only after this)
			local e = d.s and d.boat and System:GetEntity(id);
			if (e and CoopCrewed(e)) then d.s, d.sx = nil, nil; end
			if (d.s) then k = k + 1; out[k] = id.." "..d.s; end
		end
	end
	for i, e in System:GetEntities() do
		if (not COOP_Drops[e.id] and not e.COOP_NoRest) then
			if (CoopRestTracked(e)) then
				COOP_Drops[e.id] = {born = _time, t = _time, drop = (e.id >= COOP_STATIC_IDS and not COOP_COPY_CLASSES[e.classname]), boat = (COOP_REST_CLASSES[e.classname] == 2)};
			else
				e.COOP_NoRest = 1; -- looked at once
			end
		end
	end
	for id, d in COOP_Drops do
		local e = System:GetEntity(id);
		if (not e or (d.drop and e:GetState() == "Inactive")) then -- gone, or picked up
			COOP_Drops[id] = nil;
		else
			local p = e:GetPos();
			local x, y, z = p.x, p.y, p.z; -- GetPos returns a shared table
			local still = d.x and (x - d.x) * (x - d.x) + (y - d.y) * (y - d.y) + (z - d.z) * (z - d.z) < 0.0025;
			d.x, d.y, d.z = x, y, z;
			local sent = d.sx and (x - d.sx) * (x - d.sx) + (y - d.sy) * (y - d.sy) + (z - d.sz) * (z - d.sz) < 0.0025;
			-- a body that never comes to rest (a deck under way, a pontoon on the water): every second
			-- a boat with anybody in it is the snapshot's: set at rest on a client, its crew stayed 60 m behind
			local crewed = d.boat and CoopCrewed(e);
			if (crewed or (d.boat and not still)) then
				d.s, d.sx = nil, nil; -- not resent (every 10 s) to a sailing boat's old rest place
			elseif ((still and not sent) or (not still and not d.boat and _time - d.born >= 5 and _time - d.t >= 1)) then
				local a = e:GetAngles();
				d.sx, d.sy, d.sz, d.t = x, y, z, _time;
				d.s = format("%.2f %.2f %.2f %.1f %.1f %.1f", x, y, z, a.x, a.y, a.z);
				k = k + 1;
				out[k] = id.." "..d.s;
			end
		end
	end
	if (k > 0) then CoopSendRest(out); end
end

-- AI classes copy BasicAI's functions when they are defined: replace Drop in every class table.
function CoopWrapDrop()
	if (not Server or not BasicAI or not BasicAI.Drop) then return; end
	if (not COOP_OrigDrop) then COOP_OrigDrop = BasicAI.Drop; end
	for name, t in globals() do
		if (type(t) == "table" and t.Drop == COOP_OrigDrop) then
			t.Drop = CoopDrop;
		end
	end
end

-- Players who join after the intro started never see it (a sequence is forwarded only when it
-- starts). The host knows how many players come (the Co-op menu): COOP_ExpectPlayers (coop_minplayers N)
-- holds the map start until that many are in (docs/specs/lobby-and-cutscenes.md, points 1-3),
-- for at most COOP_ExpectTimeout seconds of the map, or until the host types coop_start. Who is in
-- already waits where he spawned: kept on that spot (moved back if he walks off more than 3 m; a
-- start boat's driver is followed, CoopStartBoats), unhurt, and told every 5 s how many are in.
-- Then everybody goes to the host (but for drivers of their own start boats) and the map intro
-- starts for all at once (CoopMapIntro). A save load has its own wait (CoopApplyLoad).
COOP_ExpectPlayers = COOP_ExpectPlayers or 1;
COOP_ExpectTimeout = COOP_ExpectTimeout or 120;
COOP_WaitDone, COOP_WaitHold, COOP_WaitMsgAt = nil, {}, nil; -- this file runs on every map load: every map start waits
-- The waiting players make no noise for the AI, and for COOP_QUIET_AFTER_WAIT seconds after the
-- start: ai_ignoreplayer hides them from the AI's eyes, not from its ears. Everybody spawns on
-- the same spot, a player who comes in lands on the others' heads and slides off, and its
-- footsteps (BasicPlayer: AI:SoundEvent) got through. On Cooler they brought a big mutant 11 m
-- away (Mutant_fool_archive_1) to the spawn spot; once the wait was over it saw the players 3.5 m
-- away and killed them one by one (2026-12-06, tests/cooler-start-3.txt: 3 of 5 runs). The
-- start's gather (CoopGather, on the host's spot) stacks them once more, hence the time after.
COOP_QUIET_AFTER_WAIT = 5;
COOP_QuietUntil = nil; -- _time restarts with every map load
if (AI and not COOP_OrigSoundEvent) then COOP_OrigSoundEvent = AI.SoundEvent; end
if (COOP_OrigSoundEvent) then
	AI.SoundEvent = function(self, id, pos, radius, threat, interest, source)
		-- the AI takes the sound's source from the last argument (SDK ScriptObjectAI.cpp, SoundEvent);
		-- the first one is not always an entity id: a shot passes its sound (BasicWeapon)
		if ((not COOP_WaitDone or _time < (COOP_QuietUntil or 0)) and type(source) == "number") then
			local e = System:GetEntity(source);
			if (e and e.classname == "Player") then return; end
		end
		return COOP_OrigSoundEvent(self, id, pos, radius, threat, interest, source);
	end
end
function CoopWaitOver()
	if (COOP_WaitDone) then return 1; end
	local list = CoopPlayers();
	if (getn(list) == 0) then return; end
	if (not (getn(list) >= COOP_ExpectPlayers or _time >= COOP_ExpectTimeout or COOP_ForceStart or COOP_PendingLoad)) then return; end
	COOP_WaitDone, COOP_ForceStart, COOP_QuietUntil = 1, nil, _time + COOP_QUIET_AFTER_WAIT;
	if (COOP_WaitIgnore) then setglobal("ai_ignoreplayer", 0); COOP_WaitIgnore = nil; end
	if (next(COOP_WaitHold) and getn(list) > 1 and not COOP_PendingLoad) then
		CoopGather(nil, 1);
		CoopAnnounce(format("Starting with %d of %d players", getn(list), COOP_ExpectPlayers));
	end
	COOP_WaitHold = {};
	return 1;
end
function CoopWaitTick()
	if (CoopWaitOver()) then return; end
	-- the AI leaves the waiting players alone: on Cooler the mutants' rockets hit the spawn spot,
	-- where single player shows the intro at once (NO_PLAYER: ai_ignoreplayer, the player hidden)
	if (not COOP_WaitIgnore and tonumber(getglobal("ai_ignoreplayer")) ~= 1) then
		setglobal("ai_ignoreplayer", 1);
		COOP_WaitIgnore = 1;
	end
	local list = CoopPlayers();
	for i, P in list do
		if (BasicPlayer.IsAlive(P)) then
			local t = P:GetPos();
			local x, y, z = t.x, t.y, t.z; -- GetPos returns a shared table
			local h = COOP_WaitHold[P.id];
			if (not h) then
				COOP_WaitHold[P.id] = {x = x, y = y, z = z};
			elseif (CoopStartBoatDriver(P)) then -- the hold follows him (a second late) and stays where he gets out
				h.x = x;
				h.y = y;
				h.z = z;
			elseif ((x - h.x) * (x - h.x) + (y - h.y) * (y - h.y) > 9) then
				CoopMovePlayer(P, h);
			end
		end
	end
	if (_time >= (COOP_WaitMsgAt or 0)) then
		COOP_WaitMsgAt = _time + 5;
		local text = format("Waiting for players: %d/%d, starting in %d s", getn(list), COOP_ExpectPlayers, max(0, floor(COOP_ExpectTimeout - _time)));
		if (Hud and Hud.AddMessage) then Hud:AddMessage(text); else Server:BroadcastCommand("MHUD msg "..text); end
		CoopMonEvent("S", "wait "..getn(list).."/"..COOP_ExpectPlayers);
	end
end
function CoopMapIntro()
	if (not g_MapChanged or not _localplayer or COOP_PendingLoad or not Mission or not Mission.OnMapChange) then return; end
	local list = CoopPlayers();
	if (getn(list) == 0) then return; end
	if (not CoopWaitOver()) then return; end
	for i, P in list do
		if (not BasicPlayer.IsAlive(P)) then return; end
	end
	Mission:OnMapChange();
	g_MapChanged = nil;
end

COOP_MaterialsFixed = nil -- this file runs on every map load (Materials.lua)

function GameRules:OnUpdate(DeltaTime)
	if COOP_PendingMap then -- next level asked for by a mission end (CoopStartLevel)
		local map = COOP_PendingMap
		COOP_PendingMap = nil
		if (not COOP_PendingLoad) then -- else the save has the weapons
			call(CoopSaveLoadouts, {}, "x", function(msg) System:LogAlways("coop: loadout save error: "..tostring(msg)); end)
		end
		CoopMap(map)
		return
	end
	CoopRun("level end", CoopExitTick)
	CoopRun("holds", CoopHoldTick)
	if (not COOP_MaterialsFixed) then CoopRun("materials", function() COOP_MaterialsFixed = CoopMaterialFixes("S") > 0; end); end
	CoopRun("votes", CoopVoteCheck) -- the time runs out, a player leaves
	if (not COOP_PListTick or _time > COOP_PListTick + 1 or _time < COOP_PListTick) then
		COOP_PListTick = _time;
		CoopRun("player list", CoopSendPlayerList)
	end
	CoopRun("preload weapons", CoopPreloadWeapons)
	if next(COOP_HPDirty) then
		CoopRun("ai health", function() CoopSyncAIHealth(COOP_HPDirty) end)
		COOP_HPDirty = {}
	end
	COOP_AIPlayers = CoopPlayers() -- for CoopAIPlayer; every frame, players respawn as new entities
	CoopRun("monitor", function() CoopMonitor("S") end)
	CoopRun("danger meters", CoopSendPerception)
	CoopRun("update keys", CoopUpdateKeys)
	-- nobody gets hurt while waiting for the players (CoopWaitTick) or while the host is in a
	-- cutscene (its NO_HUD flag): single player hides its player then (NO_PLAYER), here the players
	-- stand where they are, and on Cooler the mutants' rockets of the intro killed both
	if not COOP_WaitDone or (_localplayer and tonumber(getglobal("cl_display_hud")) == 0) then
		for i, P in CoopPlayers() do
			if P.cnt and P.cnt.health > 0 then P.cnt.health = P.cnt.max_health; end
		end
	end
	if COOP_God == 1 then -- coop_god: refill every frame
		for i, P in CoopPlayers() do
			if P.cnt.health > 0 then P.cnt.health = P.cnt.max_health; end
		end
	end
	-- _time restarts with every map load, but Lua globals survive coop_restart
	if _time < COOP_NextWake and COOP_NextWake - _time <= 1 then return end
	COOP_NextWake = _time + 1
	COOP_Ticks = (COOP_Ticks or 0) + 1 -- once-per-second block ran (read from the console when debugging)
	-- first, before the unprotected calls below: an error in one of them would end this function and the watch never ran
	call(CoopTeleWatch, {}, "x", function(msg) System:LogAlways("coop: tele watch error: "..tostring(msg)); end)
	-- coop_map turned cutscenes off for a dedicated server; a listen host (it has a
	-- _localplayer) plays the campaign as in single player, cutscenes included
	if _localplayer then setglobal("mov_NoCutscenes", 0) end
	CoopRun("steam lobby", CoopLobbyUpdate) -- the map and the player count in the game list
	CoopRun("wrap behaviours", CoopWrapBehaviours)
	CoopRun("wrap hud", CoopWrapHud)
	CoopRun("wrap release user", CoopWrapReleaseUser)
	CoopRun("wrap user entered", CoopWrapUserEntered)
	CoopRun("send veh out", CoopSendVehOut)
	CoopRun("vehicle copies", CoopVehicleCopies)
	CoopRun("start boats", CoopStartBoats)
	CoopRun("wrap cutscene moves", CoopWrapCutsceneMoves)
	CoopRun("wrap drop", CoopWrapDrop)
	CoopRun("wrap lifts", CoopWrapLifts)
	CoopRun("wait for players", CoopWaitTick)
	CoopRun("map intro", CoopMapIntro)
	CoopRun("boat seats", CoopBoatSeats)
	CoopRun("ai health sweep", CoopSyncAIHealth)
	-- before "drops": that one moves COOP_DropResend on
	CoopRun("heli guns", function() CoopSyncHeliGuns(COOP_DropResend[1] and _time >= COOP_DropResend[1]) end)
	CoopRun("heli rotors", function() CoopSyncHeliRotors(COOP_DropResend[1] and _time >= COOP_DropResend[1]) end)
	CoopRun("sleepers", function() CoopSyncSleepers(COOP_DropResend[1] and _time >= COOP_DropResend[1]) end)
	CoopRun("ai animation system", function() CoopSyncAnimSys(COOP_DropResend[1] and _time >= COOP_DropResend[1]) end)
	CoopRun("drops", CoopSyncDrops)
	CoopRun("join near team", CoopJoinNearTeam)
	CoopRun("announce connecting", CoopAnnounceConnecting)
	CoopRun("mission items", CoopKeepItems)
	CoopRun("gates", CoopGateTick)
	CoopRun("pickups", CoopWrapPickups)
	CoopRun("versions", CoopCheckVersions)
	call(CoopApplyLoadouts, {}, "x", function(msg) System:LogAlways("coop: loadout error: "..tostring(msg)); end)
	call(CoopApplyPrefs, {}, "x", function(msg) System:LogAlways("coop: prefs error: "..tostring(msg)); end)
	call(CoopUpdateBots, {}, "x", function(msg) System:LogAlways("coop: bot error: "..tostring(msg)); end)
	if COOP_PendingLoad then call(CoopApplyLoad, {}, "x", function(msg) System:LogAlways("coop: load error: "..tostring(msg)); COOP_PendingLoad = nil; end); end
	local players = {}
	for i, P in CoopPlayers() do
		local t = P:GetPos() -- GetPos returns a shared table: copy the values
		players[i] = {x = t.x, y = t.y, z = t.z}
	end
	if getn(players) == 0 then return end
	local wake2 = COOP_WAKE_RADIUS * COOP_WAKE_RADIUS
	for i, e in System:GetEntities() do
		if e.ai and not e.COOP_AnimWrapped then CoopWrapAnim(e) end
		if e.ai and e.Say and not e.COOP_SayWrapped then CoopWrapSay(e) end
		if e.classname == "GameEvent" and not e.COOP_Wrapped then CoopWrapGameEvent(e) end
		if (e.Event_Hide or e.Event_UnHide) and not e.COOP_HideWrapped then CoopWrapHide(e) end
		if e.classname == "Gunship" and not e.COOP_TrooperWrapped then CoopWrapTrooperOut(e) end
		if COOP_EANIM_CLASSES[e.classname] and not e.COOP_EAnimWrapped then CoopWrapEntityAnim(e) end
		if e.IsValidSource and e.Properties and e.Properties.bOnlyMyPlayer and not e.COOP_ProxWrapped then CoopWrapProximity(e) end
		if e.OccupiedUse and e.OccupiedUse.OnUpdate and e.Empty and e.Occupied and not e.OccupiedUse.COOP_UseWrapped then CoopWrapUseStates(e) end
		if e.Occupied and e.Occupied.COOP_LeaveWrapped then CoopSweepOccupied(e) end
		if e.OccupiedUse and not e.COOP_GateChecked then e.COOP_GateChecked = 1 local g = CoopGateOf(e) if g then CoopWrapGate(e, g) end end
		if e.Behaviour and e.cnt and e.Properties and e.Properties.species and not e.COOP_Awake
			and e.Enemy_Hidden ~= 1 and e.Properties.bSleepOnSpawn ~= 1 then
			local t = e:GetPos()
			for j = 1, getn(players) do
				local q = players[j]
				if (t.x-q.x)*(t.x-q.x) + (t.y-q.y)*(t.y-q.y) + (t.z-q.z)*(t.z-q.z) < wake2 then
					-- one bad entity must not stop the wake-up of the rest: catch and log once
					call(CoopWake, {e}, "x", CoopWakeError)
					break
				end
			end
		end
	end
end

-- see CoopMovePlayer: resend a move until the remote player is within 6 m of it (at most 8 times, for
-- 15 s), and move it again if it falls through the ground in the next 8 s; a dead player is waited for. Cleared with every map load (this file runs on each).
COOP_TeleWatch = {};
function CoopTeleWatch()
	for i, slot in Server:GetServerSlotMap() do
		local id = slot:GetId();
		local w = COOP_TeleWatch[id];
		if (w) then
			local P = System:GetEntity(slot:GetPlayerId());
			if (_time < w.t or _time - w.t > 15 or w.tries >= 8) then -- second test: _time restarted
				COOP_TeleWatch[id] = nil;
			elseif (P and P.cnt and P.cnt.health > 0 and BasicPlayer.IsAlive(P)) then
				local t = P:GetPos();
				local dx, dy, dz = t.x - w.pos.x, t.y - w.pos.y, t.z - w.pos.z;
				if (not w.arrived and dx * dx + dy * dy + dz * dz < 36) then w.arrived = _time; end
				if (w.arrived) then
					-- 8 s more: a player put down where the ground has not streamed in on its machine falls
					-- through it (Training: z -100 a few seconds after the move)
					if (_time < w.arrived or _time - w.arrived > 8) then
						COOP_TeleWatch[id] = nil;
					elseif (t.z < w.pos.z - 10 and not w.ride) then -- ride: a lift took it down (CoopGateFired)
						w.tries = w.tries + 1;
						System:LogAlways(format("coop: tele again (%d) for %s: it fell to z %.0f", w.tries, P:GetName(), t.z));
						if (w.tries >= 2 and _localplayer and _localplayer.id ~= P.id) then -- the spot has no ground for it: use the host's
							local h = _localplayer:GetPos();
							w.pos = {x = h.x + 1, y = h.y, z = h.z};
						end
						CoopMovePlayer(P, w.pos, w.ang, 1);
						w.arrived = nil;
						w.t = _time;
					end
				elseif (_time - w.t >= 1.5) then
					w.tries = w.tries + 1;
					CoopMonEvent("S", format("tele again (%d) for %s", w.tries, P:GetName()));
					System:LogAlways(format("coop: tele again (%d) for %s", w.tries, P:GetName()));
					CoopMovePlayer(P, w.pos, w.ang, 1);
				end
			elseif (not w.logged) then -- waiting for the player to be alive: say why, once
				w.logged = 1;
				System:LogAlways(format("coop: tele watch waits for %s: hp %s state %s vehicle %s", tostring(P and P:GetName()),
					tostring(P and P.cnt and P.cnt.health), tostring(P and P.GetState and P:GetState()), tostring(P and P.theVehicle ~= nil)));
			end
		end
	end
end

function CoopWake(e)
	e.COOP_Awake = 1 -- set first, so a failing entity is not retried every second
	e:TriggerEvent(AIEVENT_WAKEUP)
	e:TriggerEvent(AIEVENT_ENABLE)
end

-- "SEEN <id> ...": sleepers a remote client has on its screen (COOP ClientStuff CoopReportSeen)
function CoopWakeSeen(tk)
	for i = 2, getn(tk) do
		local e = System:GetEntity(tonumber(tk[i]) or 0);
		if (e and e.ai and e.Properties and e.Properties.bSleepOnSpawn == 1 and not e.COOP_Awake
			and e.Enemy_Hidden ~= 1 and e.cnt and e.cnt.health > 0) then
			call(CoopWake, {e}, "x", CoopWakeError);
		end
	end
end

function CoopWakeError(msg)
	if not COOP_WakeErrorLogged then
		COOP_WakeErrorLogged = 1
		System:LogAlways("coop: AI wake-up error: "..tostring(msg))
	end
end

-- Mission objectives and messages: mission scripts run on the server and call its Hud, which
-- nobody sees. Forward every call to the clients ("MHUD <op> <text>", COOP ClientStuff;
-- "HUD" is taken by the pickup icons), and send
-- the current objectives to a client that asks ("HUDSYNC": it joined after they were given).
-- The flag lives in Hud itself, so a reloaded Hud gets wrapped again.
-- ponytail: Hud.DisplayControl (hide radar/ammo) is not forwarded, add when a mission needs it
function CoopWrapHud()
	if (not Hud or Hud.COOP_Wrapped) then return; end
	Hud.COOP_Wrapped = 1;
	local wrap = function(name, op)
		local old = Hud[name];
		Hud[name] = function(self, a, b, c, d)
			local r = %old(self, a, b, c, d);
			local text = (%op == "push") and b or a; -- PushObjective(pos, text)
			Server:BroadcastCommand("MHUD "..%op.." "..tostring(text or ""));
			return r;
		end
	end
	wrap("AddMessage", "msg");
	wrap("PushObjective", "push");
	wrap("CompleteObjective", "done");
	wrap("FlashObjectives", "flash");
	local oldRadar = Hud.SetRadarObjective;
	Hud.SetRadarObjective = function(self, name)
		Hud.COOP_Radar = name;
		%oldRadar(self, name);
		Server:BroadcastCommand("MHUD radar "..tostring(name));
	end
end
CoopWrapHud();

-- Hide/UnHide events (mission triggers showing and hiding things: the freighter of Boat is
-- hidden by ProximityTrigger_HIDE_SHIP and shown again by Trigger_ACTIVATE_FREIGHTER) run only
-- on the machine where the trigger fired, so the freighter stayed hidden for a client. Each
-- entity's Event_Hide/Event_UnHide is wrapped (per entity: class-level wraps do not reach
-- existing entities, see AreaTrigger in NOTES) to tell the clients ("HIDE <id> 1/0", COOP
-- ClientStuff), and a joining client gets the current state (CoopHudSync).
COOP_HideState = {} -- this file runs on every map load
function CoopWrapHide(e)
	e.COOP_HideWrapped = 1;
	local wrap = function(name, v)
		local old = %e[name];
		if (not old) then return; end
		%e[name] = function(self, a, b)
			local r = %old(self, a, b);
			COOP_HideState[self.id] = %v;
			Server:BroadcastCommand("HIDE "..self.id.." "..%v);
			return r;
		end
	end
	wrap("Event_Hide", 1);
	wrap("Event_UnHide", 0);
end

-- An object's animation started, stopped or reset by a mission event (Event_StartAnimation,
-- Event_StopAnimtion, Event_ResetAnimation of BasicEntity and its kin): not replicated. A trigger
-- of the host started the keycard reader's on the host only (Training ProximityKeyTrigger1 →
-- Switches.KeyCardSwitch0: red, then the card and green), a client's stayed red (owner's playtest
-- 2026-11-24, item 5; tests/keycard-switch.txt). The server sends each one ("EANIM <id> <start|stop|
-- reset>", COOP ClientStuff), the started ones once to a player who joins later, and they go into
-- the saves (CoopSave, CoopApplyMissionState). A client's own copies of these events run only from
-- EANIM (CoopGuardEntityAnims): its copy of the trigger fires too when it uses the reader itself.
-- Not the elevators (theirs move them, synced as they are) and not AnimObject, the cutscene actors
-- (their sequences play on every machine).
COOP_EANIM_CLASSES = {BasicEntity = 1, SaveableBasicEntity = 1}
COOP_EAnimState, COOP_EAnimSent = {}, {} -- entity id -> its last one / server slot id -> 1; this file runs on every map load
function CoopWrapEntityAnim(e)
	e.COOP_EAnimWrapped = 1;
	local wrap = function(name, v)
		local old = %e[name];
		if (not old) then return; end
		%e[name] = function(self, a, b)
			local r = %old(self, a, b);
			COOP_EAnimState[self.id] = %v;
			Server:BroadcastCommand("EANIM "..self.id.." "..%v);
			return r;
		end
	end
	wrap("Event_StartAnimation", "start");
	wrap("Event_StopAnimtion", "stop");
	wrap("Event_ResetAnimation", "reset");
end
-- once per client and map: a respawn sends HUDSYNC again, and the animation would play again
function CoopSendEntityAnims(server_slot)
	local id = server_slot:GetId();
	if (COOP_EAnimSent[id]) then return; end
	COOP_EAnimSent[id] = 1;
	for eid, v in COOP_EAnimState do
		if (v == "start") then server_slot:SendCommand("EANIM "..eid.." start"); end
	end
end

-- Lifts (AutomaticElevator) are not network entities: a client's copy rides on its own, only a
-- change of state comes (COOP ClientStuff, CoopFixLifts). At the end of each ride the server says
-- where it stopped ("LIFT <id> <distance>"), and a player who comes in later gets those not at
-- their start ("... 1"), once per client and map: his copy of the map has every lift at its start,
-- both Idle, and nothing came (Archive's end lift up after its ride, 2026-12-06,
-- tests/lift-late-join.txt). The class's tables are shared by its entities: wrapped once.
COOP_LiftDist, COOP_LiftSent = {}, {} -- entity id -> distance / server slot id -> 1; this file runs on every map load
function CoopWrapLifts()
	for i, e in System:GetEntities() do
		local t = e.classname == "AutomaticElevator" and e.Server;
		if (t and t.Idle and t.Idle.OnBeginState and not t.COOP_LiftWrapped) then
			t.COOP_LiftWrapped = 1;
			local idle = t.Idle.OnBeginState;
			t.Idle.OnBeginState = function(self)
				local r = %idle(self);
				if (not self.DuringLoading and self.Distance) then -- not its OnReset at the map start
					COOP_LiftDist[self.id] = self.Distance;
					Server:BroadcastCommand(format("LIFT %d %.3f", self.id, self.Distance));
				end
				return r;
			end
		end
	end
end
function CoopSendLifts(server_slot)
	local id = server_slot:GetId();
	if (COOP_LiftSent[id]) then return; end
	COOP_LiftSent[id] = 1;
	for eid, d in COOP_LiftDist do
		if (d > 0.01) then server_slot:SendCommand(format("LIFT %d %.3f 1", eid, d)); end
	end
end

-- A player who joins later never got the SEQ of the sequences started before: send each one with
-- the time since its start ("SEQAT <ms> <name>", COOP ClientStuff), once per client and map (a
-- respawn sends HUDSYNC again). A stopped one goes to its end.
COOP_SeqStart, COOP_SeqSent = {}, {}; -- this file runs on every map load
function CoopSendSequences(server_slot)
	local id = server_slot:GetId();
	if (COOP_SeqSent[id]) then return; end
	COOP_SeqSent[id] = 1;
	for name, t in COOP_SeqStart do
		server_slot:SendCommand(format("SEQAT %d %s", floor((_time - t) * 1000), name));
		CoopMonEvent("S", format("seqat %s %.1f s", name, _time - t));
	end
end

function CoopHudSync(server_slot)
	CoopSendSequences(server_slot);
	for id, v in COOP_HideState do server_slot:SendCommand("HIDE "..id.." "..v); end
	CoopSendEntityAnims(server_slot);
	CoopSendLifts(server_slot);
	call(CoopSendAttach, {server_slot}, "x", function(msg) System:LogAlways("coop: attach sync error: "..tostring(msg)); end);
	CoopSendAllHP(server_slot);
	CoopSendSeats(server_slot);
	CoopSendVProps(server_slot);
	COOP_DropResend = {_time + 2, _time + 5, _time + 15};
	server_slot:SendCommand("MHUD flash ");
	for i, o in (Hud and Hud.objectives or {}) do
		if (type(o) == "table") then
			server_slot:SendCommand("MHUD push "..tostring(o.text));
			if (o.completed) then server_slot:SendCommand("MHUD done "..tostring(o.text)); end
		end
	end
	if (Hud and Hud.COOP_Radar) then server_slot:SendCommand("MHUD radar "..Hud.COOP_Radar); end
	CoopRadarSendTags(server_slot);
end

-- An enemy a player tagged with the binoculars, on everyone's radar (COOP Radar.lua: the player's
-- client says "RTAG <id>", the host's own calls this with own). As the stock tracker does on the
-- machine that tagged (MoTrackLayer:DrawOverlay), the enemy's AI is told it is watched: for a
-- client's tag only here, the host's did it.
COOP_RadarTags = {} -- entity id -> the entity, tagged; the file runs again with each map
function CoopRadarTag(id, own)
	local e = System:GetEntity(tonumber(id) or 0);
	if (not e or not e.ai or e.COOP_Tag) then return; end
	e.COOP_Tag = 1;
	e.bShowOnRadar = 1;
	COOP_RadarTags[e.id] = e;
	if (not own) then AI:Signal(0, 1, "YOU_ARE_BEING_WATCHED", e.id); end
	Server:BroadcastCommand("RTAG "..e.id);
end
-- the tags of this map, to a player who came
function CoopRadarSendTags(slot)
	local list = {};
	for id, e in COOP_RadarTags do
		if (System:GetEntity(id) == e and e.COOP_Tag) then tinsert(list, tostring(id)); else COOP_RadarTags[id] = nil; end
	end
	CoopSendPacked("RTAG", list, slot);
end

-- The mod's version (COOP Version.lua): every client says its own (COOPVER, COOP ClientStuff) and
-- gets ours back. One with another version is disconnected with a reason that says both, and so is
-- one that has not said it COOP_VER_WAIT seconds after its player came (a version before this
-- check). The reason ends with a newline: the stock ClientOnDisconnect (Multiplayer/Connecting.lua)
-- shows such a reason as it is and takes any other for a string id ("@" in front).
COOP_SlotVer, COOP_VerSeen = COOP_SlotVer or {}, COOP_VerSeen or {} -- server slot id -> version / since when it is awaited
COOP_VerRefused = COOP_VerRefused or {} -- server slot id -> 1 while it is being disconnected for its version
-- disconnect a slot for its version; GameRules:OnClientDisconnect then leaves its equipment alone
function CoopRefuseVersion(slot, reason)
	COOP_VerRefused[slot:GetId()] = 1;
	slot:Disconnect(reason);
end
function CoopSetVersion(slot, v)
	local id = slot:GetId();
	if (v == COOP_VERSION) then
		COOP_SlotVer[id], COOP_VerSeen[id] = v, nil;
		slot:SendCommand("COOPVER "..COOP_VERSION);
		return;
	end
	v = strsub(tostring(v), 1, 24); -- the reason has to keep its newline (the stock box shows it as it is)
	CoopMonEvent("S", format("version: %s has %s, turned away", tostring(slot:GetName()), v));
	CoopRefuseVersion(slot, format("This game runs FC1 Co-op %s, you have %s. Everyone needs the same version: install the host's.\n", COOP_VERSION, v));
end
function CoopCheckVersions()
	for i, slot in Server:GetServerSlotMap() do
		local id, P = slot:GetId(), System:GetEntity(slot:GetPlayerId());
		if (COOP_SlotVer[id] or not P or P == _localplayer) then
			COOP_VerSeen[id] = nil; -- known, or not in yet (loading a map), or the host's own
		else
			local t = COOP_VerSeen[id];
			if (not t or t > _time) then
				COOP_VerSeen[id] = _time; -- _time restarts with a map load
			elseif (_time - t >= COOP_VER_WAIT) then
				COOP_VerSeen[id] = nil;
				CoopMonEvent("S", format("version: %s never said it, turned away", tostring(slot:GetName())));
				CoopRefuseVersion(slot, format("This game runs FC1 Co-op %s, you have an older version. Everyone needs the same version: install the host's.\n", COOP_VERSION));
			end
		end
	end
end

-- Client-side hits (see COOP ClientStuff): apply the damage a client reports for its own shot.
function GameRules:OnClientCmd(server_slot, cmd)
	local tk = tokenize(cmd);
	if (tk[1] == "CHIT") then CoopClientHit(server_slot, tk);
	elseif (tk[1] == "HUDSYNC") then CoopHudSync(server_slot);
	elseif (tk[1] == "PREF") then CoopSetPrefs(server_slot, tk);
	elseif (tk[1] == "COOPID") then CoopSetKey(server_slot, cmd);
	elseif (tk[1] == "COOPVER") then CoopSetVersion(server_slot, tk[2]);
	elseif (tk[1] == "SKIPVOTE") then CoopCountSkipVote(server_slot, tonumber(tk[2]));
	elseif (tk[1] == "CALLVOTE") then CoopCallVote(server_slot, tk);
	elseif (tk[1] == "CASTVOTE") then CoopCastVote(server_slot, tonumber(tk[2]));
	elseif (tk[1] == "ADMIN") then CoopAdminCmd(server_slot, tk);
	elseif (tk[1] == "SEEN") then CoopWakeSeen(tk);
	elseif (tk[1] == "RTAG") then CoopRadarTag(tk[2]); end
end

function CoopClientHit(server_slot, tk)
	local shooter = System:GetEntity(server_slot:GetPlayerId());
	local target = System:GetEntity(tonumber(tk[2]) or 0);
	local damage = tonumber(tk[3]) or 0;
	if (not shooter or not target or target.type ~= "Player" or not BasicPlayer.IsAlive(shooter)
		or not BasicPlayer.IsAlive(target) or damage <= 0 or damage > 1000) then
		return; -- ponytail: trusts the client otherwise (co-op among friends), add checks if cheating matters
	end
	local hit = {
		shooter = shooter, target = target, weapon = shooter.cnt.weapon,
		damage = damage, ipart = tonumber(tk[4]) or -1, damage_type = "normal", landed = 1,
		target_material = Materials["mat_"..tk[5]] or Materials["mat_flesh"],
		pos = {x = tonumber(tk[6]), y = tonumber(tk[7]), z = tonumber(tk[8])},
		dir = {x = tonumber(tk[9]), y = tonumber(tk[10]), z = tonumber(tk[11])},
		normal = {x = -tonumber(tk[9]), y = -tonumber(tk[10]), z = -tonumber(tk[11])},
		impact_force_mul = 0, impact_force_mul_final = 0, impact_force_mul_final_torso = 0,
		COOP_ClientHit = 1,
	};
	target:Damage(hit);
end

-- just respawned (GameRules:RespawnPlayer)? _time restarts with a map load: a mark more than
-- COOP_SPAWN_SAFE ahead is from before it
function CoopSpawnSafe(P)
	local u = P and P.COOP_SafeUntil;
	return u and _time < u and u - _time <= COOP_SPAWN_SAFE;
end

-- Server-side bullets of remote players would double the client-reported damage: drop them.
-- The host of a listen server (its _localplayer) keeps server-side hits.
if (not COOP_OldOnDamage) then COOP_OldOnDamage = GameRules.OnDamage; end -- once: this file reloads on coop_restart
-- A joined player's screen effects of being hurt (red flash, drowning blue, blast, shake, which
-- way it came from) and its pain cry are BasicPlayer:Client_OnDamage on its own game, but the
-- damage is done here: its game never ran it (tests/hurt-fx.txt). Sent to that player only, with
-- what Client_OnDamage reads ("HURT <damage> <kinds> <dir x y z> <shooter id> <ipart>", COOP
-- ClientStuff). Not a fall or a blast: the player's own game takes those itself (a blast: every
-- client replays the server's explosion and its damage, tests/hurt-fx.txt).
function CoopSendHurt(P, hit, damage)
	if (hit.falling or hit.explosion or not Server) then return; end
	local slot = Server:GetServerSlotByEntityId(P.id);
	if (not slot) then return; end
	local k = (hit.explosion and "e" or "")..(hit.drowning and "d" or "")..(hit.fire and "f" or "")..(hit.melee and "m" or "");
	local d = hit.dir or {x = 0, y = 0, z = 0};
	local s = type(hit.shooter) == "table" and hit.shooter.id or 0;
	slot:SendCommand(format("HURT %.1f %s %.2f %.2f %.2f %d %d", hit.damage or damage, k ~= "" and k or "-", d.x or 0, d.y or 0, d.z or 0, s, hit.ipart or -1));
end
function GameRules:OnDamage(hit)
	local s, t = hit.shooter, hit.target;
	if (CoopExitHeld(t) or CoopExitHeld(s)) then return end -- waiting at the exit (COOP LevelEnd)
	if (CoopSpawnSafe(t)) then return end -- just respawned (GameRules:RespawnPlayer)
	if (s and not s.ai and s ~= _localplayer and t and t.ai and not hit.COOP_ClientHit) then return end
	if (t and t.ai and not t.COOP_Awake and t.Enemy_Hidden ~= 1) then
		call(CoopWake, {t}, "x", CoopWakeError); -- a sleeper that gets shot wakes up
	end
	local hp0 = t and t.type == "Player" and not t.ai and t ~= _localplayer and t.cnt and t.cnt.health and (t.cnt.health + (t.cnt.armor or 0));
	local r = COOP_OldOnDamage(self, hit);
	if (t and CoopSyncsHP(t)) then COOP_HPDirty[t.id] = t; end -- the clients get the new health this frame (CoopSyncAIHealth)
	-- health or armor taken (armor alone: single player flashes too); not the killing blow (no
	-- effects on the way to Dead in single player either)
	if (hp0 and t.cnt.health > 0 and t.cnt.health + (t.cnt.armor or 0) < hp0) then
		call(CoopSendHurt, {t, hit, hp0 - t.cnt.health - (t.cnt.armor or 0)}, "x", function(msg) System:LogAlways("coop: HURT error: "..tostring(msg)); end);
	end
	-- the AI's pain cry on the clients (COOP ClientStuff PAIN): a hit runs its client OnDamage only
	-- on the machine that fired, so not to that one; at most one a third of a second (automatic
	-- fire); no cry from a blast it is sheltered from (as BasicPlayer:Client_OnDamage)
	if (t and t.ai and Server and hit.damage and hit.damage > 0 and t.cnt and t.cnt.health and t.cnt.health > 0
		and abs(_time - (t.COOP_PainAt or -100)) > 0.3
		and not (hit.explosion and t.IsAffectedByExplosion and t:IsAffectedByExplosion() <= 0)) then
		t.COOP_PainAt = _time;
		local from = hit.COOP_ClientHit and s;
		for i, slot in Server:GetServerSlotMap() do
			if (not (from and slot:GetPlayerId() == from.id)) then slot:SendCommand("PAIN "..t.id); end
		end
	end
	return r;
end

-- Campaign saves (host only), as in single player: a checkpoint saves by itself ("auto"), F6 is
-- quicksave ("quick"), F7 quickload; coop_savegame <name> / coop_loadgame <name> by hand.
-- The engine's own CXGame::Save refuses to run in multiplayer, so this is a Lua save kept in
-- Mods\FarCryCoop\save_<name>.lua: map, every player's position, health, armor, weapons and
-- ammo, which AI are dead, and the respawn point. Loading reloads the map with
-- LoadLevelMPServer, so joined players stay connected (a load from a fresh game start needs them
-- to join again), removes the dead AI and puts everybody back. Static entity ids from the level
-- XML stay the same when the same map reloads, so entities are matched by id.
-- Mission state (version 2), what the single-player save keeps too (CXGame::SaveToStream):
-- the level entities that are gone (picked-up items, removed AI and objects) are removed again;
-- living AI get their position and health back; triggers, doors and mission hints keep their
-- state through their own OnSave/OnLoad, called with a stream that writes into the save table
-- (CoopStm); hidden entities (COOP_HideState) and the mission objectives come back. Not saved: the
-- Mission table's own variables and AI behaviour states (the engine save does not have them
-- either, or keeps them in its AI chunk).
COOP_STATIC_IDS = 32768 -- ponytail: level entities have small ids, dynamic ones (players, spawned) are given from 65535 down
-- classes whose OnSave/OnLoad only keep mission flags (read in the game scripts); players, AI and
-- vehicles have their own, heavier ones, and are left out
COOP_SAVE_CLASSES = {AreaTrigger = 1, ProximityTrigger = 1, ProximityKeyTrigger = 1, DelayTrigger = 1, MultipleTrigger = 1,
	AITrigger = 1, VisibilityTrigger = 1, Door = 1, AutomaticDoor = 1, MissionHint = 1}

-- a stand-in for the CStream that OnSave/OnLoad get in single player: values go into t[1..n]
function CoopStm(t)
	local put = function(self, v) self.n = self.n + 1; self.t[self.n] = v; end
	local get = function(self) self.n = self.n + 1; return self.t[self.n]; end
	return {t = t or {}, n = 0, WriteInt = put, WriteFloat = put, WriteString = put, WriteByte = put,
		WriteBool = function(self, v) %put(self, (v and v ~= 0) and 1 or 0); end,
		ReadInt = get, ReadFloat = get, ReadString = get, ReadByte = get,
		ReadBool = function(self) local v = %get(self); if (v and v ~= 0) then return 1; end end};
end

function CoopSer(v)
	local t = type(v);
	if (t == "number") then return format("%.10g", v); end
	if (t == "string") then return format("%q", v); end
	if (t == "table") then
		local s = "{";
		for k, x in v do
			if (type(k) == "number" or type(k) == "string") then s = s.."["..CoopSer(k).."]="..CoopSer(x)..","; end
		end
		return s.."}";
	end
	return "nil";
end

function CoopSave(name)
	name = name or "quick";
	if (not Game:IsServer()) then return; end
	if (not COOP_Map) then System:LogAlways("coop_save: no co-op map running"); return; end
	-- the mission end has fired and its triggers are spent: a save from now on would load a level
	-- that never ends (COOP LevelEnd)
	if (COOP_Exit) then CoopSaveMessage("no saving at the level exit"); return; end
	if (strfind(name, "[^%w_]")) then System:LogAlways("coop_save: the name may have only letters, digits and _"); return; end
	local save = {version = 2, map = COOP_Map, name = name, difficulty = COOP_Difficulty, players = {}, dead = {},
		present = {}, ai = {}, state = {}, hidden = new(COOP_HideState), eanim = new(COOP_EAnimState), objectives = {}, radar = Hud and Hud.COOP_Radar};
	if (date) then save.date = date("%Y-%m-%d %H:%M"); end
	for i, P in CoopPlayers() do
		local t, a = P:GetPos(), P:GetAngles();
		local slot = Server:GetServerSlotByEntityId(P.id);
		local key = slot and (COOP_SlotKeys[slot:GetId()] or "slot"..slot:GetId());
		local L = (key and new(CoopKeyLoadout(key, P))) or CoopCollectLoadout(P) or {weapons = {}, ammo = new(P.Ammo or {})};
		L.key = key;
		if (key and P.cnt.health > 0) then
			COOP_Progress[key] = CoopKeyLoadout(key, P);
			COOP_SavePoint[key] = CoopKeyLoadout(key, P);
			COOP_PickAtSave[key] = CoopPicksOf(key);
		end
		L.pos = {x = t.x, y = t.y, z = t.z};
		L.ang = {x = a.x, y = a.y, z = a.z};
		L.health = (P.cnt.health > 0) and P.cnt.health or P.cnt.max_health; -- a dead player is saved alive
		L.armor = P.cnt.armor;
		save.players[i] = L;
	end
	save.progress = COOP_Progress; -- also the players who are not here now
	save.items = CoopTeamItems();
	save.taken = CoopCopyTaken(COOP_PickTaken); -- who took his copy of which level pickup (a copy:
	-- CoopWriteProgress writes COOP_LastSave again later, and must not take the later picks along)
	local nd = 0;
	for i, e in System:GetEntities() do
		if (e.ai and e.cnt and e.cnt.health and e.cnt.health <= 0) then nd = nd + 1; save.dead[nd] = e.id; end
		if (e.id < COOP_STATIC_IDS) then
			save.present[e.id] = 1;
			if (e.ai and e.cnt and e.cnt.health and e.cnt.health > 0) then
				local p, a = e:GetPos(), e:GetAngles();
				-- t: tagged with the binoculars, on everyone's radar (CoopRadarTag), as single player's
				-- save keeps bShowOnRadar (BasicPlayer OnSave)
				save.ai[e.id] = {x = p.x, y = p.y, z = p.z, a = a.z, h = e.cnt.health, t = e.COOP_Tag and 1 or nil};
			elseif (COOP_SAVE_CLASSES[e.classname] and e.OnSave) then
				local stm = CoopStm();
				e:OnSave(stm);
				save.state[e.id] = {n = stm.n, v = stm.t};
			end
		end
	end
	for i, o in (Hud and Hud.objectives or {}) do
		if (type(o) == "table" and o.text) then save.objectives[getn(save.objectives) + 1] = {text = o.text, done = o.completed}; end
	end
	if (_LastCheckPPos) then
		save.check = {pos = new(_LastCheckPPos), ang = _LastCheckPAngles and new(_LastCheckPAngles) or nil};
	end
	writeto(COOP_SAVE_PATH..name..".lua");
	write("COOP_LoadedSave = "..CoopSer(save).."\n");
	writeto();
	COOP_LastSave = save; -- CoopWriteProgress keeps its progress part up to date
	CoopSaveMessage(format("saved %s: %d players, %d dead AI on %s", name, getn(save.players), nd, save.map));
end

function CoopSaveError(msg) System:LogAlways("coop: save error: "..tostring(msg)); writeto(); end
function CoopQuickSave() call(CoopSave, {"quick"}, "x", CoopSaveError); end

-- the checkpoint (a GameEvent save trigger, after it set _LastCheckPPos) saves by itself
if (not COOP_OldAfterSave) then COOP_OldAfterSave = Game.OnAfterSave or 0; end -- once: this file reloads
function Game:OnAfterSave()
	if (COOP_Map and Game:IsServer()) then call(CoopSave, {"auto"}, "x", CoopSaveError); end
	if (COOP_OldAfterSave ~= 0) then return CoopAfterSaveScreen(self, COOP_OldAfterSave); end -- not with the menu open (COOP SaveScreen.lua)
end

-- CoopLoad, CoopQuickLoad: Scripts/Multiplayer/AvailableMods.lua (CoopLoad runs from the main menu, before any co-op map)

Game:AddCommand("coop_save", "CoopQuickSave()", "coop_save: quicksave (F6)");
Game:AddCommand("coop_load", "CoopQuickLoad()", "coop_load: quickload (F7)");
Game:AddCommand("coop_savegame", "CoopSave(%%)", "coop_savegame <name>: save the co-op game");
if (Input) then
	Input:BindCommandToKey("#CoopQuickSave()", "f6", 1);
	Input:BindCommandToKey("#CoopQuickLoad()", "f7", 1);
end

function CoopApplyLoad()
	local save = COOP_PendingLoad;
	local list = CoopPlayers();
	if (getn(list) == 0) then return; end
	for i, P in list do
		if (not BasicPlayer.IsAlive(P)) then return; end -- wait until every player has spawned
	end
	-- a client still respawning after LoadLevelMPServer has a slot but no entity yet: wait for it
	-- (30 s at most), and for every player's key
	local slots, keys = 0, 0;
	for i, slot in Server:GetServerSlotMap() do
		slots = slots + 1;
		if (CoopSlotKey(slot)) then keys = keys + 1; end
	end
	save.t0 = save.t0 or _time;
	if ((getn(list) < slots or keys < slots) and _time - save.t0 < 30) then return; end
	COOP_PendingLoad = nil;
	COOP_LastSave = save;
	for i, slot in Server:GetServerSlotMap() do COOP_JoinedSlots[slot:GetId()] = 1; end -- placed below, not next to the team
	-- everyone the save knows is owed their equipment; who is here gets it below, the rest on joining
	COOP_Progress, COOP_Owed = save.progress or {}, {};
	for key, L in COOP_Progress do COOP_Owed[key] = 1; end
	COOP_SavePoint, COOP_RespawnOwed, COOP_RespawnLoadout = {}, {}, {}; -- the save point is the save's own records, not its progress part
	for j = 1, getn(save.players) do
		local L = save.players[j];
		if (L.key and L.weapons) then COOP_SavePoint[L.key] = L; end
	end
	local keyed = save.players[1] and save.players[1].key; -- older saves give the records by join order
	for i = 1, getn(save.dead) do
		local e = System:GetEntity(save.dead[i]);
		if (e and e.ai) then Server:RemoveEntity(e.id); end
	end
	if (save.present) then CoopApplyMissionState(save); end
	local c = save.check or {pos = save.players[1].pos, ang = save.players[1].ang};
	for i, P in list do
		local s;
		if (keyed) then
			local slot = Server:GetServerSlotByEntityId(P.id);
			local key = slot and CoopSlotKey(slot);
			for j = 1, getn(save.players) do
				if (save.players[j].key == key) then s = save.players[j]; end
			end
			if (key) then COOP_Owed[key] = nil; end
		else
			s = save.players[i] or save.players[1];
		end
		if (s) then
			CoopMovePlayer(P, s.pos, s.ang);
			P.cnt.health = s.health;
			P.cnt.armor = s.armor;
			if (s.weapons and P.cnt.GetWeaponsSlots) then CoopGiveLoadout(P, s); end
		else -- not in this save: to the team's respawn point, with what the save keeps for them
			CoopMovePlayer(P, c.pos, c.ang);
			local slot = Server:GetServerSlotByEntityId(P.id);
			local key = slot and CoopSlotKey(slot);
			if (key and COOP_Progress[key]) then
				CoopGiveLoadout(P, COOP_Progress[key]);
				COOP_SavePoint[key] = COOP_SavePoint[key] or COOP_Progress[key];
			end
		end
	end
	if (save.items) then
		local H = list[1];
		for i, P in list do if (P == _localplayer) then H = P; end end
		CoopGiveItems(H, save.items);
	end
	_LastCheckPPos = new(c.pos);
	if (c.ang) then _LastCheckPAngles = new(c.ang); end
	CoopSaveMessage(format("loaded %s: %d players, %d dead AI removed", tostring(save.name), getn(list), getn(save.dead)));
end

-- the mission state of a version 2 save, on the freshly loaded map (see CoopSave)
function CoopApplyMissionState(save)
	local gone, n = {}, 0;
	for i, e in System:GetEntities() do
		if (e.id < COOP_STATIC_IDS and not save.present[e.id] and e.type ~= "Player") then n = n + 1; gone[n] = e.id; end
	end
	for i = 1, n do Server:RemoveEntity(gone[i]); end
	COOP_PickTaken = CoopCopyTaken(save.taken or {});
	COOP_PickAtSave = {}; -- the save is every player's save point (CoopUntakePicks)
	for id, keys in COOP_PickTaken do
		for key, v in keys do
			COOP_PickAtSave[key] = COOP_PickAtSave[key] or {};
			COOP_PickAtSave[key][id] = 1;
		end
	end
	for i, slot in Server:GetServerSlotMap() do
		local key = COOP_SlotKeys[slot:GetId()];
		if (key) then CoopSendTaken(slot, key); end
	end
	for id, a in save.ai do
		local e = System:GetEntity(id);
		if (e and e.ai and e.cnt) then
			e:SetPos({x = a.x, y = a.y, z = a.z});
			e:SetAngles({x = 0, y = 0, z = a.a});
			e.cnt.health = a.h;
			if (a.t) then CoopRadarTag(id, 1); end -- the players who come get it with the HUD (CoopRadarSendTags)
		end
	end
	local ns = 0;
	for id, st in save.state do
		local e = System:GetEntity(id);
		if (e and e.OnLoad and COOP_SAVE_CLASSES[e.classname]) then
			local stm = CoopStm(st.v);
			call(e.OnLoad, {e, stm}, "x", function(msg) System:LogAlways("coop: load state of "..%e:GetName()..": "..tostring(msg)); end);
			ns = ns + 1;
		end
	end
	for id, v in (save.hidden or {}) do
		local e = System:GetEntity(id);
		if (e) then
			if (not e.COOP_HideWrapped) then CoopWrapHide(e); end
			local ev = (v == 1) and e.Event_Hide or e.Event_UnHide; -- wrapped: tells the clients (HIDE)
			if (ev) then ev(e, e); else e:Hide(v); end
		end
	end
	for id, v in (save.eanim or {}) do -- the started animations (CoopWrapEntityAnim)
		local e = System:GetEntity(id);
		if (e and v == "start" and COOP_EANIM_CLASSES[e.classname] and e.Event_StartAnimation) then
			if (not e.COOP_EAnimWrapped) then CoopWrapEntityAnim(e); end
			e:Event_StartAnimation(e); -- wrapped: tells the clients (EANIM)
		end
	end
	if (Hud and save.objectives) then
		Hud:FlashObjectives(); -- wrapped (CoopWrapHud): the clients get the same list
		for i, o in save.objectives do
			Hud:PushObjective({}, o.text);
			if (o.done) then Hud:CompleteObjective(o.text); end
		end
		if (save.radar) then Hud:SetRadarObjective(save.radar); end
	end
	CoopSaveMessage(format("mission state: %d entities removed, %d states restored, %d objectives", n, ns, getn(save.objectives or {})));
end

-- A Gunship's mounted gun (MountedWeaponVehicle, "MWeapon_heli") is spawned and bound to the
-- helicopter on the server only (Gunship:InitMountedWeapon). A script spawn has no net presence
-- and is not even in the snapshot list (the ASI never saw it), so a client never learned the bind:
-- its copy of the gun, and the AI gunner on it, stayed where the helicopter started (Pier: 126 m
-- off while the helicopter flew). The server tells the clients which gun belongs to which
-- helicopter ("MWBIND <gun> <heli> ...", COOP ClientStuff), and they bind it the same way; a
-- joining client gets them all again 2, 5 and 15 s after HUDSYNC, as the rest places.
COOP_GunBinds = {} -- gun id -> heli id sent; this file runs on every map load
function CoopSyncHeliGuns(all)
	local out, k = {}, 0;
	for i, e in System:GetEntities() do
		local gun = e.mountedWeaponId and System:GetEntity(e.mountedWeaponId);
		if (gun and gun.isBound == e and (all or COOP_GunBinds[gun.id] ~= e.id)) then
			COOP_GunBinds[gun.id] = e.id;
			k = k + 1;
			out[k] = gun.id.." "..e.id;
		end
	end
	if (k > 0) then CoopSendPacked("MWBIND", out); end
end

-- Spawn-sleepers (bSleepOnSpawn) settle on the server's ground right after the map loads
-- (Training: REINF_ONE2 from inside the parked Gunship5 down 4.6 m, MercCover_M4_4..6 on the hill
-- 2-3 m) and then do not move, so nothing about them is sent. A client that joined got their
-- ground places only now and then: when the map started (the wait for players ended) before its
-- slot was set up, it kept the level's heights (harness tests/sleepers-pos.txt: 1 of 5 runs, and
-- smoke-training). Those still lying where they were a second ago go to the clients ("AIPOS <id>
-- x y z ...", COOP ClientStuff) with the rest places, 2, 5 and 15 s after a client's HUDSYNC. One
-- woken up by the engine (a trigger, the host's view) moves: not sent, the snapshot has it;
-- neither are crews in their seats and hidden ones.
function CoopSyncSleepers(all) -- once a second, with the other CoopRun sweeps
	for i, e in System:GetEntities() do
		if (e.ai and e.Properties and e.Properties.bSleepOnSpawn == 1) then
			local p = e:GetPos();
			local x, y, z = p.x, p.y, p.z; -- GetPos returns a shared table
			local s = e.COOP_SleepAt;
			if (s) then
				e.COOP_SleepStill = (x - s.x) * (x - s.x) + (y - s.y) * (y - s.y) + (z - s.z) * (z - s.z) < 0.0025;
				s.x, s.y, s.z = x, y, z;
			else
				e.COOP_SleepAt = {x = x, y = y, z = z};
			end
		end
	end
	if (not all) then return; end
	local out, k = {}, 0;
	for i, e in System:GetEntities() do
		-- a crew's seat is the client's own vehicle's (its boat may lie a metre or two off ours)
		if (e.COOP_SleepStill and not e.COOP_Awake and not e.theVehicle and e.Enemy_Hidden ~= 1
			and e.cnt and e.cnt.health and e.cnt.health > 0) then
			local s = e.COOP_SleepAt;
			k = k + 1;
			out[k] = format("%d %.2f %.2f %.2f", e.id, s.x, s.y, s.z);
		end
	end
	if (k > 0) then CoopSendPacked("AIPOS", out); end
end

-- A helicopter's rotor (rotor shader, engine sound, dust under it) is started and stopped by map
-- events on the server: Gunship:Event_GoPatrol and the like call HC.StartRotor, HC:Land stops it.
-- A client copy never got them and flew with the rotor still and silent (Pier: client rotorOn 0,
-- rotorSpeed 0 while the server had 1 and 1616). The server tells the clients when it changes
-- ("HROTOR <heli> <0|1> ...", COOP ClientStuff); a joining client gets them all again with the
-- gun binds.
COOP_RotorSent = {} -- heli id -> rotorOn sent; this file runs on every map load
function CoopSyncHeliRotors(all)
	local out, k = {}, 0;
	for i, e in System:GetEntities() do
		if ((e.classname == "Gunship" or e.classname == "CargoChopper") and e.rotorOn
			and (all or COOP_RotorSent[e.id] ~= e.rotorOn)) then
			COOP_RotorSent[e.id] = e.rotorOn;
			k = k + 1;
			out[k] = e.id.." "..e.rotorOn;
		end
	end
	if (k > 0) then CoopSendPacked("HROTOR", out); end
end

-- The crews of the level's vehicles died in the first frame of a co-op map (Training: the Humvee
-- and boat crews, 4 AI, hp 0 at t=0.01; alive and seated in single player). VC:OnResetCommon
-- (VehicleCommon.lua) gives every vehicle JustSpawned=5 in multiplayer, and VC:OnContactServerT
-- kills whoever touches it during those first updates (VC:KillPlayer, 5000 damage from
-- themselves): telefrag protection for vehicles respawning in deathmatch. In co-op nothing
-- respawns into a vehicle's place (CoopVehicleCopies waits for a free spot), so the level's
-- vehicles do not get it. The level's vehicles are reset before this file runs, so their flag
-- is cleared here; later resets (coop_restart, spawned copies) go through the wrapper.
function CoopNoTelefrag()
	if (not VC or not VC.OnResetCommon) then return; end
	if (not COOP_OrigVCReset) then COOP_OrigVCReset = VC.OnResetCommon; end -- once: this file runs on every map load
	VC.OnResetCommon = function(self)
		COOP_OrigVCReset(self);
		self.JustSpawned = nil;
	end
	for i, e in System:GetEntities() do
		if (e.JustSpawned) then e.JustSpawned = nil; end
	end
end
CoopNoTelefrag();

-- Cutscenes are skipped by vote (docs/specs/lobby-and-cutscenes.md, point 4): the single-player
-- skip key (spacebar, "\SkipCutScene" -> Movie:StopAllCutScenes(), SDK GameActionInput.cpp)
-- votes instead (COOP ClientStuff CoopSkipVote, "SKIPVOTE 1/0", pressed again it takes the vote
-- back; the count here has its own name: on a listen host both files share the globals, and one
-- CoopSkipVote for both looped through SendCommand and hung the host). When more than half of
-- the players voted, the server stops the cutscenes the way the skip key does and so do the
-- clients ("SEQSKIP"); every player sees the count. A new sequence starts a new vote
-- (Movie.PlaySequence below). The host votes like anybody else.
COOP_SkipVotes = {} -- slot id -> 1
function CoopCountSkipVote(server_slot, v)
	COOP_SkipVotes[server_slot:GetId()] = (v == 1) and 1 or nil;
	local n, c = 0, 0;
	for i, slot in Server:GetServerSlotMap() do
		n = n + 1;
		if (COOP_SkipVotes[slot:GetId()]) then c = c + 1; end
	end
	local need = floor(n / 2) + 1;
	-- who voted and the count, for every player's cutscene (COOP ClientStuff SKIPWHO: a card with
	-- the voter's avatar and name, the count on top; owner's playtest 2026-11-20 item 7)
	Server:BroadcastCommand(format("SKIPWHO %d %d %d %d", server_slot:GetPlayerId() or 0, (v == 1) and 1 or 0, c, need));
	if (c >= need) then
		COOP_SkipVotes = {};
		CoopMonEvent("S", "cutscene skipped by "..c.." of "..n);
		-- not Movie:StopAllCutScenes: on a game with a player that votes (COOP ClientStuff)
		if (CoopStopCutScenes) then CoopStopCutScenes(); else Movie:StopAllCutScenes(); end
		Server:BroadcastCommand("SEQSKIP");
	else
		CoopMonEvent("S", "announce "..format("Skip cutscene: %d/%d", c, need));
	end
end

-- Votes (owner, 2026-11-19: kick, ban and map change by vote, as in TF2, drawn as the game's own
-- HUD): a player calls one from the in-game menu (MenuScreens/CoopVote.lua, "CALLVOTE kick <player
-- entity id>", "CALLVOTE ban <player entity id>", "CALLVOTE map <map>"), everyone answers with the
-- vote keys (F3 yes, F4 no; "CASTVOTE 1/0"), the caller has said yes. It passes once more than half
-- of the players who vote said yes (the one to be kicked does not vote, nor a player still
-- loading), fails once that cannot happen any more or after COOP_VOTE_TIME. One vote at a time;
-- whoever called one waits COOP_VOTE_COOLDOWN for the next. The host is never kicked: it is the
-- game. Players are told apart by their key (Steam ID, CoopSetKey), not by the slot id: the key
-- stays with the player who leaves and comes back, the slot id does not (review 2026-11-20).
-- A ban keeps the key in Mods/FarCryCoop/bans.lua on the host: the player is turned away when the
-- key comes, in this game and the next ones. A ban vote goes on if its player leaves.
-- A map vote: only campaign maps, never while a save loads or a level ends (the save or the
-- mission's next map would land on the voted map).
-- The clients get "VOTEUP <seconds left> <yes> <no> <needed> <question>" on every change and
-- "VOTEEND <1 passed/0 failed> <question>" at the end (COOP ClientStuff draws them).
COOP_VOTE_TIME = 30
COOP_VOTE_COOLDOWN = 60
COOP_VOTE_MAPS = {"Training", "Carrier", "Fort", "Pier", "Research", "Treehouse", "Bunker", "Steam",
	"Regulator", "Control", "Rebellion", "Archive", "Cooler", "Boat", "Catacombs", "River",
	"Swamp", "Factory", "Dam", "Volcano"} -- MenuScreens/Coop.lua Maps
COOP_Vote = nil
COOP_VoteWait = COOP_VoteWait or {} -- caller key -> no new vote before this _time
if (not COOP_Banned) then
	COOP_Banned = {}; -- key -> name
	local f = openfile("Mods/FarCryCoop/bans.lua", "r");
	if (f) then closefile(f); dofile("Mods/FarCryCoop/bans.lua"); end
end

function CoopSaveBans()
	local f = openfile("Mods/FarCryCoop/bans.lua", "w");
	if (not f) then System:LogAlways("coop: cannot write Mods/FarCryCoop/bans.lua"); return; end
	write(f, "COOP_Banned = {\n");
	for k, name in COOP_Banned do write(f, format("\t[%q] = %q,\n", k, tostring(name))); end
	write(f, "}\n");
	closefile(f);
end

function CoopIsHostSlot(slot)
	return _localplayer and slot:GetPlayerId() == _localplayer.id;
end
function CoopVoteTell(slot, text) slot:SendCommand("VOTEMSG "..text); end
-- the slot of a key, if that player is in
function CoopVoteSlotOf(key)
	for i, slot in Server:GetServerSlotMap() do
		if (COOP_SlotKeys[slot:GetId()] == key) then return slot; end
	end
end

function CoopCallVote(slot, tk)
	local kind, arg = tk[2], tk[3];
	local key = COOP_SlotKeys[slot:GetId()];
	if (not key) then CoopVoteTell(slot, "Wait a moment: you are still joining."); return; end
	if (COOP_Vote) then CoopVoteTell(slot, "A vote is already on."); return; end
	local w = COOP_VoteWait[key];
	if (w and w > _time and w < _time + COOP_VOTE_COOLDOWN + 1) then
		CoopVoteTell(slot, format("You can call a vote again in %d s.", ceil(w - _time)));
		return;
	end
	local v = {kind = kind, caller = key, yes = {}, no = {}, ends = _time + COOP_VOTE_TIME};
	if (kind == "kick" or kind == "ban") then
		local t = Server:GetServerSlotByEntityId(tonumber(arg) or 0);
		if (not t) then CoopVoteTell(slot, "That player is gone."); return; end
		if (t:GetId() == slot:GetId()) then CoopVoteTell(slot, "Not yourself."); return; end
		if (CoopIsHostSlot(t)) then CoopVoteTell(slot, "The host cannot be kicked."); return; end
		v.target, v.targetname = COOP_SlotKeys[t:GetId()], t:GetName();
		if (not v.target) then CoopVoteTell(slot, "That player is still joining."); return; end
		v.text = format("%s %s?", (kind == "kick") and "Kick" or "Ban", tostring(t:GetName()));
	elseif (kind == "map") then
		for i, m in COOP_VOTE_MAPS do
			if (strlower(m) == strlower(tostring(arg))) then v.map = m; end
		end
		if (not v.map) then CoopVoteTell(slot, "No such map."); return; end
		if (COOP_PendingLoad or COOP_PendingMap or COOP_Exit) then CoopVoteTell(slot, "Not now: the level is changing."); return; end
		v.text = format("Change the map to %s?", v.map);
	else
		return;
	end
	COOP_Vote = v;
	v.yes[key] = 1;
	CoopMonEvent("S", format("vote called by %s: %s", tostring(slot:GetName()), v.text));
	CoopVoteCheck();
end

function CoopCastVote(slot, yes)
	local v = COOP_Vote;
	local key = COOP_SlotKeys[slot:GetId()];
	if (not v or not key or key == v.target) then return; end
	if (yes == 1) then v.yes[key], v.no[key] = 1, nil; else v.yes[key], v.no[key] = nil, 1; end
	CoopVoteCheck();
end

-- who votes: everyone in the game (a player entity, a key) but the one to be kicked
function CoopVoteCount(v)
	local n, y, no = 0, 0, 0;
	for i, slot in Server:GetServerSlotMap() do
		local key = COOP_SlotKeys[slot:GetId()];
		if (key and key ~= v.target and slot:GetPlayerId() ~= 0 and System:GetEntity(slot:GetPlayerId())) then
			n = n + 1;
			if (v.yes[key]) then y = y + 1; elseif (v.no[key]) then no = no + 1; end
		end
	end
	return n, y, no, floor(n / 2) + 1;
end

function CoopVoteCheck()
	local v = COOP_Vote;
	if (not v) then return; end
	-- the one to be kicked left: nothing to do (a ban goes on, the key is known)
	if (v.kind == "kick" and not CoopVoteSlotOf(v.target)) then return CoopVoteEnd(v, nil, 1); end
	local n, y, no, need = CoopVoteCount(v);
	if (y >= need) then return CoopVoteEnd(v, 1); end
	if (n - no < need or _time > v.ends or _time + COOP_VOTE_TIME + 1 < v.ends) then return CoopVoteEnd(v, nil); end
	local s = format("VOTEUP %d %d %d %d %s", max(0, ceil(v.ends - _time)), y, no, need, v.text);
	if (s ~= v.sent) then
		v.sent = s;
		Server:BroadcastCommand(s);
	end
end

function CoopVoteEnd(v, passed, gone)
	COOP_Vote = nil;
	if (passed and v.kind == "map" and (COOP_PendingLoad or COOP_PendingMap or COOP_Exit)) then passed = nil; end -- the level changes anyway
	Server:BroadcastCommand(format("VOTEEND %d %s", passed and 1 or 0, v.text));
	CoopMonEvent("S", format("vote %s: %s", passed and "passed" or "failed", v.text));
	if (not gone) then COOP_VoteWait[v.caller] = _time + COOP_VOTE_COOLDOWN; end
	if (not passed) then return; end
	if (v.kind == "kick" or v.kind == "ban") then
		if (v.kind == "ban") then
			COOP_Banned[v.target] = v.targetname or v.target;
			CoopSaveBans();
		end
		local t = CoopVoteSlotOf(v.target);
		if (t) then
			if (v.kind == "ban") then COOP_VerRefused[t:GetId()] = 1; end -- out of the game's records, as a refused version
			t:Disconnect((v.kind == "ban") and "You were banned from this game by vote.\n" or "You were kicked from this game by vote.\n");
		end
	elseif (v.kind == "map") then
		COOP_PendingMap = v.map; -- GameRules:OnUpdate changes it, as a level end does
	end
end

-- a banned player's key: turned away (CoopSetKey). The key comes from the player's game once it is
-- in (COOP ClientStuff OnSetPlayer); the game's records skip it, as for a refused version.
function CoopCheckBan(slot, key)
	if (COOP_Banned[key] and not CoopIsHostSlot(slot)) then
		CoopMonEvent("S", format("banned %s (%s) turned away", tostring(slot:GetName()), key));
		COOP_VerRefused[slot:GetId()] = 1;
		slot:Disconnect("You are banned from this game.\n");
		return 1;
	end
end

-- The host decides without a vote (the plan: the same actions straight from the host), in the
-- console: coop_kick <name>, coop_ban <name>, coop_unban <name or key, or all>, coop_bans
-- (Multiplayer/AvailableMods.lua). Names as the scoreboard shows them, any case.
function CoopAdminSlot(name)
	name = strlower(tostring(name or ""));
	for i, slot in Server:GetServerSlotMap() do
		if (strlower(tostring(slot:GetName())) == name) then return slot; end
	end
	System:LogAlways("coop: no player called "..name);
end
function CoopAdminKick(name, ban)
	if (not Server or not Game:IsServer()) then return; end
	local slot = CoopAdminSlot(name);
	if (slot) then CoopAdminKickSlot(slot, ban); end
end
function CoopAdminKickSlot(slot, ban)
	if (CoopIsHostSlot(slot)) then System:LogAlways("coop: the host stays"); return; end
	local who = tostring(slot:GetName());
	if (ban) then
		local key = COOP_SlotKeys[slot:GetId()];
		if (key) then
			COOP_Banned[key] = who; CoopSaveBans();
			COOP_VerRefused[slot:GetId()] = 1; -- out of the game's records, as a vote ban (CoopVoteEnd)
		else
			ban = nil; -- no key yet (still joining): nothing to keep out, a kick
		end
	end
	CoopMonEvent("S", format("%s %s by the host", who, ban and "banned" or "kicked"));
	slot:Disconnect(ban and "You were banned from this game by the host.\n" or "You were kicked from this game by the host.\n");
	Server:BroadcastCommand(format("VOTEMSG %s was %s by the host.", who, ban and "banned" or "kicked"));
end
-- The same from the host's in-game menu (MenuScreens/CoopInGame.lua: the icons in the player
-- list), "ADMIN kick|ban <player entity id>". Only the host's own slot may: a joined player's game
-- has no such icons, and a changed one that sends the line anyway is refused.
function CoopAdminCmd(slot, tk)
	if (not CoopIsHostSlot(slot)) then
		CoopMonEvent("S", format("admin %s from %s refused: not the host", tostring(tk[2]), tostring(slot:GetName())));
		CoopVoteTell(slot, "Only the host can do that.");
		return;
	end
	if (tk[2] == "map") then return CoopAdminMap(slot, tk[3]); end
	local t = Server:GetServerSlotByEntityId(tonumber(tk[3]) or 0);
	if (not t or (tk[2] ~= "kick" and tk[2] ~= "ban")) then return; end
	CoopAdminKickSlot(t, tk[2] == "ban");
end
-- "ADMIN map <map>" (the host's "Change now" on the Call a vote page, MenuScreens/CoopVote.lua;
-- owner's playtest 2026-11-20 item 6): the map changes for everyone as after a passed vote, no
-- vote. A vote that is on ends: the level changes anyway.
function CoopAdminMap(slot, arg)
	local map;
	for i, m in COOP_VOTE_MAPS do
		if (strlower(m) == strlower(tostring(arg))) then map = m; end
	end
	if (not map) then CoopVoteTell(slot, "No such map."); return; end
	if (COOP_PendingLoad or COOP_PendingMap or COOP_Exit) then CoopVoteTell(slot, "Not now: the level is changing."); return; end
	if (COOP_Vote) then CoopVoteEnd(COOP_Vote, nil, 1); end
	CoopMonEvent("S", "admin map "..map);
	Server:BroadcastCommand(format("VOTEMSG The host changed the map to %s.", map));
	COOP_PendingMap = map; -- GameRules:OnUpdate changes it, as a level end does
end

-- Who is in, for the player list of the in-game menu: "PLIST <serial> <entity id>:<Steam ID or
-- ->:<1 the host, else 0> ..." (packed, COOP_CMD_MAX), sent again when it changes; a new serial
-- starts a new list. The Steam ID (a key of digits, CoopSetKey) gets the player's avatar.
COOP_PListSerial = COOP_PListSerial or 0
function CoopSendPlayerList()
	local list, k, names = {}, 0, {};
	for i, slot in Server:GetServerSlotMap() do
		local id = slot:GetPlayerId();
		if (id ~= 0 and System:GetEntity(id)) then
			local key = COOP_SlotKeys[slot:GetId()];
			if (not key or strfind(key, "[^%d]")) then key = "-"; end
			k = k + 1;
			list[k] = format("%d:%s:%d", id, key, CoopIsHostSlot(slot) and 1 or 0);
			names[k] = id.." "..tostring(System:GetEntity(id):GetName() or "");
		end
	end
	local all = "";
	for i = 1, k do all = all..list[i].." "..names[i].."|"; end
	if (all == COOP_PListSent and _time > (COOP_PListAt or 0) and _time < (COOP_PListAt or 0) + 10) then return; end
	COOP_PListSent, COOP_PListAt = all, _time; -- and every 10 s for a list lost on the way
	COOP_PListSerial = mod(COOP_PListSerial + 1, 1000);
	-- the names too: a map change (LoadLevelMPServer) brings the players' entities to the clients
	-- without them, and the Esc menu's list and the player info showed nobody (owner's playtest
	-- 2026-11-20, item 4; COOP ClientStuff PNAME, tests/menu-after-map-change.txt)
	for i = 1, k do Server:BroadcastCommand("PNAME "..names[i]); end
	if (k == 0) then Server:BroadcastCommand("PLIST "..COOP_PListSerial); return; end
	CoopSendPacked("PLIST "..COOP_PListSerial, list);
end

function CoopAdminUnban(who)
	who = strlower(tostring(who or ""));
	local n = 0;
	for k, name in COOP_Banned do
		if (who == "all" or strlower(k) == who or strlower(tostring(name)) == who) then
			COOP_Banned[k] = nil;
			n = n + 1;
		end
	end
	CoopSaveBans();
	System:LogAlways(format("coop: %d unbanned", n));
end
function CoopAdminBans()
	local n = 0;
	for k, name in COOP_Banned do
		System:LogAlways(format("coop: banned %s (%s)", tostring(name), k));
		n = n + 1;
	end
	System:LogAlways(format("coop: %d banned", n));
end

-- Movie sequences (e.g. the heli fly-by on Pier, started by a ProximityTrigger) play only on
-- the machine that calls Movie:PlaySequence, and the entities they animate are not sent over
-- the network. The server forwards every sequence start/stop to the clients ("SEQ"/"SEQSTOP",
-- handled in COOP ClientStuff). Once: this file reloads on coop_restart.
if (not COOP_OrigPlaySequence) then
	COOP_OrigPlaySequence, COOP_OrigStopSequence = Movie.PlaySequence, Movie.StopSequence;
	Movie.PlaySequence = function(self, name)
		CoopMonEvent("S", "sequence "..tostring(name));
		COOP_SkipVotes = {}; -- a new vote for every sequence (CoopCountSkipVote)
		if (COOP_SeqStart) then COOP_SeqStart[tostring(name)] = _time; end -- for players who join later (CoopSendSequences)
		COOP_OrigPlaySequence(self, name);
		Server:BroadcastCommand("SEQ "..tostring(name));
	end
	Movie.StopSequence = function(self, name)
		COOP_OrigStopSequence(self, name);
		if (COOP_SeqStart and COOP_SeqStart[tostring(name)]) then COOP_SeqStart[tostring(name)] = -1000000; end -- a late joiner: to its end
		Server:BroadcastCommand("SEQSTOP "..tostring(name));
	end
end
