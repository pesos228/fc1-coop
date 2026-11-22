-- FarCryCoop main menu: the game's own, with "Co-op" in place of "Campaign" and "Multiplayer"
-- (owner, docs/specs/in-game-menu.md: no single player in the mod's menu; one player is a co-op
-- game for one). The co-op screens live in MenuScreens/Coop.lua, loaded from here because
-- UISystem.lua loads this file before the other screens.

UI.PageMainScreen =
{
	GUI=
	{
		OnActivate = function(self)
			self.fActivateTime = System:GetCurrAsyncTime();
			if (CoopVoicePatchMenus) then CoopVoicePatchMenus(); end -- all menu scripts are in now
			if (CoopViewPatchMenus) then CoopViewPatchMenus(); end
		end,

		-- as in the game: credits and demo loops quit with escape into the game otherwise
		OnUpdate = function(self)
			if ((self.fActivateTime) and (System:GetCurrAsyncTime() - self.fActivateTime > 0.125)) then
				self.fActivateTime = nil;
				UI:EnableSwitch(1);
			end
		end
	},

	QuitYes = function()
		Game:SendMessage("Quit-Yes");
	end,

	ShowConfirmation = function()
		UI.YesNoBox(Localize("Quit"), Localize("QuitConfirmation"), UI.PageMainScreen.QuitYes);
	end,
}

AddUISideMenu(UI.PageMainScreen.GUI,
{
	{ "Coop", "Co-op", "Coop", },
	{ "Options", Localize("Options"), "Options", },
	{ "Profiles", Localize("Profiles"), "Profiles", },
	{ "Mods", Localize("Mods"), "Mods", },
	{ "DemoLoop", Localize("DemoLoop"), "DemoLoop", 0},
	{ "Credits", Localize("Credits"), "Credits", 0},
	{ "Quit", Localize("Quit"), UI.PageMainScreen.ShowConfirmation, },
});

UI:CreateScreenFromTable("MainScreen", UI.PageMainScreen.GUI);

UI.PageMainScreenInGame =
{
	GUI=
	{
		OnActivate = function(self)
			self.fActivateTime = System:GetCurrAsyncTime();
		end,

		OnUpdate = function(self)
			if ((self.fActivateTime) and (System:GetCurrAsyncTime() - self.fActivateTime > 0.125)) then
				self.fActivateTime = nil;
				UI:EnableSwitch(1);
			end
		end
	},
}

AddUISideMenu(UI.PageMainScreenInGame.GUI,
{
	{ "Return", Localize("ReturnToGame"), "$Return$", },
	{ "-", "-", "-", },
	{ "Coop", "Co-op", "Coop", },
	{ "CoopVote", "Call a vote", "CoopVote", },
	{ "Options", Localize("Options"), "Options", },
	{ "Profiles", Localize("Profiles"), "Profiles", },
	{ "Mods", Localize("Mods"), "Mods", },
	{ "Quit", Localize("Quit"), UI.PageMainScreen.ShowConfirmation, },
});

UI:CreateScreenFromTable("MainScreenInGame", UI.PageMainScreenInGame.GUI);

-- The game's own connect code (Multiplayer/Connecting.lua: a refused or lost connection, e.g.
-- "@ServerFull") sends the player to its "Multiplayer" screen, which this menu has no entry for
-- and no way back from: the Co-op screen instead (tests/menu-password.txt).
if (not COOP_GotoPage) then COOP_GotoPage = GotoPage; end
function GotoPage(PageName, Back, HideBackground)
	if (PageName == "Multiplayer") then PageName = "Coop"; end
	-- in a co-op game "Main Menu" (Options and the other pages) leads back to the co-op Esc menu
	-- (MenuScreens/CoopInGame.lua), not to the game's own in-game main screen
	-- with the menu's dark panel (BackScreen "BackStatic"): the "Main Menu" entries of the game's
	-- pages and of Co-op ask for none (showback 0, right for the game's own main screen), and the
	-- Esc menu came back with its list over the bare background (owner's playtest 2026-11-20,
	-- docs/specs/playtest-2026-11-20.md item 3)
	if (PageName == "$MainScreen$" and ClientStuff and ClientStuff.CoopMenu) then PageName, Back = ClientStuff:GetInGameMenuName(), nil; end
	return COOP_GotoPage(PageName, Back, HideBackground);
end

Script:LoadScript("Scripts/MenuScreens/Coop.lua", 1);
Script:LoadScript("Scripts/MenuScreens/CoopPlayer.lua", 1);
Script:LoadScript("Scripts/MenuScreens/CoopFind.lua", 1);
Script:LoadScript("Scripts/MenuScreens/CoopVoice.lua", 1);
Script:LoadScript("Scripts/MenuScreens/CoopView.lua", 1);
Script:LoadScript("Scripts/MenuScreens/CoopVote.lua", 1);
Script:LoadScript("Scripts/MenuScreens/CoopInGame.lua", 1);
