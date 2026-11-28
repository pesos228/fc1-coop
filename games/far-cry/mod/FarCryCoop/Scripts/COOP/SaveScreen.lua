-- FarCryCoop: a checkpoint reached with the Esc menu open. Loaded by the server rules
-- (gamerules.lua) and the client rules (ClientStuff.lua).
-- A checkpoint (GameEvent) runs single player's Game:OnBeforeSave and Game:OnAfterSave
-- (MenuScreens/Ingame/InGameSingle.lua): before, every UI screen off and "Saving Game" on with the UI
-- overlay; after, all screens off and the overlay off. Single player is paused in its menu, co-op
-- goes on behind it: the menu's screen went off while the game stayed in the menu, and the HUD
-- and "Saving Game" were drawn over a menu that no longer took the mouse (the host), or the frame
-- froze under it until "Return to Game" (a joined player, whose own copy of the trigger runs the
-- checkpoint too). Owner's playtest 2026-11-24, items 2 and 4; tests/menu-checkpoint.txt.
-- With the menu open neither runs: the menu stays; the save itself (COOP gamerules, Game:OnAfterSave)
-- goes on.
function CoopBeforeSaveScreen(self, stock)
	COOP_SaveInMenu = Game:IsInMenu() and 1 or nil;
	if (not COOP_SaveInMenu and stock) then return stock(self); end
end
function CoopAfterSaveScreen(self, stock)
	if (COOP_SaveInMenu) then COOP_SaveInMenu = nil; return; end
	if (stock) then return stock(self); end
end
-- Game:OnAfterSave of the server is COOP gamerules' (it calls CoopAfterSaveScreen itself); a joined
-- player's is the stock one. Taken once: after hosting, Game:OnAfterSave is the rules' one, which
-- calls the one before it (COOP_OldAfterSave); taken again after a join, host, join in one run of
-- the game, it would be this wrapper's own chain and call itself without end.
function CoopWrapSaveScreen()
	if (Game.OnBeforeSave and Game.OnBeforeSave ~= COOP_BeforeSave) then
		COOP_StockBeforeSave = Game.OnBeforeSave;
		COOP_BeforeSave = function(self) return CoopBeforeSaveScreen(self, COOP_StockBeforeSave); end
		Game.OnBeforeSave = COOP_BeforeSave;
	end
	if (not Game:IsServer() and Game.OnAfterSave and Game.OnAfterSave ~= COOP_AfterSave) then
		if (not COOP_StockAfterSave) then COOP_StockAfterSave = Game.OnAfterSave; end
		COOP_AfterSave = function(self) return CoopAfterSaveScreen(self, COOP_StockAfterSave); end
		Game.OnAfterSave = COOP_AfterSave;
	end
end
